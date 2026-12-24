//! Storage overview, locales, rollback status, security status, portals, and PipeWire video streams.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use zbus::{Connection, Proxy};
use zbus::zvariant::OwnedValue;

use crate::boot::read_efivar_byte;
use crate::{home_dir, out_json, sh, sh_timeout};

const PORTAL_DEST: &str = "org.freedesktop.impl.portal.PermissionStore";
const PORTAL_PATH: &str = "/org/freedesktop/impl/portal/PermissionStore";
const PORTAL_IFACE: &str = "org.freedesktop.impl.portal.PermissionStore";
const PORTAL_TABLES: [&str; 12] = [
    "devices",
    "camera",
    "microphone",
    "screenshot",
    "screencast",
    "remote-desktop",
    "background",
    "location",
    "notifications",
    "inhibit",
    "usb",
    "webcam",
];

/// None: it took too long to measure.
fn du_bytes(path: &Path) -> Option<u64> {
    if !path.exists() {
        return Some(0);
    }
    let p_str = path.display().to_string();
    let Ok((code, stdout)) = sh_timeout("du", &["-sxb", &p_str], 15) else {
        return None;
    };
    if code != 0 && code != 1 {
        return Some(0);
    }
    let bytes = stdout
        .split_whitespace()
        .next()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    Some(bytes)
}

fn extract_vdf_quoted_value(text: &str, key: &str) -> Vec<String> {
    let needle = format!("\"{key}\"");
    let mut vals = Vec::new();
    let mut pos = 0;
    while let Some(idx) = text[pos..].find(&needle) {
        let mut cur = &text[pos + idx + needle.len()..];
        cur = cur.trim_start();
        if let Some(after_q) = cur.strip_prefix('"')
            && let Some(end_q) = after_q.find('"')
        {
            vals.push(after_q[..end_q].to_string());
        }
        pos += idx + needle.len();
    }
    vals
}

fn steam_libraries() -> Vec<PathBuf> {
    let home = home_dir();
    let dot_steam = home.join(".steam/root");
    let root = if dot_steam.exists() {
        fs::canonicalize(&dot_steam).unwrap_or(dot_steam)
    } else {
        home.join(".local/share/Steam")
    };
    let mut libs = vec![root.clone()];
    let mut canon_seen: Vec<PathBuf> = vec![fs::canonicalize(&root).unwrap_or(root.clone())];
    let vdf = root.join("steamapps/libraryfolders.vdf");
    if vdf.is_file()
        && let Ok(bytes) = fs::read(&vdf)
    {
        let text = String::from_utf8_lossy(&bytes);
        for raw in extract_vdf_quoted_value(&text, "path") {
            let p = PathBuf::from(raw.replace("\\\\", "\\"));
            let canon = fs::canonicalize(&p).unwrap_or_else(|_| p.clone());
            if !canon_seen.contains(&canon) {
                canon_seen.push(canon);
                libs.push(p);
            }
        }
    }
    libs.into_iter()
        .filter(|l| l.join("steamapps").is_dir())
        .collect()
}

