use std::collections::{HashMap, HashSet};
use std::env;
use std::fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, UNIX_EPOCH};

use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use serde_json::{Map, Value, json};

use crate::sha1::sha1_hex;

const QUERY_ENCODE: &AsciiSet = &NON_ALPHANUMERIC.remove(b'-').remove(b'_').remove(b'.').remove(b'~');

const PROPERTY_TYPES: &[&str] = &[
    "bool",
    "slider",
    "combo",
    "color",
    "textinput",
    "group",
    "text",
    "file",
    "directory",
    "scenetexture",
    "usershortcut",
];

pub fn home_dir() -> PathBuf {
    env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub fn library_dir() -> PathBuf {
    if let Some(v) = env::var_os("LIVE_WALLPAPER_LIBRARY")
        && !v.is_empty()
    {
        return PathBuf::from(v);
    }
    home_dir().join(".local/share/caelestia/wallpaper-engine")
}

fn cache_dir() -> PathBuf {
    let base = env::var_os("XDG_CACHE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".cache"));
    base.join("caelestia/workshop")
}

fn stills_dir() -> PathBuf {
    let base = env::var_os("XDG_CACHE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".cache"));
    base.join("caelestia/live-stills")
}

pub fn libraries() -> Vec<PathBuf> {
    let home = home_dir();
    let roots = [
        home.join(".local/share/Steam"),
        home.join(".steam/steam"),
        home.join(".var/app/com.valvesoftware.Steam/.local/share/Steam"),
        home.join(".var/app/com.valvesoftware.Steam/.data/Steam"),
    ];
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for root in &roots {
        if !root.is_dir() {
            continue;
        }
        let mut candidates = vec![root.clone()];
        let vdf = root.join("steamapps/libraryfolders.vdf");
        if let Ok(text) = fs::read_to_string(&vdf) {
            for p in parse_vdf_paths(&text) {
                candidates.push(PathBuf::from(p));
            }
        }
        for c in candidates {
            let Ok(key) = fs::canonicalize(&c) else {
                continue;
            };
            if seen.insert(key) && c.join("steamapps").is_dir() {
                out.push(c);
            }
        }
    }
    out
}

fn parse_vdf_paths(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    for line in text.lines() {
        let mut rest = line.trim();
        let Some(after_key) = rest.strip_prefix("\"path\"") else {
            continue;
        };
        rest = after_key.trim_start();
        if let Some(after_q) = rest.strip_prefix('"')
            && let Some(end) = after_q.find('"')
        {
            out.push(after_q[..end].to_string());
        }
    }
    out
}

fn ui_label(key: &str) -> Option<&'static str> {
    match key {
        "ui_browse_properties_scheme_color" => Some("Colour scheme"),
        "ui_browse_properties_alignment" => Some("Alignment"),
        "ui_browse_properties_scaling" => Some("Scaling"),
        "ui_browse_properties_play_sound" => Some("Play sound"),
        "ui_browse_properties_volume" => Some("Volume"),
        "ui_browse_properties_rate" => Some("Playback speed"),
        "ui_browse_properties_background_color" => Some("Background colour"),
        _ => None,
    }
}

fn decode_html_entity(ent: &str) -> Option<String> {
    match ent {
        "amp" => Some("&".into()),
        "lt" => Some("<".into()),
        "gt" => Some(">".into()),
        "quot" => Some("\"".into()),
        "apos" | "#39" => Some("'".into()),
        "nbsp" => Some(" ".into()),
        "mdash" => Some("\u{2014}".into()),
        "ndash" => Some("\u{2013}".into()),
        "hellip" => Some("\u{2026}".into()),
        "middot" => Some("\u{00B7}".into()),
        _ if ent.starts_with("#x") || ent.starts_with("#X") => {
            u32::from_str_radix(&ent[2..], 16)
                .ok()
                .and_then(char::from_u32)
                .map(|c| c.to_string())
        }
        _ if ent.starts_with('#') => ent[1..]
            .parse::<u32>()
            .ok()
            .and_then(char::from_u32)
            .map(|c| c.to_string()),
        _ => None,
    }
}

fn html_unescape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'&'
            && let Some(rel_semi) = text[i + 1..].find(';')
            && rel_semi > 0
            && rel_semi <= 12
        {
            let ent = &text[i + 1..i + 1 + rel_semi];
            if let Some(decoded) = decode_html_entity(ent) {
                out.push_str(&decoded);
                i += 1 + rel_semi + 1;
                continue;
            }
        }
        let Some(ch) = text[i..].chars().next() else {
            break;
        };
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

pub fn html_text(text: &str) -> String {
    let mut no_br = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(pos) = rest.find('<') {
        no_br.push_str(&rest[..pos]);
        let after = &rest[pos..];
        if let Some(end) = after.find('>') {
            let tag = &after[1..end];
            let trimmed = tag.trim_start();
            // (get: a tag may start with a letter of several bytes)
            if trimmed.get(..2).is_some_and(|t| t.eq_ignore_ascii_case("br")) {
                let after_br = trimmed[2..].trim_start();
                if after_br.is_empty() || after_br == "/" {
                    no_br.push(' ');
                }
            }
            rest = &after[end + 1..];
        } else {
            no_br.push_str(after);
            rest = "";
            break;
        }
    }
    no_br.push_str(rest);

    // Replace &nbsp; or bare &nbsp (case-insensitive) with space
    let mut nbsp_clean = String::with_capacity(no_br.len());
    let lower = no_br.to_ascii_lowercase();
    let mut i = 0;
    while i < no_br.len() {
        if lower[i..].starts_with("&nbsp;") {
            nbsp_clean.push(' ');
            i += 6;
        } else if lower[i..].starts_with("&nbsp") {
            nbsp_clean.push(' ');
            i += 5;
        } else {
            let Some(ch) = no_br[i..].chars().next() else {
                break;
            };
            nbsp_clean.push(ch);
            i += ch.len_utf8();
        }
    }

    let decoded = html_unescape(&nbsp_clean);
    decoded.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn has_img_tag(text: &str) -> bool {
    text.to_ascii_lowercase().contains("<img")
}

fn image_only(text: &str) -> bool {
    has_img_tag(text) && html_text(text).is_empty()
}

fn py_capitalize(s: &str) -> String {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return String::new();
    };
    let mut out = first.to_uppercase().collect::<String>();
    out.push_str(&chars.as_str().to_lowercase());
    out
}

fn clean_label(mut text: String, name: &str, loc: Option<&Map<String, Value>>) -> String {
    if let Some(loc_map) = loc
        && let Some(val) = loc_map.get(&text)
        && let Some(s) = value_as_str(val)
    {
        text = s;
    }
    let clean = html_text(&text);
    if let Some(mapped) = ui_label(&clean) {
        return mapped.to_string();
    }
    if clean.is_empty() || clean.starts_with("ui_") {
        let replaced: String = name
            .chars()
            .map(|c| if c == '_' || c == '-' { ' ' } else { c })
            .collect();
        return py_capitalize(replaced.trim());
    }
    clean
}

fn value_as_str(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(if *b { "True".into() } else { "False".into() }),
        Value::Null => None,
        other => Some(other.to_string()),
    }
}

fn order_num(v: Option<&Value>, fallback: usize) -> f64 {
    match v {
        Some(Value::Number(n)) => n.as_f64().unwrap_or(0.0),
        Some(Value::Bool(true)) => 1.0,
        Some(Value::Bool(false)) => 0.0,
        None => fallback as f64,
        _ => 0.0,
    }
}

fn ordered_property_keys(raw: &str) -> Vec<String> {
    let bytes = raw.as_bytes();
    let n = bytes.len();
    let mut i = 0usize;
    let mut depth = 0usize;
    let mut in_general = false;
    let mut general_depth = 0usize;
    let mut in_props = false;
    let mut props_depth = 0usize;
    let mut last_key: Option<String> = None;
    let mut props_keys = Vec::new();

    while i < n {
        match bytes[i] {
            b'"' => {
                let start = i;
                i += 1;
                while i < n {
                    if bytes[i] == b'\\' {
                        i += 2;
                    } else if bytes[i] == b'"' {
                        i += 1;
                        break;
                    } else {
                        i += 1;
                    }
                }
                let slice = &raw[start..i.min(n)];
                let mut j = i;
                while j < n && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < n && bytes[j] == b':' {
                    let key = serde_json::from_str::<String>(slice).unwrap_or_default();
                    if in_props && depth == props_depth {
                        props_keys.push(key);
                        last_key = None;
                    } else {
                        last_key = Some(key);
                    }
                } else {
                    last_key = None;
                }
            }
            b'{' => {
                depth += 1;
                if let Some(k) = last_key.take() {
                    if !in_general && depth == 2 && k == "general" {
                        in_general = true;
                        general_depth = depth;
                    } else if in_general && !in_props && depth == general_depth + 1 && k == "properties" {
                        in_props = true;
                        props_depth = depth;
                    }
                }
                i += 1;
            }
            b'}' => {
                if in_props && depth == props_depth {
                    return props_keys;
                }
                if in_general && depth == general_depth {
                    in_general = false;
                }
                depth = depth.saturating_sub(1);
                last_key = None;
                i += 1;
            }
            b':' | b' ' | b'\t' | b'\r' | b'\n' => {
                i += 1;
            }
            _ => {
                last_key = None;
                i += 1;
            }
        }
    }
    props_keys
}

pub fn parse_properties(project: &Value) -> Vec<Value> {
    parse_properties_ordered(project, None)
}

fn parse_properties_ordered(project: &Value, raw_json: Option<&str>) -> Vec<Value> {
    let general = project.get("general");
    let Some(props) = general
        .and_then(|g| g.get("properties"))
        .and_then(Value::as_object)
    else {
        return Vec::new();
    };
    let locs = general
        .and_then(|g| g.get("localization"))
        .and_then(Value::as_object);
    let loc = locs
        .and_then(|l| l.get("en-us").or_else(|| l.get("en")))
        .and_then(Value::as_object);

    let ordered_keys: Vec<&String> = if let Some(raw) = raw_json {
        let parsed = ordered_property_keys(raw);
        let mut keys = Vec::with_capacity(props.len());
        let mut seen_keys = HashSet::with_capacity(props.len());
        for k in &parsed {
            if let Some((map_k, _)) = props.get_key_value(k.as_str())
                && seen_keys.insert(map_k.as_str())
            {
                keys.push(map_k);
            }
        }
        for map_k in props.keys() {
            if seen_keys.insert(map_k.as_str()) {
                keys.push(map_k);
            }
        }
        keys
    } else {
        props.keys().collect()
    };

    let mut out: Vec<(f64, Value)> = Vec::new();
    for (i, name) in ordered_keys.into_iter().enumerate() {
        let Some(p) = props.get(name).and_then(Value::as_object) else {
            continue;
        };
        let kind = p
            .get("type")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or("text");
        if !PROPERTY_TYPES.contains(&kind) {
            continue;
        }
        let mut raw = p
            .get("text")
            .and_then(value_as_str)
            .unwrap_or_default();
        if let Some(loc_map) = loc
            && let Some(lv) = loc_map.get(&raw)
            && let Some(ls) = value_as_str(lv)
        {
            raw = ls;
        }
        let condition = p
            .get("condition")
            .and_then(value_as_str)
            .unwrap_or_default();
        let order_val = p.get("order").cloned().unwrap_or_else(|| json!(i));
        let sort_key = order_num(p.get("order"), i);

        if image_only(&raw) {
            if let Some((_, last)) = out.last()
                && last.get("type").and_then(Value::as_str) != Some("divider")
            {
                out.push((
                    sort_key,
                    json!({
                        "name": name,
                        "type": "divider",
                        "label": "",
                        "value": Value::Null,
                        "order": order_val,
                        "condition": condition,
                    }),
                ));
            }
            continue;
        }
        if matches!(kind, "text" | "group") && html_text(&raw).is_empty() {
            continue;
        }

        let mut entry = Map::new();
        entry.insert("name".into(), json!(name));
        entry.insert("type".into(), json!(kind));
        entry.insert(
            "label".into(),
            json!(clean_label(
                p.get("text").and_then(value_as_str).unwrap_or_default(),
                name,
                loc
            )),
        );
        entry.insert(
            "value".into(),
            p.get("value").cloned().unwrap_or(Value::Null),
        );
        entry.insert("order".into(), order_val);
        entry.insert("condition".into(), json!(condition));
        if kind == "file" {
            entry.insert(
                "fileType".into(),
                json!(p.get("fileType").and_then(value_as_str).unwrap_or_default()),
            );
        }
        for k in ["min", "max", "step"] {
            if let Some(val) = p.get(k) {
                entry.insert(k.into(), val.clone());
            }
        }
        if kind == "combo" {
            let mut opts = Vec::new();
            if let Some(arr) = p.get("options").and_then(Value::as_array) {
                for o_val in arr {
                    let Some(o) = o_val.as_object() else {
                        continue;
                    };
                    let val = o.get("value").cloned().unwrap_or(Value::Null);
                    let fallback = value_as_str(&val).unwrap_or_else(|| "None".into());
                    let lbl = o
                        .get("label")
                        .and_then(value_as_str)
                        .unwrap_or_default();
                    opts.push(json!({
                        "label": clean_label(lbl, &fallback, loc),
                        "value": val,
                    }));
                }
            }
            entry.insert("options".into(), Value::Array(opts));
        }
        out.push((sort_key, Value::Object(entry)));
    }
    out.sort_by(|a, b| a.0.total_cmp(&b.0));
    out.into_iter().map(|(_, v)| v).collect()
}

fn gif_frame0_is_bright(path: &Path) -> Option<bool> {
    let bytes = fs::read(path).ok()?;
    if bytes.len() < 14 || (&bytes[..6] != b"GIF87a" && &bytes[..6] != b"GIF89a") {
        return None;
    }
    let packed = bytes[10];
    let mut pos = 13usize;
    let gct = if (packed & 0x80) != 0 {
        let len = 3usize * (1usize << ((packed & 0x07) + 1));
        if pos + len > bytes.len() {
            return None;
        }
        let slice = &bytes[pos..pos + len];
        pos += len;
        Some(slice)
    } else {
        None
    };

    while pos < bytes.len() {
        match bytes[pos] {
            0x21 => {
                pos += 2;
                while pos < bytes.len() {
                    let sub_len = bytes[pos] as usize;
                    pos += 1;
                    if sub_len == 0 {
                        break;
                    }
                    pos += sub_len;
                }
            }
            0x2C => {
                if pos + 11 > bytes.len() {
                    return None;
                }
                let w = u16::from_le_bytes([bytes[pos + 5], bytes[pos + 6]]) as usize;
                let h = u16::from_le_bytes([bytes[pos + 7], bytes[pos + 8]]) as usize;
                let img_packed = bytes[pos + 9];
                pos += 10;
                if w == 0 || h == 0 || (img_packed & 0x40) != 0 {
                    return None;
                }
                let lct = if (img_packed & 0x80) != 0 {
                    let len = 3usize * (1usize << ((img_packed & 0x07) + 1));
                    if pos + len > bytes.len() {
                        return None;
                    }
                    let slice = &bytes[pos..pos + len];
                    pos += len;
                    Some(slice)
                } else {
                    None
                };
                let pal = lct.or(gct)?;
                if pos >= bytes.len() {
                    return None;
                }
                let min_cs = bytes[pos] as usize;
                pos += 1;
                if !(2..=8).contains(&min_cs) {
                    return None;
                }
                let clear_code = 1usize << min_cs;
                let eoi_code = clear_code + 1;
                let mut next_code = eoi_code + 1;
                let mut code_size = min_cs + 1;
                let mut prefix = [u16::MAX; 4096];
                let mut suffix = [0u8; 4096];
                let mut stack = [0u8; 4096];
                for (c, s) in suffix.iter_mut().enumerate().take(clear_code) {
                    *s = c as u8;
                }

                let mut bit_buf = 0u32;
                let mut bit_cnt = 0usize;
                let mut prev_code: Option<usize> = None;
                let mut first_char = 0u8;
                let mut luma_sum = 0u64;
                let mut pixel_cnt = 0u64;
                let target_pixels = (w * h) as u64;

                'blocks: while pos < bytes.len() {
                    let sub_len = bytes[pos] as usize;
                    pos += 1;
                    if sub_len == 0 {
                        break;
                    }
                    if pos + sub_len > bytes.len() {
                        return None;
                    }
                    for &byte in &bytes[pos..pos + sub_len] {
                        bit_buf |= (byte as u32) << bit_cnt;
                        bit_cnt += 8;
                        while bit_cnt >= code_size {
                            let mask = (1u32 << code_size) - 1;
                            let code = (bit_buf & mask) as usize;
                            bit_buf >>= code_size;
                            bit_cnt -= code_size;

                            if code == clear_code {
                                next_code = eoi_code + 1;
                                code_size = min_cs + 1;
                                prev_code = None;
                                continue;
                            }
                            if code == eoi_code {
                                break 'blocks;
                            }

                            let mut sp = 0usize;
                            let mut cur = if code < next_code {
                                code
                            } else if code == next_code
                                && let Some(pc) = prev_code
                            {
                                stack[sp] = first_char;
                                sp += 1;
                                pc
                            } else {
                                return None;
                            };
                            while cur >= clear_code && sp < 4096 {
                                stack[sp] = suffix[cur];
                                sp += 1;
                                let p = prefix[cur];
                                if p == u16::MAX {
                                    return None;
                                }
                                cur = p as usize;
                            }
                            if sp >= 4096 {
                                return None;
                            }
                            stack[sp] = suffix[cur];
                            sp += 1;
                            first_char = stack[sp - 1];

                            while sp > 0 && pixel_cnt < target_pixels {
                                sp -= 1;
                                let idx = (stack[sp] as usize) * 3;
                                if idx + 2 < pal.len() {
                                    let r = pal[idx] as u64;
                                    let g = pal[idx + 1] as u64;
                                    let b = pal[idx + 2] as u64;
                                    let y = (r * 299 + g * 587 + b * 114 + 500) / 1000;
                                    luma_sum += y;
                                }
                                pixel_cnt += 1;
                            }

                            if let Some(pc) = prev_code
                                && next_code < 4096
                            {
                                prefix[next_code] = pc as u16;
                                suffix[next_code] = first_char;
                                next_code += 1;
                                if next_code == (1usize << code_size) && code_size < 12 {
                                    code_size += 1;
                                }
                            }
                            prev_code = Some(code);
                        }
                    }
                    pos += sub_len;
                }
                if pixel_cnt == 0 {
                    return None;
                }
                return Some((luma_sum as f64 / pixel_cnt as f64) > 40.0);
            }
            0x3B => return None,
            _ => return None,
        }
    }
    None
}

