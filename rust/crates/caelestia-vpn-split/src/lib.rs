//! Caelestia settings: per-app VPN split tunneling (cgroup v2 + nftables + policy routing).
//!
//! Commands:
//! - `caelestia-vpn-split status`
//! - `caelestia-vpn-split daemon`
//! - `caelestia-vpn-split cleanup`
//! - `caelestia-vpn-split --dry-run [--mode include|exclude] [--apps bin1,bin2]`
//! - `caelestia-vpn-split --self-test`

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Write;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime};

use serde::Serialize;

const CONF_PATH: &str = "/etc/caelestia/vpn-split.json";
const SERVICE_NAME: &str = "caelestia-vpn-split.service";
const CGROUP_NAME: &str = "caelestia-vpn-split";
const CGROUP_DIR: &str = "/sys/fs/cgroup/caelestia-vpn-split";
const CGROUP_PROCS: &str = "/sys/fs/cgroup/caelestia-vpn-split/cgroup.procs";
const NFT_TABLE: &str = "caelestia_vpn_split";
const FWMARK: &str = "0xca01";
const ROUTE_TABLE: &str = "51822";
const RULE_PREF: &str = "89";

const VPN_IFACE_PREFIXES: [&str; 11] = [
    "CloudflareWARP",
    "cf-warp",
    "wg",
    "tun",
    "tap",
    "tailscale",
    "wt",
    "proton",
    "mullvad",
    "nordlynx",
    "ppp",
];

const INTERPRETER_BINS: [&str; 12] = [
    "env", "bash", "sh", "dash", "zsh", "python", "python3", "node", "nodejs", "java", "umu-run",
    "flatpak",
];

static RUNNING: AtomicBool = AtomicBool::new(true);

extern "C" fn handle_stop(_sig: libc::c_int) {
    RUNNING.store(false, Ordering::SeqCst);
}

#[derive(Debug, Clone, Serialize)]
struct AppEntry {
    id: String,
    name: String,
    icon: String,
    binaries: Vec<String>,
}

#[derive(Debug, Clone)]
struct SplitConfig {
    mode: String,
    apps: Vec<AppEntry>,
}

impl Default for SplitConfig {
    fn default() -> Self {
        Self {
            mode: "all".to_string(),
            apps: Vec::new(),
        }
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct StatusOutput {
    mode: String,
    apps: Vec<AppEntry>,
    service_active: bool,
    active: bool,
    vpn_iface: String,
    uplink_iface: String,
    uplink_gw: String,
    matched_pids: usize,
    running_by_app: HashMap<String, usize>,
}

fn is_valid_bin(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'+' | b'@' | b':' | b'-'))
}

fn is_valid_iface(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 32
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'@' | b'-'))
}

fn is_vpn_iface_name(name: &str) -> bool {
    if name.is_empty() || name == "lo" {
        return false;
    }
    VPN_IFACE_PREFIXES.iter().any(|p| name.starts_with(p))
}

fn load_config() -> (SplitConfig, Option<SystemTime>) {
    let mut cfg = SplitConfig::default();
    let Ok(meta) = fs::metadata(CONF_PATH) else {
        return (cfg, None);
    };
    let mtime = meta.modified().ok();
    let Ok(raw_str) = fs::read_to_string(CONF_PATH) else {
        return (cfg, None);
    };
    let Ok(raw) = serde_json::from_str::<serde_json::Value>(&raw_str) else {
        return (cfg, None);
    };
    if let Some(obj) = raw.as_object() {
        if let Some(mode) = obj.get("mode").and_then(|v| v.as_str())
            && matches!(mode, "all" | "include" | "exclude")
        {
            cfg.mode = mode.to_string();
        }
        if let Some(apps_arr) = obj.get("apps").and_then(|v| v.as_array()) {
            for item in apps_arr {
                let Some(item_obj) = item.as_object() else {
                    continue;
                };
                let bins: Vec<String> = item_obj
                    .get("binaries")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| {
                                let s = match v {
                                    serde_json::Value::String(s) => s.trim().to_string(),
                                    _ => v.to_string(),
                                };
                                is_valid_bin(&s).then_some(s)
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                if bins.is_empty() {
                    continue;
                }
                let id = item_obj
                    .get("id")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&bins[0])
                    .to_string();
                let name = item_obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&bins[0])
                    .to_string();
                let icon = item_obj
                    .get("icon")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                cfg.apps.push(AppEntry {
                    id,
                    name,
                    icon,
                    binaries: bins,
                });
            }
        }
    }
    (cfg, mtime)
}

