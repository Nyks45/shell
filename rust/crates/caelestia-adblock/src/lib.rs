//! Caelestia DNS ad-blocker daemon (`caelestia-dnsd`) and CLI controller (`caelestia-adblock`).
#![forbid(unsafe_code)]

mod api;
mod cli;
mod config;
mod dns;
mod filter;
mod safety;
mod stats;

use std::fs;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, RwLock};

use tokio::net::{TcpListener, UdpSocket as TokioUdpSocket};

use crate::config::{
    DEFAULT_API_ADDR, DEFAULT_CONFIG_PATH, DEFAULT_DATA_DIR, DEFAULT_DNS_ADDR, DEFAULT_TOKEN_PATH,
    DEFAULT_YAML_PATH, DnsdConfig,
};
use crate::dns::{DaemonState, DnsCache, UpstreamPool, run_dns_tcp, run_dns_udp};
use crate::stats::StatsStore;

pub fn run_cli(args: &[String]) -> i32 {
    cli::run(args)
}

pub fn run_daemon(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        if let Err(e) = daemon_self_test() {
            eprintln!("caelestia-dnsd self-test failed: {e}");
            return 1;
        }
        println!("{{\"selfTest\":\"ok\"}}");
        return 0;
    }

    let mut dns_listen = DEFAULT_DNS_ADDR.to_string();
    let mut api_listen = DEFAULT_API_ADDR.to_string();
    let mut cfg_path = PathBuf::from(DEFAULT_CONFIG_PATH);
    let mut data_dir = PathBuf::from(DEFAULT_DATA_DIR);
    let mut token_path = PathBuf::from(DEFAULT_TOKEN_PATH);
    let mut migrate_from: Option<PathBuf> = Some(PathBuf::from(DEFAULT_YAML_PATH));

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--dns-listen" if i + 1 < args.len() => {
                dns_listen = args[i + 1].clone();
                i += 2;
            }
            "--api-listen" if i + 1 < args.len() => {
                api_listen = args[i + 1].clone();
                i += 2;
            }
            "--config" if i + 1 < args.len() => {
                cfg_path = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--data" if i + 1 < args.len() => {
                data_dir = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--token" if i + 1 < args.len() => {
                token_path = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--migrate-from" if i + 1 < args.len() => {
                migrate_from = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--no-migrate" => {
                migrate_from = None;
                i += 1;
            }
            other => {
                eprintln!("caelestia-dnsd: unknown argument '{other}'");
                return 2;
            }
        }
    }

    let token_creds = fs::read_to_string(&token_path)
        .map(|s| s.trim().to_string())
        .unwrap_or_default();

    let mut cfg = DnsdConfig::load_or_migrate(&cfg_path, migrate_from.as_deref());
    let (engine, changed) = api::ensure_initial_rules_counts(&mut cfg, &data_dir);
    if changed {
        let _ = cfg.save(&cfg_path);
    }
    let upstream = Arc::new(UpstreamPool::from_config(&cfg));

    let state = Arc::new(DaemonState {
        cfg_path,
        data_dir,
        token_creds,
        cfg: Mutex::new(cfg),
        engine: RwLock::new(engine),
        stats: Mutex::new(StatsStore::default()),
        cache: Mutex::new(DnsCache::default()),
        safety: Mutex::new(safety::SafetyCache::default()),
        upstream: RwLock::new(upstream),
    });

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .max_blocking_threads(16)
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("caelestia-dnsd: tokio runtime init failed: {e}");
            return 1;
        }
    };

    rt.block_on(async move {
        let udp_sock = match TokioUdpSocket::bind(&dns_listen).await {
            Ok(s) => Arc::new(s),
            Err(e) => {
                eprintln!("caelestia-dnsd: bind UDP {dns_listen} failed: {e}");
                return 1;
            }
        };
        let tcp_dns = match TcpListener::bind(&dns_listen).await {
            Ok(l) => l,
            Err(e) => {
                eprintln!("caelestia-dnsd: bind TCP {dns_listen} failed: {e}");
                return 1;
            }
        };
        let api_listener = match TcpListener::bind(&api_listen).await {
            Ok(l) => l,
            Err(e) => {
                eprintln!("caelestia-dnsd: bind API {api_listen} failed: {e}");
                return 1;
            }
        };

        tokio::spawn(run_dns_udp(udp_sock, state.clone()));
        tokio::spawn(run_dns_tcp(tcp_dns, state.clone()));
        tokio::spawn(api::run_api_server(api_listener, state.clone()));
        tokio::spawn(api::run_periodic_filter_refresh(state));

        let _ = tokio::signal::ctrl_c().await;
        0
    })
}