pub fn still_for_preview(preview: &Path) -> String {
    let ext = preview
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if ext != "gif" {
        return String::new();
    }
    let Ok(meta) = fs::metadata(preview) else {
        return String::new();
    };
    let mtime_ns = (meta.mtime() as i128) * 1_000_000_000 + (meta.mtime_nsec() as i128);
    let key_input = format!("{}:{mtime_ns}:{}", preview.display(), meta.size());
    let out_dir = stills_dir();
    let out_path = out_dir.join(format!("{}.jpg", sha1_hex(key_input.as_bytes())));
    if out_path.is_file() {
        return out_path.to_string_lossy().into_owned();
    }

    if gif_frame0_is_bright(preview) == Some(true) {
        return String::new();
    }

    // Cache miss with dark frame 0: sample up to 12 frames using magick
    let Ok(id_out) = Command::new("magick")
        .arg("identify")
        .arg("-format")
        .arg("%[fx:mean*255]\n")
        .arg(preview)
        .stderr(Stdio::null())
        .output()
    else {
        return String::new();
    };
    if !id_out.status.success() {
        return String::new();
    }
    let means: Vec<f64> = String::from_utf8_lossy(&id_out.stdout)
        .lines()
        .filter_map(|l| l.trim().parse::<f64>().ok())
        .collect();
    if means.is_empty() {
        return String::new();
    }
    let step = (means.len() / 12).max(1);
    let mut best = 0usize;
    let mut best_light = -1.0f64;
    for i in (0..means.len()).step_by(step) {
        let light = means[i];
        if light > best_light {
            best = i;
            best_light = light;
        }
        if light > 40.0 {
            best = i;
            break;
        }
    }
    if best == 0 {
        return String::new();
    }
    if fs::create_dir_all(&out_dir).is_err() {
        return String::new();
    }
    let frame_spec = format!("{}[{best}]", preview.display());
    let Ok(status) = Command::new("magick")
        .arg(&frame_spec)
        .arg("-quality")
        .arg("92")
        .arg(&out_path)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
    else {
        return String::new();
    };
    if status.success() && out_path.is_file() {
        out_path.to_string_lossy().into_owned()
    } else {
        String::new()
    }
}

