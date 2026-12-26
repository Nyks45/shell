//! Configuration, state persistence, and AdGuardHome.yaml migration.

use std::fs;
use std::io::Write as _;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

pub const DEFAULT_API_ADDR: &str = "127.0.0.1:3053";
pub const DEFAULT_DNS_ADDR: &str = "127.0.0.55:53";
pub const DEFAULT_CONFIG_PATH: &str = "/etc/caelestia-adblock/dnsd.json";
pub const DEFAULT_YAML_PATH: &str = "/etc/caelestia-adblock/AdGuardHome.yaml";
pub const DEFAULT_DATA_DIR: &str = "/var/lib/caelestia-adblock";
pub const DEFAULT_TOKEN_PATH: &str = "/etc/caelestia-adblock/api-token";
pub const NM_DROPIN: &str = "/etc/NetworkManager/conf.d/zz-caelestia-adblock.conf";
pub const RESOLVED_DROPIN: &str = "/etc/systemd/resolved.conf.d/zz-caelestia-adblock.conf";

pub struct ServiceDef {
    pub id: &'static str,
    pub name: &'static str,
    pub domains: &'static [&'static str],
}

pub const CURATED_SERVICES: &[ServiceDef] = &[
    ServiceDef {
        id: "tiktok",
        name: "TikTok",
        domains: &["tiktok.com", "tiktokv.com", "tiktokcdn.com", "byteoversea.com", "muscdn.com"],
    },
    ServiceDef {
        id: "instagram",
        name: "Instagram",
        domains: &["instagram.com", "cdninstagram.com", "ig.me"],
    },
    ServiceDef {
        id: "facebook",
        name: "Facebook",
        domains: &["facebook.com", "fb.com", "fbcdn.net", "fbsbx.com", "messenger.com"],
    },
    ServiceDef {
        id: "youtube",
        name: "YouTube",
        domains: &["youtube.com", "youtu.be", "ytimg.com", "googlevideo.com", "youtube-nocookie.com"],
    },
    ServiceDef {
        id: "reddit",
        name: "Reddit",
        domains: &["reddit.com", "redd.it", "redditstatic.com", "redditmedia.com"],
    },
    ServiceDef {
        id: "twitch",
        name: "Twitch",
        domains: &["twitch.tv", "ttvnw.net", "jtvnw.net"],
    },
    ServiceDef {
        id: "discord",
        name: "Discord",
        domains: &["discord.com", "discordapp.com", "discord.gg", "discordapp.net", "discord.media"],
    },
    ServiceDef {
        id: "steam",
        name: "Steam",
        domains: &["steampowered.com", "steamcommunity.com", "steamstatic.com", "steamcontent.com"],
    },
    ServiceDef {
        id: "snapchat",
        name: "Snapchat",
        domains: &["snapchat.com", "sc-cdn.net", "snapkit.com"],
    },
    ServiceDef {
        id: "twitter",
        name: "X (Twitter)",
        domains: &["twitter.com", "x.com", "twimg.com", "t.co"],
    },
    ServiceDef {
        id: "spotify",
        name: "Spotify",
        domains: &["spotify.com", "scdn.co", "spotifycdn.com"],
    },
    ServiceDef {
        id: "netflix",
        name: "Netflix",
        domains: &["netflix.com", "nflxvideo.net", "nflximg.net", "nflxso.net", "nflxext.com"],
    },
    ServiceDef {
        id: "telegram",
        name: "Telegram",
        domains: &["telegram.org", "t.me", "telegram.me", "telesco.pe"],
    },
    ServiceDef {
        id: "whatsapp",
        name: "WhatsApp",
        domains: &["whatsapp.com", "whatsapp.net", "wa.me"],
    },
    ServiceDef {
        id: "roblox",
        name: "Roblox",
        domains: &["roblox.com", "rbxcdn.com"],
    },
    ServiceDef {
        id: "epic_games",
        name: "Epic Games",
        domains: &["epicgames.com", "unrealengine.com", "ol.epicgames.com"],
    },
    ServiceDef {
        id: "amazon_streaming",
        name: "Prime Video",
        domains: &["primevideo.com", "amazonvideo.com"],
    },
    ServiceDef {
        id: "openai",
        name: "ChatGPT / OpenAI",
        domains: &["openai.com", "chatgpt.com", "oaiusercontent.com", "oaistatic.com"],
    },
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FilterEntry {
    pub id: u32,
    pub name: String,
    pub url: String,
    #[serde(default)]
    pub rules_count: usize,
    pub enabled: bool,
    #[serde(default)]
    pub last_updated: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SafeSearchConfig {
    pub enabled: bool,
    #[serde(default = "default_true")]
    pub bing: bool,
    #[serde(default = "default_true")]
    pub duckduckgo: bool,
    #[serde(default = "default_true")]
    pub ecosia: bool,
    #[serde(default = "default_true")]
    pub google: bool,
    #[serde(default = "default_true")]
    pub pixabay: bool,
    #[serde(default = "default_true")]
    pub yandex: bool,
    #[serde(default = "default_true")]
    pub youtube: bool,
}

impl Default for SafeSearchConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            bing: true,
            duckduckgo: true,
            ecosia: true,
            google: true,
            pixabay: true,
            yandex: true,
            youtube: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BlockedServicesConfig {
    #[serde(default)]
    pub ids: Vec<String>,
    #[serde(default = "default_schedule")]
    pub schedule: serde_json::Value,
}

impl Default for BlockedServicesConfig {
    fn default() -> Self {
        Self {
            ids: Vec::new(),
            schedule: default_schedule(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DnsdConfig {
    #[serde(default = "default_true")]
    pub protection_enabled: bool,
    #[serde(default)]
    pub pause_until_ms: i64,
    #[serde(default = "default_upstreams")]
    pub upstream_dns: Vec<String>,
    #[serde(default = "default_bootstrap")]
    pub bootstrap_dns: Vec<String>,
    #[serde(default = "default_true")]
    pub dnssec_enabled: bool,
    #[serde(default = "default_blocking_mode")]
    pub blocking_mode: String,
    #[serde(default)]
    pub filters: Vec<FilterEntry>,
    #[serde(default)]
    pub user_rules: Vec<String>,
    #[serde(default)]
    pub safe_browsing: bool,
    #[serde(default)]
    pub safe_search: SafeSearchConfig,
    #[serde(default)]
    pub parental: bool,
    #[serde(default)]
    pub blocked_services: BlockedServicesConfig,
}

fn default_true() -> bool {
    true
}

fn default_blocking_mode() -> String {
    "default".to_string()
}

fn default_schedule() -> serde_json::Value {
    serde_json::json!({ "time_zone": "Local" })
}

fn default_upstreams() -> Vec<String> {
    vec![
        "[/warp-svc/]127.0.2.2".to_string(),
        "https://dns.cloudflare.com/dns-query".to_string(),
        "https://unfiltered.adguard-dns.com/dns-query".to_string(),
    ]
}

fn default_bootstrap() -> Vec<String> {
    vec!["1.1.1.1".to_string(), "9.9.9.9".to_string()]
}

impl Default for DnsdConfig {
    fn default() -> Self {
        Self {
            protection_enabled: true,
            pause_until_ms: 0,
            upstream_dns: default_upstreams(),
            bootstrap_dns: default_bootstrap(),
            dnssec_enabled: true,
            blocking_mode: default_blocking_mode(),
            filters: vec![
                FilterEntry {
                    id: 1,
                    name: "AdGuard DNS filter".to_string(),
                    url: "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt".to_string(),
                    rules_count: 0,
                    enabled: true,
                    last_updated: String::new(),
                },
                FilterEntry {
                    id: 2,
                    name: "HaGeZi's Normal Blocklist".to_string(),
                    url: "https://adguardteam.github.io/HostlistsRegistry/assets/filter_34.txt".to_string(),
                    rules_count: 0,
                    enabled: true,
                    last_updated: String::new(),
                },
            ],
            user_rules: Vec::new(),
            safe_browsing: false,
            safe_search: SafeSearchConfig::default(),
            parental: false,
            blocked_services: BlockedServicesConfig::default(),
        }
    }
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn now_rfc3339() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    format_unix_rfc3339(secs)
}

pub fn format_unix_rfc3339(unix_secs: i64) -> String {
    // Civil date conversion (Howard Hinnant's algorithm) avoids extra chrono dependency.
    let days = unix_secs.div_euclid(86_400);
    let rem = unix_secs.rem_euclid(86_400);
    let hh = rem / 3600;
    let mm = (rem % 3600) / 60;
    let ss = rem % 60;

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(m <= 2);
    format!("{year:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z")
}

pub fn filter_file_path(data_dir: &Path, id: u32) -> PathBuf {
    data_dir.join(format!("data/filters/{id}.txt"))
}

pub fn atomic_write(path: &Path, content: &[u8], mode: u32) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = path.with_file_name(format!(
        "{}.tmp.{}",
        path.file_name().and_then(|s| s.to_str()).unwrap_or("dnsd"),
        std::process::id()
    ));
    // (on the disk before it takes the old one's place: a power cut leaves one of the two)
    let written = fs::File::create(&tmp).and_then(|mut f| {
        f.set_permissions(fs::Permissions::from_mode(mode))?;
        f.write_all(content)?;
        f.sync_all()
    });
    if let Err(err) = written {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

impl DnsdConfig {
    pub fn load_or_migrate(cfg_path: &Path, yaml_path: Option<&Path>) -> Self {
        if let Ok(raw) = fs::read_to_string(cfg_path) {
            match serde_json::from_str::<Self>(&raw) {
                Ok(mut parsed) => {
                    parsed.replace_quad9();
                    return parsed;
                }
                Err(e) => {
                    // Kept aside: the next save would write over the lists and rules in it
                    eprintln!("caelestia-dnsd: {} is unreadable: {e}", cfg_path.display());
                    let _ = fs::copy(cfg_path, cfg_path.with_extension("json.broken"));
                }
            }
        }
        if let Some(yp) = yaml_path
            && let Ok(yaml_raw) = fs::read_to_string(yp)
        {
            let mut migrated = parse_adguard_yaml(&yaml_raw);
            migrated.replace_quad9();
            if let Ok(bytes) = serde_json::to_vec_pretty(&migrated) {
                let _ = atomic_write(cfg_path, &bytes, 0o600);
            }
            return migrated;
        }
        Self::default()
    }

    /// Quad9 answers HTTP/2 only (505 to everything else) and this program speaks HTTP/1.1: as the second server it
    /// never stepped in, alone it left the computer without lookups. AdGuard's server without filters takes its place.
    fn replace_quad9(&mut self) {
        const INSTEAD: &str = "https://unfiltered.adguard-dns.com/dns-query";
        let mut out: Vec<String> = Vec::with_capacity(self.upstream_dns.len());
        for server in self.upstream_dns.drain(..) {
            let server = if server.starts_with("https://dns.quad9.net/") {
                INSTEAD.to_string()
            } else {
                server
            };
            if !out.contains(&server) {
                out.push(server);
            }
        }
        self.upstream_dns = out;
    }

    pub fn save(&self, cfg_path: &Path) -> std::io::Result<()> {
        let bytes = serde_json::to_vec_pretty(self)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        atomic_write(cfg_path, &bytes, 0o600)
    }

    pub fn next_filter_id(&self) -> u32 {
        self.filters.iter().map(|f| f.id).max().unwrap_or(0) + 1
    }

    pub fn effective_protection(&mut self) -> (bool, i64) {
        if self.protection_enabled {
            return (true, 0);
        }
        if self.pause_until_ms > 0 {
            let now = now_ms();
            if self.pause_until_ms <= now {
                self.protection_enabled = true;
                self.pause_until_ms = 0;
                return (true, 0);
            }
            return (false, self.pause_until_ms - now);
        }
        (false, 0)
    }
}

fn unquote_yaml(s: &str) -> String {
    let t = s.trim();
    if t.len() >= 2
        && ((t.starts_with('\'') && t.ends_with('\''))
            || (t.starts_with('"') && t.ends_with('"')))
    {
        return t[1..t.len() - 1].to_string();
    }
    t.to_string()
}

/// Lightweight parser importing Caelestia's existing `AdGuardHome.yaml` settings.
pub fn parse_adguard_yaml(yaml: &str) -> DnsdConfig {
    let mut cfg = DnsdConfig::default();
    let mut parsed_upstreams: Vec<String> = Vec::new();
    let mut parsed_bootstrap: Vec<String> = Vec::new();
    let mut parsed_filters: Vec<FilterEntry> = Vec::new();
    let mut parsed_user_rules: Vec<String> = Vec::new();
    let mut parsed_blocked_services: Vec<String> = Vec::new();

    #[derive(Copy, Clone, PartialEq, Eq)]
    enum Section {
        None,
        Dns,
        Filters,
        Filtering,
    }
    #[derive(Copy, Clone, PartialEq, Eq)]
    enum ListKey {
        None,
        Bootstrap,
        Upstream,
        UserRules,
        BlockedIds,
    }

    let mut section = Section::None;
    let mut list_key = ListKey::None;
    let mut in_safesearch = false;
    let mut cur_filter: Option<FilterEntry> = None;

    for raw in yaml.lines() {
        let indent = raw.len() - raw.trim_start().len();
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }

        if indent == 0 && trimmed.ends_with(':') {
            if let Some(f) = cur_filter.take() {
                parsed_filters.push(f);
            }
            in_safesearch = false;
            if trimmed == "user_rules:" {
                section = Section::None;
                list_key = ListKey::UserRules;
            } else {
                list_key = ListKey::None;
                section = match trimmed.trim_end_matches(':') {
                    "dns" => Section::Dns,
                    "filters" => Section::Filters,
                    "filtering" => Section::Filtering,
                    _ => Section::None,
                };
            }
            continue;
        }

        if section == Section::Filters {
            if let Some(rest) = trimmed.strip_prefix("- enabled:") {
                if let Some(f) = cur_filter.take() {
                    parsed_filters.push(f);
                }
                cur_filter = Some(FilterEntry {
                    id: (parsed_filters.len() as u32) + 1,
                    name: String::new(),
                    url: String::new(),
                    rules_count: 0,
                    enabled: rest.trim() == "true",
                    last_updated: String::new(),
                });
            } else if let Some(ref mut f) = cur_filter {
                if let Some(v) = trimmed.strip_prefix("url:") {
                    f.url = unquote_yaml(v);
                } else if let Some(v) = trimmed.strip_prefix("name:") {
                    f.name = unquote_yaml(v);
                } else if let Some(v) = trimmed.strip_prefix("id:")
                    && let Ok(id) = v.trim().parse::<u32>()
                {
                    f.id = id;
                }
            }
            continue;
        }

        if let Some(rest) = trimmed.strip_prefix("- ") {
            let val = unquote_yaml(rest);
            match list_key {
                ListKey::Bootstrap if section == Section::Dns => parsed_bootstrap.push(val),
                ListKey::Upstream if section == Section::Dns => parsed_upstreams.push(val),
                ListKey::UserRules => parsed_user_rules.push(val),
                ListKey::BlockedIds if section == Section::Filtering => parsed_blocked_services.push(val),
                _ => {}
            }
            continue;
        }

        if indent == 0 && trimmed == "user_rules: []" {
            list_key = ListKey::None;
            continue;
        }

        if let Some((k, v)) = trimmed.split_once(':') {
            let key = k.trim();
            let val = unquote_yaml(v);
            match (section, key) {
                (Section::Dns, "bootstrap_dns") => {
                    list_key = if val.is_empty() { ListKey::Bootstrap } else { ListKey::None };
                }
                (Section::Dns, "upstream_dns") => {
                    list_key = if val.is_empty() { ListKey::Upstream } else { ListKey::None };
                }
                (Section::Dns, "enable_dnssec") => {
                    list_key = ListKey::None;
                    cfg.dnssec_enabled = val == "true";
                }
                (Section::Filtering, "blocking_mode") => {
                    list_key = ListKey::None;
                    in_safesearch = false;
                    if matches!(val.as_str(), "default" | "nxdomain" | "null_ip") {
                        cfg.blocking_mode = val;
                    }
                }
                (Section::Filtering, "protection_enabled") => {
                    list_key = ListKey::None;
                    in_safesearch = false;
                    cfg.protection_enabled = val == "true";
                }
                (Section::Filtering, "parental_enabled") => {
                    list_key = ListKey::None;
                    in_safesearch = false;
                    cfg.parental = val == "true";
                }
                (Section::Filtering, "safebrowsing_enabled") => {
                    list_key = ListKey::None;
                    in_safesearch = false;
                    cfg.safe_browsing = val == "true";
                }
                (Section::Filtering, "safe_search") => {
                    list_key = ListKey::None;
                    in_safesearch = true;
                }
                (Section::Filtering, "enabled") if in_safesearch => {
                    cfg.safe_search.enabled = val == "true";
                }
                (Section::Filtering, "ids") => {
                    list_key = if val == "[]" { ListKey::None } else { ListKey::BlockedIds };
                }
                _ => {
                    if !val.is_empty() && val != "[]" {
                        list_key = ListKey::None;
                    }
                }
            }
        }
    }
    if let Some(f) = cur_filter.take() {
        parsed_filters.push(f);
    }

    if !parsed_upstreams.is_empty() {
        cfg.upstream_dns = parsed_upstreams;
    }
    if !parsed_bootstrap.is_empty() {
        cfg.bootstrap_dns = parsed_bootstrap;
    }
    if !parsed_filters.is_empty() {
        cfg.filters = parsed_filters;
    }
    cfg.user_rules = parsed_user_rules;
    cfg.blocked_services.ids = parsed_blocked_services;
    cfg
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quad9_in_old_settings_is_replaced() {
        let cf = "https://dns.cloudflare.com/dns-query";
        let q = "https://dns.quad9.net/dns-query";
        let ag = "https://unfiltered.adguard-dns.com/dns-query";
        let path = std::env::temp_dir().join(format!("dnsd-quad9-{}.json", std::process::id()));
        for (was, is) in [
            (vec![cf, q], vec![cf, ag]),
            (vec![q], vec![ag]),
            (vec![ag, q], vec![ag]),
            (vec!["9.9.9.9", cf], vec!["9.9.9.9", cf]),
        ] {
            let old = DnsdConfig {
                upstream_dns: was.iter().map(|s| s.to_string()).collect(),
                ..Default::default()
            };
            old.save(&path).unwrap();
            assert_eq!(DnsdConfig::load_or_migrate(&path, None).upstream_dns, is);
        }
        let _ = fs::remove_file(&path);
    }
}