fn run_json(args: &[&str]) -> Vec<serde_json::Value> {
    let Ok(out) = Command::new("ip")
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
    else {
        return Vec::new();
    };
    if !out.status.success() {
        return Vec::new();
    }
    let Ok(text) = String::from_utf8(out.stdout) else {
        return Vec::new();
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    match serde_json::from_str::<serde_json::Value>(trimmed) {
        Ok(serde_json::Value::Array(arr)) => arr,
        _ => Vec::new(),
    }
}

fn detect_vpn_iface() -> String {
    for link in run_json(&["-j", "link", "show", "up"]) {
        if let Some(name) = link.get("ifname").and_then(|v| v.as_str())
            && is_vpn_iface_name(name)
            && is_valid_iface(name)
        {
            return name.to_string();
        }
    }
    String::new()
}

fn pick_default_route(routes: &[serde_json::Value]) -> Option<(String, String)> {
    let mut candidates: Vec<(i64, String, String)> = Vec::new();
    for r in routes {
        if r.get("dst").and_then(|v| v.as_str()) != Some("default") {
            continue;
        }
        let dev = r.get("dev").and_then(|v| v.as_str()).unwrap_or("");
        let gw = r.get("gateway").and_then(|v| v.as_str()).unwrap_or("");
        if dev.is_empty()
            || gw.is_empty()
            || !is_valid_iface(dev)
            || dev == "lo"
            || is_vpn_iface_name(dev)
        {
            continue;
        }
        let metric = r.get("metric").and_then(|v| v.as_i64()).unwrap_or(0);
        candidates.push((metric, dev.to_string(), gw.to_string()));
    }
    candidates.sort();
    candidates.into_iter().next().map(|(_, dev, gw)| (dev, gw))
}

fn detect_uplink() -> (String, String, String, String) {
    let (mut v4_iface, mut v4_gw) = (String::new(), String::new());
    for args in [
        ["-j", "-4", "route", "show", "table", "main"].as_slice(),
        ["-j", "-4", "route", "show", "table", "all"].as_slice(),
    ] {
        let routes = run_json(args);
        if let Some((dev, gw)) = pick_default_route(&routes) {
            v4_iface = dev;
            v4_gw = gw;
            break;
        }
    }

    let routes6 = run_json(&["-j", "-6", "route", "show", "table", "main"]);
    let (v6_iface, v6_gw) = pick_default_route(&routes6).unwrap_or_default();

    (v4_iface, v4_gw, v6_iface, v6_gw)
}

fn basename_lower(path: &str) -> String {
    Path::new(path.trim_end_matches('/'))
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
}

fn pid_binary_tokens(pid: u32) -> (Option<u32>, HashSet<String>) {
    let mut tokens = HashSet::new();
    let proc_dir = format!("/proc/{pid}");
    let Ok(meta) = fs::metadata(&proc_dir) else {
        return (None, tokens);
    };
    let uid = meta.uid();
    if uid < 1000 {
        return (Some(uid), tokens);
    }

    if let Ok(exe_path) = fs::read_link(format!("{proc_dir}/exe")) {
        let mut exe_str = exe_path.to_string_lossy().into_owned();
        if let Some(stripped) = exe_str.strip_suffix(" (deleted)") {
            exe_str = stripped.to_string();
        }
        let base = basename_lower(&exe_str);
        if !base.is_empty() {
            tokens.insert(base);
        }
    }

    if let Ok(comm) = fs::read_to_string(format!("{proc_dir}/comm")) {
        let c = comm.trim().to_ascii_lowercase();
        if !c.is_empty() {
            tokens.insert(c);
        }
    }

    if let Ok(raw) = fs::read(format!("{proc_dir}/cmdline"))
        && !raw.is_empty()
    {
        let parts: Vec<String> = raw
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .map(|s| String::from_utf8_lossy(s).into_owned())
            .collect();
        if let Some(first) = parts.first() {
            let b0 = basename_lower(first);
            if !b0.is_empty() {
                tokens.insert(b0.clone());
            }
            let is_interp = INTERPRETER_BINS
                .iter()
                .any(|&x| b0 == x || b0.starts_with(&format!("{x}.")))
                || b0.contains("electron")
                || b0.starts_with("wine");
            if is_interp {
                for arg in parts.iter().skip(1).take(4) {
                    if !arg.is_empty()
                        && !arg.starts_with('-')
                        && !arg.chars().take(32).any(|c| c == '=')
                    {
                        let b1 = basename_lower(arg);
                        if !b1.is_empty() {
                            tokens.insert(b1);
                        }
                        break;
                    }
                }
            }
        }
    }

    (Some(uid), tokens)
}

fn scan_matching_pids(apps: &[AppEntry]) -> (HashMap<u32, HashSet<String>>, HashMap<String, usize>) {
    let mut bin_to_apps: HashMap<String, HashSet<String>> = HashMap::new();
    let mut counts: HashMap<String, usize> = HashMap::new();
    for app in apps {
        counts.insert(app.id.clone(), 0);
        for b in &app.binaries {
            bin_to_apps
                .entry(b.to_ascii_lowercase())
                .or_default()
                .insert(app.id.clone());
        }
    }

    let mut matched = HashMap::new();
    if bin_to_apps.is_empty() {
        return (matched, counts);
    }

    let Ok(entries) = fs::read_dir("/proc") else {
        return (matched, counts);
    };

    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if !name_str.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let Ok(pid) = name_str.parse::<u32>() else {
            continue;
        };
        let (uid_opt, toks) = pid_binary_tokens(pid);
        if uid_opt.is_none_or(|u| u < 1000) || toks.is_empty() {
            continue;
        }
        let mut hit_apps = HashSet::new();
        for t in toks {
            if let Some(app_ids) = bin_to_apps.get(&t) {
                hit_apps.extend(app_ids.iter().cloned());
            }
        }
        if !hit_apps.is_empty() {
            for aid in &hit_apps {
                *counts.entry(aid.clone()).or_insert(0) += 1;
            }
            matched.insert(pid, hit_apps);
        }
    }

    (matched, counts)
}