fn dir_size(path: &Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in rd.flatten() {
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if ft.is_dir() {
                stack.push(entry.path());
            } else if ft.is_file()
                && let Ok(meta) = entry.metadata()
            {
                total = total.saturating_add(meta.len());
            }
        }
    }
    total
}

fn mtime_ms(path: &Path) -> u64 {
    fs::metadata(path)
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| (d.as_secs_f64() * 1000.0) as u64)
        .unwrap_or(0)
}

fn rating_code(raw: &str) -> &'static str {
    match raw.to_ascii_lowercase().as_str() {
        "everyone" => "g",
        "questionable" => "pg13",
        "mature" => "r",
        _ => "",
    }
}

pub fn scan_dir(folder: &Path, source: &str, seen: &mut HashSet<String>) -> Vec<Value> {
    let mut out = Vec::new();
    let Ok(rd) = fs::read_dir(folder) else {
        return out;
    };
    let mut entries: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
    entries.sort_by(|a, b| a.file_name().cmp(&b.file_name()));

    for d in entries {
        let Some(name_os) = d.file_name() else {
            continue;
        };
        let name = name_os.to_string_lossy().into_owned();
        if seen.contains(&name) {
            continue;
        }
        let pj = d.join("project.json");
        if !pj.is_file() {
            continue;
        }
        let Ok(bytes) = fs::read(&pj) else {
            continue;
        };
        let text = String::from_utf8_lossy(&bytes);
        // Some editors start the file with a byte order mark
        let text = text.trim_start_matches('\u{feff}');
        let Ok(project) = serde_json::from_str::<Value>(text) else {
            continue;
        };
        seen.insert(name.clone());

        let preview_rel = project
            .get("preview")
            .and_then(Value::as_str)
            .unwrap_or("");
        let mut prev_path = if !preview_rel.is_empty() {
            let p = d.join(preview_rel);
            if p.is_file() { Some(p) } else { None }
        } else {
            None
        };
        if prev_path.is_none() {
            prev_path = ["preview.gif", "preview.jpg", "preview.png", "preview.jpeg"]
                .iter()
                .map(|f| d.join(f))
                .find(|p| p.is_file());
        }

        let mut kind = project
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("scene")
            .to_ascii_lowercase();
        if !matches!(kind.as_str(), "scene" | "video" | "web" | "application") {
            kind = "scene".into();
        }

        let added = mtime_ms(&d);
        let updated = mtime_ms(&pj);
        let size = dir_size(&d);
        let title = project
            .get("title")
            .and_then(value_as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| name.clone());
        let tags: Vec<String> = project
            .get("tags")
            .and_then(Value::as_array)
            .map(|arr| arr.iter().filter_map(value_as_str).collect())
            .unwrap_or_default();
        let rating = rating_code(
            project
                .get("contentrating")
                .and_then(Value::as_str)
                .unwrap_or(""),
        );
        let preview_str = prev_path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        let still_str = prev_path
            .as_ref()
            .map(|p| still_for_preview(p))
            .unwrap_or_default();

        out.push(json!({
            "path": d.to_string_lossy(),
            "id": name,
            "title": title,
            "type": kind,
            "preview": preview_str,
            "still": still_str,
            "tags": tags,
            "rating": rating,
            "source": source,
            "updated": updated,
            "added": added,
            "size": size,
            "properties": parse_properties_ordered(&project, Some(text)),
        }));
    }
    out
}