pub fn cmd_storage_overview() -> i32 {
    let mut apps: u64 = 0;
    if let Ok(rd) = fs::read_dir("/var/lib/pacman/local") {
        for ent in rd.flatten() {
            let desc = ent.path().join("desc");
            if let Ok(bytes) = fs::read(&desc) {
                let text = String::from_utf8_lossy(&bytes);
                if let Some(idx) = text.find("%SIZE%\n") {
                    let rest = &text[idx + 7..];
                    let line = rest.split('\n').next().unwrap_or("").trim();
                    if let Ok(n) = line.parse::<u64>() {
                        apps = apps.saturating_add(n);
                    }
                }
            }
        }
    }
    let home = home_dir();
    // Kinds with a folder that couldn't be measured in time: their sum is too small
    let mut unknown: Vec<&str> = Vec::new();
    let mut size = |kind: &'static str, path: &Path| {
        du_bytes(path).unwrap_or_else(|| {
            unknown.push(kind);
            0
        })
    };
    apps = apps
        .saturating_add(size("apps", Path::new("/var/lib/flatpak")))
        .saturating_add(size("apps", &home.join(".local/share/flatpak")));

    let mut games: u64 = 0;
    for lib in steam_libraries() {
        let sa = lib.join("steamapps");
        if let Ok(rd) = fs::read_dir(sa) {
            for ent in rd.flatten() {
                let fname = ent.file_name();
                let Some(s) = fname.to_str() else { continue };
                if s.starts_with("appmanifest_")
                    && s.ends_with(".acf")
                    && let Ok(bytes) = fs::read(ent.path())
                {
                    let text = String::from_utf8_lossy(&bytes);
                    for val in extract_vdf_quoted_value(&text, "SizeOnDisk") {
                        if let Ok(n) = val.parse::<u64>() {
                            games = games.saturating_add(n);
                        }
                    }
                }
            }
        }
    }
    games = games.saturating_add(size("games", &home.join("Games")));

    let caches =
        size("caches", Path::new("/var/cache/pacman/pkg")).saturating_add(size("caches", &home.join(".cache")));
    let logs = size("logs", Path::new("/var/log/journal"))
        .saturating_add(size("logs", Path::new("/var/lib/systemd/coredump")));

    let mut snap_count: u64 = 0;
    let mut snap_bytes: u64 = 0;
    for (cfg, fallback_dir) in [("root", "/.snapshots"), ("home", "/home/.snapshots")] {
        let mut got = false;
        if let Ok((_code, raw)) = sh_timeout("snapper", &["--jsonout", "-c", cfg, "list"], 4)
            && !raw.trim().is_empty()
            && let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&raw)
            && let Some(rows) = parsed.get(cfg).and_then(|v| v.as_array())
        {
            let filtered: Vec<&serde_json::Value> = rows
                .iter()
                .filter(|s| {
                    !matches!(
                        s.get("number"),
                        None | Some(serde_json::Value::Null)
                    ) && s.get("number").and_then(|v| v.as_i64()) != Some(0)
                        && s.get("number").and_then(|v| v.as_str()) != Some("0")
                })
                .collect();
            snap_count += filtered.len() as u64;
            for s in filtered {
                snap_bytes = snap_bytes.saturating_add(
                    s.get("used-space").and_then(|v| v.as_u64()).unwrap_or(0),
                );
            }
            got = true;
        }
        if !got && let Ok(rd) = fs::read_dir(fallback_dir) {
            for ent in rd.flatten() {
                if let Some(n) = ent.file_name().to_str()
                    && !n.is_empty()
                    && n != "0"
                    && n.bytes().all(|b| b.is_ascii_digit())
                {
                    snap_count += 1;
                }
            }
        }
    }

    out_json(&serde_json::json!({
        "apps": apps,
        "games": games,
        "caches": caches,
        "logs": logs,
        "snapshots": snap_bytes,
        "snapshotCount": snap_count,
        "unknown": unknown,
    }));
    0
}

pub fn normalize_utf8_locale(raw: &str) -> Option<String> {
    let mut loc = raw.trim().to_string();
    let lower = loc.to_ascii_lowercase();
    if lower.ends_with(".utf8") {
        loc.truncate(loc.len() - 5);
        loc.push_str(".UTF-8");
    } else if lower.ends_with(".utf-8") {
        loc.truncate(loc.len() - 6);
        loc.push_str(".UTF-8");
    }
    let prefix = loc.strip_suffix(".UTF-8")?;
    let (lang, country) = prefix.split_once('_')?;
    let lang_ok = (2..=3).contains(&lang.len()) && lang.bytes().all(|b| b.is_ascii_lowercase());
    let country_ok = country.len() == 2 && country.bytes().all(|b| b.is_ascii_uppercase());
    (lang_ok && country_ok).then_some(loc)
}

