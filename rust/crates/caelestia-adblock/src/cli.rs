//! Drop-in CLI controller for `services/AdBlocker.qml` (`caelestia-adblock`).
//!
//! Preserves exact JSON stdout/stderr schemas, mock mode (`CAELESTIA_ADBLOCK_MOCK=1`),
//! and argument forms of the legacy Python script.

use std::fs;
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Map, Value, json};

use crate::config::{
    CURATED_SERVICES, DEFAULT_CONFIG_PATH, DEFAULT_TOKEN_PATH, DEFAULT_YAML_PATH, NM_DROPIN,
    RESOLVED_DROPIN, now_ms, now_rfc3339,
};

const API_BASE: &str = "http://127.0.0.1:3053";
const MOCK_FILE: &str = "/tmp/caelestia-adblock-mock.json";

fn is_mock() -> bool {
    matches!(
        std::env::var("CAELESTIA_ADBLOCK_MOCK")
            .unwrap_or_default()
            .as_str(),
        "1" | "true" | "yes"
    )
}

fn find_adblock_bin() -> bool {
    [
        "/usr/lib/caelestia/caelestia-dnsd",
        "/usr/bin/adguardhome",
        "/usr/bin/AdGuardHome",
    ]
    .iter()
    .any(|p| {
        fs::metadata(p)
            .map(|m| m.is_file() && (m.permissions().mode() & 0o111) != 0)
            .unwrap_or(false)
    })
}

fn read_auth_header() -> Result<String, String> {
    let raw = fs::read_to_string(DEFAULT_TOKEN_PATH)
        .map_err(|e| format!("Failed to read {DEFAULT_TOKEN_PATH}: {e}"))?;
    Ok(format!("Basic {}", STANDARD.encode(raw.trim().as_bytes())))
}

fn api_call(method: &str, path: &str, payload: Option<&Value>, timeout_secs: u64) -> Result<Value, String> {
    let auth = read_auth_header()?;
    let cfg = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(timeout_secs)))
        .http_status_as_error(false)
        .build();
    let agent = ureq::Agent::new_with_config(cfg);
    let url = format!("{API_BASE}{path}");

    let resp = match method {
        "GET" => agent.get(&url).header("Authorization", &auth).call(),
        "POST" => {
            let req = agent.post(&url).header("Authorization", &auth);
            if let Some(p) = payload {
                req.header("Content-Type", "application/json")
                    .send(serde_json::to_vec(p).map_err(|e| e.to_string())?)
            } else {
                req.send(&[][..])
            }
        }
        "PUT" => {
            let req = agent.put(&url).header("Authorization", &auth);
            if let Some(p) = payload {
                req.header("Content-Type", "application/json")
                    .send(serde_json::to_vec(p).map_err(|e| e.to_string())?)
            } else {
                req.send(&[][..])
            }
        }
        other => return Err(format!("Unsupported HTTP method: {other}")),
    }
    .map_err(|e| format!("Cannot reach DNS blocker API: {e}"))?;

    let status = resp.status();
    let text = resp
        .into_body()
        .read_to_string()
        .unwrap_or_default()
        .trim()
        .to_string();
    if !status.is_success() {
        return Err(format!("AdBlock API {method} {path} failed ({status}): {text}"));
    }
    if text.is_empty() {
        return Ok(json!({}));
    }
    Ok(serde_json::from_str(&text).unwrap_or_else(|_| json!({ "text": text })))
}

fn curated_services_json() -> Value {
    Value::Array(
        CURATED_SERVICES
            .iter()
            .map(|s| json!({ "id": s.id, "name": s.name }))
            .collect(),
    )
}