pub fn assets_dir() -> String {
    if let Some(ov) = env::var_os("LIVE_WALLPAPER_ASSETS") {
        let p = PathBuf::from(&ov);
        if !ov.is_empty() && p.is_dir() {
            return p.to_string_lossy().into_owned();
        }
    }
    let lib_assets = library_dir().join("assets");
    if lib_assets.is_dir() {
        return lib_assets.to_string_lossy().into_owned();
    }
    for lib in libraries() {
        let a = lib.join("steamapps/common/wallpaper_engine/assets");
        if a.is_dir() {
            return a.to_string_lossy().into_owned();
        }
    }
    String::new()
}

fn is_ignored_line(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    lower.contains("the platform does not provide") && lower.contains("window position")
        || lower.contains("the platform does not support") && lower.contains("window position")
}

fn is_broken_line(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    lower.contains("segmentation fault")
        || lower.contains("segfault")
        || lower.contains("failed to initialize glfw")
        || (lower.contains("glfw") && lower.contains("error"))
        || (lower.contains("abort") && lower.contains("core dumped"))
        || lower.contains("cannot open display")
}

fn is_minor_line(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    [
        "missing texture",
        "missing shader",
        "missing material",
        "scenescript",
        "cannot find",
        "warning",
        "not supported",
        "failed to load",
    ]
    .iter()
    .any(|pat| lower.contains(pat))
}

fn read_child_stderr(child: &mut Child) -> String {
    let mut buf = String::new();
    if let Some(mut se) = child.stderr.take() {
        let _ = se.read_to_string(&mut buf);
    }
    buf
}

