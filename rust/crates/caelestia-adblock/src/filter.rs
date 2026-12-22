//! Compact hash-based domain & AdGuard/ABP/hosts filter engine.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::Path;

use sha2::{Digest, Sha256};

use crate::config::{CURATED_SERVICES, DnsdConfig, filter_file_path};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FilterReason {
    Allowed,
    AllowedByFilter,
    AllowedByUserRule,
    BlockedByFilter,
    BlockedByUserRule,
    BlockedService,
    BlockedMalware,
    BlockedAdult,
    /// Not blocked: sent to the search engine's own filtered address.
    SafeSearch,
}

impl FilterReason {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Allowed => "NotFilteredNotFound",
            Self::AllowedByFilter => "NotFilteredWhiteList",
            Self::AllowedByUserRule => "NotFilteredWhiteList",
            Self::BlockedByFilter => "FilteredBlackList",
            Self::BlockedByUserRule => "FilteredBlackList",
            Self::BlockedService => "FilteredBlockedService",
            Self::BlockedMalware => "FilteredSafeBrowsing",
            Self::BlockedAdult => "FilteredParental",
            Self::SafeSearch => "FilteredSafeSearch",
        }
    }

    pub fn is_blocked(self) -> bool {
        matches!(
            self,
            Self::BlockedByFilter
                | Self::BlockedByUserRule
                | Self::BlockedService
                | Self::BlockedMalware
                | Self::BlockedAdult
        )
    }
}

#[derive(Debug, Clone)]
pub struct MatchOutcome {
    pub reason: FilterReason,
    pub rule: String,
    pub filter_id: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct BlockedEntry {
    hi: u64,
    lo: u64,
    filter_id: u32,
}

#[derive(Debug, Clone, Copy)]
enum ParsedRule<'a> {
    Block(&'a str),
    Allow(&'a str),
}

#[derive(Debug, Default)]
pub struct FilterEngine {
    blocked: Vec<BlockedEntry>,
    allowed: Vec<u128>,
    user_blocked: Vec<u128>,
    user_allowed: Vec<u128>,
    service_blocked: Vec<u128>,
}

pub fn normalize_domain(raw: &str) -> String {
    raw.trim().trim_end_matches('.').to_ascii_lowercase()
}

pub fn is_valid_domain(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 253
        && s.contains('.')
        && !s.starts_with('.')
        && !s.ends_with('.')
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'-' | b'_'))
}

fn split_hash(domain: &str) -> (u64, u64) {
    let digest = Sha256::digest(domain.as_bytes());
    let mut hi_bytes = [0u8; 8];
    let mut lo_bytes = [0u8; 8];
    hi_bytes.copy_from_slice(&digest[..8]);
    lo_bytes.copy_from_slice(&digest[8..16]);
    (u64::from_le_bytes(hi_bytes), u64::from_le_bytes(lo_bytes))
}

fn hash128(domain: &str) -> u128 {
    let (hi, lo) = split_hash(domain);
    ((hi as u128) << 64) | (lo as u128)
}

fn is_ignored_host(d: &str) -> bool {
    matches!(
        d,
        "localhost"
            | "localhost.localdomain"
            | "broadcasthost"
            | "local"
            | "ip6-localhost"
            | "ip6-loopback"
    )
}