fn build_nft_ruleset(mode: &str, v4_iface: &str, v6_iface: &str) -> String {
    let mode_rules = if mode == "include" {
        format!(
            "        meta skuid 0-999 return\n\
             \x20       meta mark & 0x10000 == 0x10000 return\n\
             \x20       meta mark & 0xca6c == 0xca6c return\n\
             \x20       socket cgroupv2 level 1 \"{CGROUP_NAME}\" return\n\
             \x20       meta mark set {FWMARK}\n"
        )
    } else {
        format!(
            "        socket cgroupv2 level 1 \"{CGROUP_NAME}\" meta mark set {FWMARK}\n"
        )
    };

    let mut nat_rules = String::new();
    if !v4_iface.is_empty() {
        nat_rules.push_str(&format!(
            "        oifname \"{v4_iface}\" meta mark {FWMARK} masquerade\n"
        ));
    }
    if !v6_iface.is_empty() && v6_iface != v4_iface {
        nat_rules.push_str(&format!(
            "        oifname \"{v6_iface}\" meta mark {FWMARK} masquerade\n"
        ));
    }

    format!(
        "table inet {NFT_TABLE} {{\n\
         \x20   chain output {{\n\
         \x20       type route hook output priority mangle; policy accept;\n\
         \x20       ip daddr {{ 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4 }} return\n\
         \x20       ip6 daddr {{ ::1, fc00::/7, fe80::/10, ff00::/8 }} return\n\
         {mode_rules}\
         \x20   }}\n\
         \x20   chain postrouting {{\n\
         \x20       type nat hook postrouting priority srcnat; policy accept;\n\
         {nat_rules}\
         \x20   }}\n\
         }}\n"
    )
}