fn test_wallpapers(folders: &[String]) {
    let assets = assets_dir();
    let mut pending: Vec<String> = folders.to_vec();
    let mut running: Vec<(String, Child, Instant)> = Vec::new();

    while !pending.is_empty() || !running.is_empty() {
        while !pending.is_empty() && running.len() < 3 {
            let folder = pending.remove(0);
            let mut cmd = Command::new("linux-wallpaperengine");
            cmd.args(["--window", "0x0x1x1", "--silent", "--disable-mouse"]);
            if !assets.is_empty() {
                cmd.args(["--assets-dir", &assets]);
            }
            cmd.arg(&folder)
                .stdout(Stdio::null())
                .stderr(Stdio::piped());
            match cmd.spawn() {
                Ok(child) => running.push((folder, child, Instant::now())),
                Err(e) => {
                    println!(
                        "{}",
                        json!({"path": folder, "grade": "broken", "errors": [e.to_string()]})
                    );
                }
            }
        }
        std::thread::sleep(Duration::from_millis(200));
        let mut idx = 0;
        while idx < running.len() {
            let exited_status = running[idx].1.try_wait().ok().flatten();
            let timed_out = running[idx].2.elapsed() >= Duration::from_secs(5);
            if exited_status.is_none() && !timed_out {
                idx += 1;
                continue;
            }
            let (folder, mut child, _) = running.remove(idx);
            let exited = exited_status.is_some();
            if !exited {
                let _ = child.kill();
            }
            let status = if let Some(s) = exited_status {
                Some(s)
            } else {
                child.wait().ok()
            };
            let err = read_child_stderr(&mut child);
            let lines: Vec<String> = err
                .lines()
                .map(str::trim)
                .filter(|l| !l.is_empty() && !is_ignored_line(l))
                .map(ToString::to_string)
                .collect();
            let unexpected_exit = exited
                && status
                    // (no exit code at all: a crash)
                    .is_some_and(|s| !s.success());
            let (grade, errors): (&str, Vec<String>) = if unexpected_exit {
                let mut errs = vec!["Process exited unexpectedly".to_string()];
                errs.extend(lines.iter().filter(|l| is_broken_line(l)).take(3).cloned());
                ("broken", errs)
            } else if lines.iter().any(|l| is_broken_line(l)) {
                (
                    "broken",
                    lines.iter().filter(|l| is_broken_line(l)).take(5).cloned().collect(),
                )
            } else if lines.iter().any(|l| is_minor_line(l)) {
                let mut seen = HashSet::new();
                let mut uniq = Vec::new();
                for l in lines.iter().filter(|l| is_minor_line(l)) {
                    if seen.insert(l.clone()) {
                        uniq.push(l.clone());
                        if uniq.len() >= 5 {
                            break;
                        }
                    }
                }
                ("minor", uniq)
            } else {
                ("perfect", Vec::new())
            };
            println!(
                "{}",
                json!({"path": folder, "grade": grade, "errors": errors})
            );
        }
    }
}

fn http_agent() -> ureq::Agent {
    let cfg = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(20)))
        .build();
    ureq::Agent::new_with_config(cfg)
}

fn http_get_text(url: &str) -> Result<String, String> {
    let agent = http_agent();
    let mut resp = agent
        .get(url)
        .header("User-Agent", "Mozilla/5.0")
        .header("Accept-Language", "en")
        .call()
        .map_err(|e| e.to_string())?;
    resp.body_mut()
        .read_to_string()
        .map_err(|e| e.to_string())
}

fn http_post_form(url: &str, fields: &[(&str, &str)]) -> Result<String, String> {
    let agent = http_agent();
    let body = fields
        .iter()
        .map(|(k, v)| {
            format!(
                "{}={}",
                utf8_percent_encode(k, QUERY_ENCODE),
                utf8_percent_encode(v, QUERY_ENCODE)
            )
        })
        .collect::<Vec<_>>()
        .join("&");
    let mut resp = agent
        .post(url)
        .header("User-Agent", "Mozilla/5.0")
        .header("Accept-Language", "en")
        .header("Content-Type", "application/x-www-form-urlencoded")
        .send(body)
        .map_err(|e| e.to_string())?;
    resp.body_mut()
        .read_to_string()
        .map_err(|e| e.to_string())
}

fn cache_path(key: &str) -> PathBuf {
    cache_dir().join(format!("{}.json", sha1_hex(key.as_bytes())))
}

fn cache_read(key: &str) -> String {
    fs::read_to_string(cache_path(key)).unwrap_or_default()
}

fn cache_write(key: &str, text: &str) {
    let dir = cache_dir();
    if fs::create_dir_all(&dir).is_err() {
        return;
    }
    let path = cache_path(key);
    let tmp = path.with_extension("tmp");
    if fs::write(&tmp, text).is_ok() {
        let _ = fs::rename(&tmp, &path);
    }
}

fn deep_decode(v: Value) -> Value {
    match v {
        Value::String(s) => {
            if (s.starts_with('{') || s.starts_with('['))
                && let Ok(parsed) = serde_json::from_str::<Value>(&s)
            {
                return deep_decode(parsed);
            }
            Value::String(s)
        }
        Value::Array(arr) => Value::Array(arr.into_iter().map(deep_decode).collect()),
        Value::Object(map) => Value::Object(
            map.into_iter()
                .map(|(k, val)| (k, deep_decode(val)))
                .collect(),
        ),
        other => other,
    }
}

fn extract_ssr(html: &str) -> Value {
    let Some(id_pos) = html.find("id=\"valve-ssr-data\"") else {
        return Value::Object(Map::new());
    };
    let Some(open_end) = html[id_pos..].find('>') else {
        return Value::Object(Map::new());
    };
    let body_start = id_pos + open_end + 1;
    let lower = html[body_start..].to_ascii_lowercase();
    let Some(close_rel) = lower.find("</script>") else {
        return Value::Object(Map::new());
    };
    let raw = &html[body_start..body_start + close_rel];
    serde_json::from_str::<Value>(raw)
        .map(deep_decode)
        .unwrap_or_else(|_| Value::Object(Map::new()))
}

fn item_json(r: &Value, names: &HashMap<String, String>) -> Value {
    let tags: Vec<String> = r
        .get("tags")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .map(|t| {
                    t.get("tag")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string()
                })
                .collect()
        })
        .unwrap_or_default();
    let preview = r
        .get("preview_url")
        .and_then(Value::as_str)
        .unwrap_or("");
    let preview_sized = if !preview.is_empty() && !preview.contains('?') {
        format!("{preview}?imw=800&imh=800&ima=fit")
    } else {
        preview.to_string()
    };
    let creator = r
        .get("creator")
        .and_then(value_as_str)
        .unwrap_or_default();
    let author = names.get(&creator).cloned().unwrap_or_default();
    let file_size = r
        .get("file_size")
        .and_then(|v| {
            v.as_u64()
                .or_else(|| v.as_str().and_then(|s| s.parse::<u64>().ok()))
        })
        .unwrap_or(0);
    let desc = r
        .get("short_description")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| r.get("file_description").and_then(Value::as_str))
        .unwrap_or("");

    json!({
        "id": r.get("publishedfileid").and_then(value_as_str).unwrap_or_default(),
        "title": r.get("title").and_then(Value::as_str).unwrap_or(""),
        "preview": preview_sized,
        "previewFull": preview,
        "rating": r.get("star_rating").cloned().unwrap_or_else(|| json!(0)),
        "votes": r.get("total_votes").cloned().unwrap_or_else(|| json!(0)),
        "subscriptions": r.get("subscriptions").cloned().unwrap_or_else(|| json!(0)),
        "favorited": r.get("favorited").cloned().unwrap_or_else(|| json!(0)),
        "size": file_size,
        "updated": r.get("time_updated").cloned().unwrap_or_else(|| json!(0)),
        "created": r.get("time_created").cloned().unwrap_or_else(|| json!(0)),
        "author": author,
        "authorId": creator,
        "description": desc,
        "tags": tags,
    })
}