/// Parses one line from a filter list or user rule into Block(domain) or Allow(domain).
fn parse_rule_line(line: &str) -> Option<ParsedRule<'_>> {
    let t = line.trim();
    if t.is_empty()
        || t.starts_with('!')
        || t.starts_with('#')
        || t.contains("##")
        || t.contains("#@#")
        || t.contains("#?#")
        || t.contains("#$#")
    {
        return None;
    }

    // Strip inline comments and rule options like `$important`.
    let (base_raw, opts) = match t.split_once('$') {
        Some((lhs, rhs)) => (lhs, Some(rhs)),
        None => (t, None),
    };
    if let Some(o) = opts {
        let low = o.to_ascii_lowercase();
        // Rules for some cases only: taken without their conditions they'd block far too much
        if ["badfilter", "dnstype=", "denyallow=", "dnsrewrite", "client=", "ctag="]
            .iter()
            .any(|m| low.contains(m))
        {
            return None;
        }
    }

    let mut s = base_raw.trim();
    if s.starts_with('/') && s.ends_with('/') && s.len() > 2 {
        return None; // regex rule
    }

    let allow = if let Some(rest) = s.strip_prefix("@@") {
        s = rest.trim_start();
        true
    } else {
        false
    };

    if let Some(rest) = s.strip_prefix("||") {
        // One page of a site, which DNS can't tell from the rest of it
        if rest.split_once('/').is_some_and(|(_, page)| !page.trim_matches(['^', '*', '|']).is_empty()) {
            return None;
        }
        let dom = rest
            .split(['^', '/', '*', '|'])
            .next()
            .unwrap_or("")
            .trim()
            .trim_start_matches("*.");
        if dom.contains('*') || dom.is_empty() {
            return None;
        }
        return Some(if allow {
            ParsedRule::Allow(dom)
        } else {
            ParsedRule::Block(dom)
        });
    }

    if !allow {
        // Check hosts-file syntax: `0.0.0.0 example.com` or `127.0.0.1 example.com`
        let mut parts = s.split_whitespace();
        if let Some(first) = parts.next() {
            if matches!(first, "0.0.0.0" | "127.0.0.1" | "::" | "::1") {
                for cand in parts {
                    if cand.starts_with('#') {
                        break;
                    }
                    if !is_ignored_host(cand) && !cand.contains('*') {
                        return Some(ParsedRule::Block(cand));
                    }
                }
                return None;
            }
            let dom = first.trim_end_matches('^');
            if !dom.contains('*') && !dom.contains('/') {
                return Some(ParsedRule::Block(dom));
            }
        }
    } else {
        let dom = s.trim_start_matches('|').trim_end_matches('^');
        if !dom.contains('*') && !dom.contains('/') {
            return Some(ParsedRule::Allow(dom));
        }
    }
    None
}

/// Every rule in a line: a hosts line can name several sites (`0.0.0.0 a.example b.example`).
fn rules_in_line(line: &str) -> impl Iterator<Item = ParsedRule<'_>> {
    let mut parts = line.split_whitespace();
    let hosts = matches!(parts.next(), Some("0.0.0.0" | "127.0.0.1" | "::" | "::1"));
    let more = parts
        .take_while(move |p| hosts && !p.starts_with('#'))
        .filter(|p| !is_ignored_host(p) && !p.contains('*'))
        .skip(1) // (the first one is parse_rule_line's)
        .map(ParsedRule::Block);
    parse_rule_line(line).into_iter().chain(more)
}

impl FilterEngine {
    pub fn compile(cfg: &DnsdConfig, data_dir: &Path) -> (Self, HashMap<u32, usize>) {
        let mut engine = Self::default();
        let mut rule_counts = HashMap::new();

        for flt in &cfg.filters {
            let path = filter_file_path(data_dir, flt.id);
            let mut count = 0usize;
            if let Ok(file) = File::open(&path) {
                let reader = BufReader::with_capacity(64 * 1024, file);
                for line in reader.lines().map_while(Result::ok) {
                    for rule in rules_in_line(&line) {
                        count += 1;
                        if flt.enabled {
                            match rule {
                                ParsedRule::Block(raw) => {
                                    let d = normalize_domain(raw);
                                    if is_valid_domain(&d) {
                                        let (hi, lo) = split_hash(&d);
                                        engine.blocked.push(BlockedEntry {
                                            hi,
                                            lo,
                                            filter_id: flt.id,
                                        });
                                    }
                                }
                                ParsedRule::Allow(raw) => {
                                    let d = normalize_domain(raw);
                                    if is_valid_domain(&d) {
                                        engine.allowed.push(hash128(&d));
                                    }
                                }
                            }
                        }
                    }
                }
            }
            rule_counts.insert(flt.id, count);
        }

        for rule_line in &cfg.user_rules {
            for parsed in rules_in_line(rule_line) {
                match parsed {
                    ParsedRule::Block(raw) => {
                        let d = normalize_domain(raw);
                        if is_valid_domain(&d) {
                            engine.user_blocked.push(hash128(&d));
                        }
                    }
                    ParsedRule::Allow(raw) => {
                        let d = normalize_domain(raw);
                        if is_valid_domain(&d) {
                            engine.user_allowed.push(hash128(&d));
                        }
                    }
                }
            }
        }

        if !cfg.blocked_services.ids.is_empty() {
            let enabled_svcs: HashSet<&str> = cfg
                .blocked_services
                .ids
                .iter()
                .map(String::as_str)
                .collect();
            for def in CURATED_SERVICES {
                if enabled_svcs.contains(def.id) {
                    for dom in def.domains {
                        let d = normalize_domain(dom);
                        engine.service_blocked.push(hash128(&d));
                    }
                }
            }
        }

        engine.blocked.sort_unstable();
        engine.blocked.dedup_by(|a, b| a.hi == b.hi && a.lo == b.lo);
        engine.blocked.shrink_to_fit();

        for vec in [
            &mut engine.allowed,
            &mut engine.user_blocked,
            &mut engine.user_allowed,
            &mut engine.service_blocked,
        ] {
            vec.sort_unstable();
            vec.dedup();
            vec.shrink_to_fit();
        }

        (engine, rule_counts)
    }