fn default_mock_state() -> Value {
    let now = now_ms();
    json!({
        "installed": true,
        "configured": true,
        "serviceActive": true,
        "dnsRouted": true,
        "protectionEnabled": true,
        "pauseUntilMs": 0,
        "version": "v1.0.0",
        "warpActive": false,
        "stats": {
            "numDnsQueries": 14820,
            "numBlockedFiltering": 3412,
            "blockedPercent": 23.0,
            "avgProcessingMs": 3.4,
            "numReplacedSafebrowsing": 4,
            "numReplacedParental": 0,
            "topBlockedDomains": [
                {"domain": "pagead2.googlesyndication.com", "count": 642},
                {"domain": "graph.instagram.com", "count": 489},
                {"domain": "telemetry.mozilla.org", "count": 318},
            ],
            "topQueriedDomains": [
                {"domain": "github.com", "count": 512},
                {"domain": "cloudflare.com", "count": 401},
                {"domain": "archlinux.org", "count": 287},
            ],
            "dnsQueriesSeries": [180, 120, 95, 70, 65, 90, 210, 460, 720, 890, 950, 1020, 980, 870, 910, 1100, 1240, 1180, 960, 820, 690, 540, 410, 260],
            "blockedSeries": [41, 28, 19, 14, 12, 18, 52, 110, 168, 215, 224, 241, 220, 198, 205, 264, 290, 275, 222, 186, 154, 121, 88, 57],
        },
        "filters": [
            {
                "id": 1,
                "name": "AdGuard DNS filter",
                "url": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt",
                "rulesCount": 78420,
                "enabled": true,
                "lastUpdated": "2026-11-24T10:00:00Z",
            },
            {
                "id": 2,
                "name": "HaGeZi's Normal Blocklist",
                "url": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_34.txt",
                "rulesCount": 145120,
                "enabled": true,
                "lastUpdated": "2026-11-24T10:00:00Z",
            },
        ],
        "userRules": ["||ads.example.com^", "@@||analytics.trusted.dev^"],
        "safeBrowsing": true,
        "safeSearch": false,
        "parental": false,
        "blockedServices": ["tiktok"],
        "availableServices": curated_services_json(),
        "upstreamDns": ["https://dns.cloudflare.com/dns-query", "https://unfiltered.adguard-dns.com/dns-query"],
        "bootstrapDns": ["1.1.1.1", "9.9.9.9"],
        "dnssecEnabled": true,
        "blockingMode": "default",
        "queryLog": [
            {"time": now - 4000, "domain": "doubleclick.net", "type": "HTTPS", "blocked": true, "reason": "Blocked by filter list", "rule": "||doubleclick.net^", "filterId": 1, "elapsedMs": 0.4, "answer": "0.0.0.0"},
            {"time": now - 9000, "domain": "api.github.com", "type": "A", "blocked": false, "reason": "Allowed", "rule": "", "filterId": 0, "elapsedMs": 8.2, "answer": "140.82.121.6"},
        ],
    })
}

fn load_mock() -> Value {
    if let Ok(raw) = fs::read_to_string(MOCK_FILE)
        && let Ok(val @ Value::Object(_)) = serde_json::from_str::<Value>(&raw)
    {
        return val;
    }
    let data = default_mock_state();
    let _ = save_mock(&data);
    data
}

fn save_mock(data: &Value) -> Result<(), String> {
    let tmp = format!("{MOCK_FILE}.tmp");
    let bytes = serde_json::to_vec_pretty(data).map_err(|e| e.to_string())?;
    fs::write(&tmp, bytes).map_err(|e| e.to_string())?;
    fs::rename(&tmp, MOCK_FILE).map_err(|e| e.to_string())?;
    Ok(())
}

fn mock_status(data: &mut Value) -> Value {
    let now = now_ms();
    let prot = data.get("protectionEnabled").and_then(|v| v.as_bool()).unwrap_or(true);
    let pause_until = data.get("pauseUntilMs").and_then(|v| v.as_i64()).unwrap_or(0);
    if !prot && pause_until > 0 && pause_until <= now {
        data["protectionEnabled"] = Value::Bool(true);
        data["pauseUntilMs"] = Value::from(0);
        let _ = save_mock(data);
    }
    let prot_now = data.get("protectionEnabled").and_then(|v| v.as_bool()).unwrap_or(true);
    let pause_now = data.get("pauseUntilMs").and_then(|v| v.as_i64()).unwrap_or(0);
    let rem_ms = if !prot_now && pause_now > now { pause_now - now } else { 0 };
    json!({
        "installed": data.get("installed").and_then(|v| v.as_bool()).unwrap_or(true),
        "configured": data.get("configured").and_then(|v| v.as_bool()).unwrap_or(true),
        "serviceActive": data.get("serviceActive").and_then(|v| v.as_bool()).unwrap_or(true),
        "dnsRouted": data.get("dnsRouted").and_then(|v| v.as_bool()).unwrap_or(true),
        "protectionEnabled": prot_now,
        "pauseRemainingMs": rem_ms,
        "version": data.get("version").and_then(|v| v.as_str()).unwrap_or("v1.0.0"),
        "warpActive": data.get("warpActive").and_then(|v| v.as_bool()).unwrap_or(false),
        "stats": data.get("stats").cloned().unwrap_or_else(|| json!({})),
        "filters": data.get("filters").cloned().unwrap_or_else(|| json!([])),
        "userRules": data.get("userRules").cloned().unwrap_or_else(|| json!([])),
        "safeBrowsing": data.get("safeBrowsing").and_then(|v| v.as_bool()).unwrap_or(false),
        "safeSearch": data.get("safeSearch").and_then(|v| v.as_bool()).unwrap_or(false),
        "safeSearchYoutube": data.get("safeSearchYoutube").and_then(|v| v.as_bool()).unwrap_or(true),
        "parental": data.get("parental").and_then(|v| v.as_bool()).unwrap_or(false),
        "blockedServices": data.get("blockedServices").cloned().unwrap_or_else(|| json!([])),
        "availableServices": data.get("availableServices").cloned().unwrap_or_else(curated_services_json),
        "upstreamDns": data.get("upstreamDns").cloned().unwrap_or_else(|| json!([])),
        "bootstrapDns": data.get("bootstrapDns").cloned().unwrap_or_else(|| json!([])),
        "dnssecEnabled": data.get("dnssecEnabled").and_then(|v| v.as_bool()).unwrap_or(true),
        "blockingMode": data.get("blockingMode").and_then(|v| v.as_str()).unwrap_or("default"),
    })
}