fn daemon_self_test() -> Result<(), String> {
    let mut cfg = DnsdConfig {
        user_rules: vec![
            "||blocked.example.com^".to_string(),
            "@@||allow.blocked.example.com^".to_string(),
        ],
        ..DnsdConfig::default()
    };
    cfg.blocked_services.ids = vec!["tiktok".to_string()];
    let tmp = std::env::temp_dir().join("caelestia-dnsd-selftest");
    let _ = fs::remove_dir_all(&tmp);
    let filt_dir = tmp.join("data/filters");
    fs::create_dir_all(&filt_dir).map_err(|e| e.to_string())?;
    fs::write(filt_dir.join("1.txt"), "||ads.example.net^\n0.0.0.0 track.test\n")
        .map_err(|e| e.to_string())?;
    let (eng, _) = filter::FilterEngine::compile(&cfg, &tmp);
    let _ = fs::remove_dir_all(&tmp);

    if !eng.match_domain("sub.ads.example.net").reason.is_blocked() {
        return Err("filter match failed".into());
    }
    if eng.match_domain("allow.blocked.example.com").reason.is_blocked() {
        return Err("user allow override failed".into());
    }
    if !eng.match_domain("cdn.tiktok.com").reason.is_blocked() {
        return Err("blocked service match failed".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::parse_adguard_yaml;
    use crate::dns::{
        build_blocked_response, extract_response_info, parse_query, parse_upstream_list,
        UpstreamTarget,
    };
    use crate::filter::{FilterEngine, FilterReason};
    use std::net::{Ipv4Addr, SocketAddr};

    #[test]
    fn hosts_lines_can_name_several_sites() {
        let list = b"0.0.0.0 localhost ads.example.com track.example.com # x.example.com\n0.0.0.0 one.example.com\n";
        assert_eq!(FilterEngine::count_rules(list), 3);
    }

    fn sample_dns_query(name: &str, qtype: u16, txid: u16) -> Vec<u8> {
        let mut pkt = Vec::new();
        pkt.extend_from_slice(&txid.to_be_bytes());
        pkt.extend_from_slice(&[0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
        for lbl in name.split('.') {
            pkt.push(lbl.len() as u8);
            pkt.extend_from_slice(lbl.as_bytes());
        }
        pkt.push(0);
        pkt.extend_from_slice(&qtype.to_be_bytes());
        pkt.extend_from_slice(&1u16.to_be_bytes());
        pkt
    }

    #[test]
    fn parses_wire_query_and_builds_blocked_responses() {
        let req = sample_dns_query("pagead2.googlesyndication.com", 1, 0xABCD);
        let q = parse_query(&req).unwrap();
        assert_eq!(q.txid, 0xABCD);
        assert_eq!(q.qname, "pagead2.googlesyndication.com");
        assert_eq!(q.qtype, 1);

        let resp_zero = build_blocked_response(&req, &q, "default");
        assert_eq!(resp_zero[3] & 0x0F, 0);
        let (_, ans) = extract_response_info(&resp_zero);
        assert_eq!(ans, vec!["0.0.0.0"]);

        let req_v6 = sample_dns_query("pagead2.googlesyndication.com", 28, 0x1234);
        let q6 = parse_query(&req_v6).unwrap();
        let resp_v6 = build_blocked_response(&req_v6, &q6, "null_ip");
        let (_, ans6) = extract_response_info(&resp_v6);
        assert_eq!(ans6, vec!["::"]);

        let resp_nx = build_blocked_response(&req, &q, "nxdomain");
        assert_eq!(resp_nx[3] & 0x0F, 3);
    }

    #[test]
    fn migrates_adguard_yaml_cleanly() {
        let yaml = r#"
dns:
  bootstrap_dns:
    - 1.1.1.1
    - 9.9.9.9
  upstream_dns:
    - '[/warp-svc/]127.0.2.2'
    - https://dns.cloudflare.com/dns-query
  enable_dnssec: true
filters:
  - enabled: true
    url: https://example.com/1.txt
    name: List One
    id: 1
  - enabled: false
    url: https://example.com/2.txt
    name: List Two
    id: 2
user_rules:
  - '||bad.test^'
filtering:
  blocking_mode: nxdomain
  protection_enabled: true
  blocked_services:
    ids:
      - youtube
"#;
        let cfg = parse_adguard_yaml(yaml);
        assert_eq!(cfg.blocking_mode, "nxdomain");
        assert_eq!(cfg.filters.len(), 2);
        assert!(cfg.filters[0].enabled);
        assert!(!cfg.filters[1].enabled);
        assert_eq!(cfg.user_rules, vec!["||bad.test^"]);
        assert_eq!(cfg.blocked_services.ids, vec!["youtube"]);
        assert_eq!(cfg.upstream_dns.len(), 2);

        let targets = parse_upstream_list(&cfg.upstream_dns);
        assert!(matches!(
            &targets[0],
            UpstreamTarget::ConditionalUdp { domain_suffix, addr }
            if domain_suffix == "warp-svc" && *addr == SocketAddr::from((Ipv4Addr::new(127, 0, 2, 2), 53))
        ));
    }

    #[test]
    fn filter_priority_and_stats_work() {
        let tmp = std::env::temp_dir().join("caelestia-adblock-unit");
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("data/filters")).unwrap();
        fs::write(
            tmp.join("data/filters/1.txt"),
            "! comment\n||example.org^\n@@||safe.example.org^\n0.0.0.0 hosts-tracker.org\n",
        )
        .unwrap();

        let mut cfg = DnsdConfig::default();
        cfg.filters.truncate(1);
        cfg.user_rules = vec![
            "@@||sub.example.org^".to_string(),
            "||custom.block^".to_string(),
        ];
        cfg.blocked_services.ids = vec!["discord".to_string()];

        let (eng, counts) = FilterEngine::compile(&cfg, &tmp);
        let _ = fs::remove_dir_all(&tmp);
        assert_eq!(counts.get(&1).copied(), Some(3));
        assert_eq!(eng.match_domain("ads.example.org").reason, FilterReason::BlockedByFilter);
        assert_eq!(eng.match_domain("safe.example.org").reason, FilterReason::AllowedByFilter);
        assert_eq!(eng.match_domain("deep.sub.example.org").reason, FilterReason::AllowedByUserRule);
        assert_eq!(eng.match_domain("hosts-tracker.org").reason, FilterReason::BlockedByFilter);
        assert_eq!(eng.match_domain("cdn.discord.com").reason, FilterReason::BlockedService);
        assert_eq!(eng.match_domain("archlinux.org").reason, FilterReason::Allowed);

        let mut st = StatsStore::default();
        st.record(stats::QueryRecord {
            domain: "ads.example.org",
            qtype: "A",
            reason: FilterReason::BlockedByFilter,
            rule: "||example.org^",
            filter_id: 1,
            elapsed_ms: 0.5,
            answers: vec!["0.0.0.0".into()],
        });
        st.record(stats::QueryRecord {
            domain: "archlinux.org",
            qtype: "A",
            reason: FilterReason::Allowed,
            rule: "",
            filter_id: 0,
            elapsed_ms: 5.0,
            answers: vec!["95.217.163.246".into()],
        });
        let j = st.stats_json();
        assert_eq!(j["num_dns_queries"], 2);
        assert_eq!(j["num_blocked_filtering"], 1);
        assert_eq!(st.query_log("ads", "filtered", 10).len(), 1);
    }
}
