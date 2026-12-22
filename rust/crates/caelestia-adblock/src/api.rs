//! Lightweight loopback HTTP/1.1 control API matching AdGuard Home endpoints
//! consumed by `caelestia-adblock` and `caelestia-admin`.

use std::sync::Arc;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

use crate::config::{
    CURATED_SERVICES, DnsdConfig, FilterEntry, atomic_write, filter_file_path, now_ms, now_rfc3339,
};
use crate::dns::{SharedState, UpstreamPool};
use crate::filter::FilterEngine;

const VERSION_STR: &str = "caelestia-dnsd 0.1.0";

fn const_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn check_basic_auth(headers: &[httparse::Header<'_>], expected_creds: &str) -> bool {
    // No token file: nobody gets in, rather than everybody on this computer
    if expected_creds.is_empty() {
        return false;
    }
    let expected_header = format!("Basic {}", STANDARD.encode(expected_creds.as_bytes()));
    for h in headers {
        if h.name.eq_ignore_ascii_case("Authorization") {
            return const_time_eq(h.value, expected_header.as_bytes());
        }
    }
    false
}

fn query_param(raw_query: &str, wanted: &str) -> String {
    for pair in raw_query.split('&') {
        let Some((k, v)) = pair.split_once('=') else {
            continue;
        };
        if k == wanted {
            return percent_decode(v);
        }
    }
    String::new()
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or("");
                if let Ok(b) = u8::from_str_radix(hex, 16) {
                    out.push(b);
                    i += 3;
                    continue;
                }
                out.push(b'%');
                i += 1;
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

async fn write_http_json(stream: &mut TcpStream, status: u16, reason: &str, body: &str) {
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes()).await;
}

fn rebuild_and_save(state: &SharedState) -> Result<(), String> {
    let (cfg_clone, data_dir) = {
        let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
        let _ = cfg.effective_protection();
        (cfg.clone(), state.data_dir.clone())
    };
    let (engine, counts) = FilterEngine::compile(&cfg_clone, &data_dir);
    {
        // Only the counts: a setting changed while this compiled stays
        let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
        for f in &mut cfg.filters {
            if let Some(&c) = counts.get(&f.id) {
                f.rules_count = c;
            }
        }
        cfg.save(&state.cfg_path)
            .map_err(|e| format!("failed saving config: {e}"))?;
    }
    {
        let mut eng = state.engine.write().unwrap_or_else(|e| e.into_inner());
        *eng = engine;
    }
    state.cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
    Ok(())
}

/// Which lists to download.
enum Fetch<'a> {
    One(&'a str),
    Enabled,
    /// Those older than a day, or missing.
    Stale,
}

async fn download_filters(state: &SharedState, which: Fetch<'_>) -> Result<(), String> {
    let (cfg_snapshot, targets, data_dir) = {
        let cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
        let list: Vec<(u32, String)> = cfg
            .filters
            .iter()
            .filter(|f| match which {
                Fetch::One(u) => f.url == u,
                Fetch::Enabled => f.enabled,
                Fetch::Stale => f.enabled && is_stale(&state.data_dir, f.id),
            })
            .map(|f| (f.id, f.url.clone()))
            .collect();
        (cfg.clone(), list, state.data_dir.clone())
    };

    if targets.is_empty() {
        return Ok(());
    }

    // A failed source must not prevent the other lists from reaching the running engine.
    let (fetched, failures) = tokio::task::spawn_blocking(move || {
        let agent = UpstreamPool::filter_fetch_agent(&cfg_snapshot);
        let fetch = |id: u32, url: String| -> Result<usize, String> {
            let resp = agent
                .get(&url)
                .call()
                .map_err(|e| format!("download {url}: {e}"))?;
            if !resp.status().is_success() {
                return Err(format!("download {url}: HTTP {}", resp.status()));
            }
            let bytes = resp
                .into_body()
                .with_config()
                .limit(64 * 1024 * 1024)
                .read_to_vec()
                .map_err(|e| format!("read {url}: {e}"))?;
            let path = filter_file_path(&data_dir, id);
            // A login or error page instead of the list: keep the list there is
            if FilterEngine::count_rules(&bytes) == 0 {
                return Err(format!("{url} has no rules in it"));
            }
            atomic_write(&path, &bytes, 0o600)
                .map_err(|e| format!("write {}: {e}", path.display()))?;
            Ok(FilterEngine::count_rules_in_file(&path))
        };
        let mut results = Vec::new();
        let mut failures = Vec::new();
        for (id, url) in targets {
            match fetch(id, url) {
                Ok(count) => results.push((id, count, now_rfc3339())),
                Err(error) => failures.push(error),
            }
        }
        (results, failures)
    })
    .await
    .map_err(|e| format!("filter task panicked: {e}"))?;

    if fetched.is_empty() {
        return Err(failures.join(", "));
    }
    {
        let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
        for (id, count, ts) in fetched {
            if let Some(flt) = cfg.filters.iter_mut().find(|f| f.id == id) {
                flt.rules_count = count;
                flt.last_updated = ts;
            }
        }
    }
    rebuild_and_save(state)?;
    if failures.is_empty() {
        Ok(())
    } else {
        Err(failures.join(", "))
    }
}

#[derive(Deserialize)]
struct ProtectionReq {
    enabled: bool,
    #[serde(default)]
    duration: i64,
}

#[derive(Deserialize)]
struct SetUrlReq {
    url: String,
    data: SetUrlData,
}

#[derive(Deserialize)]
struct SetUrlData {
    name: String,
    url: String,
    enabled: bool,
}

#[derive(Deserialize)]
struct AddUrlReq {
    name: String,
    url: String,
}

#[derive(Deserialize)]
struct RemoveUrlReq {
    url: String,
}

#[derive(Deserialize)]
struct SetRulesReq {
    rules: Vec<String>,
}

#[derive(Deserialize)]
struct BlockedServicesUpdateReq {
    ids: Vec<String>,
    schedule: Option<serde_json::Value>,
}

#[derive(Deserialize)]
struct DnsConfigReq {
    upstream_dns: Option<Vec<String>>,
    bootstrap_dns: Option<Vec<String>>,
    dnssec_enabled: Option<bool>,
    blocking_mode: Option<String>,
}

async fn handle_api_request(state: &SharedState, method: &str, full_path: &str, body: &[u8]) -> (u16, &'static str, String) {
    let (path, query) = full_path.split_once('?').unwrap_or((full_path, ""));

    match (method, path) {
        ("GET", "/control/status") => {
            let (prot, rem) = {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                let prev = cfg.protection_enabled;
                let res = cfg.effective_protection();
                if prev != cfg.protection_enabled {
                    let _ = cfg.save(&state.cfg_path);
                }
                res
            };
            (
                200,
                "OK",
                serde_json::json!({
                    "protection_enabled": prot,
                    "protection_disabled_duration": rem,
                    "version": VERSION_STR,
                    "running": true,
                })
                .to_string(),
            )
        }
        ("POST", "/control/protection") => {
            let Ok(req) = serde_json::from_slice::<ProtectionReq>(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                cfg.protection_enabled = req.enabled;
                cfg.pause_until_ms = if !req.enabled && req.duration > 0 {
                    now_ms() + req.duration
                } else {
                    0
                };
                if let Err(e) = cfg.save(&state.cfg_path) {
                    return (500, "Internal Server Error", format!("{{\"error\":\"{e}\"}}"));
                }
            }
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/stats") => {
            let val = state
                .stats
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .stats_json();
            (200, "OK", val.to_string())
        }
        ("POST", "/control/stats_reset") => {
            state
                .stats
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .reset_stats();
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/querylog") => {
            let limit = query_param(query, "limit")
                .parse::<usize>()
                .unwrap_or(100);
            let search = query_param(query, "search");
            let status = query_param(query, "response_status");
            let data = state
                .stats
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .query_log(&search, &status, limit);
            (200, "OK", serde_json::json!({ "data": data }).to_string())
        }
        ("POST", "/control/querylog_clear") => {
            state
                .stats
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear_log();
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/filtering/status") => {
            let (filters, user_rules) = {
                let cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                (cfg.filters.clone(), cfg.user_rules.clone())
            };
            (
                200,
                "OK",
                serde_json::json!({
                    "enabled": true,
                    "filters": filters,
                    "user_rules": user_rules,
                })
                .to_string(),
            )
        }
        ("POST", "/control/filtering/set_url") => {
            let Ok(req) = serde_json::from_slice::<SetUrlReq>(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            let (need_fetch, before) = {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                let Some(f) = cfg.filters.iter_mut().find(|f| f.url == req.url) else {
                    return (400, "Bad Request", "{\"error\":\"filter not found\"}".to_string());
                };
                let before = f.clone();
                let moved = f.url != req.data.url;
                f.url = req.data.url.clone();
                f.name = req.data.name;
                f.enabled = req.data.enabled;
                (
                    moved || (f.enabled && !filter_file_path(&state.data_dir, f.id).is_file()),
                    before,
                )
            };
            if need_fetch
                && let Err(e) = download_filters(state, Fetch::One(&req.data.url)).await
            {
                // As it was: a list that can't be had isn't shown as changed or on
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(f) = cfg.filters.iter_mut().find(|f| f.id == before.id) {
                    *f = before;
                }
                return (502, "Bad Gateway", serde_json::json!({ "error": e }).to_string());
            }
            if let Err(e) = rebuild_and_save(state) {
                return (500, "Internal Server Error", serde_json::json!({ "error": e }).to_string());
            }
            (200, "OK", "{}".to_string())
        }
        ("POST", "/control/filtering/add_url") => {
            let Ok(req) = serde_json::from_slice::<AddUrlReq>(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            let url = req.url.trim().to_string();
            if !(url.starts_with("https://") || url.starts_with("http://")) {
                return (400, "Bad Request", "{\"error\":\"invalid URL\"}".to_string());
            }
            let added = {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                if cfg.filters.iter().any(|f| f.url == url) {
                    None
                } else {
                    let id = cfg.next_filter_id();
                    cfg.filters.push(FilterEntry {
                        id,
                        name: if req.name.trim().is_empty() {
                            url.clone()
                        } else {
                            req.name.trim().to_string()
                        },
                        url: url.clone(),
                        rules_count: 0,
                        enabled: true,
                        last_updated: String::new(),
                    });
                    Some(id)
                }
            };
            if let Err(e) = download_filters(state, Fetch::One(&url)).await {
                if let Some(id) = added {
                    let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                    cfg.filters.retain(|f| f.id != id);
                }
                return (502, "Bad Gateway", serde_json::json!({ "error": e }).to_string());
            }
            (200, "OK", "{}".to_string())
        }
        ("POST", "/control/filtering/remove_url") => {
            let Ok(req) = serde_json::from_slice::<RemoveUrlReq>(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            let removed_ids: Vec<u32> = {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                let ids: Vec<u32> = cfg
                    .filters
                    .iter()
                    .filter(|f| f.url == req.url)
                    .map(|f| f.id)
                    .collect();
                cfg.filters.retain(|f| f.url != req.url);
                ids
            };
            for id in removed_ids {
                FilterEngine::remove_filter_file(&state.data_dir, id);
            }
            if let Err(e) = rebuild_and_save(state) {
                return (500, "Internal Server Error", serde_json::json!({ "error": e }).to_string());
            }
            (200, "OK", "{}".to_string())
        }
        ("POST", "/control/filtering/refresh") => {
            if let Err(e) = download_filters(state, Fetch::Enabled).await {
                return (502, "Bad Gateway", serde_json::json!({ "error": e }).to_string());
            }
            (200, "OK", "{}".to_string())
        }
        ("POST", "/control/filtering/set_rules") => {
            let Ok(req) = serde_json::from_slice::<SetRulesReq>(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                cfg.user_rules = req
                    .rules
                    .into_iter()
                    .map(|r| r.trim().to_string())
                    .filter(|r| !r.is_empty())
                    .collect();
            }
            if let Err(e) = rebuild_and_save(state) {
                return (500, "Internal Server Error", serde_json::json!({ "error": e }).to_string());
            }
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/safebrowsing/status") => {
            let en = state.cfg.lock().unwrap_or_else(|e| e.into_inner()).safe_browsing;
            (200, "OK", serde_json::json!({ "enabled": en }).to_string())
        }
        ("POST", "/control/safebrowsing/enable") | ("POST", "/control/safebrowsing/disable") => {
            let en = path.ends_with("/enable");
            {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                cfg.safe_browsing = en;
                let _ = cfg.save(&state.cfg_path);
            }
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/parental/status") => {
            let en = state.cfg.lock().unwrap_or_else(|e| e.into_inner()).parental;
            (200, "OK", serde_json::json!({ "enabled": en }).to_string())
        }
        ("POST", "/control/parental/enable") | ("POST", "/control/parental/disable") => {
            let en = path.ends_with("/enable");
            {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                cfg.parental = en;
                let _ = cfg.save(&state.cfg_path);
            }
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/safesearch/status") => {
            let ss = state.cfg.lock().unwrap_or_else(|e| e.into_inner()).safe_search.clone();
            (200, "OK", serde_json::to_string(&ss).unwrap_or_else(|_| "{}".to_string()))
        }
        ("PUT", "/control/safesearch/settings") => {
            let Ok(ss) = serde_json::from_slice(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                cfg.safe_search = ss;
                let _ = cfg.save(&state.cfg_path);
            }
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/blocked_services/get") => {
            let bs = state.cfg.lock().unwrap_or_else(|e| e.into_inner()).blocked_services.clone();
            (200, "OK", serde_json::to_string(&bs).unwrap_or_else(|_| "{}".to_string()))
        }
        ("GET", "/control/blocked_services/all") => {
            let list: Vec<serde_json::Value> = CURATED_SERVICES
                .iter()
                .map(|s| serde_json::json!({ "id": s.id, "name": s.name }))
                .collect();
            (200, "OK", serde_json::json!({ "blocked_services": list }).to_string())
        }
        ("PUT", "/control/blocked_services/update") => {
            let Ok(req) = serde_json::from_slice::<BlockedServicesUpdateReq>(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                cfg.blocked_services.ids = req.ids;
                if let Some(sched) = req.schedule {
                    cfg.blocked_services.schedule = sched;
                }
            }
            if let Err(e) = rebuild_and_save(state) {
                return (500, "Internal Server Error", serde_json::json!({ "error": e }).to_string());
            }
            (200, "OK", "{}".to_string())
        }
        ("GET", "/control/dns_info") => {
            let cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
            (
                200,
                "OK",
                serde_json::json!({
                    "upstream_dns": cfg.upstream_dns,
                    "bootstrap_dns": cfg.bootstrap_dns,
                    "dnssec_enabled": cfg.dnssec_enabled,
                    "blocking_mode": cfg.blocking_mode,
                })
                .to_string(),
            )
        }
        ("POST", "/control/dns_config") => {
            let Ok(req) = serde_json::from_slice::<DnsConfigReq>(body) else {
                return (400, "Bad Request", "{\"error\":\"invalid JSON\"}".to_string());
            };
            let new_pool = {
                let mut cfg = state.cfg.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(u) = req.upstream_dns {
                    cfg.upstream_dns = u;
                }
                if let Some(b) = req.bootstrap_dns {
                    cfg.bootstrap_dns = b;
                }
                if let Some(d) = req.dnssec_enabled {
                    cfg.dnssec_enabled = d;
                }
                if let Some(m) = req.blocking_mode
                    && matches!(m.as_str(), "default" | "nxdomain" | "null_ip")
                {
                    cfg.blocking_mode = m;
                }
                if let Err(e) = cfg.save(&state.cfg_path) {
                    return (500, "Internal Server Error", serde_json::json!({ "error": e.to_string() }).to_string());
                }
                Arc::new(UpstreamPool::from_config(&cfg))
            };
            *state.upstream.write().unwrap_or_else(|e| e.into_inner()) = new_pool;
            state.cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
            (200, "OK", "{}".to_string())
        }
        _ => (404, "Not Found", "{\"error\":\"not found\"}".to_string()),
    }
}

async fn handle_http_conn(mut stream: TcpStream, state: SharedState) {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 2048];
    let header_end: usize;

    loop {
        if buf.len() > 64 * 1024 {
            write_http_json(&mut stream, 413, "Payload Too Large", "{\"error\":\"headers too large\"}").await;
            return;
        }
        let Ok(Ok(n)) = tokio::time::timeout(std::time::Duration::from_secs(5), stream.read(&mut tmp)).await else {
            return;
        };
        if n == 0 {
            return;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
    }

    let (method, path, authorized, content_len) = {
        let mut headers = [httparse::EMPTY_HEADER; 32];
        let mut req = httparse::Request::new(&mut headers);
        match req.parse(&buf[..header_end]) {
            Ok(httparse::Status::Complete(_)) => {
                let method = req.method.unwrap_or("").to_string();
                let path = req.path.unwrap_or("").to_string();
                let authorized = check_basic_auth(req.headers, &state.token_creds);
                let content_len = req
                    .headers
                    .iter()
                    .find(|h| h.name.eq_ignore_ascii_case("Content-Length"))
                    .and_then(|h| std::str::from_utf8(h.value).ok())
                    .and_then(|s| s.trim().parse::<usize>().ok())
                    .unwrap_or(0)
                    .min(1024 * 1024);
                (method, path, authorized, content_len)
            }
            _ => {
                write_http_json(&mut stream, 400, "Bad Request", "{\"error\":\"malformed request\"}").await;
                return;
            }
        }
    };

    if !authorized {
        write_http_json(&mut stream, 401, "Unauthorized", "{\"error\":\"unauthorized\"}").await;
        return;
    }

    while buf.len() < header_end + content_len {
        let Ok(Ok(n)) = tokio::time::timeout(std::time::Duration::from_secs(5), stream.read(&mut tmp)).await else {
            return;
        };
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    let body_end = (header_end + content_len).min(buf.len());
    let body = &buf[header_end..body_end];

    let (code, reason, resp_body) = handle_api_request(&state, &method, &path, body).await;
    write_http_json(&mut stream, code, reason, &resp_body).await;
}

pub async fn run_api_server(listener: TcpListener, state: SharedState) {
    loop {
        let Ok((stream, _)) = listener.accept().await else {
            continue;
        };
        let st = state.clone();
        tokio::spawn(async move {
            handle_http_conn(stream, st).await;
        });
    }
}

/// Keeps the block lists at most a day old. Checked by the files' age once an hour: a 24 h
/// interval timer stops while the laptop sleeps and restarts with every boot, so it rarely
/// fired, and a fresh setup (no files yet) blocked nothing until it did.
pub async fn run_periodic_filter_refresh(state: SharedState) {
    loop {
        if let Err(e) = download_filters(&state, Fetch::Stale).await {
            eprintln!("caelestia-dnsd: list update: {e}");
        }
        tokio::time::sleep(std::time::Duration::from_secs(3600)).await;
    }
}

fn is_stale(data_dir: &std::path::Path, id: u32) -> bool {
    const MAX_AGE: std::time::Duration = std::time::Duration::from_secs(24 * 3600);
    std::fs::metadata(filter_file_path(data_dir, id))
        .and_then(|m| m.modified())
        .map_or(true, |t| t.elapsed().is_ok_and(|age| age > MAX_AGE))
}

pub fn ensure_initial_rules_counts(cfg: &mut DnsdConfig, data_dir: &std::path::Path) -> (FilterEngine, bool) {
    let (engine, counts) = FilterEngine::compile(cfg, data_dir);
    let mut changed = false;
    for f in &mut cfg.filters {
        if let Some(&c) = counts.get(&f.id)
            && f.rules_count != c
        {
            f.rules_count = c;
            changed = true;
        }
    }
    (engine, changed)
}