fn sort_key(s: &str) -> &'static str {
    match s {
        "toprated" => "toprated",
        "recent" => "mostrecent",
        "updated" => "lastupdated",
        "subscribed" => "totaluniquesubscribers",
        _ => "trend",
    }
}

#[derive(Clone)]
struct BrowseOpt {
    sort: String,
    days: String,
    page: String,
    search: String,
}

fn browse_url(opt: &BrowseOpt, tags: &[String], mature: bool) -> String {
    let mut sort = sort_key(&opt.sort);
    let mut params: Vec<(&str, &str)> = vec![("appid", "431960"), ("section", "readytouseitems")];
    if !opt.search.is_empty() {
        sort = "textsearch";
    }
    params.push(("browsesort", sort));
    params.push(("actualsort", sort));
    let p = if opt.page.is_empty() { "1" } else { &opt.page };
    params.push(("p", p));
    if sort == "trend" {
        let d = if opt.days.is_empty() { "7" } else { &opt.days };
        params.push(("days", d));
    }
    if !opt.search.is_empty() {
        params.push(("searchtext", &opt.search));
    }
    let query = params
        .iter()
        .map(|(k, v)| {
            format!(
                "{}={}",
                utf8_percent_encode(k, QUERY_ENCODE),
                utf8_percent_encode(v, QUERY_ENCODE)
            )
        })
        .collect::<Vec<_>>()
        .join("&");
    let mut url = format!("https://steamcommunity.com/workshop/browse/?{query}");
    let add_everyone = !mature && !tags.iter().any(|t| t == "Questionable" || t == "Mature");
    for t in tags {
        url.push_str("&requiredtags%5B%5D=");
        url.push_str(&utf8_percent_encode(t, QUERY_ENCODE).to_string());
    }
    if add_everyone {
        url.push_str("&requiredtags%5B%5D=Everyone");
    }
    url
}

fn fetch_page(url: &str, page: i64) -> Result<String, String> {
    let html = http_get_text(url)?;
    let data = extract_ssr(&html);
    let mut names: HashMap<String, String> = HashMap::new();
    let mut browse: Option<&Map<String, Value>> = None;
    let mut declared: Vec<Value> = Vec::new();

    if let Some(queries) = data
        .get("renderContext")
        .and_then(|r| r.get("queryData"))
        .and_then(|q| q.get("queries"))
        .and_then(Value::as_array)
    {
        for qd in queries {
            let key = qd.get("queryKey").and_then(Value::as_array);
            let k0 = key
                .and_then(|a| a.first())
                .and_then(Value::as_str)
                .unwrap_or("");
            let st = qd.get("state").and_then(|s| s.get("data"));
            if k0 == "workshop_browse"
                && let Some(obj) = st.and_then(Value::as_object)
            {
                browse = Some(obj);
            } else if k0 == "PlayerLinkDetails"
                && let Some(obj) = st.and_then(Value::as_object)
                && let Some(id_val) = key.and_then(|a| a.get(1)).and_then(value_as_str)
            {
                let persona = obj
                    .get("public_data")
                    .and_then(|p| p.get("persona_name"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                names.insert(id_val, persona.to_string());
            } else if k0 == "declared_tags_v6"
                && key
                    .and_then(|a| a.get(1))
                    .and_then(value_as_str)
                    .as_deref()
                    == Some("431960")
                && let Some(obj) = st.and_then(Value::as_object)
                && let Some(groups) = obj.get("mtx_tags").and_then(Value::as_array)
            {
                for g in groups {
                    let g_name = g.get("name").and_then(Value::as_str).unwrap_or("");
                    let multi = g.get("htmlelement").and_then(Value::as_str) == Some("checkbox");
                    let g_tags: Vec<String> = g
                        .get("tags")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter(|t| {
                                    !t.get("admin_only")
                                        .and_then(Value::as_bool)
                                        .unwrap_or(false)
                                })
                                .filter_map(|t| t.get("name").and_then(Value::as_str))
                                .map(ToString::to_string)
                                .collect()
                        })
                        .unwrap_or_default();
                    declared.push(json!({
                        "name": g_name,
                        "multi": multi,
                        "tags": g_tags,
                    }));
                }
            }
        }
    }

    let Some(b) = browse else {
        return Err("Steam changed its Workshop page (no results data found)".into());
    };
    let items: Vec<Value> = b
        .get("results")
        .and_then(Value::as_array)
        .map(|arr| arr.iter().map(|r| item_json(r, &names)).collect())
        .unwrap_or_default();
    Ok(json!({
        "items": items,
        "page": page,
        "pages": b.get("total_pages").cloned().unwrap_or_else(|| json!(1)),
        "total": b.get("total_count").cloned().unwrap_or_else(|| json!(0)),
        "tagGroups": declared,
    })
    .to_string())
}

fn workshop(args: &[String]) {
    let mut opt = BrowseOpt {
        sort: "trend".into(),
        days: "7".into(),
        page: "1".into(),
        search: String::new(),
    };
    let mut tags = Vec::new();
    let mut mature = false;
    let mut prefetch = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--tag" => {
                if let Some(v) = args.get(i + 1) {
                    tags.push(v.clone());
                    i += 1;
                }
            }
            "--mature" => mature = true,
            "--prefetch" => prefetch = true,
            "--sort" => {
                if let Some(v) = args.get(i + 1) {
                    opt.sort = v.clone();
                    i += 1;
                }
            }
            "--days" => {
                if let Some(v) = args.get(i + 1) {
                    opt.days = v.clone();
                    i += 1;
                }
            }
            "--page" => {
                if let Some(v) = args.get(i + 1) {
                    opt.page = v.clone();
                    i += 1;
                }
            }
            "--search" => {
                if let Some(v) = args.get(i + 1) {
                    opt.search = v.clone();
                    i += 1;
                }
            }
            _ => {}
        }
        i += 1;
    }

    let page = opt.page.parse::<i64>().unwrap_or(1);
    let url = browse_url(&opt, &tags, mature);
    if !prefetch {
        let cached = cache_read(&url);
        if cached.ends_with('}') {
            println!("{}, \"cached\": true}}", &cached[..cached.len() - 1]);
        }
        match fetch_page(&url, page) {
            Ok(fresh) => {
                cache_write(&url, &fresh);
                if fresh != cached {
                    println!("{fresh}");
                }
            }
            Err(e) => {
                if cached.is_empty() {
                    println!("{}", json!({"error": e, "items": []}));
                }
                return;
            }
        }
        // Flush stdout and fork a detached worker for ahead-of-time prefetch.
        let _ = std::io::Write::flush(&mut std::io::stdout());
        // SAFETY: standard POSIX fork/setsid/dup2 for detached background prefetch;
        // parent returns immediately while child redirects stdio to /dev/null and exits via _exit(0).
        let pid = unsafe { libc::fork() };
        if pid != 0 {
            return;
        }
        // SAFETY: post-fork child detaches session and redirects stdio descriptors to /dev/null.
        unsafe {
            libc::setsid();
            let devnull = libc::open(c"/dev/null".as_ptr(), libc::O_RDWR);
            if devnull >= 0 {
                for fd in 0..=2 {
                    libc::dup2(devnull, fd);
                }
                if devnull > 2 {
                    libc::close(devnull);
                }
            }
        }
    }

    let mut ahead = Vec::new();
    if prefetch {
        ahead.push(opt);
    } else {
        let mut next_pg = opt.clone();
        next_pg.page = (page + 1).to_string();
        ahead.push(next_pg);
        if page == 1 && opt.search.is_empty() {
            for srt in ["trend", "toprated", "recent", "updated", "subscribed"] {
                if srt != opt.sort {
                    let mut o = opt.clone();
                    o.sort = srt.into();
                    o.page = "1".into();
                    ahead.push(o);
                }
            }
        }
    }
    for o in &ahead {
        let u = browse_url(o, &tags, mature);
        if (prefetch || cache_read(&u).is_empty())
            && let Ok(fresh) = fetch_page(&u, o.page.parse::<i64>().unwrap_or(1))
        {
            cache_write(&u, &fresh);
        }
    }
    if !prefetch {
        // SAFETY: exiting the forked background child without running parent cleanup.
        // SAFETY: post-fork child detaches session and redirects stdio descriptors to /dev/null.
        unsafe { libc::_exit(0) };
    }
}