pub fn cmd_locales() -> i32 {
    let mut conf: HashMap<String, String> = HashMap::new();
    if let Ok(bytes) = fs::read("/etc/locale.conf") {
        let text = String::from_utf8_lossy(&bytes);
        for raw_line in text.lines() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            if let Some((k, v)) = line.split_once('=') {
                conf.insert(
                    k.trim().to_string(),
                    v.trim().trim_matches('"').trim_matches('\'').to_string(),
                );
            }
        }
    }
    if conf.get("LANG").is_none_or(String::is_empty) {
        for line in sh("localectl", &["status"]).lines() {
            for key in ["LANG=", "LC_TIME=", "LC_NUMERIC="] {
                if let Some(idx) = line.find(key) {
                    let prev_ok = idx == 0
                        || !line.as_bytes()[idx - 1].is_ascii_alphanumeric()
                            && line.as_bytes()[idx - 1] != b'_';
                    if prev_ok {
                        let k = &key[..key.len() - 1];
                        let val = line[idx + key.len()..]
                            .split_whitespace()
                            .next()
                            .unwrap_or("");
                        if !val.is_empty() {
                            conf.entry(k.to_string()).or_insert_with(|| val.to_string());
                        }
                    }
                }
            }
        }
    }

    let env_lang = std::env::var("LANG").ok().filter(|s| !s.is_empty());
    let lang = conf
        .get("LANG")
        .filter(|s| !s.is_empty())
        .cloned()
        .or(env_lang)
        .unwrap_or_else(|| "en_US.UTF-8".to_string());
    let regional = conf
        .get("LC_TIME")
        .filter(|s| !s.is_empty())
        .or_else(|| conf.get("LC_NUMERIC").filter(|s| !s.is_empty()))
        .cloned()
        .unwrap_or_else(|| lang.clone());

    let mut enabled_set = BTreeSet::new();
    for line in sh("locale", &["-a"]).lines() {
        if let Some(loc) = normalize_utf8_locale(line) {
            enabled_set.insert(loc);
        }
    }
    let mut available_set = enabled_set.clone();
    if let Ok(bytes) = fs::read("/etc/locale.gen") {
        let text = String::from_utf8_lossy(&bytes);
        for raw_line in text.lines() {
            let commented = raw_line.starts_with('#');
            let rest = raw_line.strip_prefix('#').unwrap_or(raw_line).trim_start();
            if let Some(tok) = rest.split_whitespace().next()
                && let Some(loc) = normalize_utf8_locale(tok)
            {
                available_set.insert(loc.clone());
                if !commented {
                    enabled_set.insert(loc);
                }
            }
        }
    }

    out_json(&serde_json::json!({
        "lang": lang,
        "regional": regional,
        "enabled": enabled_set.into_iter().collect::<Vec<_>>(),
        "available": available_set.into_iter().collect::<Vec<_>>(),
    }));
    0
}

pub fn rollback_blocker_from(cmdline: &str, fstab: &str) -> String {
    for tok in cmdline.split_whitespace() {
        if let Some(rf) = tok.strip_prefix("rootflags=")
            && rf
                .split(',')
                .any(|part| part.starts_with("subvol=") || part.starts_with("subvolid="))
        {
            return format!("the boot entry names the system's subvolume ({rf})");
        }
    }
    for line in fstab.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let f: Vec<&str> = trimmed.split_whitespace().collect();
        if f.len() >= 4
            && f[1] == "/"
            && f[3]
                .split(',')
                .any(|part| part.starts_with("subvol=") || part.starts_with("subvolid="))
        {
            let first_opt = f[3].split(',').next().unwrap_or("");
            return format!("/etc/fstab names the system's subvolume ({first_opt})");
        }
    }
    String::new()
}

fn rollback_blocker() -> String {
    let cmdline = fs::read_to_string("/proc/cmdline").unwrap_or_default();
    let fstab = fs::read_to_string("/etc/fstab").unwrap_or_default();
    rollback_blocker_from(&cmdline, &fstab)
}

fn booted_from_snapshot() -> (String, bool) {
    let fsroot = sh("findmnt", &["-n", "-o", "FSROOT", "/"]).trim().to_string();
    let booted = fsroot.contains("/.snapshots/") || fsroot.contains("/.refind-btrfs/");
    (fsroot, booted)
}

pub fn cmd_rollback_status() -> i32 {
    let (fsroot, booted) = booted_from_snapshot();
    out_json(&serde_json::json!({
        "fsroot": fsroot,
        "bootedSnapshot": booted,
        "rollbackBlocker": rollback_blocker(),
    }));
    0
}

