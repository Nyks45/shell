//! AppStream XML.gz parser and disk cache (`~/.cache/caelestia/appstream-index.json`).

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::BufReader;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use flate2::read::GzDecoder;
use quick_xml::Reader;
use quick_xml::events::Event;
use serde::{Deserialize, Serialize};

const SWCATALOG: &str = "/usr/share/swcatalog/xml";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppEntry {
    pub id: String,
    pub name: String,
    pub summary: String,
    pub icon: String,
    pub categories: Vec<String>,
    pub keywords: Vec<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct CacheFile {
    stamp: Vec<(String, f64)>,
    apps: HashMap<String, Vec<AppEntry>>,
}

fn cache_path() -> PathBuf {
    let home = std::env::var_os("HOME").unwrap_or_else(|| "/tmp".into());
    PathBuf::from(home).join(".cache/caelestia/appstream-index.json")
}

fn mtime_f64(p: &Path) -> Option<f64> {
    let meta = fs::metadata(p).ok()?;
    Some((meta.mtime() as f64) + (meta.mtime_nsec() as f64) / 1_000_000_000.0)
}

fn stamp_matches(a: &[(String, f64)], b: &[(String, f64)]) -> bool {
    a.len() == b.len()
        && a.iter()
            .zip(b.iter())
            .all(|((p1, t1), (p2, t2))| p1 == p2 && (*t1 - *t2).abs() < 1e-3)
}

pub fn load_appstream() -> HashMap<String, Vec<AppEntry>> {
    let mut files: Vec<PathBuf> = fs::read_dir(SWCATALOG)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.ends_with(".xml.gz"))
        })
        .collect();
    files.sort();

    let stamp: Vec<(String, f64)> = files
        .iter()
        .filter_map(|f| Some((f.display().to_string(), mtime_f64(f)?)))
        .collect();

    let cp = cache_path();
    if let Ok(raw) = fs::read_to_string(&cp)
        && let Ok(cached) = serde_json::from_str::<CacheFile>(&raw)
        && stamp_matches(&cached.stamp, &stamp)
    {
        return cached.apps;
    }

    let mut apps: HashMap<String, Vec<AppEntry>> = HashMap::new();
    for f in &files {
        if let Ok(file) = File::open(f) {
            let gz = GzDecoder::new(BufReader::new(file));
            parse_appstream_reader(BufReader::new(gz), &mut apps);
        }
    }

    if let Some(parent) = cp.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = PathBuf::from(format!("{}.tmp", cp.display()));
    if let Ok(body) = serde_json::to_string(&CacheFile {
        stamp,
        apps: apps.clone(),
    }) && fs::write(&tmp, body).is_ok()
    {
        let _ = fs::rename(&tmp, &cp);
    }
    apps
}