    pub fn count_rules(list: &[u8]) -> usize {
        // (a web page's lines are no rules, though "<html>" alone would pass for a bare name)
        list.split(|&b| b == b'\n')
            .filter_map(|l| std::str::from_utf8(l).ok())
            .flat_map(rules_in_line)
            .filter(|r| {
                let (ParsedRule::Block(d) | ParsedRule::Allow(d)) = r;
                is_valid_domain(&normalize_domain(d))
            })
            .count()
    }
    pub fn count_rules_in_file(path: &Path) -> usize {
        let Ok(file) = File::open(path) else {
            return 0;
        };
        let reader = BufReader::with_capacity(64 * 1024, file);
        reader
            .lines()
            .map_while(Result::ok)
            .filter(|l| parse_rule_line(l).is_some())
            .count()
    }

    fn contains_blocked(&self, hi: u64, lo: u64) -> Option<u32> {
        let idx = self
            .blocked
            .partition_point(|e| (e.hi, e.lo) < (hi, lo));
        self.blocked
            .get(idx)
            .filter(|e| e.hi == hi && e.lo == lo)
            .map(|e| e.filter_id)
    }

    pub fn match_domain(&self, raw_domain: &str) -> MatchOutcome {
        let norm = normalize_domain(raw_domain);
        if norm.is_empty() {
            return MatchOutcome {
                reason: FilterReason::Allowed,
                rule: String::new(),
                filter_id: 0,
            };
        }

        // Collect suffix slices from most specific to root (`a.b.c`, `b.c`, `c`).
        let mut suffixes: Vec<&str> = Vec::with_capacity(8);
        suffixes.push(norm.as_str());
        for (i, b) in norm.bytes().enumerate() {
            if b == b'.' && i + 1 < norm.len() {
                suffixes.push(&norm[i + 1..]);
            }
        }

        // Compute hashes once per suffix for priority checks.
        let mut hashes: Vec<(u64, u64, u128)> = Vec::with_capacity(suffixes.len());
        for s in &suffixes {
            let (hi, lo) = split_hash(s);
            let h128 = ((hi as u128) << 64) | (lo as u128);
            hashes.push((hi, lo, h128));
        }

        for (idx, (_, _, h128)) in hashes.iter().enumerate() {
            if self.user_allowed.binary_search(h128).is_ok() {
                return MatchOutcome {
                    reason: FilterReason::AllowedByUserRule,
                    rule: format!("@@||{}^", suffixes[idx]),
                    filter_id: 0,
                };
            }
        }
        for (idx, (_, _, h128)) in hashes.iter().enumerate() {
            if self.user_blocked.binary_search(h128).is_ok() {
                return MatchOutcome {
                    reason: FilterReason::BlockedByUserRule,
                    rule: format!("||{}^", suffixes[idx]),
                    filter_id: 0,
                };
            }
        }
        for (idx, (_, _, h128)) in hashes.iter().enumerate() {
            if self.service_blocked.binary_search(h128).is_ok() {
                return MatchOutcome {
                    reason: FilterReason::BlockedService,
                    rule: format!("||{}^", suffixes[idx]),
                    filter_id: 0,
                };
            }
        }
        for (idx, (_, _, h128)) in hashes.iter().enumerate() {
            if self.allowed.binary_search(h128).is_ok() {
                return MatchOutcome {
                    reason: FilterReason::AllowedByFilter,
                    rule: format!("@@||{}^", suffixes[idx]),
                    filter_id: 0,
                };
            }
        }
        for (idx, (hi, lo, _)) in hashes.iter().enumerate() {
            if let Some(fid) = self.contains_blocked(*hi, *lo) {
                return MatchOutcome {
                    reason: FilterReason::BlockedByFilter,
                    rule: format!("||{}^", suffixes[idx]),
                    filter_id: fid,
                };
            }
        }

        MatchOutcome {
            reason: FilterReason::Allowed,
            rule: String::new(),
            filter_id: 0,
        }
    }

    pub fn remove_filter_file(data_dir: &Path, id: u32) {
        let _ = fs::remove_file(filter_file_path(data_dir, id));
    }
}