fn domain_from_rule(rule: &str) -> &str {
    let r = rule.trim();
    if let Some(rest) = r.strip_prefix("@@||").and_then(|s| s.strip_suffix('^')) {
        return rest;
    }
    if let Some(rest) = r.strip_prefix("||").and_then(|s| s.strip_suffix('^')) {
        return rest;
    }
    ""
}

pub fn normalize_domain_input(raw: &str) -> Result<String, String> {
    let mut d = raw.trim().to_ascii_lowercase();
    if let Some(pos) = d.find("://")
        && d[..pos].bytes().all(|b| b.is_ascii_alphabetic())
    {
        d = d[pos + 3..].to_string();
    }
    let host = d.split('/').next().unwrap_or("").split(':').next().unwrap_or("").trim_matches('.');
    if host.is_empty()
        || host.len() > 253
        || !host
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'-' | b'_'))
    {
        return Err(format!("Invalid domain: {raw:?}"));
    }
    Ok(host.to_string())
}

fn normalize_pairs(entries: Option<&Vec<Value>>) -> Vec<Value> {
    let mut out = Vec::new();
    for item in entries.into_iter().flatten() {
        if let Some(obj) = item.as_object() {
            for (k, v) in obj {
                out.push(json!({
                    "domain": k,
                    "count": v.as_i64().unwrap_or(0),
                }));
            }
        }
    }
    out
}

fn format_reason(reason: &str) -> &str {
    match reason {
        "NotFilteredNotFound" | "NotFilteredOK" => "Allowed",
        "NotFilteredWhiteList" => "Allowed by filter rule",
        "FilteredBlackList" => "Blocked by filter list",
        "FilteredSafeBrowsing" => "Blocked (malware / phishing)",
        "FilteredParental" => "Blocked (parental control)",
        "FilteredInvalid" => "Blocked (invalid)",
        "FilteredSafeSearch" => "Forced Safe Search",
        "FilteredBlockedService" => "Blocked service",
        "Rewrite" => "Custom rewrite",
        "RewriteEtcHosts" => "Hosts file",
        "" => "Processed",
        other => other,
    }
}