fn read_pid_cgroup_rel(pid: u32) -> String {
    let Ok(txt) = fs::read_to_string(format!("/proc/{pid}/cgroup")) else {
        return String::new();
    };
    for line in txt.lines() {
        if let Some(rest) = line.strip_prefix("0::") {
            return rest.trim().trim_start_matches('/').to_string();
        }
    }
    String::new()
}

fn restore_pid_cgroup(pid: u32, orig_cgroups: &mut HashMap<u32, String>) -> bool {
    let rel = orig_cgroups.remove(&pid).unwrap_or_default();
    let mut candidates = Vec::new();
    if !rel.is_empty() && rel != CGROUP_NAME {
        candidates.push(format!("/sys/fs/cgroup/{rel}/cgroup.procs"));
    }
    if let Ok(meta) = fs::metadata(format!("/proc/{pid}")) {
        let uid = meta.uid();
        candidates.push(format!(
            "/sys/fs/cgroup/user.slice/user-{uid}.slice/cgroup.procs"
        ));
    }
    candidates.push("/sys/fs/cgroup/user.slice/cgroup.procs".to_string());
    candidates.push("/sys/fs/cgroup/cgroup.procs".to_string());

    let pid_str = pid.to_string();
    for path in candidates {
        if Path::new(&path).exists() && fs::write(&path, &pid_str).is_ok() {
            return true;
        }
    }
    false
}

fn sync_cgroup(
    matched_pids: &HashMap<u32, HashSet<String>>,
    orig_cgroups: &mut HashMap<u32, String>,
) {
    let _ = fs::create_dir_all(CGROUP_DIR);
    let mut current = HashSet::new();
    if let Ok(txt) = fs::read_to_string(CGROUP_PROCS) {
        for line in txt.lines() {
            if let Ok(pid) = line.trim().parse::<u32>() {
                current.insert(pid);
            }
        }
    }

    let target: HashSet<u32> = matched_pids.keys().copied().collect();
    for pid in current.difference(&target) {
        restore_pid_cgroup(*pid, orig_cgroups);
    }
    for &pid in target.difference(&current) {
        let rel = read_pid_cgroup_rel(pid);
        if !rel.is_empty() && rel != CGROUP_NAME {
            orig_cgroups.insert(pid, rel);
        }
        if fs::write(CGROUP_PROCS, pid.to_string()).is_err() {
            orig_cgroups.remove(&pid);
        }
    }
}

fn clear_net_rules(dry: bool) {
    let cmds: &[&[&str]] = &[
        &["nft", "delete", "table", "inet", NFT_TABLE],
        &["ip", "-4", "rule", "del", "pref", RULE_PREF],
        &["ip", "-6", "rule", "del", "pref", RULE_PREF],
        &["ip", "-4", "route", "flush", "table", ROUTE_TABLE],
        &["ip", "-6", "route", "flush", "table", ROUTE_TABLE],
    ];
    for cmd in cmds {
        if dry {
            println!("$ {}", cmd.join(" "));
        } else {
            let _ = Command::new(cmd[0])
                .args(&cmd[1..])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }
    }
}

fn cleanup(orig_cgroups: &mut HashMap<u32, String>) {
    clear_net_rules(false);
    if let Ok(txt) = fs::read_to_string(CGROUP_PROCS) {
        for line in txt.lines() {
            if let Ok(pid) = line.trim().parse::<u32>() {
                restore_pid_cgroup(pid, orig_cgroups);
            }
        }
    }
    orig_cgroups.clear();
    if Path::new(CGROUP_DIR).is_dir() {
        let _ = fs::remove_dir(CGROUP_DIR);
    }
}

