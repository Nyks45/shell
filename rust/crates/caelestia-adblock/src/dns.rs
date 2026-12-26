//! Safe RFC 1035 DNS wire parser/builder, bounded cache, BootstrapResolver,
//! DoH/UDP upstream forwarder, and async UDP+TCP DNS listeners.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, UdpSocket as TokioUdpSocket};
use ureq::Agent;
use ureq::unversioned::resolver::{ResolvedSocketAddrs, Resolver};
use ureq::unversioned::transport::{DefaultConnector, NextTimeout};

use crate::config::DnsdConfig;
use crate::filter::{FilterEngine, FilterReason, MatchOutcome};
use crate::safety::{self, SafetyCache};
use crate::stats::{QueryRecord, StatsStore};

const MAX_CACHE_ENTRIES: usize = 2048;

pub type SharedState = Arc<DaemonState>;

pub struct DaemonState {
    pub cfg_path: std::path::PathBuf,
    pub data_dir: std::path::PathBuf,
    pub token_creds: String,
    pub cfg: Mutex<DnsdConfig>,
    pub engine: RwLock<FilterEngine>,
    pub stats: Mutex<StatsStore>,
    pub cache: Mutex<DnsCache>,
    pub safety: Mutex<SafetyCache>,
    pub upstream: RwLock<Arc<UpstreamPool>>,
}

#[derive(Debug, Clone)]
pub struct DnsQuestion {
    pub txid: u16,
    pub qname: String,
    pub qtype: u16,
    pub qclass: u16,
    pub end_offset: usize,
}

impl DnsQuestion {
    pub fn qtype_name(&self) -> &'static str {
        match self.qtype {
            1 => "A",
            2 => "NS",
            5 => "CNAME",
            6 => "SOA",
            12 => "PTR",
            15 => "MX",
            16 => "TXT",
            28 => "AAAA",
            33 => "SRV",
            64 => "SVCB",
            65 => "HTTPS",
            255 => "ANY",
            _ => "OTHER",
        }
    }
}

#[derive(Debug, Clone)]
struct CacheEntry {
    wire: Vec<u8>,
    answers: Vec<String>,
    expires_at: Instant,
}

#[derive(Debug, Default)]
pub struct DnsCache {
    entries: HashMap<(String, u16), CacheEntry>,
}

impl DnsCache {
    pub fn clear(&mut self) {
        self.entries.clear();
    }

    pub fn get(&mut self, domain: &str, qtype: u16, txid: u16) -> Option<(Vec<u8>, Vec<String>)> {
        let key = (domain.to_string(), qtype);
        let entry = self.entries.get(&key)?;
        if Instant::now() >= entry.expires_at {
            self.entries.remove(&key);
            return None;
        }
        let mut wire = entry.wire.clone();
        rewrite_txid(&mut wire, txid);
        Some((wire, entry.answers.clone()))
    }

    pub fn insert(&mut self, domain: String, qtype: u16, wire: Vec<u8>, answers: Vec<String>, ttl_secs: u32) {
        if ttl_secs == 0 || wire.len() < 12 {
            return;
        }
        if self.entries.len() >= MAX_CACHE_ENTRIES {
            let now = Instant::now();
            self.entries.retain(|_, v| v.expires_at > now);
            if self.entries.len() >= MAX_CACHE_ENTRIES {
                // Evict ~1/4 arbitrarily if still full.
                let drop_keys: Vec<(String, u16)> = self
                    .entries
                    .keys()
                    .take(MAX_CACHE_ENTRIES / 4)
                    .cloned()
                    .collect();
                for k in drop_keys {
                    self.entries.remove(&k);
                }
            }
        }
        let ttl = u64::from(ttl_secs.clamp(30, 3600));
        self.entries.insert(
            (domain, qtype),
            CacheEntry {
                wire,
                answers,
                expires_at: Instant::now() + Duration::from_secs(ttl),
            },
        );
    }
}