fn parse_rfc3339_ms(ts: &str) -> i64 {
    // Parse `YYYY-MM-DDTHH:MM:SS(.frac)?(Z|+HH:MM)` to Unix ms safely.
    let bytes = ts.as_bytes();
    if bytes.len() < 19 {
        return 0;
    }
    let Ok(year) = ts[0..4].parse::<i64>() else { return 0 };
    let Ok(month) = ts[5..7].parse::<i64>() else { return 0 };
    let Ok(day) = ts[8..10].parse::<i64>() else { return 0 };
    let Ok(hour) = ts[11..13].parse::<i64>() else { return 0 };
    let Ok(min) = ts[14..16].parse::<i64>() else { return 0 };
    let Ok(sec) = ts[17..19].parse::<i64>() else { return 0 };

    // Civil to days since 1970-01-01 (Howard Hinnant's inverse).
    let y = year - i64::from(month <= 2);
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = month + if month > 2 { -3 } else { 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let secs = days * 86_400 + hour * 3600 + min * 60 + sec;
    secs * 1000
}

fn collect_live_status() -> Result<Value, String> {
    let installed = find_adblock_bin();
    let configured =
        (Path::new(DEFAULT_CONFIG_PATH).exists() || Path::new(DEFAULT_YAML_PATH).exists())
            && Path::new(DEFAULT_TOKEN_PATH).exists();
    let service_active = Command::new("systemctl")
        .args(["is-active", "--quiet", "caelestia-adblock.service"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    let dns_routed = Path::new(NM_DROPIN).exists() && Path::new(RESOLVED_DROPIN).exists();
    let warp_active = Path::new("/sys/class/net/CloudflareWARP").exists()
        || Path::new("/sys/class/net/cf-warp").exists();

    let mut res = json!({
        "installed": installed,
        "configured": configured,
        "serviceActive": service_active,
        "dnsRouted": dns_routed,
        "protectionEnabled": false,
        "pauseRemainingMs": 0,
        "version": "",
        "warpActive": warp_active,
        "stats": {
            "numDnsQueries": 0,
            "numBlockedFiltering": 0,
            "blockedPercent": 0.0,
            "avgProcessingMs": 0.0,
            "numReplacedSafebrowsing": 0,
            "numReplacedParental": 0,
            "topBlockedDomains": [],
            "topQueriedDomains": [],
            "dnsQueriesSeries": [],
            "blockedSeries": [],
        },
        "filters": [],
        "userRules": [],
        "safeBrowsing": false,
        "safeSearch": false,
        "parental": false,
        "blockedServices": [],
        "availableServices": curated_services_json(),
        "upstreamDns": [],
        "bootstrapDns": [],
        "dnssecEnabled": true,
        "blockingMode": "default",
    });

    if !(configured && service_active) {
        return Ok(res);
    }

    let st = api_call("GET", "/control/status", None, 10)?;
    res["protectionEnabled"] = Value::Bool(
        st.get("protection_enabled")
            .and_then(|v| v.as_bool())
            .unwrap_or(false),
    );
    res["pauseRemainingMs"] = Value::from(
        st.get("protection_disabled_duration")
            .and_then(|v| v.as_i64())
            .unwrap_or(0),
    );
    res["version"] = Value::String(
        st.get("version")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string(),
    );

    let stats = api_call("GET", "/control/stats", None, 10)?;
    let total = stats.get("num_dns_queries").and_then(|v| v.as_u64()).unwrap_or(0);
    let filt_b = stats.get("num_blocked_filtering").and_then(|v| v.as_u64()).unwrap_or(0);
    let sb_b = stats.get("num_replaced_safebrowsing").and_then(|v| v.as_u64()).unwrap_or(0);
    let par_b = stats.get("num_replaced_parental").and_then(|v| v.as_u64()).unwrap_or(0);
    let blocked = filt_b + sb_b + par_b;
    let avg_raw = stats.get("avg_processing_time").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let avg_ms = if avg_raw < 10.0 {
        (avg_raw * 10000.0).round() / 10.0
    } else {
        (avg_raw * 10.0).round() / 10.0
    };
    let blocked_pct = if total > 0 {
        (((blocked as f64) * 100.0 / (total as f64)) * 10.0).round() / 10.0
    } else {
        0.0
    };

    let mut top_blocked = normalize_pairs(stats.get("top_blocked_domains").and_then(|v| v.as_array()));
    top_blocked.truncate(12);
    let mut top_queried = normalize_pairs(stats.get("top_queried_domains").and_then(|v| v.as_array()));
    top_queried.truncate(12);

    res["stats"] = json!({
        "numDnsQueries": total,
        "numBlockedFiltering": filt_b,
        "blockedPercent": blocked_pct,
        "avgProcessingMs": avg_ms,
        "numReplacedSafebrowsing": sb_b,
        "numReplacedParental": par_b,
        "topBlockedDomains": top_blocked,
        "topQueriedDomains": top_queried,
        "dnsQueriesSeries": stats.get("dns_queries").cloned().unwrap_or_else(|| json!([])),
        "blockedSeries": stats.get("blocked_filtering").cloned().unwrap_or_else(|| json!([])),
    });

    let filt = api_call("GET", "/control/filtering/status", None, 10)?;
    let filters_out: Vec<Value> = filt
        .get("filters")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .map(|f| {
            let url = f.get("url").and_then(|v| v.as_str()).unwrap_or("");
            let name = f.get("name").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or(url);
            json!({
                "id": f.get("id").and_then(|v| v.as_u64()).unwrap_or(0),
                "name": name,
                "url": url,
                "rulesCount": f.get("rules_count").and_then(|v| v.as_u64()).unwrap_or(0),
                "enabled": f.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false),
                "lastUpdated": f.get("last_updated").and_then(|v| v.as_str()).unwrap_or(""),
            })
        })
        .collect();
    res["filters"] = Value::Array(filters_out);
    res["userRules"] = Value::Array(
        filt.get("user_rules")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter(|v| v.is_string())
            .cloned()
            .collect(),
    );

    if let Ok(sb) = api_call("GET", "/control/safebrowsing/status", None, 10) {
        res["safeBrowsing"] = Value::Bool(sb.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false));
    }
    if let Ok(ss) = api_call("GET", "/control/safesearch/status", None, 10) {
        res["safeSearch"] = Value::Bool(ss.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false));
        res["safeSearchYoutube"] = Value::Bool(ss.get("youtube").and_then(|v| v.as_bool()).unwrap_or(true));
    }
    if let Ok(pr) = api_call("GET", "/control/parental/status", None, 10) {
        res["parental"] = Value::Bool(pr.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false));
    }
    if let Ok(bs) = api_call("GET", "/control/blocked_services/get", None, 10) {
        res["blockedServices"] = bs.get("ids").cloned().unwrap_or_else(|| json!([]));
    }
    if let Ok(bs_all) = api_call("GET", "/control/blocked_services/all", None, 10)
        && let Some(arr) = bs_all.get("blocked_services").and_then(|v| v.as_array())
    {
        let mapped: Vec<Value> = arr
            .iter()
            .filter_map(|s| {
                let id = s.get("id").and_then(|v| v.as_str()).filter(|x| !x.is_empty())?;
                let name = s.get("name").and_then(|v| v.as_str()).filter(|x| !x.is_empty()).unwrap_or(id);
                Some(json!({ "id": id, "name": name }))
            })
            .collect();
        if !mapped.is_empty() {
            res["availableServices"] = Value::Array(mapped);
        }
    }

    let dns_info = api_call("GET", "/control/dns_info", None, 10)?;
    res["upstreamDns"] = Value::Array(
        dns_info
            .get("upstream_dns")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter(|v| !v.as_str().unwrap_or("").starts_with("[/warp-svc/]"))
            .cloned()
            .collect(),
    );
    res["bootstrapDns"] = dns_info.get("bootstrap_dns").cloned().unwrap_or_else(|| json!([]));
    res["dnssecEnabled"] = Value::Bool(dns_info.get("dnssec_enabled").and_then(|v| v.as_bool()).unwrap_or(false));
    res["blockingMode"] = Value::String(
        dns_info
            .get("blocking_mode")
            .and_then(|v| v.as_str())
            .unwrap_or("default")
            .to_string(),
    );

    Ok(res)
}