fn apply_net_rules(
    mode: &str,
    v4_iface: &str,
    v4_gw: &str,
    v6_iface: &str,
    v6_gw: &str,
    dry: bool,
) -> bool {
    if v4_iface.is_empty() || v4_gw.is_empty() {
        if !dry {
            clear_net_rules(false);
        }
        return false;
    }

    let ruleset = build_nft_ruleset(mode, v4_iface, v6_iface);
    let mut cmds: Vec<Vec<&str>> = vec![
        vec!["ip", "-4", "route", "flush", "table", ROUTE_TABLE],
        vec![
            "ip",
            "-4",
            "route",
            "replace",
            "default",
            "via",
            v4_gw,
            "dev",
            v4_iface,
            "table",
            ROUTE_TABLE,
        ],
        vec!["ip", "-4", "rule", "del", "pref", RULE_PREF],
        vec![
            "ip",
            "-4",
            "rule",
            "add",
            "pref",
            RULE_PREF,
            "fwmark",
            FWMARK,
            "lookup",
            ROUTE_TABLE,
        ],
    ];
    if !v6_iface.is_empty() && !v6_gw.is_empty() {
        cmds.extend([
            vec!["ip", "-6", "route", "flush", "table", ROUTE_TABLE],
            vec![
                "ip",
                "-6",
                "route",
                "replace",
                "default",
                "via",
                v6_gw,
                "dev",
                v6_iface,
                "table",
                ROUTE_TABLE,
            ],
            vec!["ip", "-6", "rule", "del", "pref", RULE_PREF],
            vec![
                "ip",
                "-6",
                "rule",
                "add",
                "pref",
                RULE_PREF,
                "fwmark",
                FWMARK,
                "lookup",
                ROUTE_TABLE,
            ],
        ]);
    }

    if dry {
        let v6_note = if !v6_iface.is_empty() && !v6_gw.is_empty() {
            format!(" (v6: {v6_iface} via {v6_gw})")
        } else {
            String::new()
        };
        println!("# mode={mode} uplink={v4_iface} via {v4_gw}{v6_note}");
        println!("$ nft -f - <<'EOF'");
        print!("{ruleset}");
        println!("EOF");
        for c in cmds {
            println!("$ {}", c.join(" "));
        }
        return true;
    }

    for c in cmds {
        let ignore_err = c.contains(&"del") || c.contains(&"flush");
        match Command::new(c[0])
            .args(&c[1..])
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .output()
        {
            Ok(out) if !out.status.success() && !ignore_err => {
                eprintln!(
                    "caelestia-vpn-split: {}: {}",
                    c.join(" "),
                    String::from_utf8_lossy(&out.stderr).trim()
                );
                return false;
            }
            Err(err) if !ignore_err => {
                eprintln!("caelestia-vpn-split: {}: {err}", c.join(" "));
                return false;
            }
            _ => {}
        }
    }

    let _ = Command::new("nft")
        .args(["delete", "table", "inet", NFT_TABLE])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    let Ok(mut child) = Command::new("nft")
        .args(["-f", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
    else {
        eprintln!("caelestia-vpn-split: failed to spawn nft");
        return false;
    };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(ruleset.as_bytes());
    }
    match child.wait_with_output() {
        Ok(out) if out.status.success() => true,
        Ok(out) => {
            eprintln!(
                "caelestia-vpn-split: nft apply failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
            false
        }
        Err(err) => {
            eprintln!("caelestia-vpn-split: nft wait failed: {err}");
            false
        }
    }
}

fn cmd_status() -> i32 {
    let (cfg, _) = load_config();
    let vpn_iface = detect_vpn_iface();
    let (v4_iface, v4_gw, _, _) = detect_uplink();

    let svc_active = Command::new("systemctl")
        .args(["is-active", "--quiet", SERVICE_NAME])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());

    let rule_out = Command::new("ip")
        .args(["-4", "rule", "show"])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default();
    let pref_prefix = format!("{RULE_PREF}:");
    let rule_present = rule_out
        .lines()
        .any(|line| line.starts_with(&pref_prefix) && line.contains(FWMARK));

    let (matched, counts) = scan_matching_pids(&cfg.apps);
    let active = svc_active
        && rule_present
        && !vpn_iface.is_empty()
        && cfg.mode != "all"
        && !cfg.apps.is_empty();

    let out = StatusOutput {
        mode: cfg.mode,
        apps: cfg.apps,
        service_active: svc_active,
        active,
        vpn_iface,
        uplink_iface: v4_iface,
        uplink_gw: v4_gw,
        matched_pids: matched.len(),
        running_by_app: counts,
    };
    println!("{}", serde_json::to_string(&out).unwrap());
    0
}

type ApplySig = (String, Option<SystemTime>, String, String, String, String, String);

/// Tells when a network link or route changes, so nothing has to be asked again and again.
struct NetWatch(libc::c_int);

impl NetWatch {
    fn open() -> Self {
        const GROUPS: u32 = 0x1 | 0x40 | 0x400; // links, IPv4 routes, IPv6 routes
        // SAFETY: plain socket calls on a zeroed, correctly sized address; the descriptor is only used here.
        unsafe {
            let fd = libc::socket(
                libc::AF_NETLINK,
                libc::SOCK_RAW | libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK,
                libc::NETLINK_ROUTE,
            );
            if fd < 0 {
                return Self(-1);
            }
            let mut addr: libc::sockaddr_nl = std::mem::zeroed();
            addr.nl_family = libc::AF_NETLINK as libc::sa_family_t;
            addr.nl_groups = GROUPS;
            let len = std::mem::size_of::<libc::sockaddr_nl>() as libc::socklen_t;
            if libc::bind(fd, (&raw const addr).cast(), len) != 0 {
                libc::close(fd);
                return Self(-1);
            }
            Self(fd)
        }
    }

    /// Waits at most `ms`, less when the network changes (true) or a signal comes.
    fn wait(&self, ms: i32) -> bool {
        let mut p = libc::pollfd { fd: self.0, events: libc::POLLIN, revents: 0 };
        // SAFETY: one valid pollfd (a negative descriptor is skipped) and a buffer of the given size.
        unsafe {
            if libc::poll(&raw mut p, 1, ms) <= 0 {
                return false;
            }
            // Changes come in bunches
            libc::poll(std::ptr::null_mut(), 0, 200);
            let mut buf = [0u8; 8192];
            while libc::recv(self.0, buf.as_mut_ptr().cast(), buf.len(), 0) > 0 {}
        }
        true
    }
}

fn cmd_daemon() -> i32 {
    RUNNING.store(true, Ordering::SeqCst);
    // SAFETY: `handle_stop` only stores `false` into `RUNNING` (`AtomicBool`), which is async-signal-safe.
    unsafe {
        libc::signal(libc::SIGTERM, handle_stop as *const () as libc::sighandler_t);
        libc::signal(libc::SIGINT, handle_stop as *const () as libc::sighandler_t);
    }

    let mut orig_cgroups = HashMap::new();
    let mut last_sig: Option<ApplySig> = None;
    let _ = fs::create_dir_all(CGROUP_DIR);
    let net = NetWatch::open();
    let mut look = true;
    let mut looked = std::time::Instant::now();
    let (mut vpn_iface, mut uplink) = (String::new(), <(String, String, String, String)>::default());

    while RUNNING.load(Ordering::SeqCst) {
        let (cfg, mtime) = load_config();
        if cfg.mode == "all" || cfg.apps.is_empty() {
            cleanup(&mut orig_cgroups);
            return 0;
        }

        // (once a minute anyway, should a change have been missed)
        if look || net.0 < 0 || looked.elapsed() > Duration::from_secs(60) {
            vpn_iface = detect_vpn_iface();
            uplink = detect_uplink();
            looked = std::time::Instant::now();
        }
        let (v4_iface, v4_gw, v6_iface, v6_gw) = uplink.clone();

        // Without a VPN every app takes the same way: no need to look for them
        if !vpn_iface.is_empty() {
            let (matched, _) = scan_matching_pids(&cfg.apps);
            sync_cgroup(&matched, &mut orig_cgroups);
        }

        if !vpn_iface.is_empty() && !v4_iface.is_empty() && !v4_gw.is_empty() {
            let sig = (
                cfg.mode.clone(),
                mtime,
                vpn_iface.clone(),
                v4_iface.clone(),
                v4_gw.clone(),
                v6_iface.clone(),
                v6_gw.clone(),
            );
            if last_sig.as_ref() != Some(&sig)
                && apply_net_rules(&cfg.mode, &v4_iface, &v4_gw, &v6_iface, &v6_gw, false)
            {
                last_sig = Some(sig);
            }
        } else if last_sig.is_some() {
            clear_net_rules(false);
            last_sig = None;
        }

        look = net.wait(if vpn_iface.is_empty() && net.0 >= 0 { 30_000 } else { 2_000 });
    }

    cleanup(&mut orig_cgroups);
    0
}

fn cmd_dry_run(argv: &[String]) -> i32 {
    let mut mode: Option<String> = None;
    let mut bins_arg: Option<Vec<String>> = None;
    let mut i = 0;
    while i < argv.len() {
        if argv[i] == "--mode" && i + 1 < argv.len() {
            mode = Some(argv[i + 1].clone());
            i += 2;
        } else if argv[i] == "--apps" && i + 1 < argv.len() {
            let parsed: Vec<String> = argv[i + 1]
                .split(',')
                .map(|x| x.trim().to_string())
                .filter(|x| is_valid_bin(x))
                .collect();
            bins_arg = Some(parsed);
            i += 2;
        } else {
            i += 1;
        }
    }

    let (mut cfg, _) = load_config();
    if let Some(m) = mode
        && matches!(m.as_str(), "include" | "exclude" | "all")
    {
        cfg.mode = m;
    }
    if let Some(bins) = bins_arg {
        cfg.apps = bins
            .into_iter()
            .map(|b| AppEntry {
                id: b.clone(),
                name: b.clone(),
                icon: String::new(),
                binaries: vec![b],
            })
            .collect();
    }

    let vpn_iface = detect_vpn_iface();
    let (v4_iface, v4_gw, v6_iface, v6_gw) = detect_uplink();
    let (matched, _) = scan_matching_pids(&cfg.apps);

    println!(
        "# vpnIface={} uplink={} gw={} matchedPids={}",
        if vpn_iface.is_empty() {
            "none"
        } else {
            &vpn_iface
        },
        if v4_iface.is_empty() {
            "none"
        } else {
            &v4_iface
        },
        if v4_gw.is_empty() { "none" } else { &v4_gw },
        matched.len()
    );

    if cfg.mode == "all" || cfg.apps.is_empty() {
        clear_net_rules(true);
    } else {
        apply_net_rules(
            &cfg.mode,
            if v4_iface.is_empty() {
                "eth0"
            } else {
                &v4_iface
            },
            if v4_gw.is_empty() {
                "192.168.1.1"
            } else {
                &v4_gw
            },
            &v6_iface,
            &v6_gw,
            true,
        );
    }
    0
}

fn bin_in_path(name: &str) -> bool {
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if let Ok(meta) = fs::metadata(&candidate)
            && meta.is_file()
            && (meta.permissions().mode() & 0o111) != 0
        {
            return true;
        }
    }
    false
}

