//! Safe Browsing, parental control and Safe Search.
//!
//! The first two ask AdGuard's lists without telling them the site: only the first two bytes of
//! the name's hash are sent, and the answer has every listed hash that starts with them.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

use crate::config::SafeSearchConfig;
use crate::dns::{SharedState, UpstreamPool, build_query, doh_forward};
use crate::filter::FilterReason;

const LOOKUP_URL: &str = "https://family.adguard-dns.com/dns-query";
const TTL: Duration = Duration::from_secs(1800);
const MAX_ENTRIES: usize = 4096;
const TXT: u16 = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum List {
    Malware,
    Adult,
}

impl List {
    fn suffix(self) -> &'static str {
        match self {
            Self::Malware => "sb.dns.adguard.com",
            Self::Adult => "pc.dns.adguard.com",
        }
    }

    fn reason(self) -> FilterReason {
        match self {
            Self::Malware => FilterReason::BlockedMalware,
            Self::Adult => FilterReason::BlockedAdult,
        }
    }
}

#[derive(Debug, Default)]
pub struct SafetyCache {
    verdicts: HashMap<(List, String), (bool, Instant)>,
}

impl SafetyCache {
    fn get(&self, list: List, domain: &str) -> Option<bool> {
        self.verdicts
            .get(&(list, domain.to_string()))
            .filter(|(_, until)| Instant::now() < *until)
            .map(|(bad, _)| *bad)
    }

    fn insert(&mut self, list: List, domain: &str, bad: bool) {
        if self.verdicts.len() >= MAX_ENTRIES {
            self.verdicts.clear();
        }
        self.verdicts
            .insert((list, domain.to_string()), (bad, Instant::now() + TTL));
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Hashes of the name and the ones above it (four labels at most, never the top level alone).
pub fn name_hashes(domain: &str) -> Vec<String> {
    let labels: Vec<&str> = domain.split('.').filter(|l| !l.is_empty()).collect();
    (labels.len().saturating_sub(4)..labels.len().saturating_sub(1))
        .map(|i| hex(&Sha256::digest(labels[i..].join(".").as_bytes())))
        .collect()
}

/// Whether DOMAIN is on LIST. `false` when it can't be asked: the web keeps working without it.
async fn listed(state: &SharedState, pool: &Arc<UpstreamPool>, list: List, domain: &str) -> bool {
    if let Some(known) = state
        .safety
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(list, domain)
    {
        return known;
    }
    let hashes = name_hashes(domain);
    if hashes.is_empty() {
        return false;
    }
    let prefixes: Vec<&str> = hashes.iter().map(|h| &h[..4]).collect();
    let name = format!("{}.{}", prefixes.join("."), list.suffix());
    let Some(query) = build_query(&name, TXT, 0) else {
        return false;
    };
    let asked = tokio::time::timeout(
        Duration::from_secs(2),
        doh_forward(pool.agent.clone(), LOOKUP_URL.to_string(), query),
    )
    .await;
    let Ok(Some(resp)) = asked else {
        return false;
    };
    let bad = hashes
        .iter()
        .any(|h| resp.windows(h.len()).any(|w| w == h.as_bytes()));
    state
        .safety
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(list, domain, bad);
    bad
}

/// Why DOMAIN is unsafe, by the lists that are turned on.
pub async fn check(
    state: &SharedState,
    pool: &Arc<UpstreamPool>,
    domain: &str,
    malware: bool,
    adult: bool,
) -> Option<FilterReason> {
    if domain.ends_with(".arpa") || domain.ends_with(".local") || domain.ends_with(".lan") {
        return None;
    }
    let one = async |on: bool, list: List| on && listed(state, pool, list, domain).await;
    let (bad, grown_up) = tokio::join!(one(malware, List::Malware), one(adult, List::Adult));
    if bad {
        Some(List::Malware.reason())
    } else if grown_up {
        Some(List::Adult.reason())
    } else {
        None
    }
}

/// The filtered address of a search engine's DOMAIN, when Safe Search covers it.
pub fn safe_search_host(cfg: &SafeSearchConfig, domain: &str) -> Option<&'static str> {
    if !cfg.enabled {
        return None;
    }
    // www.google.com, www.google.com.tr, www.google.de ...
    let country = |engine: &str| {
        domain
            .strip_prefix("www.")
            .or((engine == "yandex").then_some(domain))
            .and_then(|d| d.strip_prefix(engine))
            .and_then(|d| d.strip_prefix('.'))
            .is_some_and(|tld| {
                let mut parts = tld.split('.');
                parts.clone().count() <= 2 && parts.all(|p| (2..=3).contains(&p.len()))
            })
    };
    match domain {
        "www.youtube.com" | "m.youtube.com" | "youtubei.googleapis.com" | "youtube.googleapis.com"
        | "www.youtube-nocookie.com"
            if cfg.youtube =>
        {
            Some("restrictmoderate.youtube.com")
        }
        "www.bing.com" if cfg.bing => Some("strict.bing.com"),
        "duckduckgo.com" | "www.duckduckgo.com" | "start.duckduckgo.com" if cfg.duckduckgo => {
            Some("safe.duckduckgo.com")
        }
        "www.ecosia.org" if cfg.ecosia => Some("strict-safe-search.ecosia.org"),
        "pixabay.com" if cfg.pixabay => Some("safesearch.pixabay.com"),
        _ if cfg.google && country("google") => Some("forcesafesearch.google.com"),
        _ if cfg.yandex && country("yandex") => Some("familysearch.yandex.ru"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hashes_stop_before_the_top_level() {
        assert_eq!(name_hashes("com").len(), 0);
        assert_eq!(name_hashes("example.com").len(), 1);
        assert_eq!(name_hashes("a.b.c.d.example.com").len(), 3);
        assert!(name_hashes("wmconvirus.narod.ru")[0].starts_with("f2607d9e"));
    }

    #[test]
    fn safe_search_names() {
        let mut cfg = SafeSearchConfig {
            enabled: true,
            ..SafeSearchConfig::default()
        };
        for d in ["www.google.com", "www.google.com.tr", "www.google.de"] {
            assert_eq!(safe_search_host(&cfg, d), Some("forcesafesearch.google.com"), "{d}");
        }
        for d in ["mail.google.com", "www.google.example.com", "google.com", "accounts.google.com"] {
            assert_eq!(safe_search_host(&cfg, d), None, "{d}");
        }
        assert!(safe_search_host(&cfg, "www.youtube.com").is_some());
        cfg.youtube = false;
        assert_eq!(safe_search_host(&cfg, "www.youtube.com"), None);
        cfg.enabled = false;
        assert_eq!(safe_search_host(&cfg, "www.google.com"), None);
    }
}