#[derive(Default)]
struct ComponentBuilder {
    active: bool,
    depth: usize,
    pkgname: Option<String>,
    id: String,
    name: Option<String>,
    summary: Option<String>,
    icon: Option<String>,
    categories: Vec<String>,
    keywords: Vec<String>,
    cur_tag: Option<(usize, CurrentTag)>,
    cur_text: String,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum CurrentTag {
    Pkgname,
    Id,
    Name,
    Summary,
    Icon,
    Category,
    Keyword,
}

fn has_xml_lang(e: &quick_xml::events::BytesStart<'_>) -> bool {
    e.attributes().flatten().any(|a| {
        let k = a.key.as_ref();
        k == b"xml:lang" || k.ends_with(b":lang")
    })
}

pub fn parse_appstream_reader<R: std::io::BufRead>(
    reader: R,
    apps: &mut HashMap<String, Vec<AppEntry>>,
) {
    let mut xml = Reader::from_reader(reader);
    xml.config_mut().trim_text(false);
    let mut buf = Vec::with_capacity(4096);
    let mut cur = ComponentBuilder::default();

    loop {
        match xml.read_event_into(&mut buf) {
            Ok(Event::Start(ref e)) => {
                let name = e.local_name();
                let tag = name.as_ref();
                if tag == b"component" {
                    let is_desktop = e.attributes().flatten().any(|a| {
                        a.key.as_ref() == b"type" && a.value.as_ref() == b"desktop-application"
                    });
                    cur = ComponentBuilder {
                        active: is_desktop,
                        depth: 0,
                        ..Default::default()
                    };
                } else if cur.active {
                    cur.depth += 1;
                    if cur.cur_tag.is_none() {
                        cur.cur_text.clear();
                        let matched = match tag {
                            b"pkgname" if cur.depth == 1 => Some(CurrentTag::Pkgname),
                            b"id" if cur.depth == 1 => Some(CurrentTag::Id),
                            b"name" if cur.depth == 1 && !has_xml_lang(e) && cur.name.is_none() => {
                                Some(CurrentTag::Name)
                            }
                            b"summary"
                                if cur.depth == 1 && !has_xml_lang(e) && cur.summary.is_none() =>
                            {
                                Some(CurrentTag::Summary)
                            }
                            b"icon"
                                if cur.depth == 1
                                    && cur.icon.is_none()
                                    && e.attributes().flatten().any(|a| {
                                        a.key.as_ref() == b"type" && a.value.as_ref() == b"stock"
                                    }) =>
                            {
                                Some(CurrentTag::Icon)
                            }
                            b"category" => Some(CurrentTag::Category),
                            b"keyword" if !has_xml_lang(e) => Some(CurrentTag::Keyword),
                            _ => None,
                        };
                        if let Some(t) = matched {
                            cur.cur_tag = Some((cur.depth, t));
                        }
                    }
                }
            }
            Ok(Event::Text(e)) if cur.active && cur.cur_tag.is_some() => {
                if let Ok(t) = e.unescape() {
                    cur.cur_text.push_str(&t);
                }
            }
            Ok(Event::CData(e)) if cur.active && cur.cur_tag.is_some() => {
                if let Ok(t) = e.decode() {
                    cur.cur_text.push_str(&t);
                }
            }
            Ok(Event::End(ref e)) => {
                let tag = e.local_name();
                if tag.as_ref() == b"component" {
                    if cur.active
                        && let Some(pkg) = cur.pkgname.take()
                        && let Some(app_name) = cur.name.take()
                        && !pkg.is_empty()
                    {
                        let id = cur
                            .id
                            .strip_suffix(".desktop")
                            .unwrap_or(&cur.id)
                            .to_string();
                        apps.entry(pkg).or_default().push(AppEntry {
                            id,
                            name: app_name,
                            summary: cur.summary.take().unwrap_or_default(),
                            icon: cur.icon.take().unwrap_or_default(),
                            categories: std::mem::take(&mut cur.categories),
                            keywords: std::mem::take(&mut cur.keywords),
                        });
                    }
                    cur.active = false;
                    cur.depth = 0;
                    cur.cur_tag = None;
                } else if cur.active {
                    if let Some((tag_depth, t)) = cur.cur_tag
                        && tag_depth == cur.depth
                    {
                        cur.cur_tag = None;
                        let val = std::mem::take(&mut cur.cur_text);
                        match t {
                            CurrentTag::Pkgname => {
                                if !val.is_empty() {
                                    cur.pkgname = Some(val);
                                }
                            }
                            CurrentTag::Id => {
                                cur.id = val;
                            }
                            CurrentTag::Name => {
                                cur.name = Some(val);
                            }
                            CurrentTag::Summary => {
                                cur.summary = Some(val);
                            }
                            CurrentTag::Icon => {
                                cur.icon = Some(val);
                            }
                            CurrentTag::Category => {
                                if !val.is_empty() {
                                    cur.categories.push(val);
                                }
                            }
                            CurrentTag::Keyword => {
                                if !val.is_empty() {
                                    cur.keywords.push(val);
                                }
                            }
                        }
                    }
                    cur.depth = cur.depth.saturating_sub(1);
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
}

pub fn app_of<'a>(
    apps: &'a HashMap<String, Vec<AppEntry>>,
    name: &str,
) -> Option<&'a AppEntry> {
    let comps = apps.get(name)?;
    let lower = name.to_ascii_lowercase();
    let stripped = lower
        .strip_suffix("-bin")
        .or_else(|| lower.strip_suffix("-git"))
        .or_else(|| lower.strip_suffix("-desktop"))
        .or_else(|| lower.strip_suffix("-studio"))
        .unwrap_or(&lower);
    comps
        .iter()
        .find(|c| c.id.to_ascii_lowercase().contains(stripped))
        .or_else(|| comps.first())
}
