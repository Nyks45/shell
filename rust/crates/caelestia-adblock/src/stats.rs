//! Bounded ring-buffer query log and 24-hour rolling DNS statistics.

use std::collections::{HashMap, VecDeque};

use serde::Serialize;

use crate::config::now_rfc3339;
use crate::filter::FilterReason;

const MAX_LOG_ENTRIES: usize = 500;
const MAX_DOMAIN_KEYS: usize = 512;

#[derive(Debug, Clone, Serialize)]
pub struct LogQuestion {
    pub name: String,
    #[serde(rename = "type")]
    pub qtype: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct LogRule {
    pub text: String,
    pub filter_list_id: u32,
}

#[derive(Debug, Clone, Serialize)]
pub struct LogAnswer {
    pub value: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct QueryLogEntry {
    pub question: LogQuestion,
    pub reason: String,
    pub rules: Vec<LogRule>,
    pub answer: Vec<LogAnswer>,
    pub time: String,
    #[serde(rename = "elapsedMs")]
    pub elapsed_ms: f64,
    #[serde(skip_serializing)]
    pub blocked: bool,
}

#[derive(Debug, Default)]
pub struct StatsStore {
    num_queries: u64,
    num_blocked_filtering: u64,
    num_malware: u64,
    num_adult: u64,
    total_elapsed_ms: f64,
    current_hour_key: u64,
    dns_queries: [u64; 24],
    blocked_filtering: [u64; 24],
    top_blocked: HashMap<String, u64>,
    top_queried: HashMap<String, u64>,
    log: VecDeque<QueryLogEntry>,
}

fn current_hour_epoch() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() / 3600)
        .unwrap_or(0)
}

fn trim_top_map(map: &mut HashMap<String, u64>) {
    if map.len() <= MAX_DOMAIN_KEYS {
        return;
    }
    let mut pairs: Vec<(String, u64)> = map.drain().collect();
    pairs.sort_by_key(|a| std::cmp::Reverse(a.1));
    pairs.truncate(128);
    for (k, v) in pairs {
        map.insert(k, v);
    }
}

pub struct QueryRecord<'a> {
    pub domain: &'a str,
    pub qtype: &'a str,
    pub reason: FilterReason,
    pub rule: &'a str,
    pub filter_id: u32,
    pub elapsed_ms: f64,
    pub answers: Vec<String>,
}

fn top_pairs(map: &HashMap<String, u64>, limit: usize) -> Vec<serde_json::Value> {
    let mut pairs: Vec<(&String, &u64)> = map.iter().collect();
    pairs.sort_by(|a, b| b.1.cmp(a.1).then_with(|| a.0.cmp(b.0)));
    pairs
        .into_iter()
        .take(limit)
        .map(|(k, v)| serde_json::json!({ k: v }))
        .collect()
}

impl StatsStore {
    fn advance_hour_buckets(&mut self) {
        let now_h = current_hour_epoch();
        if self.current_hour_key == 0 {
            self.current_hour_key = now_h;
            return;
        }
        if now_h <= self.current_hour_key {
            return;
        }
        let diff = (now_h - self.current_hour_key) as usize;
        if diff >= 24 {
            self.dns_queries = [0; 24];
            self.blocked_filtering = [0; 24];
        } else {
            self.dns_queries.rotate_left(diff);
            self.blocked_filtering.rotate_left(diff);
            for idx in (24 - diff)..24 {
                self.dns_queries[idx] = 0;
                self.blocked_filtering[idx] = 0;
            }
        }
        self.current_hour_key = now_h;
    }

    pub fn record(&mut self, rec: QueryRecord<'_>) {
        self.advance_hour_buckets();
        let blocked = rec.reason.is_blocked();
        self.num_queries += 1;
        self.total_elapsed_ms += rec.elapsed_ms;
        self.dns_queries[23] += 1;

        *self.top_queried.entry(rec.domain.to_string()).or_insert(0) += 1;
        trim_top_map(&mut self.top_queried);

        if blocked {
            match rec.reason {
                FilterReason::BlockedMalware => self.num_malware += 1,
                FilterReason::BlockedAdult => self.num_adult += 1,
                _ => self.num_blocked_filtering += 1,
            }
            self.blocked_filtering[23] += 1;
            *self.top_blocked.entry(rec.domain.to_string()).or_insert(0) += 1;
            trim_top_map(&mut self.top_blocked);
        }

        let rules = if rec.rule.is_empty() {
            Vec::new()
        } else {
            vec![LogRule {
                text: rec.rule.to_string(),
                filter_list_id: rec.filter_id,
            }]
        };

        let entry = QueryLogEntry {
            question: LogQuestion {
                name: rec.domain.to_string(),
                qtype: rec.qtype.to_string(),
            },
            reason: rec.reason.as_str().to_string(),
            rules,
            answer: rec
                .answers
                .into_iter()
                .map(|value| LogAnswer { value })
                .collect(),
            time: now_rfc3339(),
            elapsed_ms: (rec.elapsed_ms * 100.0).round() / 100.0,
            blocked,
        };

        if self.log.len() >= MAX_LOG_ENTRIES {
            self.log.pop_back();
        }
        self.log.push_front(entry);
    }

    pub fn stats_json(&mut self) -> serde_json::Value {
        self.advance_hour_buckets();
        // AdGuardHome reports avg_processing_time in seconds (`caelestia-adblock` multiplies <10 by 1000).
        let avg_sec = if self.num_queries > 0 {
            (self.total_elapsed_ms / (self.num_queries as f64)) / 1000.0
        } else {
            0.0
        };
        serde_json::json!({
            "num_dns_queries": self.num_queries,
            "num_blocked_filtering": self.num_blocked_filtering,
            "num_replaced_safebrowsing": self.num_malware,
            "num_replaced_parental": self.num_adult,
            "avg_processing_time": avg_sec,
            "top_blocked_domains": top_pairs(&self.top_blocked, 12),
            "top_queried_domains": top_pairs(&self.top_queried, 12),
            "dns_queries": self.dns_queries,
            "blocked_filtering": self.blocked_filtering,
        })
    }

    pub fn query_log(&self, search: &str, response_status: &str, limit: usize) -> Vec<QueryLogEntry> {
        let q = search.trim().to_ascii_lowercase();
        let cap = limit.clamp(1, 500);
        self.log
            .iter()
            .filter(|e| match response_status {
                "filtered" => e.blocked,
                "processed" => !e.blocked,
                _ => true,
            })
            .filter(|e| {
                q.is_empty()
                    || e.question.name.to_ascii_lowercase().contains(&q)
                    || e.reason.to_ascii_lowercase().contains(&q)
            })
            .take(cap)
            .cloned()
            .collect()
    }

    pub fn reset_stats(&mut self) {
        self.num_queries = 0;
        self.num_blocked_filtering = 0;
        self.num_malware = 0;
        self.num_adult = 0;
        self.total_elapsed_ms = 0.0;
        self.dns_queries = [0; 24];
        self.blocked_filtering = [0; 24];
        self.top_blocked.clear();
        self.top_queried.clear();
    }

    pub fn clear_log(&mut self) {
        self.log.clear();
    }
}