fn urlencode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn cmd_querylog(args: &[String]) -> Result<Value, String> {
    let mut search = String::new();
    let mut flt = "all".to_string();
    let mut limit = 100usize;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--search" if i + 1 < args.len() => {
                search = args[i + 1].trim().to_string();
                i += 2;
            }
            "--filter" if i + 1 < args.len() => {
                flt = args[i + 1].clone();
                i += 2;
            }
            "--limit" if i + 1 < args.len() => {
                limit = args[i + 1].parse().unwrap_or(100);
                i += 2;
            }
            _ => i += 1,
        }
    }
    limit = limit.clamp(1, 500);

    if is_mock() {
        let data = load_mock();
        let q = search.to_ascii_lowercase();
        let items: Vec<Value> = data
            .get("queryLog")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter(|it| {
                let b = it.get("blocked").and_then(|v| v.as_bool()).unwrap_or(false);
                match flt.as_str() {
                    "blocked" => b,
                    "allowed" => !b,
                    _ => true,
                }
            })
            .filter(|it| {
                q.is_empty()
                    || it.get("domain").and_then(|v| v.as_str()).unwrap_or("").to_ascii_lowercase().contains(&q)
                    || it.get("reason").and_then(|v| v.as_str()).unwrap_or("").to_ascii_lowercase().contains(&q)
            })
            .take(limit)
            .cloned()
            .collect();
        return Ok(json!({ "items": items }));
    }

    if !(Path::new(DEFAULT_CONFIG_PATH).exists() || Path::new(DEFAULT_YAML_PATH).exists())
        || !Path::new(DEFAULT_TOKEN_PATH).exists()
    {
        return Ok(json!({ "items": [] }));
    }

    let resp_status = match flt.as_str() {
        "blocked" => "filtered",
        "allowed" => "processed",
        _ => "all",
    };
    let path = format!(
        "/control/querylog?limit={limit}&search={}&response_status={resp_status}",
        urlencode(&search)
    );
    let raw = api_call("GET", &path, None, 10)?;
    let out: Vec<Value> = raw
        .get("data")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .map(|entry| {
            let q = entry.get("question");
            let domain = q
                .and_then(|x| x.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim_end_matches('.');
            let qtype = q.and_then(|x| x.get("type")).and_then(|v| v.as_str()).unwrap_or("");
            let reason = entry.get("reason").and_then(|v| v.as_str()).unwrap_or("");
            let blocked = reason.starts_with("Filtered") && reason != "FilteredSafeSearch";

            let (rule_text, filter_id) = if let Some(first) = entry
                .get("rules")
                .and_then(|v| v.as_array())
                .and_then(|a| a.first())
                .and_then(|v| v.as_object())
            {
                (
                    first.get("text").and_then(|v| v.as_str()).unwrap_or(""),
                    first.get("filter_list_id").and_then(|v| v.as_u64()).unwrap_or(0),
                )
            } else {
                (
                    entry.get("rule").and_then(|v| v.as_str()).unwrap_or(""),
                    entry.get("filterId").and_then(|v| v.as_u64()).unwrap_or(0),
                )
            };

            let answers: Vec<String> = entry
                .get("answer")
                .and_then(|v| v.as_array())
                .into_iter()
                .flatten()
                .filter_map(|a| a.get("value").and_then(|v| v.as_str()).map(ToString::to_string))
                .take(3)
                .collect();
            let ts_ms = entry
                .get("time")
                .and_then(|v| v.as_str())
                .map(parse_rfc3339_ms)
                .unwrap_or(0);
            let elapsed = entry
                .get("elapsedMs")
                .and_then(|v| v.as_f64())
                .map(|x| (x * 100.0).round() / 100.0)
                .unwrap_or(0.0);
            json!({
                "time": ts_ms,
                "domain": domain,
                "type": qtype,
                "blocked": blocked,
                "reason": format_reason(reason),
                "rule": rule_text,
                "filterId": filter_id,
                "elapsedMs": elapsed,
                "answer": answers.join(", "),
            })
        })
        .collect();
    Ok(json!({ "items": out }))
}