pub fn walk_lsblk_encrypted(node: &serde_json::Value, out: &mut Vec<String>) {
    let tp = node.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let fs_tp = node.get("fstype").and_then(|v| v.as_str()).unwrap_or("");
    if tp == "crypt" || fs_tp == "crypto_LUKS" {
        let mps: Vec<String> = node
            .get("mountpoints")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter_map(|m| m.as_str().filter(|s| !s.is_empty()).map(str::to_string))
            .collect();
        if mps.is_empty() {
            let name = node.get("name").and_then(|v| v.as_str()).unwrap_or("");
            out.push(format!("/dev/{name}"));
        } else {
            out.extend(mps);
        }
    }
    if let Some(children) = node.get("children").and_then(|v| v.as_array()) {
        for ch in children {
            walk_lsblk_encrypted(ch, out);
        }
    }
}

fn block_on_portal<F: std::future::Future<Output = i32>>(fut: F) -> i32 {
    match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt.block_on(fut),
        Err(e) => {
            eprintln!("{e}");
            1
        }
    }
}

async fn portal_proxy(conn: &Connection) -> Result<Proxy<'_>, zbus::Error> {
    Proxy::new(conn, PORTAL_DEST, PORTAL_PATH, PORTAL_IFACE).await
}

async fn portal_list_permissions_async()
-> (Vec<serde_json::Map<String, serde_json::Value>>, bool) {
    let mut rows = Vec::new();
    let mut available = false;
    let Ok(conn) = Connection::session().await else {
        return (rows, available);
    };
    let Ok(proxy) = portal_proxy(&conn).await else {
        return (rows, available);
    };

    for table in PORTAL_TABLES {
        let Ok(Ok(obj_ids)) = tokio::time::timeout(
            Duration::from_millis(1500),
            proxy.call::<_, _, Vec<String>>("List", &(table,)),
        )
        .await
        else {
            break;
        };
        available = true;
        for obj_id in obj_ids {
            let Ok(Ok((perms_map, _data))) = tokio::time::timeout(
                Duration::from_millis(1500),
                proxy.call::<_, _, (BTreeMap<String, Vec<String>>, OwnedValue)>(
                    "Lookup",
                    &(table, obj_id.as_str()),
                ),
            )
            .await
            else {
                continue;
            };
            for (app_id, vals) in perms_map {
                let mut m = serde_json::Map::new();
                m.insert("table".into(), serde_json::json!(table));
                m.insert("id".into(), serde_json::json!(obj_id));
                m.insert("app".into(), serde_json::json!(app_id));
                m.insert("permissions".into(), serde_json::json!(vals.join(", ")));
                m.insert("values".into(), serde_json::json!(vals));
                m.insert("source".into(), serde_json::json!("portal"));
                rows.push(m);
            }
        }
    }
    (rows, available)
}

fn portal_list_permissions() -> (Vec<serde_json::Map<String, serde_json::Value>>, bool) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map(|rt| rt.block_on(portal_list_permissions_async()))
        .unwrap_or_default()
}