fn workshop_item(ids: &[String]) {
    let key = format!("item:{}", ids.join(","));
    let cached = cache_read(&key);
    if !cached.is_empty() {
        println!("{cached}");
    }
    let count_str = ids.len().to_string();
    let mut keys_owned = Vec::with_capacity(ids.len() + 1);
    for idx in 0..ids.len() {
        keys_owned.push(format!("publishedfileids[{idx}]"));
    }
    let mut form: Vec<(&str, &str)> = Vec::with_capacity(ids.len() + 1);
    form.push(("itemcount", &count_str));
    for (k, id) in keys_owned.iter().zip(ids.iter()) {
        form.push((k.as_str(), id.as_str()));
    }
    let resp_text = match http_post_form(
        "https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/",
        &form,
    ) {
        Ok(t) => t,
        Err(e) => {
            if cached.is_empty() {
                println!("{}", json!({"error": e, "items": []}));
            }
            return;
        }
    };
    let parsed: Value = serde_json::from_str(&resp_text).unwrap_or(Value::Null);
    let mut items = Vec::new();
    let empty_names = HashMap::new();
    if let Some(details) = parsed
        .get("response")
        .and_then(|r| r.get("publishedfiledetails"))
        .and_then(Value::as_array)
    {
        for d in details {
            if d.get("result").and_then(Value::as_i64) != Some(1) {
                continue;
            }
            let mut item = item_json(d, &empty_names);
            if let Some(obj) = item.as_object_mut() {
                obj.insert(
                    "description".into(),
                    json!(d.get("description").and_then(Value::as_str).unwrap_or("")),
                );
                obj.insert(
                    "views".into(),
                    d.get("views").cloned().unwrap_or_else(|| json!(0)),
                );
                for k in ["rating", "votes", "author", "preview"] {
                    obj.remove(k);
                }
            }
            items.push(item);
        }
    }
    // An answer without the details (Steam is busy) doesn't replace what is known
    if items.is_empty() && !cached.is_empty() {
        return;
    }
    let fresh = json!({"items": items}).to_string();
    cache_write(&key, &fresh);
    if fresh != cached {
        println!("{fresh}");
    }
}

fn workshop_updates() {
    let wdir = library_dir().join("workshop");
    let mut local_items: HashMap<String, (String, u64)> = HashMap::new();
    if wdir.is_dir()
        && let Ok(rd) = fs::read_dir(&wdir)
    {
        let mut entries: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
        entries.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
        for d in entries {
            let name = d
                .file_name()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_default();
            if !d.is_dir() || name.is_empty() || !name.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            let pj = d.join("project.json");
            if !pj.is_file() {
                continue;
            }
            let Ok(bytes) = fs::read(&pj) else {
                continue;
            };
            let Ok(project) = serde_json::from_str::<Value>(&String::from_utf8_lossy(&bytes)) else {
                continue;
            };
            let local_updated = fs::metadata(&pj)
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            let title = project
                .get("title")
                .and_then(value_as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| name.clone());
            local_items.insert(name, (title, local_updated));
        }
    }
    if local_items.is_empty() {
        println!("{}", json!({"updates": [], "checked": 0, "error": ""}));
        return;
    }

    let mut ids: Vec<String> = local_items.keys().cloned().collect();
    ids.sort();
    let mut updates = Vec::new();
    for chunk in ids.chunks(100) {
        let count_str = chunk.len().to_string();
        let keys_owned: Vec<String> = (0..chunk.len())
            .map(|i| format!("publishedfileids[{i}]"))
            .collect();
        let mut form: Vec<(&str, &str)> = Vec::with_capacity(chunk.len() + 1);
        form.push(("itemcount", &count_str));
        for (k, id) in keys_owned.iter().zip(chunk.iter()) {
            form.push((k.as_str(), id.as_str()));
        }
        let resp_text = match http_post_form(
            "https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/",
            &form,
        ) {
            Ok(t) => t,
            Err(e) => {
                println!(
                    "{}",
                    json!({"updates": [], "checked": local_items.len(), "error": e})
                );
                return;
            }
        };
        let parsed: Value = serde_json::from_str(&resp_text).unwrap_or(Value::Null);
        if let Some(details) = parsed
            .get("response")
            .and_then(|r| r.get("publishedfiledetails"))
            .and_then(Value::as_array)
        {
            for d in details {
                if d.get("result").and_then(Value::as_i64) != Some(1) {
                    continue;
                }
                let item_id = d
                    .get("publishedfileid")
                    .and_then(value_as_str)
                    .unwrap_or_default();
                let Some((local_title, local_updated)) = local_items.get(&item_id) else {
                    continue;
                };
                let remote_updated = d
                    .get("time_updated")
                    .and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
                    .unwrap_or(0);
                if remote_updated > local_updated + 60 {
                    let title = d
                        .get("title")
                        .and_then(value_as_str)
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| local_title.clone());
                    updates.push(json!({
                        "id": item_id,
                        "title": title,
                        "remoteUpdated": remote_updated,
                        "localUpdated": local_updated,
                    }));
                }
            }
        }
    }
    println!(
        "{}",
        json!({"updates": updates, "checked": local_items.len(), "error": ""})
    );
}