fn read_stdin_json() -> Result<Value, String> {
    let mut buf = String::new();
    std::io::stdin()
        .read_to_string(&mut buf)
        .map_err(|e| e.to_string())?;
    let trimmed = buf.trim();
    if trimmed.is_empty() {
        return Ok(json!({}));
    }
    serde_json::from_str(trimmed).map_err(|e| e.to_string())
}

fn apply_rules(rules: Vec<String>) -> Result<Value, String> {
    let clean: Vec<String> = rules
        .into_iter()
        .map(|r| r.trim().to_string())
        .filter(|r| !r.is_empty())
        .collect();
    if is_mock() {
        let mut data = load_mock();
        data["userRules"] = Value::Array(clean.into_iter().map(Value::String).collect());
        save_mock(&data)?;
        return Ok(mock_status(&mut data));
    }
    api_call("POST", "/control/filtering/set_rules", Some(&json!({ "rules": clean })), 10)?;
    collect_live_status()
}

pub fn run(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        let ok = normalize_domain_input("https://Ads.Example.com/path").as_deref() == Ok("ads.example.com")
            && domain_from_rule("@@||trusted.dev^") == "trusted.dev"
            && format_reason("FilteredBlackList") == "Blocked by filter list";
        if !ok {
            eprintln!("caelestia-adblock self-test failed");
            return 1;
        }
        println!("{{\"selfTest\":\"ok\"}}");
        return 0;
    }

    let res = match args.first().map(String::as_str) {
        Some("status") => {
            if is_mock() {
                let mut d = load_mock();
                Ok(mock_status(&mut d))
            } else {
                collect_live_status()
            }
        }
        Some("querylog") => cmd_querylog(&args[1..]),
        Some("protection") => (|| {
            let state = args.get(1).map(String::as_str).ok_or("missing on|off")?;
            let enabled = match state {
                "on" => true,
                "off" => false,
                _ => return Err(format!("invalid protection state: {state}")),
            };
            let dur: i64 = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(0);
            if is_mock() {
                let mut d = load_mock();
                d["protectionEnabled"] = Value::Bool(enabled);
                d["pauseUntilMs"] = Value::from(if !enabled && dur > 0 { now_ms() + dur } else { 0 });
                save_mock(&d)?;
                return Ok(mock_status(&mut d));
            }
            let mut payload = Map::new();
            payload.insert("enabled".to_string(), Value::Bool(enabled));
            if !enabled && dur > 0 {
                payload.insert("duration".to_string(), Value::from(dur));
            }
            api_call("POST", "/control/protection", Some(&Value::Object(payload)), 10)?;
            collect_live_status()
        })(),
        Some("filter-toggle") => (|| {
            let url = args.get(1).ok_or("missing url")?.as_str();
            let name = args.get(2).ok_or("missing name")?.as_str();
            let st = args.get(3).map(String::as_str).ok_or("missing on|off")?;
            let enabled = match st {
                "on" => true,
                "off" => false,
                _ => return Err(format!("invalid state: {st}")),
            };
            if is_mock() {
                let mut d = load_mock();
                if let Some(arr) = d.get_mut("filters").and_then(|v| v.as_array_mut()) {
                    for f in arr {
                        if f.get("url").and_then(|v| v.as_str()) == Some(url) {
                            f["enabled"] = Value::Bool(enabled);
                            if !name.is_empty() {
                                f["name"] = Value::String(name.to_string());
                            }
                        }
                    }
                }
                save_mock(&d)?;
                return Ok(mock_status(&mut d));
            }
            api_call(
                "POST",
                "/control/filtering/set_url",
                Some(&json!({
                    "url": url,
                    "data": { "name": if name.is_empty() { url } else { name }, "url": url, "enabled": enabled },
                    "whitelist": false,
                })),
                45, // (a list that isn't on the disk is downloaded first)
            )?;
            collect_live_status()
        })(),
        Some("filter-add") => (|| {
            let url = args.get(1).ok_or("missing url")?.trim().to_string();
            let raw_name = args.get(2).map(|s| s.trim()).unwrap_or("");
            let name = if raw_name.is_empty() { url.clone() } else { raw_name.to_string() };
            if is_mock() {
                let mut d = load_mock();
                let exists = d.get("filters").and_then(|v| v.as_array()).is_some_and(|arr| {
                    arr.iter().any(|f| f.get("url").and_then(|v| v.as_str()) == Some(&url))
                });
                if !exists {
                    let next_id = d
                        .get("filters")
                        .and_then(|v| v.as_array())
                        .into_iter()
                        .flatten()
                        .filter_map(|f| f.get("id").and_then(|v| v.as_u64()))
                        .max()
                        .unwrap_or(0)
                        + 1;
                    if let Some(arr) = d.get_mut("filters").and_then(|v| v.as_array_mut()) {
                        arr.push(json!({
                            "id": next_id,
                            "name": name,
                            "url": url,
                            "rulesCount": 42000,
                            "enabled": true,
                            "lastUpdated": now_rfc3339(),
                        }));
                    }
                    save_mock(&d)?;
                }
                return Ok(mock_status(&mut d));
            }
            api_call(
                "POST",
                "/control/filtering/add_url",
                Some(&json!({ "name": name, "url": url, "whitelist": false })),
                30,
            )?;
            collect_live_status()
        })(),
        Some("filter-remove") => (|| {
            let url = args.get(1).ok_or("missing url")?;
            if is_mock() {
                let mut d = load_mock();
                if let Some(arr) = d.get_mut("filters").and_then(|v| v.as_array_mut()) {
                    arr.retain(|f| f.get("url").and_then(|v| v.as_str()) != Some(url.as_str()));
                }
                save_mock(&d)?;
                return Ok(mock_status(&mut d));
            }
            api_call("POST", "/control/filtering/remove_url", Some(&json!({ "url": url, "whitelist": false })), 10)?;
            collect_live_status()
        })(),
        Some("filter-refresh") => (|| {
            if is_mock() {
                let mut d = load_mock();
                return Ok(mock_status(&mut d));
            }
            api_call("POST", "/control/filtering/refresh", Some(&json!({ "whitelist": false })), 45)?;
            collect_live_status()
        })(),
        Some("rules-set") => (|| {
            let body = read_stdin_json()?;
            let rules: Vec<String> = body
                .get("rules")
                .and_then(|v| v.as_array())
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str().map(ToString::to_string))
                .collect();
            apply_rules(rules)
        })(),
        Some("quick-rule") => (|| {
            let mode = args.get(1).map(String::as_str).ok_or("missing mode")?;
            if !matches!(mode, "block" | "allow" | "clear") {
                return Err(format!("invalid mode: {mode}"));
            }
            let domain = normalize_domain_input(args.get(2).ok_or("missing domain")?)?;
            let cur_rules: Vec<String> = if is_mock() {
                load_mock()
                    .get("userRules")
                    .and_then(|v| v.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str().map(ToString::to_string))
                    .collect()
            } else {
                api_call("GET", "/control/filtering/status", None, 10)?
                    .get("user_rules")
                    .and_then(|v| v.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str().map(ToString::to_string))
                    .collect()
            };
            let mut kept: Vec<String> = cur_rules
                .into_iter()
                .filter(|r| domain_from_rule(r) != domain)
                .collect();
            match mode {
                "block" => kept.push(format!("||{domain}^")),
                "allow" => kept.push(format!("@@||{domain}^")),
                _ => {}
            }
            apply_rules(kept)
        })(),
        Some("safety") => (|| {
            let kind = args.get(1).map(String::as_str).ok_or("missing kind")?;
            let st = args.get(2).map(String::as_str).ok_or("missing state")?;
            let enabled = st == "on";
            if !matches!(st, "on" | "off") {
                return Err(format!("invalid state: {st}"));
            }
            if kind == "safesearch-youtube" && !is_mock() {
                let mut cur = api_call("GET", "/control/safesearch/status", None, 10)?;
                cur["youtube"] = Value::Bool(enabled);
                api_call("PUT", "/control/safesearch/settings", Some(&cur), 10)?;
                return collect_live_status();
            }
            if is_mock() {
                let mut d = load_mock();
                let key = match kind {
                    "safesearch-youtube" => "safeSearchYoutube",
                    "safebrowsing" => "safeBrowsing",
                    "parental" => "parental",
                    "safesearch" => "safeSearch",
                    _ => return Err(format!("invalid kind: {kind}")),
                };
                d[key] = Value::Bool(enabled);
                save_mock(&d)?;
                return Ok(mock_status(&mut d));
            }
            match kind {
                "safesearch" => {
                    let mut cur = api_call("GET", "/control/safesearch/status", None, 10)?;
                    cur["enabled"] = Value::Bool(enabled);
                    for eng in ["bing", "duckduckgo", "ecosia", "google", "pixabay", "yandex", "youtube"] {
                        if cur.get(eng).is_none() {
                            cur[eng] = Value::Bool(true);
                        }
                    }
                    api_call("PUT", "/control/safesearch/settings", Some(&cur), 10)?;
                }
                "safebrowsing" | "parental" => {
                    let act = if enabled { "enable" } else { "disable" };
                    api_call("POST", &format!("/control/{kind}/{act}"), None, 10)?;
                }
                _ => return Err(format!("invalid kind: {kind}")),
            }
            collect_live_status()
        })(),
        Some("blocked-services-set") => (|| {
            let body = read_stdin_json()?;
            let ids: Vec<String> = body
                .get("ids")
                .and_then(|v| v.as_array())
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                .filter(|s| !s.is_empty())
                .collect();
            if is_mock() {
                let mut d = load_mock();
                d["blockedServices"] = Value::Array(ids.into_iter().map(Value::String).collect());
                save_mock(&d)?;
                return Ok(mock_status(&mut d));
            }
            let cur = api_call("GET", "/control/blocked_services/get", None, 10)?;
            let schedule = cur
                .get("schedule")
                .cloned()
                .unwrap_or_else(|| json!({ "time_zone": "Local" }));
            api_call(
                "PUT",
                "/control/blocked_services/update",
                Some(&json!({ "ids": ids, "schedule": schedule })),
                10,
            )?;
            collect_live_status()
        })(),
        Some("dns-set") => (|| {
            let body = read_stdin_json()?;
            let upstreams: Vec<String> = body
                .get("upstream_dns")
                .and_then(|v| v.as_array())
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                .filter(|s| !s.is_empty() && !s.starts_with("[/warp-svc/]"))
                .collect();
            if upstreams.is_empty() {
                return Err("At least one upstream DNS server is required".to_string());
            }
            let mut full_upstreams = vec!["[/warp-svc/]127.0.2.2".to_string()];
            full_upstreams.extend(upstreams.clone());
            let bootstrap: Vec<String> = body
                .get("bootstrap_dns")
                .and_then(|v| v.as_array())
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                .filter(|s| !s.is_empty())
                .collect();
            let bootstrap = if bootstrap.is_empty() {
                vec!["1.1.1.1".to_string(), "9.9.9.9".to_string()]
            } else {
                bootstrap
            };
            let dnssec = body.get("dnssec_enabled").and_then(|v| v.as_bool()).unwrap_or(true);
            let mode = body.get("blocking_mode").and_then(|v| v.as_str()).unwrap_or("default");
            if !matches!(mode, "default" | "nxdomain" | "null_ip") {
                return Err(format!("Unsupported blocking mode: {mode:?}"));
            }
            if is_mock() {
                let mut d = load_mock();
                d["upstreamDns"] = Value::Array(upstreams.into_iter().map(Value::String).collect());
                d["bootstrapDns"] = Value::Array(bootstrap.into_iter().map(Value::String).collect());
                d["dnssecEnabled"] = Value::Bool(dnssec);
                d["blockingMode"] = Value::String(mode.to_string());
                save_mock(&d)?;
                return Ok(mock_status(&mut d));
            }
            api_call(
                "POST",
                "/control/dns_config",
                Some(&json!({
                    "upstream_dns": full_upstreams,
                    "bootstrap_dns": bootstrap,
                    "dnssec_enabled": dnssec,
                    "blocking_mode": mode,
                })),
                10,
            )?;
            collect_live_status()
        })(),
        Some("stats-reset") => (|| {
            if is_mock() {
                let mut d = load_mock();
                d["stats"]["numDnsQueries"] = Value::from(0);
                d["stats"]["numBlockedFiltering"] = Value::from(0);
                d["stats"]["blockedPercent"] = Value::from(0.0);
                d["stats"]["topBlockedDomains"] = json!([]);
                d["stats"]["topQueriedDomains"] = json!([]);
                d["stats"]["dnsQueriesSeries"] = json!(vec![0u64; 24]);
                d["stats"]["blockedSeries"] = json!(vec![0u64; 24]);
                save_mock(&d)?;
                return Ok(mock_status(&mut d));
            }
            api_call("POST", "/control/stats_reset", None, 10)?;
            collect_live_status()
        })(),
        Some("querylog-clear") => (|| {
            if is_mock() {
                let mut d = load_mock();
                d["queryLog"] = json!([]);
                save_mock(&d)?;
                return Ok(json!({ "items": [] }));
            }
            api_call("POST", "/control/querylog_clear", None, 10)?;
            Ok(json!({ "items": [] }))
        })(),
        _ => Err("usage: caelestia-adblock <status|querylog|protection|filter-*|rules-set|quick-rule|safety|blocked-services-set|dns-set|stats-reset|querylog-clear>".to_string()),
    };

    match res {
        Ok(val) => {
            println!("{val}");
            0
        }
        Err(e) => {
            eprintln!("{e}");
            1
        }
    }
}