fn read_name(pkt: &[u8], start: usize) -> Option<(String, usize)> {
    let mut pos = start;
    let mut out = String::new();
    let mut jumped = false;
    let mut next_after_ptr = 0usize;
    let mut hops = 0usize;

    loop {
        if pos >= pkt.len() || hops > 64 {
            return None;
        }
        hops += 1;
        let len = pkt[pos];
        if len == 0 {
            if !jumped {
                next_after_ptr = pos + 1;
            }
            return Some((out, next_after_ptr));
        }
        if (len & 0xC0) == 0xC0 {
            if pos + 1 >= pkt.len() {
                return None;
            }
            let offset = (((len & 0x3F) as usize) << 8) | (pkt[pos + 1] as usize);
            if offset >= pkt.len() {
                return None;
            }
            if !jumped {
                next_after_ptr = pos + 2;
                jumped = true;
            }
            pos = offset;
            continue;
        }
        if (len & 0xC0) != 0 {
            return None;
        }
        let label_len = len as usize;
        pos += 1;
        if pos + label_len > pkt.len() {
            return None;
        }
        if !out.is_empty() {
            out.push('.');
        }
        out.push_str(&String::from_utf8_lossy(&pkt[pos..pos + label_len]));
        pos += label_len;
        if out.len() > 255 {
            return None;
        }
    }
}

pub fn parse_query(pkt: &[u8]) -> Option<DnsQuestion> {
    if pkt.len() < 12 {
        return None;
    }
    let txid = u16::from_be_bytes([pkt[0], pkt[1]]);
    let qdcount = u16::from_be_bytes([pkt[4], pkt[5]]);
    if qdcount == 0 {
        return None;
    }
    let (qname, qend) = read_name(pkt, 12)?;
    if qend + 4 > pkt.len() {
        return None;
    }
    let qtype = u16::from_be_bytes([pkt[qend], pkt[qend + 1]]);
    let qclass = u16::from_be_bytes([pkt[qend + 2], pkt[qend + 3]]);
    Some(DnsQuestion {
        txid,
        qname: qname.to_ascii_lowercase(),
        qtype,
        qclass,
        end_offset: qend + 4,
    })
}

pub fn rewrite_txid(pkt: &mut [u8], txid: u16) {
    if pkt.len() >= 2 {
        let bytes = txid.to_be_bytes();
        pkt[0] = bytes[0];
        pkt[1] = bytes[1];
    }
}

pub fn build_blocked_response(req: &[u8], q: &DnsQuestion, mode: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(q.end_offset + 32);
    out.extend_from_slice(&req[..q.end_offset.min(req.len())]);
    if out.len() < 12 {
        return out;
    }
    let rd = out[2] & 0x01;
    let is_nx = mode == "nxdomain";
    out[2] = 0x80 | rd; // QR=1, Opcode=0, AA=0, TC=0, RD preserved
    out[3] = 0x80 | if is_nx { 0x03 } else { 0x00 }; // RA=1, RCODE=0 or NXDOMAIN(3)
    out[4..6].copy_from_slice(&1u16.to_be_bytes()); // QDCOUNT = 1
    out[6..8].copy_from_slice(&0u16.to_be_bytes()); // ANCOUNT
    out[8..10].copy_from_slice(&0u16.to_be_bytes()); // NSCOUNT
    out[10..12].copy_from_slice(&0u16.to_be_bytes()); // ARCOUNT

    if !is_nx && matches!(q.qtype, 1 | 28) {
        out[6..8].copy_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&[0xC0, 0x0C]); // Name pointer to question QNAME
        out.extend_from_slice(&q.qtype.to_be_bytes());
        out.extend_from_slice(&q.qclass.to_be_bytes());
        out.extend_from_slice(&10u32.to_be_bytes()); // TTL = 10s
        if q.qtype == 1 {
            out.extend_from_slice(&4u16.to_be_bytes());
            out.extend_from_slice(&[0, 0, 0, 0]);
        } else {
            out.extend_from_slice(&16u16.to_be_bytes());
            out.extend_from_slice(&[0u8; 16]);
        }
    }
    out
}