fn cmd_probe() -> i32 {
    let mut bins = serde_json::Map::new();
    for b in ["wg-quick", "nmcli", "warp-cli", "tailscale", "netbird"] {
        bins.insert(b.to_string(), serde_json::Value::Bool(bin_in_path(b)));
    }
    let mut services = serde_json::Map::new();
    for svc in ["warp-svc", "tailscaled", "netbird"] {
        let state = Command::new("systemctl")
            .args(["is-active", svc])
            .stderr(Stdio::null())
            .output()
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "inactive".to_string());
        services.insert(svc.to_string(), serde_json::Value::String(state));
    }
    println!(
        "{}",
        serde_json::json!({
            "bins": serde_json::Value::Object(bins),
            "services": serde_json::Value::Object(services),
        })
    );
    0
}

fn self_test() -> Result<(), String> {
    if !is_vpn_iface_name("tailscale0") || is_vpn_iface_name("wlan0") || is_vpn_iface_name("lo") {
        return Err("is_vpn_iface_name mismatch".into());
    }
    if !is_valid_bin("firefox") || is_valid_bin("bad/bin") {
        return Err("is_valid_bin mismatch".into());
    }
    if !is_valid_iface("wlan0") || is_valid_iface("bad iface") {
        return Err("is_valid_iface mismatch".into());
    }
    let inc = build_nft_ruleset("include", "wlan0", "");
    if !inc.contains("meta skuid 0-999 return") || !inc.contains("oifname \"wlan0\"") {
        return Err("build_nft_ruleset include mismatch".into());
    }
    println!("{}", serde_json::json!({ "selfTest": "ok" }));
    Ok(())
}