pub fn cmd_security_status() -> i32 {
    let fw = if Path::new("/usr/bin/ufw").exists() {
        let active = sh("systemctl", &["is-active", "ufw"]).trim() == "active";
        let conf_on = fs::read("/etc/ufw/ufw.conf")
            .ok()
            .is_some_and(|b| {
                String::from_utf8_lossy(&b)
                    .lines()
                    .any(|l| l.trim() == "ENABLED=yes")
            });
        if active && conf_on { "active" } else { "inactive" }
    } else {
        "none"
    };

    let sb_val = read_efivar_byte("SecureBoot");
    let sb_state = if !Path::new("/sys/firmware/efi").is_dir() {
        "bios"
    } else if sb_val == Some(1) {
        "enabled"
    } else if sb_val == Some(0) {
        "disabled"
    } else {
        "unknown"
    };

    let sbctl_installed = Path::new("/usr/bin/sbctl").exists();
    let mut sbctl_enrolled = false;
    let mut setup_mode = read_efivar_byte("SetupMode") == Some(1);
    if sbctl_installed {
        let raw = sh("sbctl", &["status", "--json"]);
        if let Ok(st) = serde_json::from_str::<serde_json::Value>(if raw.trim().is_empty() { "{}" } else { &raw }) {
            sbctl_enrolled = st.get("installed").and_then(|v| v.as_bool()).unwrap_or(false);
            if let Some(sm) = st.get("setup_mode").and_then(|v| v.as_bool()) {
                setup_mode = sm;
            }
        }
    }

    let mut tpm_ver = "";
    if let Ok(rd) = fs::read_dir("/sys/class/tpm") {
        let mut paths: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
        paths.sort();
        for p in paths {
            if let Ok(raw) = fs::read_to_string(p.join("tpm_version_major")) {
                match raw.trim() {
                    "2" => {
                        tpm_ver = "2.0";
                        break;
                    }
                    "1" => tpm_ver = "1.2",
                    _ => {}
                }
            }
        }
    }

    let mut encrypted_mounts = Vec::new();
    let lsblk_raw = sh("lsblk", &["-J", "-o", "NAME,TYPE,FSTYPE,MOUNTPOINTS"]);
    if let Ok(devs) = serde_json::from_str::<serde_json::Value>(if lsblk_raw.trim().is_empty() { "{}" } else { &lsblk_raw })
        && let Some(bdevs) = devs.get("blockdevices").and_then(|v| v.as_array())
    {
        for b in bdevs {
            walk_lsblk_encrypted(b, &mut encrypted_mounts);
        }
    }
    let encrypted_targets: Vec<String> = encrypted_mounts
        .into_iter()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();

    let (fsroot, booted_snapshot) = booted_from_snapshot();
    let (portal_perms, portal_available) = portal_list_permissions();
    let mut perms_by_key: HashMap<(String, String, String), serde_json::Map<String, serde_json::Value>> =
        HashMap::new();
    for row in portal_perms {
        let key = (
            row["table"].as_str().unwrap_or("").to_string(),
            row["id"].as_str().unwrap_or("").to_string(),
            row["app"].as_str().unwrap_or("").to_string(),
        );
        perms_by_key.insert(key, row);
    }

    let flatpak_installed = Path::new("/usr/bin/flatpak").exists();
    if flatpak_installed {
        let raw_p = sh("flatpak", &["permissions", "-j"]);
        if let Ok(serde_json::Value::Array(arr)) = serde_json::from_str::<serde_json::Value>(raw_p.trim()) {
            for row in arr {
                let Some(obj) = row.as_object() else { continue };
                let vals: Vec<String> = match obj.get("permissions") {
                    Some(serde_json::Value::Array(a)) => a
                        .iter()
                        .map(|x| match x.as_str() {
                            Some(s) => s.to_string(),
                            None => x.to_string(),
                        })
                        .collect(),
                    Some(serde_json::Value::String(s)) if !s.is_empty() => vec![s.clone()],
                    Some(v) if !v.is_null() && v != &serde_json::json!(false) => {
                        vec![v.to_string()]
                    }
                    _ => Vec::new(),
                };
                let p_text = vals.join(", ");
                let tbl = obj.get("table").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let oid = obj
                    .get("object")
                    .or_else(|| obj.get("id"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let app = obj
                    .get("app")
                    .or_else(|| obj.get("app-id"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let key = (tbl.clone(), oid.clone(), app.clone());
                if let Some(existing) = perms_by_key.get_mut(&key) {
                    existing.insert("flatpak".into(), serde_json::json!(true));
                } else {
                    let mut m = serde_json::Map::new();
                    m.insert("table".into(), serde_json::json!(tbl));
                    m.insert("id".into(), serde_json::json!(oid));
                    m.insert("app".into(), serde_json::json!(app));
                    m.insert("permissions".into(), serde_json::json!(p_text));
                    m.insert("values".into(), serde_json::json!(vals));
                    m.insert("source".into(), serde_json::json!("flatpak"));
                    perms_by_key.insert(key, m);
                }
            }
        }
    }

    let mut perms: Vec<serde_json::Map<String, serde_json::Value>> =
        perms_by_key.into_values().collect();
    perms.sort_by(|a, b| {
        let aa = a.get("app").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or("~");
        let ab = b.get("app").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or("~");
        let ta = a.get("table").and_then(|v| v.as_str()).unwrap_or("");
        let tb = b.get("table").and_then(|v| v.as_str()).unwrap_or("");
        let ia = a.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let ib = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        aa.cmp(ab).then_with(|| ta.cmp(tb)).then_with(|| ia.cmp(ib))
    });
    let perms_vals: Vec<serde_json::Value> = perms.into_iter().map(serde_json::Value::Object).collect();

    out_json(&serde_json::json!({
        "firewall": fw,
        "secureBoot": sb_state,
        "sbctlInstalled": sbctl_installed,
        "sbctlEnrolled": sbctl_enrolled,
        "setupMode": setup_mode,
        "tpmVersion": tpm_ver,
        "encrypted": !encrypted_targets.is_empty(),
        "encryptedTargets": encrypted_targets,
        "fsroot": fsroot,
        "bootedSnapshot": booted_snapshot,
        "rollbackBlocker": rollback_blocker(),
        "flatpakInstalled": flatpak_installed,
        "portalAvailable": portal_available,
        "permissions": perms_vals,
    }));
    0
}

fn map_portal_err(err: zbus::Error) -> i32 {
    eprintln!("{err}");
    if let zbus::Error::MethodError(name, _, _) = err
        && (name.contains("NotAuthorized") || name.contains("PermissionDenied"))
    {
        return 126;
    }
    1
}

pub fn cmd_portal_permission_set(args: &[String]) -> i32 {
    if args.len() != 4 {
        eprintln!("usage: see caelestia-system --help (portal-permission-set)");
        return 2;
    }
    let (table, obj_id, app, value) = (&args[0], &args[1], &args[2], &args[3]);
    if table.is_empty() || obj_id.is_empty() || value.is_empty() {
        eprintln!("table, id, and value must be non-empty");
        return 2;
    }
    block_on_portal(async move {
        let conn = match Connection::session().await {
            Ok(c) => c,
            Err(e) => return map_portal_err(e),
        };
        let proxy = match portal_proxy(&conn).await {
            Ok(p) => p,
            Err(e) => return map_portal_err(e),
        };
        match tokio::time::timeout(
            Duration::from_millis(2000),
            proxy.call::<_, _, ()>(
                "SetPermission",
                &(
                    table.as_str(),
                    true,
                    obj_id.as_str(),
                    app.as_str(),
                    vec![value.as_str()],
                ),
            ),
        )
        .await
        {
            Ok(Ok(())) => {}
            Ok(Err(e)) => return map_portal_err(e),
            Err(_) => {
                eprintln!("D-Bus timeout");
                return 1;
            }
        }
        out_json(&serde_json::json!({"ok": true}));
        0
    })
}

pub fn cmd_portal_permission_delete(args: &[String]) -> i32 {
    if args.len() < 2 {
        eprintln!("usage: see caelestia-system --help (portal-permission-delete)");
        return 2;
    }
    let (table, obj_id) = (&args[0], &args[1]);
    if table.is_empty() || obj_id.is_empty() {
        eprintln!("table and id must be non-empty");
        return 2;
    }
    let app_opt = args.get(2).cloned();
    block_on_portal(async move {
        let conn = match Connection::session().await {
            Ok(c) => c,
            Err(e) => return map_portal_err(e),
        };
        let proxy = match portal_proxy(&conn).await {
            Ok(p) => p,
            Err(e) => return map_portal_err(e),
        };
        let call = async {
            if let Some(ref app) = app_opt {
                proxy
                    .call::<_, _, ()>("DeletePermission", &(table.as_str(), obj_id.as_str(), app.as_str()))
                    .await
            } else {
                proxy
                    .call::<_, _, ()>("Delete", &(table.as_str(), obj_id.as_str()))
                    .await
            }
        };
        match tokio::time::timeout(Duration::from_millis(2000), call).await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => return map_portal_err(e),
            Err(_) => {
                eprintln!("D-Bus timeout");
                return 1;
            }
        }
        out_json(&serde_json::json!({"ok": true}));
        0
    })
}

pub fn cmd_portal_permission_reset() -> i32 {
    let rc = block_on_portal(async move {
        let conn = match Connection::session().await {
            Ok(c) => c,
            Err(e) => return map_portal_err(e),
        };
        let proxy = match portal_proxy(&conn).await {
            Ok(p) => p,
            Err(e) => return map_portal_err(e),
        };
        let (rows, _) = portal_list_permissions_async().await;
        for row in rows {
            let t = row["table"].as_str().unwrap_or("");
            let id = row["id"].as_str().unwrap_or("");
            let app = row["app"].as_str().unwrap_or("");
            let _ = tokio::time::timeout(
                Duration::from_millis(2000),
                proxy.call::<_, _, ()>("DeletePermission", &(t, id, app)),
            )
            .await;
        }
        0
    });
    if rc != 0 {
        return rc;
    }
    // Run blocking `flatpak` CLI outside the async executor.
    if Path::new("/usr/bin/flatpak").exists() {
        let _ = std::process::Command::new("flatpak")
            .args(["permission-reset", "--all"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
    }
    out_json(&serde_json::json!({"ok": true}));
    0
}

pub fn parse_video_streams(raw: &str) -> Vec<serde_json::Value> {
    let Ok(nodes) = serde_json::from_str::<Vec<serde_json::Value>>(if raw.trim().is_empty() { "[]" } else { raw }) else {
        return Vec::new();
    };
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for n in nodes {
        if n.get("type").and_then(|v| v.as_str()) != Some("PipeWire:Interface:Node") {
            continue;
        }
        let Some(info) = n.get("info").and_then(|v| v.as_object()) else {
            continue;
        };
        if info.get("state").and_then(|v| v.as_str()) != Some("running") {
            continue;
        }
        let Some(p) = info.get("props").and_then(|v| v.as_object()) else {
            continue;
        };
        let mc = p.get("media.class").and_then(|v| v.as_str()).unwrap_or("");
        let role = p.get("media.role").and_then(|v| v.as_str()).unwrap_or("");
        let is_video = (mc.contains("Video") && (mc.contains("Stream") || mc.contains("Source")))
            || matches!(role, "Camera" | "Screen");
        if !is_video {
            continue;
        }
        let Some(nid) = n.get("id").and_then(|v| v.as_i64()) else {
            continue;
        };
        if !seen.insert(nid) {
            continue;
        }
        let app = p
            .get("application.name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .or_else(|| p.get("application.process.binary").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
            .or_else(|| p.get("node.description").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
            .or_else(|| p.get("node.name").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
            .unwrap_or("Video");
        let name = p
            .get("node.description")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .or_else(|| p.get("node.name").and_then(|v| v.as_str()))
            .unwrap_or("");
        let combined = format!("{mc} {name} {role}").to_ascii_lowercase();
        let kind = if ["screen", "screencast", "desktop", "monitor", "window", "xdg-desktop-portal"]
            .iter()
            .any(|k| combined.contains(k))
        {
            "screen"
        } else {
            "camera"
        };
        out.push(serde_json::json!({
            "id": nid,
            "app": app,
            "name": name,
            "mediaClass": mc,
            "kind": kind,
        }));
    }
    out.sort_by(|a, b| {
        let aa = a["app"].as_str().unwrap_or("").to_ascii_lowercase();
        let ab = b["app"].as_str().unwrap_or("").to_ascii_lowercase();
        let ia = a["id"].as_i64().unwrap_or(0);
        let ib = b["id"].as_i64().unwrap_or(0);
        aa.cmp(&ab).then_with(|| ia.cmp(&ib))
    });
    out
}

pub fn cmd_video_streams() -> i32 {
    let raw = sh("pw-dump", &[]);
    out_json(&serde_json::Value::Array(parse_video_streams(&raw)));
    0
}

pub fn cmd_video_disconnect(args: &[String]) -> i32 {
    if args.len() != 1 {
        eprintln!("usage: see caelestia-system --help (video-disconnect)");
        return 2;
    }
    let Ok(nid) = args[0].parse::<i64>() else {
        eprintln!("invalid PipeWire node id");
        return 2;
    };
    if nid <= 0 {
        eprintln!("invalid PipeWire node id");
        return 2;
    }
    match std::process::Command::new("pw-cli")
        .args(["destroy", &nid.to_string()])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .output()
    {
        Ok(o) => {
            if !o.status.success() {
                let rc = o.status.code().unwrap_or(1);
                let stderr = String::from_utf8_lossy(&o.stderr);
                let stdout = String::from_utf8_lossy(&o.stdout);
                let msg = if !stderr.trim().is_empty() {
                    stderr.trim().to_string()
                } else if !stdout.trim().is_empty() {
                    stdout.trim().to_string()
                } else {
                    format!("pw-cli exited with {rc}")
                };
                eprintln!("{msg}");
                return rc;
            }
            out_json(&serde_json::json!({"ok": true}));
            0
        }
        Err(e) => {
            eprintln!("{e}");
            1
        }
    }
}