/// A question for NAME, as a client would send it.
pub fn build_query(name: &str, qtype: u16, txid: u16) -> Option<Vec<u8>> {
    let mut pkt = Vec::with_capacity(64);
    pkt.extend_from_slice(&txid.to_be_bytes());
    pkt.extend_from_slice(&[0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
    for label in name.trim_end_matches('.').split('.') {
        if label.is_empty() || label.len() > 63 {
            return None;
        }
        pkt.push(label.len() as u8);
        pkt.extend_from_slice(label.as_bytes());
    }
    pkt.push(0);
    pkt.extend_from_slice(&qtype.to_be_bytes());
    pkt.extend_from_slice(&1u16.to_be_bytes()); // IN
    Some(pkt)
}

/// The answer ADDRS (of the question's type) to REQ; none: "no such record".
pub fn build_address_response(req: &[u8], q: &DnsQuestion, addrs: &[IpAddr], ttl: u32) -> Vec<u8> {
    let mut out = build_servfail_response(req, q);
    if out.len() < 12 {
        return out;
    }
    out[3] = 0x80;
    let mut count = 0u16;
    for ip in addrs {
        let data = match (q.qtype, ip) {
            (1, IpAddr::V4(v4)) => v4.octets().to_vec(),
            (28, IpAddr::V6(v6)) => v6.octets().to_vec(),
            _ => continue,
        };
        out.extend_from_slice(&[0xC0, 0x0C]);
        out.extend_from_slice(&q.qtype.to_be_bytes());
        out.extend_from_slice(&q.qclass.to_be_bytes());
        out.extend_from_slice(&ttl.to_be_bytes());
        out.extend_from_slice(&(data.len() as u16).to_be_bytes());
        out.extend_from_slice(&data);
        count += 1;
    }
    out[6..8].copy_from_slice(&count.to_be_bytes());
    out
}

/// How long a UDP answer REQ's sender takes (its EDNS record, else 512 bytes).
fn udp_limit(req: &[u8], q: &DnsQuestion) -> usize {
    match req.get(q.end_offset..q.end_offset + 5) {
        Some([0, 0, 41, hi, lo]) => usize::from(u16::from_be_bytes([*hi, *lo])).max(512),
        _ => 512,
    }
}

pub fn build_servfail_response(req: &[u8], q: &DnsQuestion) -> Vec<u8> {
    let mut out = Vec::with_capacity(q.end_offset);
    out.extend_from_slice(&req[..q.end_offset.min(req.len())]);
    if out.len() >= 12 {
        let rd = out[2] & 0x01;
        out[2] = 0x80 | rd;
        out[3] = 0x82; // RA=1, RCODE=2 (SERVFAIL)
        out[4..6].copy_from_slice(&1u16.to_be_bytes());
        out[6..12].fill(0);
    }
    out
}

pub fn extract_response_info(resp: &[u8]) -> (u32, Vec<String>) {
    if resp.len() < 12 {
        return (0, Vec::new());
    }
    let qdcount = u16::from_be_bytes([resp[4], resp[5]]) as usize;
    let ancount = u16::from_be_bytes([resp[6], resp[7]]) as usize;
    let mut pos = 12usize;

    for _ in 0..qdcount {
        let Some((_, next)) = read_name(resp, pos) else {
            return (0, Vec::new());
        };
        if next + 4 > resp.len() {
            return (0, Vec::new());
        }
        pos = next + 4;
    }

    let mut min_ttl = u32::MAX;
    let mut answers = Vec::new();
    for _ in 0..ancount {
        let Some((_, next)) = read_name(resp, pos) else {
            break;
        };
        if next + 10 > resp.len() {
            break;
        }
        let rtype = u16::from_be_bytes([resp[next], resp[next + 1]]);
        let ttl = u32::from_be_bytes([resp[next + 4], resp[next + 5], resp[next + 6], resp[next + 7]]);
        let rdlen = u16::from_be_bytes([resp[next + 8], resp[next + 9]]) as usize;
        let rdata_start = next + 10;
        if rdata_start + rdlen > resp.len() {
            break;
        }
        // (0: not to be kept at all)
        min_ttl = min_ttl.min(ttl);
        let rdata = &resp[rdata_start..rdata_start + rdlen];
        match (rtype, rdlen) {
            (1, 4) => answers.push(Ipv4Addr::new(rdata[0], rdata[1], rdata[2], rdata[3]).to_string()),
            (28, 16) => {
                let mut octets = [0u8; 16];
                octets.copy_from_slice(rdata);
                answers.push(Ipv6Addr::from(octets).to_string());
            }
            (5, _) => {
                if let Some((cname, _)) = read_name(resp, rdata_start) {
                    answers.push(cname);
                }
            }
            _ => {}
        }
        pos = rdata_start + rdlen;
    }

    let ttl_out = if min_ttl == u32::MAX { 60 } else { min_ttl };
    (ttl_out, answers)
}

#[derive(Debug, Clone)]
pub enum UpstreamTarget {
    ConditionalUdp { domain_suffix: String, addr: SocketAddr },
    PlainUdp(SocketAddr),
    DoH(String),
}

fn parse_sockaddr(s: &str, default_port: u16) -> Option<SocketAddr> {
    if let Ok(sa) = s.parse::<SocketAddr>() {
        return Some(sa);
    }
    if let Ok(ip) = s.parse::<IpAddr>() {
        return Some(SocketAddr::new(ip, default_port));
    }
    None
}

pub fn parse_upstream_list(lines: &[String]) -> Vec<UpstreamTarget> {
    let mut out = Vec::new();
    for raw in lines {
        let t = raw.trim();
        if t.is_empty() {
            continue;
        }
        if let Some(rest) = t.strip_prefix("[/")
            && let Some((dom, addr_str)) = rest.split_once("/]")
        {
            if let Some(sa) = parse_sockaddr(addr_str.trim(), 53) {
                let dom_clean = dom.trim().trim_matches('.').to_ascii_lowercase();
                if !dom_clean.is_empty() {
                    out.push(UpstreamTarget::ConditionalUdp {
                        domain_suffix: dom_clean,
                        addr: sa,
                    });
                }
            }
            continue;
        }
        if t.starts_with("https://") || t.starts_with("http://") {
            out.push(UpstreamTarget::DoH(t.to_string()));
            continue;
        }
        if let Some(sa) = parse_sockaddr(t, 53) {
            out.push(UpstreamTarget::PlainUdp(sa));
        }
    }
    out
}

#[derive(Debug)]
pub struct BootstrapResolver {
    bootstraps: Vec<SocketAddr>,
    cache: Mutex<HashMap<String, (Vec<IpAddr>, Instant)>>,
}

impl BootstrapResolver {
    pub fn new(bootstrap_strings: &[String]) -> Self {
        let mut bootstraps = Vec::new();
        for s in bootstrap_strings {
            if let Some(sa) = parse_sockaddr(s.trim(), 53) {
                bootstraps.push(sa);
            }
        }
        if bootstraps.is_empty() {
            bootstraps.push(SocketAddr::new(IpAddr::V4(Ipv4Addr::new(1, 1, 1, 1)), 53));
            bootstraps.push(SocketAddr::new(IpAddr::V4(Ipv4Addr::new(9, 9, 9, 9)), 53));
        }
        Self {
            bootstraps,
            cache: Mutex::new(HashMap::new()),
        }
    }

    fn fallback_well_known(host: &str) -> Vec<IpAddr> {
        match host {
            "dns.cloudflare.com" | "cloudflare-dns.com" => vec![
                IpAddr::V4(Ipv4Addr::new(104, 16, 248, 249)),
                IpAddr::V4(Ipv4Addr::new(104, 16, 249, 249)),
            ],
            "dns.quad9.net" => vec![
                IpAddr::V4(Ipv4Addr::new(9, 9, 9, 9)),
                IpAddr::V4(Ipv4Addr::new(149, 112, 112, 112)),
            ],
            "dns.mullvad.net" => vec![IpAddr::V4(Ipv4Addr::new(194, 242, 2, 2))],
            "unfiltered.adguard-dns.com" => vec![
                IpAddr::V4(Ipv4Addr::new(94, 140, 14, 140)),
                IpAddr::V4(Ipv4Addr::new(94, 140, 14, 141)),
            ],
            "dns.google" => vec![
                IpAddr::V4(Ipv4Addr::new(8, 8, 8, 8)),
                IpAddr::V4(Ipv4Addr::new(8, 8, 4, 4)),
            ],
            _ => Vec::new(),
        }
    }

    fn resolve_via_bootstrap(&self, host: &str) -> Vec<IpAddr> {
        {
            let guard = self.cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((ips, exp)) = guard.get(host)
                && Instant::now() < *exp
                && !ips.is_empty()
            {
                return ips.clone();
            }
        }

        let mut ips = Vec::new();
        if let Some(query) = build_query(host, 1, 0xCA01) {
            for ns in &self.bootstraps {
                let bind_addr = if ns.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" };
                let Ok(sock) = UdpSocket::bind(bind_addr) else {
                    continue;
                };
                let _ = sock.set_read_timeout(Some(Duration::from_millis(1200)));
                if sock.send_to(&query, ns).is_err() {
                    continue;
                }
                let mut buf = [0u8; 1024];
                let Ok((n, _)) = sock.recv_from(&mut buf) else {
                    continue;
                };
                let (_, strs) = extract_response_info(&buf[..n]);
                for s in strs {
                    if let Ok(ip) = s.parse::<IpAddr>() {
                        ips.push(ip);
                    }
                }
                if !ips.is_empty() {
                    break;
                }
            }
        }

        if ips.is_empty() {
            ips = Self::fallback_well_known(host);
        }
        if !ips.is_empty() {
            let mut guard = self.cache.lock().unwrap_or_else(|e| e.into_inner());
            guard.insert(
                host.to_string(),
                (ips.clone(), Instant::now() + Duration::from_secs(600)),
            );
        }
        ips
    }
}

impl Resolver for BootstrapResolver {
    fn resolve(
        &self,
        uri: &http::Uri,
        _config: &ureq::config::Config,
        _timeout: NextTimeout,
    ) -> Result<ResolvedSocketAddrs, ureq::Error> {
        let Some(host) = uri.host() else {
            return Err(ureq::Error::HostNotFound);
        };
        let port = uri.port_u16().unwrap_or_else(|| {
            if uri.scheme_str() == Some("https") {
                443
            } else {
                80
            }
        });

        let mut out = self.empty();
        let host_clean = host.trim_matches(['[', ']']);
        if let Ok(ip) = host_clean.parse::<IpAddr>() {
            out.push(SocketAddr::new(ip, port));
            return Ok(out);
        }

        let ips = self.resolve_via_bootstrap(host_clean);
        if ips.is_empty() {
            return Err(ureq::Error::HostNotFound);
        }
        for ip in ips.into_iter().take(16) {
            out.push(SocketAddr::new(ip, port));
        }
        Ok(out)
    }
}

pub struct UpstreamPool {
    pub targets: Vec<UpstreamTarget>,
    pub agent: Agent,
}

impl UpstreamPool {
    pub fn from_config(cfg: &DnsdConfig) -> Self {
        let targets = parse_upstream_list(&cfg.upstream_dns);
        let resolver = BootstrapResolver::new(&cfg.bootstrap_dns);
        let ureq_cfg = ureq::Agent::config_builder()
            .timeout_global(Some(Duration::from_secs(6)))
            .timeout_connect(Some(Duration::from_secs(3)))
            .build();
        let agent = Agent::with_parts(ureq_cfg, DefaultConnector::default(), resolver);
        Self { targets, agent }
    }

    pub fn filter_fetch_agent(cfg: &DnsdConfig) -> Agent {
        let resolver = BootstrapResolver::new(&cfg.bootstrap_dns);
        let ureq_cfg = ureq::Agent::config_builder()
            .timeout_global(Some(Duration::from_secs(30)))
            .timeout_connect(Some(Duration::from_secs(5)))
            .build();
        Agent::with_parts(ureq_cfg, DefaultConnector::default(), resolver)
    }
}

fn domain_matches_suffix(domain: &str, suffix: &str) -> bool {
    domain == suffix
        || (domain.len() > suffix.len()
            && domain.ends_with(suffix)
            && domain.as_bytes()[domain.len() - suffix.len() - 1] == b'.')
}

async fn udp_forward(addr: SocketAddr, query: &[u8]) -> Option<Vec<u8>> {
    let bind_addr = if addr.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" };
    let sock = TokioUdpSocket::bind(bind_addr).await.ok()?;
    sock.connect(addr).await.ok()?;
    sock.send(query).await.ok()?;
    let mut buf = vec![0u8; 4096];
    let n = tokio::time::timeout(Duration::from_secs(4), sock.recv(&mut buf))
        .await
        .ok()?
        .ok()?;
    buf.truncate(n);
    Some(buf)
}

pub async fn doh_forward(agent: Agent, url: String, query: Vec<u8>) -> Option<Vec<u8>> {
    tokio::task::spawn_blocking(move || {
        let resp = agent
            .post(&url)
            .header("Content-Type", "application/dns-message")
            .header("Accept", "application/dns-message")
            .send(&query)
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let body = resp.into_body().read_to_vec().ok()?;
        (body.len() >= 12).then_some(body)
    })
    .await
    .ok()
    .flatten()
}

async fn forward_upstream(pool: Arc<UpstreamPool>, domain: &str, query: &[u8]) -> Option<Vec<u8>> {
    for target in &pool.targets {
        if let UpstreamTarget::ConditionalUdp {
            domain_suffix,
            addr,
        } = target
            && domain_matches_suffix(domain, domain_suffix)
        {
            if let Some(resp) = udp_forward(*addr, query).await {
                return Some(resp);
            }
            return None;
        }
    }

    // A server that doesn't answer within a moment (a connection from before sleep, a blocked
    // address) doesn't hold up the next; the last gets its full time
    let last = pool.targets.len().saturating_sub(1);
    for (i, target) in pool.targets.iter().enumerate() {
        let patience = Duration::from_millis(if i == last { 6000 } else { 2000 });
        match target {
            UpstreamTarget::DoH(url) => {
                if let Ok(Some(resp)) = tokio::time::timeout(
                    patience,
                    doh_forward(pool.agent.clone(), url.clone(), query.to_vec()),
                )
                .await
                {
                    return Some(resp);
                }
            }
            UpstreamTarget::PlainUdp(addr) => {
                if let Ok(Some(resp)) = tokio::time::timeout(patience, udp_forward(*addr, query)).await {
                    return Some(resp);
                }
            }
            UpstreamTarget::ConditionalUdp { .. } => {}
        }
    }
    None
}

fn record_query(
    state: &SharedState,
    q: &DnsQuestion,
    outcome: &MatchOutcome,
    elapsed_ms: f64,
    answers: Vec<String>,
) {
    state
        .stats
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .record(QueryRecord {
            domain: &q.qname,
            qtype: q.qtype_name(),
            reason: outcome.reason,
            rule: &outcome.rule,
            filter_id: outcome.filter_id,
            elapsed_ms,
            answers,
        });
}

pub async fn handle_dns_packet(state: SharedState, pkt: Vec<u8>) -> Vec<u8> {
    let start = Instant::now();
    let Some(q) = parse_query(&pkt) else {
        return Vec::new();
    };

    let (prot_on, blocking_mode, safe_host, malware, adult, dnssec) = {
        let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
        let (on, _) = cfg.effective_protection();
        (
            on,
            cfg.blocking_mode.clone(),
            safety::safe_search_host(&cfg.safe_search, &q.qname),
            cfg.safe_browsing,
            cfg.parental,
            cfg.dnssec_enabled,
        )
    };

    let outcome = if prot_on {
        let eng = state.engine.read().unwrap_or_else(|e| e.into_inner());
        eng.match_domain(&q.qname)
    } else {
        MatchOutcome {
            reason: FilterReason::Allowed,
            rule: String::new(),
            filter_id: 0,
        }
    };

    if prot_on && outcome.reason.is_blocked() {
        let resp = build_blocked_response(&pkt, &q, &blocking_mode);
        let (_, ans) = extract_response_info(&resp);
        record_query(&state, &q, &outcome, start.elapsed().as_secs_f64() * 1000.0, ans);
        return resp;
    }

    let pool = state
        .upstream
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    if prot_on
        && let Some(host) = safe_host
        && matches!(q.qtype, 1 | 28 | 65)
        && let Some(resp) = safe_search_answer(&pool, &pkt, &q, host).await
    {
        let (_, ans) = extract_response_info(&resp);
        let outcome = MatchOutcome {
            reason: FilterReason::SafeSearch,
            rule: host.to_string(),
            filter_id: 0,
        };
        record_query(&state, &q, &outcome, start.elapsed().as_secs_f64() * 1000.0, ans);
        return resp;
    }
    // The lists are asked at the same time as the name itself, so they cost no extra wait
    let checked = prot_on && outcome.reason != FilterReason::AllowedByUserRule && matches!(q.qtype, 1 | 28 | 65);
    let (resp, unsafe_reason) = tokio::join!(
        answer(&state, &pool, &pkt, &q, dnssec),
        safety::check(&state, &pool, &q.qname, checked && malware, checked && adult)
    );
    if let Some(reason) = unsafe_reason {
        let outcome = MatchOutcome {
            reason,
            rule: String::new(),
            filter_id: 0,
        };
        let resp = build_blocked_response(&pkt, &q, &blocking_mode);
        let (_, ans) = extract_response_info(&resp);
        record_query(&state, &q, &outcome, start.elapsed().as_secs_f64() * 1000.0, ans);
        return resp;
    }
    let Some((resp, ans)) = resp else {
        return build_servfail_response(&pkt, &q);
    };
    record_query(&state, &q, &outcome, start.elapsed().as_secs_f64() * 1000.0, ans);
    resp
}

/// The engine's filtered address under the name that was asked for.
async fn safe_search_answer(
    pool: &Arc<UpstreamPool>,
    pkt: &[u8],
    q: &DnsQuestion,
    host: &str,
) -> Option<Vec<u8>> {
    // (an HTTPS record could name the usual address: there is none then)
    if q.qtype == 65 {
        return Some(build_address_response(pkt, q, &[], 300));
    }
    let query = build_query(host, q.qtype, q.txid)?;
    let resp = forward_upstream(pool.clone(), host, &query).await?;
    let (ttl, answers) = extract_response_info(&resp);
    let addrs: Vec<IpAddr> = answers.iter().filter_map(|a| a.parse().ok()).collect();
    Some(build_address_response(pkt, q, &addrs, ttl.clamp(30, 3600)))
}

/// The answer to PKT with its addresses: remembered, else from the servers.
async fn answer(
    state: &SharedState,
    pool: &Arc<UpstreamPool>,
    pkt: &[u8],
    q: &DnsQuestion,
    dnssec: bool,
) -> Option<(Vec<u8>, Vec<String>)> {
    if let Some(cached) = state
        .cache
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&q.qname, q.qtype, q.txid)
    {
        return Some(cached);
    }
    let mut query = pkt.to_vec();
    if !dnssec {
        query[3] |= 0x10; // CD: the servers don't check signatures
    }
    let mut resp = forward_upstream(pool.clone(), &q.qname, &query).await?;
    rewrite_txid(&mut resp, q.txid);
    let (ttl, ans) = extract_response_info(&resp);
    let rcode = resp.get(3).map(|b| b & 0x0F).unwrap_or(2);
    let cut_short = resp.get(2).is_some_and(|b| b & 0x02 != 0);
    if rcode == 0 && !cut_short {
        state
            .cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(q.qname.clone(), q.qtype, resp.clone(), ans.clone(), ttl);
    }
    Some((resp, ans))
}

pub async fn run_dns_udp(sock: Arc<TokioUdpSocket>, state: SharedState) {
    let mut buf = vec![0u8; 4096];
    loop {
        let Ok((n, peer)) = sock.recv_from(&mut buf).await else {
            continue;
        };
        let pkt = buf[..n].to_vec();
        let sock_c = sock.clone();
        let st = state.clone();
        tokio::spawn(async move {
            let limit = parse_query(&pkt).map(|q| (udp_limit(&pkt, &q), q));
            let mut resp = handle_dns_packet(st, pkt.clone()).await;
            // Longer than the program takes: tell it to ask over TCP, not send half
            if let Some((limit, q)) = limit
                && resp.len() > limit
            {
                resp = build_servfail_response(&pkt, &q);
                resp[2] |= 0x02;
                resp[3] = 0x80;
            }
            if !resp.is_empty() {
                let _ = sock_c.send_to(&resp, peer).await;
            }
        });
    }
}

pub async fn run_dns_tcp(listener: TcpListener, state: SharedState) {
    loop {
        let Ok((mut stream, _)) = listener.accept().await else {
            continue;
        };
        let st = state.clone();
        tokio::spawn(async move {
            let mut len_buf = [0u8; 2];
            while tokio::time::timeout(Duration::from_secs(5), stream.read_exact(&mut len_buf))
                .await
                .is_ok_and(|r| r.is_ok())
            {
                let msg_len = u16::from_be_bytes(len_buf) as usize;
                if msg_len == 0 || msg_len > 16_384 {
                    break;
                }
                let mut pkt = vec![0u8; msg_len];
                if stream.read_exact(&mut pkt).await.is_err() {
                    break;
                }
                let resp = handle_dns_packet(st.clone(), pkt).await;
                if resp.is_empty() || resp.len() > u16::MAX as usize {
                    break;
                }
                let out_len = (resp.len() as u16).to_be_bytes();
                if stream.write_all(&out_len).await.is_err()
                    || stream.write_all(&resp).await.is_err()
                {
                    break;
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Needs the internet: `cargo test -- --ignored`. The first server is dead, the default second one has to answer.
    #[test]
    #[ignore]
    fn the_second_server_steps_in() {
        let mut cfg = DnsdConfig::default();
        cfg.upstream_dns[1] = "https://127.0.0.1:1/dns-query".into();
        let pool = Arc::new(UpstreamPool::from_config(&cfg));
        let rt = tokio::runtime::Runtime::new().unwrap();
        let query = build_query("example.com", 1, 7).unwrap();
        let got = rt
            .block_on(forward_upstream(pool, "example.com", &query))
            .expect("no answer");
        assert_eq!(got[3] & 15, 0);
        assert!(u16::from_be_bytes([got[6], got[7]]) > 0);
    }

    #[test]
    fn answers_under_the_asked_name() {
        let req = build_query("www.google.com", 1, 7).unwrap();
        let q = parse_query(&req).unwrap();
        let resp = build_address_response(&req, &q, &["216.239.38.120".parse().unwrap()], 300);
        assert_eq!(extract_response_info(&resp), (300, vec!["216.239.38.120".to_string()]));
        assert_eq!(parse_query(&resp).unwrap().qname, "www.google.com");
    }

    #[test]
    fn udp_limit_from_edns() {
        let mut req = build_query("example.com", 1, 7).unwrap();
        let q = parse_query(&req).unwrap();
        assert_eq!(udp_limit(&req, &q), 512);
        req.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(udp_limit(&req, &q), 4096);
    }

    #[test]
    fn zero_ttl_is_not_kept() {
        let req = build_query("example.com", 1, 7).unwrap();
        let q = parse_query(&req).unwrap();
        let resp = build_address_response(&req, &q, &["1.2.3.4".parse().unwrap()], 0);
        assert_eq!(extract_response_info(&resp).0, 0);
    }
}