/// Entry point used by both the standalone binary and multicall `caelestia-helper`.
pub fn run(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        if let Err(err) = self_test() {
            eprintln!("self-test failed: {err}");
            return 1;
        }
        return 0;
    }
    if args.iter().any(|a| a == "--dry-run") {
        let rest: Vec<String> = args
            .iter()
            .filter(|a| a.as_str() != "--dry-run")
            .cloned()
            .collect();
        return cmd_dry_run(&rest);
    }
    match args.first().map(String::as_str) {
        None | Some("status") => cmd_status(),
        Some("probe") => cmd_probe(),
        Some("daemon") => cmd_daemon(),
        Some("cleanup") => {
            let mut orig_cgroups = HashMap::new();
            cleanup(&mut orig_cgroups);
            0
        }
        Some(other) => {
            eprintln!("unknown subcommand: {other}");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_vpn_ifaces_bins_and_iface_names() {
        assert!(is_vpn_iface_name("CloudflareWARP"));
        assert!(is_vpn_iface_name("cf-warp"));
        assert!(is_vpn_iface_name("wg0"));
        assert!(is_vpn_iface_name("tailscale0"));
        assert!(!is_vpn_iface_name("lo"));
        assert!(!is_vpn_iface_name("wlan0"));

        assert!(is_valid_bin("firefox-bin"));
        assert!(is_valid_bin("com.valvesoftware.Steam"));
        assert!(!is_valid_bin(""));
        assert!(!is_valid_bin("foo/bar"));

        assert!(is_valid_iface("enp3s0.10"));
        assert!(!is_valid_iface("eth 0"));
    }

    #[test]
    fn builds_include_and_exclude_nft_rulesets() {
        let inc = build_nft_ruleset("include", "wlan0", "wlan0");
        assert!(inc.contains("table inet caelestia_vpn_split {"));
        assert!(inc.contains("meta skuid 0-999 return"));
        assert!(inc.contains("socket cgroupv2 level 1 \"caelestia-vpn-split\" return"));
        assert!(inc.contains("meta mark set 0xca01"));
        assert_eq!(inc.matches("masquerade").count(), 1);

        let exc = build_nft_ruleset("exclude", "wlan0", "enp1s0");
        assert!(exc.contains("socket cgroupv2 level 1 \"caelestia-vpn-split\" meta mark set 0xca01"));
        assert_eq!(exc.matches("masquerade").count(), 2);
    }

    #[test]
    fn self_test_ok() {
        assert!(self_test().is_ok());
    }
}