fn we_config() -> Option<PathBuf> {
    if let Some(ov) = env::var_os("LIVE_WALLPAPER_WE_CONFIG")
        && !ov.is_empty()
    {
        return Some(PathBuf::from(ov));
    }
    for lib in libraries() {
        let d = lib.join("steamapps/common/wallpaper_engine");
        if d.is_dir() {
            return Some(d.join("config.json"));
        }
    }
    None
}

fn write_playlists(settings_file: &str) {
    let Ok(settings_text) = fs::read_to_string(settings_file) else {
        return;
    };
    let Ok(c) = serde_json::from_str::<Value>(&settings_text) else {
        return;
    };
    let Some(cfg) = we_config() else {
        return;
    };
    let existing = fs::read_to_string(&cfg).ok();
    let mut data: Value = existing
        .as_deref()
        .and_then(|t| serde_json::from_str(t).ok())
        .unwrap_or_else(|| json!({}));
    let Some(root) = data.as_object_mut() else {
        return;
    };
    let steamuser = root
        .entry("steamuser")
        .or_insert_with(|| json!({}))
        .as_object_mut();
    let Some(su) = steamuser else {
        return;
    };
    let mut playlists_out = Vec::new();
    if let Some(arr) = c.get("playlists").and_then(Value::as_array) {
        for p in arr {
            let name = p.get("name").and_then(Value::as_str).unwrap_or("");
            if name.is_empty() {
                continue;
            }
            let delay = p
                .get("delay")
                .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
                .unwrap_or(60)
                .max(1);
            let order = p
                .get("order")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or("sequential");
            let items = p
                .get("items")
                .cloned()
                .unwrap_or_else(|| Value::Array(Vec::new()));
            playlists_out.push(json!({
                "name": name,
                "items": items,
                "settings": {
                    "delay": delay,
                    "mode": "timer",
                    "order": order,
                    "updateonpause": false,
                    "videosequence": false,
                }
            }));
        }
    }
    let wc = su
        .entry("wallpaperconfig")
        .or_insert_with(|| json!({}));
    if let Some(wco) = wc.as_object_mut() {
        wco.entry("selectedwallpapers")
            .or_insert_with(|| json!({}));
    }
    let general = su.entry("general").or_insert_with(|| json!({}));
    if let Some(go) = general.as_object_mut() {
        go.insert("playlists".into(), Value::Array(playlists_out));
    }

    if let Some(orig) = existing {
        let backup = cfg.with_extension("json.backup");
        let _ = fs::write(backup, orig);
    }
    if let Ok(formatted) = serde_json::to_string_pretty(&data) {
        let _ = fs::write(cfg, formatted);
    }
}

fn expand_tilde(path: &str) -> PathBuf {
    if path == "~" {
        return home_dir();
    }
    if let Some(rest) = path.strip_prefix("~/") {
        return home_dir().join(rest);
    }
    PathBuf::from(path)
}

pub fn run(args: &[String]) -> i32 {
    let cmd = args.first().map(String::as_str).unwrap_or("");
    match cmd {
        "assets" => {
            println!("{}", assets_dir());
            return 0;
        }
        "test" => {
            test_wallpapers(&args[1..]);
            return 0;
        }
        "workshop" => {
            workshop(&args[1..]);
            return 0;
        }
        "workshop-item" => {
            workshop_item(&args[1..]);
            return 0;
        }
        "workshop-updates" => {
            workshop_updates();
            return 0;
        }
        "playlists" => {
            if let Some(file) = args.get(1) {
                write_playlists(file);
            }
            return 0;
        }
        _ => {}
    }

    let mut extra = Vec::new();
    let mut i = 0;
    while i + 1 < args.len() {
        if args[i] == "--extra" {
            extra.push(args[i + 1].clone());
            i += 2;
        } else {
            i += 1;
        }
    }

    let mut seen = HashSet::new();
    let mut items = Vec::new();
    for d in &extra {
        let p = expand_tilde(d);
        if p.join("project.json").is_file() {
            if let Some(parent) = p.parent() {
                let mut tmp_seen = HashSet::new();
                let p_str = p.to_string_lossy();
                for item in scan_dir(parent, "folder", &mut tmp_seen) {
                    let ipath = item.get("path").and_then(Value::as_str).unwrap_or("");
                    let iid = item.get("id").and_then(Value::as_str).unwrap_or("");
                    if ipath == p_str && !seen.contains(iid) {
                        seen.insert(iid.to_string());
                        items.push(item);
                    }
                }
            }
        } else {
            items.extend(scan_dir(&p, "folder", &mut seen));
        }
    }

    let lib_root = library_dir();
    items.extend(scan_dir(&lib_root.join("workshop"), "workshop", &mut seen));
    items.extend(scan_dir(
        &lib_root.join("projects/defaultprojects"),
        "built-in",
        &mut seen,
    ));
    items.extend(scan_dir(
        &lib_root.join("assets/presets"),
        "preset",
        &mut seen,
    ));

    for lib in libraries() {
        let apps = lib.join("steamapps");
        items.extend(scan_dir(
            &apps.join("workshop/content/431960"),
            "workshop",
            &mut seen,
        ));
        let we = apps.join("common/wallpaper_engine");
        items.extend(scan_dir(&we.join("projects/myprojects"), "mine", &mut seen));
        items.extend(scan_dir(
            &we.join("projects/defaultprojects"),
            "built-in",
            &mut seen,
        ));
        items.extend(scan_dir(&we.join("assets/presets"), "preset", &mut seen));
    }

    if let Ok(json_out) = serde_json::to_string(&items) {
        println!("{json_out}");
    } else {
        println!("[]");
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tags_in_other_scripts() {
        assert_eq!(html_text("a<中文>b<é>c<BR >d"), "abc d");
    }

    #[test]
    fn html_and_properties_match_python() {
        assert_eq!(html_text("<b>Hello</b><br/>World&nbsp;1&amp;2"), "Hello World 1&2");
        assert!(image_only("<img src=\"x.png\">"));
        let proj = json!({
            "general": {
                "localization": {
                    "en-us": { "ui_key": "Translated" }
                },
                "properties": {
                    "z_prop": { "type": "bool", "text": "ui_key", "value": true, "order": 10 },
                    "a_prop": { "type": "slider", "text": "Speed", "value": 1.5, "min": 0, "max": 5, "step": 0.1, "order": 2 },
                    "img_div": { "type": "text", "text": "<img src=\"bar.png\">", "order": 5 }
                }
            }
        });
        let props = parse_properties(&proj);
        assert_eq!(props.len(), 3);
        assert_eq!(props[0]["name"], "a_prop");
        assert_eq!(props[1]["type"], "divider");
        assert_eq!(props[2]["label"], "Translated");
    }
}
