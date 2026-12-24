//! Caelestia settings: apps and packages (`caelestia-packages`).

mod alpm;
mod appstream;

use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::fs;
use std::io::Read;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use quick_xml::Reader;
use quick_xml::events::Event;
use serde::{Deserialize, Serialize};
use similar::TextDiff;

use alpm::{Alpm, AlpmPkgRaw, PKG_REASON_EXPLICIT};
use appstream::{AppEntry, app_of, load_appstream};

const AUR: &str = "https://aur.archlinux.org/rpc/v5";
const UA: &str = "caelestia-settings";
const POPULAR_TTL: f64 = 21600.0;

const USAGE: &str = "Caelestia settings: apps and packages, read as JSON for the settings app
(runs as the user; changes go through caelestia-admin, paru and flatpak).

    caelestia-packages search QUERY             repos, AUR and Flathub at once
    caelestia-packages info SOURCE NAME         one package (SOURCE: repo, aur, flatpak)
    caelestia-packages installed                apps and packages installed (repo, AUR/local, Flatpak)
    caelestia-packages popular                  the popular apps by category, with what's installed
    caelestia-packages updates                  waiting updates (repo, AUR, Flatpak) and restart need
    caelestia-packages news                     Arch Linux news (the latest)
    caelestia-packages pacnew                   configuration files with an update waiting (.pacnew/.pacsave)
    caelestia-packages pacdiff PATH             what the .pacnew changes (unified diff)
    caelestia-packages versions NAME            older versions in the package cache (downgrade)
    caelestia-packages holds                    packages kept back from updates (IgnorePkg)
    caelestia-packages restart                  whether a restart is needed (kernel / driver updated)
    caelestia-packages pkgbuild NAME            AUR metadata + PKGBUILD recipe text for review
";

type PopularCategory = (&'static str, &'static str, &'static [(&'static str, &'static str)]);
type RepoRankKey = (bool, bool, bool, bool, bool, usize);

const POPULAR: &[PopularCategory] = &[
    (
        "Browsers",
        "language",
        &[
            ("repo", "firefox"),
            ("repo", "chromium"),
            ("repo", "vivaldi"),
            ("aur", "zen-browser-bin"),
            ("aur", "brave-bin"),
            ("aur", "google-chrome"),
            ("repo", "torbrowser-launcher"),
        ],
    ),
    (
        "Communication",
        "forum",
        &[
            ("repo", "discord"),
            ("repo", "telegram-desktop"),
            ("repo", "signal-desktop"),
            ("repo", "thunderbird"),
            ("repo", "element-desktop"),
            ("flatpak", "com.slack.Slack"),
            ("flatpak", "us.zoom.Zoom"),
            ("aur", "teams-for-linux-bin"),
        ],
    ),
    (
        "Office & writing",
        "description",
        &[
            ("repo", "libreoffice-fresh"),
            ("flatpak", "org.onlyoffice.desktopeditors"),
            ("repo", "obsidian"),
            ("repo", "okular"),
            ("repo", "xournalpp"),
            ("repo", "calibre"),
            ("repo", "gnome-calculator"),
        ],
    ),
    (
        "Music & video",
        "play_circle",
        &[
            ("repo", "vlc"),
            ("repo", "mpv"),
            ("flatpak", "com.spotify.Client"),
            ("repo", "strawberry"),
            ("repo", "obs-studio"),
            ("repo", "kdenlive"),
            ("repo", "audacity"),
            ("repo", "handbrake"),
        ],
    ),
    (
        "Graphics & 3D",
        "brush",
        &[
            ("repo", "gimp"),
            ("repo", "krita"),
            ("repo", "inkscape"),
            ("repo", "blender"),
            ("repo", "darktable"),
            ("repo", "pinta"),
        ],
    ),
    (
        "Games",
        "sports_esports",
        &[
            ("repo", "steam"),
            ("repo", "lutris"),
            ("aur", "heroic-games-launcher-bin"),
            ("repo", "prismlauncher"),
            ("repo", "retroarch"),
            ("flatpak", "com.usebottles.bottles"),
            ("repo", "gamemode"),
            ("repo", "mangohud"),
        ],
    ),
    (
        "Development",
        "code",
        &[
            ("repo", "code"),
            ("repo", "zed"),
            ("repo", "neovim"),
            ("repo", "docker"),
            ("repo", "podman"),
            ("flatpak", "io.podman_desktop.PodmanDesktop"),
            ("repo", "dbeaver"),
            ("aur", "visual-studio-code-bin"),
        ],
    ),
    (
        "Utilities",
        "build",
        &[
            ("repo", "keepassxc"),
            ("flatpak", "com.bitwarden.desktop"),
            ("repo", "qbittorrent"),
            ("flatpak", "org.localsend.localsend_app"),
            ("repo", "syncthing"),
            ("repo", "flameshot"),
            ("repo", "filezilla"),
            ("repo", "virt-manager"),
        ],
    ),
];

fn out_json(v: &serde_json::Value) {
    if let Ok(s) = serde_json::to_string(v) {
        println!("{s}");
    }
}

fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn run_cmd(
    bin: &str,
    args: &[&str],
    timeout_secs: u64,
    capture_stderr: bool,
) -> Result<(i32, String, String), String> {
    let mut cmd = Command::new(bin);
    cmd.args(args)
        .env("LANG", "C.UTF-8")
        .env("LC_ALL", "C.UTF-8")
        .stdout(Stdio::piped())
        .stderr(if capture_stderr {
            Stdio::piped()
        } else {
            Stdio::null()
        });
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let mut out_pipe = child.stdout.take();
    let mut err_pipe = child.stderr.take();
    let t_out = thread::spawn(move || {
        let mut s = String::new();
        if let Some(ref mut p) = out_pipe {
            let _ = p.read_to_string(&mut s);
        }
        s
    });
    let t_err = thread::spawn(move || {
        let mut s = String::new();
        if let Some(ref mut p) = err_pipe {
            let _ = p.read_to_string(&mut s);
        }
        s
    });
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    let mut timed_out = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break Some(st),
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                timed_out = true;
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            Err(_) => break None,
        }
    };
    let stdout = t_out.join().unwrap_or_default();
    let stderr = t_err.join().unwrap_or_default();
    if timed_out {
        return Err(format!("Command '{bin}' timed out after {timeout_secs} seconds"));
    }
    let code = status.and_then(|s| s.code()).unwrap_or(1);
    Ok((code, stdout, stderr))
}

fn sh(bin: &str, args: &[&str], timeout_secs: u64) -> String {
    run_cmd(bin, args, timeout_secs, false)
        .map(|(_, out, _)| out)
        .unwrap_or_default()
}

fn sh_checked(
    bin: &str,
    args: &[&str],
    ok_codes: &[i32],
    timeout_secs: u64,
) -> Result<String, String> {
    let (code, stdout, stderr) = run_cmd(bin, args, timeout_secs, true)?;
    if !ok_codes.contains(&code) {
        let raw = if !stderr.trim().is_empty() {
            stderr
        } else if !stdout.trim().is_empty() {
            stdout
        } else {
            format!("exit {code}")
        };
        let last = raw.trim().lines().last().unwrap_or("error").to_string();
        return Err(last);
    }
    Ok(stdout)
}

fn http_agent(timeout_secs: u64) -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(timeout_secs)))
        .user_agent(UA)
        .build()
        .into()
}

fn fetch_bytes(url: &str, timeout_secs: u64) -> Result<Vec<u8>, String> {
    let agent = http_agent(timeout_secs);
    let resp = agent.get(url).call().map_err(|e| e.to_string())?;
    resp.into_body()
        .read_to_vec()
        .map_err(|e| e.to_string())
}

fn fetch_json(url: &str, timeout_secs: u64) -> Result<serde_json::Value, String> {
    let agent = http_agent(timeout_secs);
    let resp = agent.get(url).call().map_err(|e| e.to_string())?;
    let body = resp.into_body().read_to_string().map_err(|e| e.to_string())?;
    serde_json::from_str(&body).map_err(|e| e.to_string())
}

fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for &b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

pub fn parse_pacman_conf_str(text: &str) -> (HashMap<String, String>, Vec<String>) {
    let mut opts: HashMap<String, String> = HashMap::new();
    let mut repos: Vec<String> = Vec::new();
    let mut section: Option<String> = None;

    for raw_line in text.lines() {
        let line = raw_line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            let sec = line[1..line.len() - 1].to_string();
            if sec != "options" {
                repos.push(sec.clone());
            }
            section = Some(sec);
            continue;
        }
        if section.as_deref() == Some("options")
            && let Some((k, v)) = line.split_once('=')
        {
            let key = k.trim().to_string();
            let val = v.trim().to_string();
            if key == "IgnorePkg" || key == "IgnoreGroup" {
                let prev = opts.get(&key).cloned().unwrap_or_default();
                let combined = format!("{prev} {val}").trim().to_string();
                opts.insert(key, combined);
            } else {
                opts.insert(key, val);
            }
        }
    }
    (opts, repos)
}

fn pacman_conf() -> (HashMap<String, String>, Vec<String>) {
    match fs::read_to_string("/etc/pacman.conf") {
        Ok(text) => parse_pacman_conf_str(&text),
        Err(_) => (HashMap::new(), Vec::new()),
    }
}

fn open_alpm() -> Result<(Alpm, HashMap<String, String>), String> {
    let (opts, repos) = pacman_conf();
    let dbpath = opts
        .get("DBPath")
        .map(String::as_str)
        .unwrap_or("/var/lib/pacman/");
    let alpm = Alpm::open(dbpath, &repos)?;
    Ok((alpm, opts))
}

fn regex_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        if matches!(
            ch,
            '.' | '^' | '$' | '*' | '+' | '?' | '(' | ')' | '[' | ']' | '{' | '}' | '\\' | '|'
        ) {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

fn contains_word_prefix(haystack_lower: &str, needle_lower: &str) -> bool {
    if needle_lower.is_empty() {
        return true;
    }
    let Some(first_ch) = needle_lower.chars().next() else {
        return true;
    };
    let needle_starts_word = is_word_char(first_ch);
    let mut start = 0;
    while let Some(pos) = haystack_lower[start..].find(needle_lower) {
        let abs = start + pos;
        let boundary_ok = if abs == 0 {
            needle_starts_word
        } else {
            let prev = haystack_lower[..abs].chars().next_back().unwrap_or(' ');
            is_word_char(prev) != needle_starts_word
        };
        if boundary_ok {
            return true;
        }
        start = abs + 1;
        while start < haystack_lower.len() && !haystack_lower.is_char_boundary(start) {
            start += 1;
        }
    }
    false
}

fn repo_item(
    alpm: &Alpm,
    apps: &HashMap<String, Vec<AppEntry>>,
    p: *mut AlpmPkgRaw,
    installed_override: Option<Option<*mut AlpmPkgRaw>>,
) -> serde_json::Value {
    let name = alpm.pkg_name(p);
    let lp = installed_override.unwrap_or_else(|| alpm.local_pkg(&name));
    let mut desc = alpm.pkg_desc(p);
    let installed_ver = lp.map(|l| alpm.pkg_version(l)).unwrap_or_default();

    let mut obj = serde_json::Map::new();
    obj.insert("source".into(), serde_json::json!("repo"));
    obj.insert("name".into(), serde_json::json!(name));
    obj.insert("version".into(), serde_json::json!(alpm.pkg_version(p)));
    obj.insert("desc".into(), serde_json::json!(desc.clone()));
    obj.insert("repo".into(), serde_json::json!(alpm.pkg_db_name(p)));
    obj.insert("size".into(), serde_json::json!(alpm.pkg_isize(p)));
    obj.insert("download".into(), serde_json::json!(alpm.pkg_size(p)));
    obj.insert("installed".into(), serde_json::json!(lp.is_some()));
    obj.insert("installedVersion".into(), serde_json::json!(installed_ver));

    if let Some(app) = app_of(apps, &name) {
        if !app.summary.is_empty() {
            desc = app.summary.clone();
            obj.insert("desc".into(), serde_json::json!(desc));
        }
        obj.insert("title".into(), serde_json::json!(app.name));
        obj.insert("iconName".into(), serde_json::json!(app.icon));
        obj.insert("isApp".into(), serde_json::json!(true));
        obj.insert("categories".into(), serde_json::json!(app.categories));
    }
    serde_json::Value::Object(obj)
}

fn search_repo(alpm: &Alpm, apps: &HashMap<String, Vec<AppEntry>>, q: &str) -> Vec<serde_json::Value> {
    let words: Vec<&str> = q.split_whitespace().collect();
    if words.is_empty() {
        return Vec::new();
    }
    let escaped: Vec<String> = words.iter().map(|w| regex_escape(w)).collect();
    let mut found_order: Vec<String> = Vec::new();
    let mut found_map: HashMap<String, *mut AlpmPkgRaw> = HashMap::new();

    for db in alpm.sync_dbs() {
        for p in alpm.db_search(db, &escaped) {
            let name = alpm.pkg_name(p);
            found_map.entry(name).or_insert_with(|| {
                found_order.push(alpm.pkg_name(p));
                p
            });
        }
    }

    let lw: Vec<String> = words.iter().map(|w| w.to_lowercase()).collect();
    for (pkg, comps) in apps {
        if found_map.contains_key(pkg) {
            continue;
        }
        let matches = comps.iter().any(|c| {
            let kw = c.keywords.join(" ");
            let text = format!("{} {} {}", c.name, c.summary, kw).to_lowercase();
            lw.iter().all(|w| contains_word_prefix(&text, w))
        });
        if matches && let Some(sp) = alpm.sync_pkg(pkg) {
            found_order.push(pkg.clone());
            found_map.insert(pkg.clone(), sp);
        }
    }

    let ql = q.to_lowercase();
    let mut ranked: Vec<(*mut AlpmPkgRaw, RepoRankKey)> = found_order
        .into_iter()
        .filter_map(|n| found_map.get(&n).copied())
        .map(|p| {
            let pname = alpm.pkg_name(p);
            let n = pname.to_lowercase();
            let app = app_of(apps, &pname);
            let title = app.map(|a| a.name.to_lowercase()).unwrap_or_default();
            let whole = title
                .split(|c: char| c.is_whitespace() || c == '-')
                .any(|tok| tok == ql)
                || n.split('-').any(|tok| tok == ql);
            let key = (
                n != ql && title != ql,
                app.is_none(),
                !whole,
                !(n.starts_with(&ql) || title.starts_with(&ql)),
                !(n.contains(&ql) || title.contains(&ql)),
                n.len(),
            );
            (p, key)
        })
        .collect();

    ranked.sort_by_key(|(_, k)| *k);
    ranked
        .into_iter()
        .take(60)
        .map(|(p, _)| repo_item(alpm, apps, p, None))
        .collect()
}

fn aur_item(alpm: &Alpm, r: &serde_json::Value) -> serde_json::Value {
    let name = r.get("Name").and_then(|v| v.as_str()).unwrap_or_default();
    let lp = alpm.local_pkg(name);
    let inst_ver = lp.map(|p| alpm.pkg_version(p)).unwrap_or_default();
    let ood = r.get("OutOfDate").is_some_and(|v| !v.is_null() && v.as_u64() != Some(0));
    serde_json::json!({
        "source": "aur",
        "name": name,
        "version": r.get("Version").and_then(|v| v.as_str()).unwrap_or(""),
        "desc": r.get("Description").and_then(|v| v.as_str()).unwrap_or(""),
        "votes": r.get("NumVotes").and_then(|v| v.as_i64()).unwrap_or(0),
        "popularity": r.get("Popularity").cloned().unwrap_or(serde_json::json!(0)),
        "outOfDate": ood,
        "maintainer": r.get("Maintainer").and_then(|v| v.as_str()).unwrap_or(""),
        "installed": lp.is_some(),
        "installedVersion": inst_ver,
    })
}

fn fetch_aur_search(q: &str) -> Result<Vec<serde_json::Value>, String> {
    let qt = q.trim();
    if qt.len() < 2 {
        return Ok(Vec::new());
    }
    let url = format!("{AUR}/search/{}?by=name-desc", url_encode(qt));
    let data = fetch_json(&url, 10)?;
    let mut res = data
        .get("results")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let ql = q.to_lowercase();
    res.sort_by(|a, b| {
        let an = a.get("Name").and_then(|v| v.as_str()).unwrap_or("").to_lowercase();
        let bn = b.get("Name").and_then(|v| v.as_str()).unwrap_or("").to_lowercase();
        let ap = a.get("Popularity").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let bp = b.get("Popularity").and_then(|v| v.as_f64()).unwrap_or(0.0);
        (an != ql)
            .cmp(&(bn != ql))
            .then_with(|| bp.partial_cmp(&ap).unwrap_or(std::cmp::Ordering::Equal))
    });
    res.truncate(40);
    Ok(res)
}

fn aur_info(names: &[String]) -> Result<HashMap<String, serde_json::Value>, String> {
    let mut out = HashMap::new();
    if names.is_empty() {
        return Ok(out);
    }
    for chunk in names.chunks(100) {
        let qs: Vec<String> = chunk
            .iter()
            .map(|n| format!("arg[]={}", url_encode(n)))
            .collect();
        let url = format!("{AUR}/info?{}", qs.join("&"));
        let data = fetch_json(&url, 10)?;
        if let Some(arr) = data.get("results").and_then(|v| v.as_array()) {
            for r in arr {
                if let Some(name) = r.get("Name").and_then(|v| v.as_str()) {
                    out.insert(name.to_string(), r.clone());
                }
            }
        }
    }
    Ok(out)
}

#[derive(Clone, Default)]
struct FlatpakApp {
    name: String,
    version: String,
    size: String,
}

fn flatpak_installed() -> HashMap<String, FlatpakApp> {
    let mut apps = HashMap::new();
    for line in sh(
        "flatpak",
        &[
            "list",
            "--app",
            "--columns=application,name,version,origin,size",
        ],
        60,
    )
    .lines()
    {
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() >= 4 {
            apps.insert(
                f[0].to_string(),
                FlatpakApp {
                    name: f[1].to_string(),
                    version: f[2].to_string(),
                    size: f.get(4).copied().unwrap_or("").to_string(),
                },
            );
        }
    }
    apps
}

fn find_flatpak_icon_in(dir: &Path, suffix: &str) -> Option<String> {
    let entries = fs::read_dir(dir).ok()?;
    let mut paths: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    paths.sort();
    for p in paths {
        if let Some(name) = p.file_name().and_then(|n| n.to_str())
            && name == suffix
        {
            return Some(p.display().to_string());
        }
    }
    None
}

fn flatpak_icon(app_id: &str) -> String {
    let home = home_dir();
    let user_appstream = home.join(".local/share/flatpak/appstream");
    for base in [Path::new("/var/lib/flatpak/appstream"), user_appstream.as_path()] {
        for size in ["128x128", "64x64"] {
            if let Ok(remotes) = fs::read_dir(base) {
                let mut rpaths: Vec<PathBuf> = remotes.flatten().map(|e| e.path()).collect();
                rpaths.sort();
                for rp in rpaths {
                    if let Ok(arches) = fs::read_dir(rp) {
                        let mut apaths: Vec<PathBuf> = arches.flatten().map(|e| e.path()).collect();
                        apaths.sort();
                        for ap in apaths {
                            let icon_dir = ap.join("active/icons").join(size);
                            if let Some(hit) =
                                find_flatpak_icon_in(&icon_dir, &format!("{app_id}.png"))
                            {
                                return hit;
                            }
                        }
                    }
                }
            }
        }
    }
    let user_icons = home.join(".local/share/flatpak/exports/share/icons/hicolor");
    for base in [
        Path::new("/var/lib/flatpak/exports/share/icons/hicolor"),
        user_icons.as_path(),
    ] {
        if let Ok(sizes) = fs::read_dir(base) {
            let mut spaths: Vec<PathBuf> = sizes.flatten().map(|e| e.path()).collect();
            spaths.sort();
            for sp in spaths {
                let apps_dir = sp.join("apps");
                if let Ok(files) = fs::read_dir(&apps_dir) {
                    let mut fpaths: Vec<PathBuf> = files.flatten().map(|e| e.path()).collect();
                    fpaths.sort();
                    let prefix = format!("{app_id}.");
                    for fp in fpaths {
                        if fp
                            .file_name()
                            .and_then(|n| n.to_str())
                            .is_some_and(|n| n.starts_with(&prefix))
                        {
                            return fp.display().to_string();
                        }
                    }
                }
            }
        }
    }
    String::new()
}

fn search_flatpak(q: &str) -> Vec<serde_json::Value> {
    if q.trim().is_empty() {
        return Vec::new();
    }
    let inst = flatpak_installed();
    let mut res = Vec::new();
    for line in sh(
        "flatpak",
        &[
            "search",
            "--columns=name,description,application,version,remotes",
            q,
        ],
        60,
    )
    .lines()
    {
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() < 5 || !f[2].contains('.') {
            continue;
        }
        let app_id = f[2];
        let remote = f[4].split(',').next().unwrap_or("");
        let installed = inst.contains_key(app_id);
        let inst_ver = inst
            .get(app_id)
            .map(|a| a.version.as_str())
            .unwrap_or("");
        res.push(serde_json::json!({
            "source": "flatpak",
            "name": f[0],
            "desc": f[1],
            "appId": app_id,
            "version": f[3],
            "remote": remote,
            "installed": installed,
            "installedVersion": inst_ver,
            "icon": flatpak_icon(app_id),
        }));
        if res.len() >= 40 {
            break;
        }
    }
    res
}

fn cmd_search(alpm: &Alpm, args: &[String]) -> i32 {
    let q = args.join(" ");
    let qt = q.trim().to_string();
    let apps = load_appstream();

    let (aur_raw_res, flatpak_res, repo_res) = thread::scope(|s| {
        let h_aur = s.spawn(|| fetch_aur_search(&qt));
        let h_flat = s.spawn(|| search_flatpak(&qt));
        let repo = search_repo(alpm, &apps, &qt);
        let aur = h_aur
            .join()
            .unwrap_or_else(|_| Err("AUR thread panicked".to_string()));
        let flat = h_flat.join().unwrap_or_default();
        (aur, flat, repo)
    });

    let mut errors = serde_json::Map::new();
    let aur = match aur_raw_res {
        Ok(items) => items.iter().map(|r| aur_item(alpm, r)).collect(),
        Err(e) => {
            errors.insert("aur".into(), serde_json::json!(e));
            Vec::new()
        }
    };

    out_json(&serde_json::json!({
        "repo": repo_res,
        "aur": aur,
        "flatpak": flatpak_res,
        "errors": errors,
    }));
    0
}

fn cmd_info(alpm: &Alpm, opts: &HashMap<String, String>, args: &[String]) -> i32 {
    if args.len() < 2 {
        eprintln!("usage: see caelestia-packages --help (info)");
        return 2;
    }
    let source = args[0].as_str();
    let name = args[1].as_str();
    match source {
        "repo" | "aur" | "local" => {
            let lp = alpm.local_pkg(name);
            let sp = alpm.sync_pkg(name);
            let apps = load_appstream();
            let mut d = serde_json::Map::new();
            d.insert("source".into(), serde_json::json!(source));
            d.insert("name".into(), serde_json::json!(name));
            d.insert("installed".into(), serde_json::json!(false));

            if let Some(p) = sp {
                d.insert("source".into(), serde_json::json!("repo"));
                d.insert("version".into(), serde_json::json!(alpm.pkg_version(p)));
                d.insert("desc".into(), serde_json::json!(alpm.pkg_desc(p)));
                d.insert("url".into(), serde_json::json!(alpm.pkg_url(p)));
                d.insert("licenses".into(), serde_json::json!(alpm.pkg_licenses(p)));
                d.insert("depends".into(), serde_json::json!(alpm.pkg_depends(p)));
                d.insert("optdepends".into(), serde_json::json!(alpm.pkg_optdepends(p)));
                d.insert("repo".into(), serde_json::json!(alpm.pkg_db_name(p)));
                d.insert("size".into(), serde_json::json!(alpm.pkg_isize(p)));
                d.insert("download".into(), serde_json::json!(alpm.pkg_size(p)));
                d.insert("packager".into(), serde_json::json!(alpm.pkg_packager(p)));
                d.insert("buildDate".into(), serde_json::json!(alpm.pkg_builddate(p)));
            } else if source != "local" {
                match aur_info(&[name.to_string()]) {
                    Ok(map) => {
                        if let Some(r) = map.get(name) {
                            let ood = r
                                .get("OutOfDate")
                                .is_some_and(|v| !v.is_null() && v.as_u64() != Some(0));
                            d.insert("source".into(), serde_json::json!("aur"));
                            d.insert(
                                "version".into(),
                                serde_json::json!(
                                    r.get("Version").and_then(|v| v.as_str()).unwrap_or("")
                                ),
                            );
                            d.insert(
                                "desc".into(),
                                serde_json::json!(
                                    r.get("Description")
                                        .and_then(|v| v.as_str())
                                        .unwrap_or("")
                                ),
                            );
                            d.insert(
                                "url".into(),
                                serde_json::json!(
                                    r.get("URL").and_then(|v| v.as_str()).unwrap_or("")
                                ),
                            );
                            d.insert(
                                "licenses".into(),
                                r.get("License")
                                    .cloned()
                                    .unwrap_or_else(|| serde_json::json!([])),
                            );
                            d.insert(
                                "depends".into(),
                                r.get("Depends")
                                    .cloned()
                                    .unwrap_or_else(|| serde_json::json!([])),
                            );
                            d.insert(
                                "optdepends".into(),
                                r.get("OptDepends")
                                    .cloned()
                                    .unwrap_or_else(|| serde_json::json!([])),
                            );
                            d.insert(
                                "makedepends".into(),
                                r.get("MakeDepends")
                                    .cloned()
                                    .unwrap_or_else(|| serde_json::json!([])),
                            );
                            d.insert(
                                "votes".into(),
                                r.get("NumVotes").cloned().unwrap_or(serde_json::json!(0)),
                            );
                            d.insert(
                                "popularity".into(),
                                r.get("Popularity").cloned().unwrap_or(serde_json::json!(0)),
                            );
                            d.insert(
                                "maintainer".into(),
                                serde_json::json!(
                                    r.get("Maintainer")
                                        .and_then(|v| v.as_str())
                                        .unwrap_or("")
                                ),
                            );
                            d.insert("outOfDate".into(), serde_json::json!(ood));
                            d.insert(
                                "lastModified".into(),
                                r.get("LastModified")
                                    .cloned()
                                    .unwrap_or(serde_json::json!(0)),
                            );
                            d.insert(
                                "aurPage".into(),
                                serde_json::json!(format!("https://aur.archlinux.org/packages/{name}")),
                            );
                        }
                    }
                    Err(e) => {
                        d.insert("error".into(), serde_json::json!(e));
                    }
                }
            }

            if let Some(app) = app_of(&apps, name) {
                d.insert("title".into(), serde_json::json!(app.name));
                d.insert("iconName".into(), serde_json::json!(app.icon));
                d.insert("isApp".into(), serde_json::json!(true));
                d.insert("summary".into(), serde_json::json!(app.summary));
                d.insert("categories".into(), serde_json::json!(app.categories));
            }

            if let Some(l) = lp {
                let has_ver = d
                    .get("version")
                    .and_then(|v| v.as_str())
                    .is_some_and(|s| !s.is_empty());
                if sp.is_none() && !has_ver {
                    d.insert("source".into(), serde_json::json!("local"));
                    d.insert("version".into(), serde_json::json!(alpm.pkg_version(l)));
                    d.insert("desc".into(), serde_json::json!(alpm.pkg_desc(l)));
                    d.insert("url".into(), serde_json::json!(alpm.pkg_url(l)));
                    d.insert("licenses".into(), serde_json::json!(alpm.pkg_licenses(l)));
                    d.insert("depends".into(), serde_json::json!(alpm.pkg_depends(l)));
                    d.insert("optdepends".into(), serde_json::json!(alpm.pkg_optdepends(l)));
                }
                d.insert("installed".into(), serde_json::json!(true));
                d.insert(
                    "installedVersion".into(),
                    serde_json::json!(alpm.pkg_version(l)),
                );
                d.insert("installDate".into(), serde_json::json!(alpm.pkg_installdate(l)));
                d.insert(
                    "explicit".into(),
                    serde_json::json!(alpm.pkg_reason(l) == PKG_REASON_EXPLICIT),
                );
                d.insert(
                    "requiredBy".into(),
                    serde_json::json!(alpm.pkg_requiredby(l)),
                );
                d.insert("apps".into(), serde_json::json!(alpm.pkg_desktop_ids(l)));
                d.insert("size".into(), serde_json::json!(alpm.pkg_isize(l)));
                let held = opts
                    .get("IgnorePkg")
                    .is_some_and(|s| s.split_whitespace().any(|w| w == name));
                d.insert("held".into(), serde_json::json!(held));
            }
            out_json(&serde_json::Value::Object(d));
            0
        }
        "flatpak" => {
            let inst = flatpak_installed();
            let mut d = serde_json::Map::new();
            d.insert("source".into(), serde_json::json!("flatpak"));
            d.insert("appId".into(), serde_json::json!(name));
            d.insert("installed".into(), serde_json::json!(inst.contains_key(name)));
            d.insert("icon".into(), serde_json::json!(flatpak_icon(name)));

            let text = if inst.contains_key(name) {
                sh("flatpak", &["info", name], 60)
            } else {
                sh("flatpak", &["remote-info", "flathub", name], 60)
            };
            for line in text.lines() {
                if let Some((k, v)) = line.split_once(':') {
                    let key = match k.trim() {
                        "ID" => Some("id"),
                        "Version" => Some("version"),
                        "License" => Some("license"),
                        "Origin" => Some("origin"),
                        "Installed" => Some("installedSize"),
                        "Download" => Some("downloadSize"),
                        "Runtime" => Some("runtime"),
                        "Date" => Some("date"),
                        "Subject" => Some("subject"),
                        _ => None,
                    };
                    if let Some(jkey) = key {
                        d.insert(jkey.into(), serde_json::json!(v.trim()));
                    }
                }
            }
            if let Some(head) = text.lines().find(|l| !l.trim().is_empty())
                && let Some((n, desc)) = head.split_once(" - ")
            {
                d.insert("name".into(), serde_json::json!(n.trim()));
                d.insert("desc".into(), serde_json::json!(desc.trim()));
            }
            if let Some(a) = inst.get(name) {
                d.insert("installedVersion".into(), serde_json::json!(a.version));
                d.entry("name").or_insert_with(|| serde_json::json!(a.name));
            }
            out_json(&serde_json::Value::Object(d));
            0
        }
        _ => {
            eprintln!("source: repo, aur or flatpak");
            1
        }
    }
}

fn cmd_installed(alpm: &Alpm, opts: &HashMap<String, String>) -> i32 {
    let held: HashSet<&str> = opts
        .get("IgnorePkg")
        .map(|s| s.split_whitespace().collect())
        .unwrap_or_default();
    let mut synced: HashSet<String> = HashSet::new();
    for db in alpm.sync_dbs() {
        for p in alpm.db_pkgcache(db) {
            synced.insert(alpm.pkg_name(p));
        }
    }

    let mut pkgs = Vec::new();
    let local_cache = alpm.db_pkgcache(alpm.local_db());
    let total = local_cache.len();
    for lp in local_cache {
        let name = alpm.pkg_name(lp);
        let foreign = !synced.contains(&name);
        let explicit = alpm.pkg_reason(lp) == PKG_REASON_EXPLICIT;
        if !explicit && !foreign {
            continue;
        }
        pkgs.push(serde_json::json!({
            "source": if foreign { "aur" } else { "repo" },
            "name": name,
            "version": alpm.pkg_version(lp),
            "desc": alpm.pkg_desc(lp),
            "size": alpm.pkg_isize(lp),
            "installDate": alpm.pkg_installdate(lp),
            "explicit": explicit,
            "apps": alpm.pkg_desktop_ids(lp),
            "held": held.contains(name.as_str()),
        }));
    }
    for (app_id, a) in flatpak_installed() {
        pkgs.push(serde_json::json!({
            "source": "flatpak",
            "name": a.name,
            "appId": app_id,
            "version": a.version,
            "desc": "",
            "sizeText": a.size,
            "apps": [app_id],
            "icon": flatpak_icon(&app_id),
        }));
    }
    out_json(&serde_json::json!({
        "packages": pkgs,
        "totalPackages": total,
    }));
    0
}

#[derive(Serialize, Deserialize)]
struct PopularCache {
    ts: f64,
    #[serde(rename = "aurNames")]
    aur_names: Vec<String>,
    #[serde(rename = "flNames")]
    fl_names: Vec<String>,
    aur: HashMap<String, serde_json::Value>,
    #[serde(rename = "flInfo")]
    fl_info: HashMap<String, serde_json::Value>,
}

fn cmd_popular(alpm: &Alpm) -> i32 {
    let fl = flatpak_installed();
    let apps = load_appstream();

    let aur_names: Vec<String> = POPULAR
        .iter()
        .flat_map(|(_, _, items)| items.iter())
        .filter(|(s, _)| *s == "aur")
        .map(|(_, n)| (*n).to_string())
        .collect();
    let fl_names: Vec<String> = POPULAR
        .iter()
        .flat_map(|(_, _, items)| items.iter())
        .filter(|(s, _)| *s == "flatpak")
        .map(|(_, n)| (*n).to_string())
        .collect();

    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0);
    let cache_path = home_dir().join(".cache/caelestia/popular-meta.json");

    let mut aur: HashMap<String, serde_json::Value> = HashMap::new();
    let mut fl_info: HashMap<String, serde_json::Value> = HashMap::new();
    let mut cache_ok = false;

    if let Ok(raw) = fs::read_to_string(&cache_path)
        && let Ok(cached) = serde_json::from_str::<PopularCache>(&raw)
        && (now - cached.ts < POPULAR_TTL)
        && cached.aur_names == aur_names
        && cached.fl_names == fl_names
    {
        aur = cached.aur;
        fl_info = cached.fl_info;
        cache_ok = !aur.is_empty() || !fl_info.is_empty();
    }

    if !cache_ok {
        let (aur_res, aur_ok, fetched_fl) = thread::scope(|s| {
            let h_aur = s.spawn(|| match aur_info(&aur_names) {
                Ok(m) => (m, true),
                Err(_) => (HashMap::new(), false),
            });
            let fl_handles: Vec<_> = fl_names
                .iter()
                .map(|name| {
                    s.spawn(move || {
                        let txt = sh(
                            "flatpak",
                            &["remote-info", "--cached", "flathub", name],
                            10,
                        );
                        for line in txt.lines().filter(|l| !l.trim().is_empty()).take(1) {
                            if let Some((n, d)) = line.split_once(" - ") {
                                return (
                                    name.clone(),
                                    serde_json::json!({
                                        "name": n.trim(),
                                        "desc": d.trim(),
                                    }),
                                );
                            }
                        }
                        (name.clone(), serde_json::json!({}))
                    })
                })
                .collect();
            let (a, ok) = h_aur.join().unwrap_or_else(|_| (HashMap::new(), false));
            let mut fm = HashMap::new();
            for h in fl_handles {
                if let Ok((k, v)) = h.join() {
                    fm.insert(k, v);
                }
            }
            (a, ok, fm)
        });
        aur = aur_res;
        fl_info = fetched_fl;
        let has_fl_values = fl_info
            .values()
            .any(|v| v.as_object().is_some_and(|m| !m.is_empty()));
        if aur_ok && has_fl_values {
            if let Some(parent) = cache_path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let tmp = PathBuf::from(format!("{}.tmp", cache_path.display()));
            let payload = PopularCache {
                ts: now,
                aur_names,
                fl_names,
                aur: aur.clone(),
                fl_info: fl_info.clone(),
            };
            if let Ok(body) = serde_json::to_string(&payload)
                && fs::write(&tmp, body).is_ok()
            {
                let _ = fs::rename(&tmp, &cache_path);
            }
        }
    }

    let mut cats = Vec::with_capacity(POPULAR.len());
    for (title, icon, items) in POPULAR {
        let mut entries = Vec::new();
        for (source, name) in *items {
            match *source {
                "repo" => {
                    if let Some(p) = alpm.sync_pkg(name) {
                        entries.push(repo_item(alpm, &apps, p, None));
                    }
                }
                "aur" => {
                    if let Some(sp) = alpm.sync_pkg(name) {
                        entries.push(repo_item(alpm, &apps, sp, None));
                        continue;
                    }
                    let lp = alpm.local_pkg(name);
                    if let Some(r) = aur.get(*name) {
                        entries.push(aur_item(alpm, r));
                    } else if let Some(l) = lp {
                        entries.push(serde_json::json!({
                            "source": "aur",
                            "name": name,
                            "version": alpm.pkg_version(l),
                            "desc": alpm.pkg_desc(l),
                            "installed": true,
                            "installedVersion": alpm.pkg_version(l),
                        }));
                    }
                }
                _ => {
                    let info = fl_info.get(*name);
                    let display_name = info
                        .and_then(|v| v.get("name"))
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .or_else(|| fl.get(*name).map(|a| a.name.as_str()).filter(|s| !s.is_empty()))
                        .unwrap_or_else(|| name.rsplit('.').next().unwrap_or(name));
                    let desc = info
                        .and_then(|v| v.get("desc"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let inst_ver = fl.get(*name).map(|a| a.version.as_str()).unwrap_or("");
                    entries.push(serde_json::json!({
                        "source": "flatpak",
                        "appId": name,
                        "name": display_name,
                        "desc": desc,
                        "installed": fl.contains_key(*name),
                        "icon": flatpak_icon(name),
                        "installedVersion": inst_ver,
                    }));
                }
            }
        }
        cats.push(serde_json::json!({
            "title": title,
            "icon": icon,
            "items": entries,
        }));
    }
    out_json(&serde_json::Value::Array(cats));
    0
}

fn uname_release() -> Option<String> {
    // SAFETY: `libc::utsname` is a plain C byte struct; all-zero bitpattern is valid.
    let mut uts: libc::utsname = unsafe { std::mem::zeroed() };
    // SAFETY: `uts` is valid initialized stack storage for `libc::uname`.
    if unsafe { libc::uname(&mut uts) } != 0 {
        return None;
    }
    // SAFETY: `libc::uname` returned 0, so `uts.release` is a NUL-terminated string.
    let rel = unsafe { std::ffi::CStr::from_ptr(uts.release.as_ptr()) };
    Some(rel.to_string_lossy().into_owned())
}

fn restart_needed(alpm: &Alpm) -> Vec<String> {
    let mut reasons = Vec::new();
    if let Some(rel) = uname_release()
        && !Path::new(&format!("/usr/lib/modules/{rel}")).is_dir()
    {
        reasons.push("kernel".to_string());
    }
    if let Ok(text) = fs::read_to_string("/proc/driver/nvidia/version")
        && let Some(loaded) = parse_nvidia_module_version(&text)
        && let Some(lp) = alpm.local_pkg("nvidia-utils")
    {
        let ver = alpm.pkg_version(lp);
        if !ver.starts_with(&loaded) {
            reasons.push("nvidia".to_string());
        }
    }
    reasons
}

fn parse_nvidia_module_version(text: &str) -> Option<String> {
    let idx = text.find("Kernel Module")?;
    let mut rest = &text[idx + "Kernel Module".len()..];
    if let Some(after) = rest.strip_prefix(" for x86_64") {
        rest = after;
    }
    let token = rest.split_whitespace().next()?;
    if token.chars().all(|c| c.is_ascii_digit() || c == '.') && !token.is_empty() {
        Some(token.to_string())
    } else {
        None
    }
}

pub fn parse_updates(text: &str) -> Vec<serde_json::Value> {
    let mut res = Vec::new();
    for line in text.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() >= 4 && parts[2] == "->" {
            res.push(serde_json::json!({
                "name": parts[0],
                "from": parts[1],
                "to": parts[3],
            }));
        }
    }
    res
}

fn own_builds() -> Vec<serde_json::Value> {
    let qm = sh("pacman", &["-Qm"], 60);
    let names: Vec<&str> = qm
        .lines()
        .filter(|l| !l.trim().is_empty())
        .filter_map(|l| l.split(' ').next())
        .collect();
    if names.is_empty() {
        return Vec::new();
    }
    let tmpdir = std::env::var_os("TMPDIR")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    // SAFETY: `libc::geteuid` has no preconditions and always succeeds.
    let uid = unsafe { libc::geteuid() };
    let dbpath = tmpdir.join(format!("checkup-db-{uid}"));
    let dbpath_str = dbpath.display().to_string();
    let fresh: Vec<&str> = if dbpath.join("sync").is_dir() {
        vec!["--dbpath", &dbpath_str]
    } else {
        Vec::new()
    };

    let mut qi_args = vec!["-Qi"];
    qi_args.extend(names.iter().copied());
    let qi = sh("pacman", &qi_args, 60);

    let mut res = Vec::new();
    for block in qi.split("\n\n") {
        let mut fields: HashMap<String, String> = HashMap::new();
        for line in block.lines() {
            if !line.starts_with(' ')
                && !line.starts_with('\t')
                && let Some((k, v)) = line.split_once(':')
            {
                fields.insert(k.trim().to_string(), v.trim().to_string());
            }
        }
        let name = fields.get("Name").map(String::as_str).unwrap_or("");
        let provides = fields.get("Provides").map(String::as_str).unwrap_or("");
        for prov in provides.split_whitespace() {
            let Some((base, built)) = prov.split_once('=') else {
                continue;
            };
            if base == name || base.contains(".so") {
                continue;
            }
            let mut si_args = vec!["-Si", base];
            si_args.extend(fresh.iter().copied());
            let si = sh("pacman", &si_args, 60);
            let repo_ver = si.lines().find_map(|l| {
                let (k, v) = l.split_once(':')?;
                if k.trim() == "Version" {
                    v.split_whitespace().next().map(str::to_string)
                } else {
                    None
                }
            });
            let Some(repo) = repo_ver else {
                continue;
            };
            let upstream = match repo.rsplit_once('-') {
                Some((u, _)) => u,
                None => repo.as_str(),
            };
            let newer = sh("vercmp", &[upstream, built], 30).trim() == "1";
            res.push(serde_json::json!({
                "name": name,
                "base": base,
                "version": fields.get("Version").map(String::as_str).unwrap_or(""),
                "built": built,
                "repo": repo,
                "newer": newer,
            }));
            break;
        }
    }
    res
}

fn cmd_updates(alpm: &Alpm, opts: &HashMap<String, String>) -> i32 {
    let held: Vec<&str> = opts
        .get("IgnorePkg")
        .map(|s| s.split_whitespace().collect())
        .unwrap_or_default();
    let restart = restart_needed(alpm);

    let (repo_res, aur_res, flat_res) = thread::scope(|s| {
        let h_repo = s.spawn(|| -> Result<(Vec<serde_json::Value>, Vec<serde_json::Value>), String> {
            let text = sh_checked("checkupdates", &[], &[0, 2], 120)?;
            let ups = parse_updates(&text);
            let own = own_builds();
            Ok((ups, own))
        });
        let h_aur = s.spawn(|| -> Result<Vec<serde_json::Value>, String> {
            if !Path::new("/usr/bin/paru").exists() {
                return Ok(Vec::new());
            }
            let (code, stdout, stderr) = run_cmd("paru", &["-Qua"], 120, true)?;
            if code == 0 {
                return Ok(parse_updates(&stdout));
            }
            if code == 1 && stderr.trim().is_empty() && stdout.trim().is_empty() {
                return Ok(Vec::new());
            }
            let raw = if !stderr.trim().is_empty() {
                stderr
            } else if !stdout.trim().is_empty() {
                stdout
            } else {
                format!("exit {code}")
            };
            let last = raw.trim().lines().last().unwrap_or("error").to_string();
            Err(last)
        });
        let h_flat = s.spawn(|| -> Result<Vec<serde_json::Value>, String> {
            if !Path::new("/usr/bin/flatpak").exists() {
                return Ok(Vec::new());
            }
            let inst = flatpak_installed();
            let text = sh_checked(
                "flatpak",
                &["remote-ls", "--updates", "--columns=application,version"],
                &[0],
                120,
            )?;
            let mut res = Vec::new();
            for line in text.lines() {
                let f: Vec<&str> = line.split('\t').collect();
                if let Some(&app_id) = f.first()
                    && !app_id.is_empty()
                {
                    let name = inst
                        .get(app_id)
                        .map(|a| a.name.as_str())
                        .unwrap_or(app_id);
                    let from = inst
                        .get(app_id)
                        .map(|a| a.version.as_str())
                        .unwrap_or("");
                    let to = f.get(1).copied().unwrap_or("");
                    res.push(serde_json::json!({
                        "name": name,
                        "appId": app_id,
                        "from": from,
                        "to": to,
                    }));
                }
            }
            Ok(res)
        });

        (
            h_repo.join().unwrap_or_else(|_| Err("repo thread failed".into())),
            h_aur.join().unwrap_or_else(|_| Err("aur thread failed".into())),
            h_flat.join().unwrap_or_else(|_| Err("flatpak thread failed".into())),
        )
    });

    let mut errors = serde_json::Map::new();
    let (repo, own) = match repo_res {
        Ok(pair) => pair,
        Err(e) => {
            errors.insert("repo".into(), serde_json::json!(e));
            (Vec::new(), Vec::new())
        }
    };
    let aur = match aur_res {
        Ok(v) => v,
        Err(e) => {
            errors.insert("aur".into(), serde_json::json!(e));
            Vec::new()
        }
    };
    let flatpak = match flat_res {
        Ok(v) => v,
        Err(e) => {
            errors.insert("flatpak".into(), serde_json::json!(e));
            Vec::new()
        }
    };

    out_json(&serde_json::json!({
        "repo": repo,
        "aur": aur,
        "flatpak": flatpak,
        "own": own,
        "errors": errors,
        "restart": restart,
        "held": held,
    }));
    0
}

pub fn html_unescape(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp..];
        if let Some(semi) = after.find(';')
            && semi <= 12
        {
            let entity = &after[1..semi];
            let decoded = match entity {
                "amp" => Some('&'),
                "lt" => Some('<'),
                "gt" => Some('>'),
                "quot" => Some('"'),
                "apos" => Some('\''),
                "nbsp" => Some('\u{00A0}'),
                "mdash" => Some('—'),
                "ndash" => Some('–'),
                "hellip" => Some('…'),
                _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                    u32::from_str_radix(&entity[2..], 16)
                        .ok()
                        .and_then(char::from_u32)
                }
                _ if entity.starts_with('#') => entity[1..].parse::<u32>().ok().and_then(char::from_u32),
                _ => None,
            };
            if let Some(ch) = decoded {
                out.push(ch);
                rest = &after[semi + 1..];
                continue;
            }
        }
        out.push('&');
        rest = &rest[amp + 1..];
    }
    out.push_str(rest);
    out
}

pub fn strip_html_collapse(text: &str, max_chars: usize) -> String {
    let unescaped = html_unescape(text);
    let mut plain = String::with_capacity(unescaped.len());
    let mut in_tag = false;
    for ch in unescaped.chars() {
        if ch == '<' {
            in_tag = true;
            plain.push(' ');
        } else if ch == '>' {
            in_tag = false;
        } else if !in_tag {
            plain.push(ch);
        }
    }
    let collapsed = plain.split_whitespace().collect::<Vec<_>>().join(" ");
    collapsed.chars().take(max_chars).collect()
}

pub fn parse_news_rss(xml_bytes: &[u8]) -> Result<Vec<serde_json::Value>, String> {
    let mut reader = Reader::from_reader(xml_bytes);
    reader.config_mut().trim_text(false);
    let mut buf = Vec::with_capacity(4096);
    let mut items = Vec::new();
    let mut in_item = false;
    let mut cur_field: Option<&'static str> = None;
    let mut title = String::new();
    let mut link = String::new();
    let mut pub_date = String::new();
    let mut description = String::new();

    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(ref e)) => {
                let tag = e.local_name();
                match tag.as_ref() {
                    b"item" => {
                        in_item = true;
                        title.clear();
                        link.clear();
                        pub_date.clear();
                        description.clear();
                        cur_field = None;
                    }
                    b"title" if in_item => cur_field = Some("title"),
                    b"link" if in_item => cur_field = Some("link"),
                    b"pubDate" if in_item => cur_field = Some("pubDate"),
                    b"description" if in_item => cur_field = Some("description"),
                    _ if in_item => cur_field = None,
                    _ => {}
                }
            }
            Ok(Event::Text(e)) if in_item => {
                if let Some(f) = cur_field
                    && let Ok(t) = e.unescape()
                {
                    match f {
                        "title" => title.push_str(&t),
                        "link" => link.push_str(&t),
                        "pubDate" => pub_date.push_str(&t),
                        "description" => description.push_str(&t),
                        _ => {}
                    }
                }
            }
            Ok(Event::CData(e)) if in_item => {
                if let Some(f) = cur_field
                    && let Ok(t) = e.decode()
                {
                    match f {
                        "title" => title.push_str(&t),
                        "link" => link.push_str(&t),
                        "pubDate" => pub_date.push_str(&t),
                        "description" => description.push_str(&t),
                        _ => {}
                    }
                }
            }
            Ok(Event::End(ref e)) => {
                if e.local_name().as_ref() == b"item" && in_item {
                    items.push(serde_json::json!({
                        "title": title,
                        "link": link,
                        "date": pub_date,
                        "summary": strip_html_collapse(&description, 400),
                    }));
                    in_item = false;
                    if items.len() >= 8 {
                        break;
                    }
                }
                cur_field = None;
            }
            Ok(Event::Eof) => break,
            Err(e) => return Err(e.to_string()),
            _ => {}
        }
        buf.clear();
    }
    Ok(items)
}

fn cmd_news() -> i32 {
    match fetch_bytes("https://archlinux.org/feeds/news/", 10).and_then(|b| parse_news_rss(&b)) {
        Ok(items) => out_json(&serde_json::json!({"items": items})),
        Err(e) => out_json(&serde_json::json!({"items": [], "error": e})),
    }
    0
}

fn is_readable(path: &Path) -> bool {
    let Ok(cpath) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: `cpath` is a valid NUL-terminated path string for `libc::access`.
    unsafe { libc::access(cpath.as_ptr(), libc::R_OK) == 0 }
}

fn walk_pacnew(dir: &Path, found: &mut Vec<serde_json::Value>) {
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    for entry in rd.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        let p = entry.path();
        if ft.is_dir() {
            walk_pacnew(&p, found);
            continue;
        }
        if !ft.is_file() {
            continue;
        }
        let Some(fname) = p.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let p_str = p.display().to_string();
        if let Some(orig) = p_str.strip_suffix(".caelestia-old") {
            let same = match (fs::read(&p), fs::read(orig)) {
                (Ok(a), Ok(b)) => a == b,
                _ => false,
            };
            if !same {
                let ctime = fs::metadata(&p).map(|m| m.ctime()).unwrap_or(0);
                found.push(serde_json::json!({
                    "path": p_str,
                    "original": orig,
                    "kind": "replaced",
                    "originalExists": Path::new(orig).exists(),
                    "date": ctime,
                    "readable": is_readable(&p),
                }));
            }
            continue;
        }
        if fname.ends_with(".pacnew") || fname.ends_with(".pacsave") {
            let Some((orig, kind)) = p_str.rsplit_once('.') else {
                continue;
            };
            let mtime = fs::metadata(&p).map(|m| m.mtime()).unwrap_or(0);
            let orig_exists = Path::new(orig).exists();
            let readable = is_readable(&p) && (!orig_exists || is_readable(Path::new(orig)));
            found.push(serde_json::json!({
                "path": p_str,
                "original": orig,
                "kind": kind,
                "originalExists": orig_exists,
                "date": mtime,
                "readable": readable,
            }));
        }
    }
}

fn cmd_pacnew() -> i32 {
    let mut found = Vec::new();
    walk_pacnew(Path::new("/etc"), &mut found);
    found.sort_by(|a, b| {
        let da = a.get("date").and_then(|v| v.as_i64()).unwrap_or(0);
        let db = b.get("date").and_then(|v| v.as_i64()).unwrap_or(0);
        db.cmp(&da)
    });
    out_json(&serde_json::Value::Array(found));
    0
}

const CRITICAL_FILES: [&str; 12] = [
    "pacman.conf",
    "fstab",
    "sudoers",
    "passwd",
    "group",
    "shadow",
    "gshadow",
    "crypttab",
    "mkinitcpio.conf",
    "locale.gen",
    "hosts",
    "makepkg.conf",
];

pub fn compute_pacdiff(orig: &str, p: &str, old_text: &str, new_text: &str) -> serde_json::Value {
    let old_lines: Vec<String> = old_text.lines().map(str::to_string).collect();
    let new_lines: Vec<String> = new_text.lines().map(str::to_string).collect();
    let old_norm: String = old_lines.iter().map(|l| format!("{l}\n")).collect();
    let new_norm: String = new_lines.iter().map(|l| format!("{l}\n")).collect();
    let diff_str = TextDiff::from_lines(&old_norm, &new_norm)
        .unified_diff()
        .context_radius(2)
        .header(orig, p)
        .to_string();
    let diff_lines: Vec<&str> = diff_str.lines().collect();
    let truncated = diff_lines.len() > 800;
    let shown = diff_lines.into_iter().take(800).collect::<Vec<_>>().join("\n");

    let settings = |lines: &[String]| -> Vec<String> {
        lines
            .iter()
            .map(|l| l.trim())
            .filter(|l| !l.is_empty() && !l.starts_with('#') && !l.starts_with(';'))
            .map(str::to_string)
            .collect()
    };
    let mine = settings(&old_lines);
    let theirs = settings(&new_lines);
    let lost: Vec<String> = mine
        .iter()
        .filter(|l| !theirs.contains(l))
        .take(200)
        .cloned()
        .collect();
    let added: Vec<String> = theirs
        .iter()
        .filter(|l| !mine.contains(l))
        .take(200)
        .cloned()
        .collect();
    let critical = Path::new(orig)
        .file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| CRITICAL_FILES.contains(&n));

    serde_json::json!({
        "diff": shown,
        "truncated": truncated,
        "lost": lost,
        "added": added,
        "critical": critical,
    })
}

fn cmd_pacdiff(args: &[String]) -> i32 {
    if args.is_empty() {
        eprintln!("usage: see caelestia-packages --help (pacdiff)");
        return 2;
    }
    let canon = match fs::canonicalize(&args[0]) {
        Ok(p) => p,
        Err(_) => PathBuf::from(&args[0]),
    };
    let p_str = canon.display().to_string();
    if !p_str.starts_with("/etc/")
        || (!p_str.ends_with(".pacnew")
            && !p_str.ends_with(".pacsave")
            && !p_str.ends_with(".caelestia-old"))
    {
        eprintln!("not a .pacnew/.pacsave under /etc");
        return 1;
    }
    let orig = p_str
        .strip_suffix(".caelestia-old")
        .or_else(|| p_str.rsplit_once('.').map(|(a, _)| a))
        .unwrap_or(&p_str);
    let new_text = match fs::read(&canon) {
        Ok(b) => String::from_utf8_lossy(&b).into_owned(),
        Err(e) => {
            out_json(&serde_json::json!({"error": e.to_string()}));
            return 0;
        }
    };
    let old_text = if Path::new(orig).exists() {
        match fs::read(orig) {
            Ok(b) => String::from_utf8_lossy(&b).into_owned(),
            Err(e) => {
                out_json(&serde_json::json!({"error": e.to_string()}));
                return 0;
            }
        }
    } else {
        String::new()
    };
    out_json(&compute_pacdiff(orig, &p_str, &old_text, &new_text));
    0
}

pub fn parse_cache_pkg_version(file_name: &str, pkg_name: &str) -> Option<String> {
    if file_name.ends_with(".sig") {
        return None;
    }
    let idx = file_name.rfind(".pkg.tar.")?;
    let ext = &file_name[idx + ".pkg.tar.".len()..];
    if ext.is_empty() || !ext.chars().all(|c| c.is_alphanumeric() || c == '_') {
        return None;
    }
    let stem = &file_name[..idx];
    let parts: Vec<&str> = stem.rsplitn(4, '-').collect();
    if parts.len() == 4 && parts[3] == pkg_name {
        Some(format!("{}-{}", parts[2], parts[1]))
    } else {
        None
    }
}

fn cmd_versions(alpm: &Alpm, opts: &HashMap<String, String>, args: &[String]) -> i32 {
    if args.is_empty() {
        eprintln!("usage: see caelestia-packages --help (versions)");
        return 2;
    }
    let name = &args[0];
    let lp = alpm.local_pkg(name);
    let inst_ver = lp.map(|p| alpm.pkg_version(p)).unwrap_or_default();
    let dirs: Vec<&str> = opts
        .get("CacheDir")
        .map(|s| s.split_whitespace().collect())
        .filter(|v: &Vec<&str>| !v.is_empty())
        .unwrap_or_else(|| vec!["/var/cache/pacman/pkg/"]);

    struct VerEntry {
        version: String,
        file: String,
        current: bool,
        date: i64,
    }
    let mut vers: Vec<VerEntry> = Vec::new();
    let prefix = format!("{name}-");
    for d in dirs {
        let Ok(rd) = fs::read_dir(d) else {
            continue;
        };
        for entry in rd.flatten() {
            let fname_os = entry.file_name();
            let Some(fname) = fname_os.to_str() else {
                continue;
            };
            if !fname.starts_with(&prefix) {
                continue;
            }
            if let Some(ver) = parse_cache_pkg_version(fname, name) {
                let path = entry.path();
                let date = fs::metadata(&path).map(|m| m.mtime()).unwrap_or(0);
                vers.push(VerEntry {
                    current: lp.is_some() && inst_ver == ver,
                    version: ver,
                    file: path.display().to_string(),
                    date,
                });
            }
        }
    }
    vers.sort_by(|a, b| {
        let cmp = alpm.vercmp(&b.version, &a.version);
        if cmp < 0 {
            std::cmp::Ordering::Less
        } else if cmp > 0 {
            std::cmp::Ordering::Greater
        } else {
            std::cmp::Ordering::Equal
        }
    });
    let out_vers: Vec<serde_json::Value> = vers
        .into_iter()
        .map(|v| {
            serde_json::json!({
                "version": v.version,
                "file": v.file,
                "current": v.current,
                "date": v.date,
            })
        })
        .collect();
    out_json(&serde_json::json!({
        "installed": inst_ver,
        "versions": out_vers,
    }));
    0
}

fn cmd_holds(opts: &HashMap<String, String>) -> i32 {
    let pkgs: Vec<&str> = opts
        .get("IgnorePkg")
        .map(|s| s.split_whitespace().collect())
        .unwrap_or_default();
    let groups: Vec<&str> = opts
        .get("IgnoreGroup")
        .map(|s| s.split_whitespace().collect())
        .unwrap_or_default();
    out_json(&serde_json::json!({
        "packages": pkgs,
        "groups": groups,
    }));
    0
}

fn cmd_restart(alpm: &Alpm) -> i32 {
    out_json(&serde_json::json!({"reasons": restart_needed(alpm)}));
    0
}

fn valid_pkgname(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    let ok_first = first.is_ascii_lowercase()
        || first.is_ascii_digit()
        || matches!(first, '@' | '_' | '+');
    ok_first
        && chars.all(|c| {
            c.is_ascii_lowercase()
                || c.is_ascii_digit()
                || matches!(c, '@' | '.' | '_' | '+' | '-')
        })
}

fn cmd_pkgbuild(args: &[String]) -> i32 {
    if args.is_empty() {
        eprintln!("usage: see caelestia-packages --help (pkgbuild)");
        return 2;
    }
    let name = &args[0];
    if !valid_pkgname(name) {
        out_json(&serde_json::json!({
            "name": name,
            "pkgbuild": "",
            "error": "Invalid package name.",
        }));
        return 0;
    }
    let mut d = serde_json::json!({
        "name": name,
        "packageBase": name,
        "version": "",
        "desc": "",
        "maintainer": "",
        "votes": 0,
        "popularity": 0,
        "outOfDate": false,
        "lastModified": 0,
        "url": "",
        "aurPage": format!("https://aur.archlinux.org/packages/{}", url_encode(name)),
        "pkgbuild": "",
        "truncated": false,
        "error": "",
    });
    let info_map = match aur_info(std::slice::from_ref(name)) {
        Ok(m) => m,
        Err(e) => {
            d["error"] = serde_json::json!(format!("Couldn't reach the AUR: {e}"));
            out_json(&d);
            return 0;
        }
    };
    let Some(r) = info_map.get(name) else {
        d["error"] = serde_json::json!(format!("Package '{name}' was not found on the AUR."));
        out_json(&d);
        return 0;
    };
    let pkgbase = r
        .get("PackageBase")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(name);
    let ood = r
        .get("OutOfDate")
        .is_some_and(|v| !v.is_null() && v.as_u64() != Some(0));
    d["packageBase"] = serde_json::json!(pkgbase);
    d["version"] = serde_json::json!(r.get("Version").and_then(|v| v.as_str()).unwrap_or(""));
    d["desc"] = serde_json::json!(r.get("Description").and_then(|v| v.as_str()).unwrap_or(""));
    d["maintainer"] = serde_json::json!(r.get("Maintainer").and_then(|v| v.as_str()).unwrap_or(""));
    d["votes"] = r.get("NumVotes").cloned().unwrap_or(serde_json::json!(0));
    d["popularity"] = r.get("Popularity").cloned().unwrap_or(serde_json::json!(0));
    d["outOfDate"] = serde_json::json!(ood);
    d["lastModified"] = r.get("LastModified").cloned().unwrap_or(serde_json::json!(0));
    d["url"] = serde_json::json!(r.get("URL").and_then(|v| v.as_str()).unwrap_or(""));
    d["aurPage"] = serde_json::json!(format!(
        "https://aur.archlinux.org/packages/{}",
        url_encode(pkgbase)
    ));

    let url = format!(
        "https://aur.archlinux.org/cgit/aur.git/snapshot/{}.tar.gz",
        url_encode(pkgbase)
    );
    let files = fetch_bytes(&url, 15).and_then(|raw| {
        let mut tar = Vec::new();
        // (recipes are small; a broken or hostile one doesn't fill the memory)
        flate2::read::GzDecoder::new(raw.as_slice())
            .take(32 << 20)
            .read_to_end(&mut tar)
            .map_err(|e| e.to_string())?;
        Ok(untar(&tar))
    });
    match files {
        Ok(files) if files.iter().any(|(n, _)| n == "PKGBUILD") => {
            let raw = &files.iter().find(|(n, _)| n == "PKGBUILD").unwrap().1;
            d["pkgbuild"] = serde_json::json!(String::from_utf8_lossy(&raw[..raw.len().min(RECIPE_MAX)]));
            d["truncated"] = serde_json::json!(raw.len() > RECIPE_MAX);
            let built = last_built(pkgbase);
            d["compared"] = serde_json::json!(built.is_some());
            d["files"] = serde_json::json!(recipe_files(&files, built.as_ref()));
        }
        Ok(_) => d["error"] = serde_json::json!("There is no PKGBUILD in this recipe."),
        Err(e) => d["error"] = serde_json::json!(format!("Couldn't fetch PKGBUILD: {e}")),
    }
    out_json(&d);
    0
}

const RECIPE_MAX: usize = 131072; // bytes shown of a file

/// The files of an AUR snapshot (a plain tar with one folder), without that folder.
fn untar(tar: &[u8]) -> Vec<(String, Vec<u8>)> {
    let field = |b: &[u8]| String::from_utf8_lossy(b.split(|c| *c == 0).next().unwrap_or_default()).into_owned();
    let mut out = Vec::new();
    let mut at = 0;
    while let Some(head) = tar.get(at..at + 512) {
        if head[0] == 0 {
            break;
        }
        let Ok(size) = usize::from_str_radix(field(&head[124..136]).trim(), 8) else {
            break;
        };
        let (name, prefix) = (field(&head[..100]), field(&head[345..500]));
        let path = if prefix.is_empty() { name } else { format!("{prefix}/{name}") };
        let Some(end) = (at + 512).checked_add(size) else {
            break;
        };
        let Some(data) = tar.get(at + 512..end) else {
            break;
        };
        let inside = path.split_once('/').map_or("", |(_, p)| p);
        match head[156] {
            b'0' | 0 if !inside.is_empty() => out.push((inside.to_string(), data.to_vec())),
            // (a link: what it points to)
            b'2' if !inside.is_empty() => {
                out.push((inside.to_string(), format!("-> {}", field(&head[157..257])).into_bytes()))
            }
            _ => {}
        }
        at = end.div_ceil(512) * 512;
    }
    out
}

/// The recipe as paru built it last: the files of its clone's last commit. None: never built here.
fn last_built(pkgbase: &str) -> Option<HashMap<String, Vec<u8>>> {
    let cache = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".cache"));
    let dir = cache.join("paru/clone").join(pkgbase);
    if !dir.join(".git").is_dir() {
        return None;
    }
    let git = |args: &[&str]| -> Option<Vec<u8>> {
        let out = Command::new("git")
            .arg("-C")
            .arg(&dir)
            .args(args)
            .stderr(Stdio::null())
            .output()
            .ok()?;
        out.status.success().then_some(out.stdout)
    };
    let names = git(&["ls-tree", "-r", "-z", "--name-only", "HEAD"])?;
    let mut files = HashMap::new();
    for name in names.split(|c| *c == 0).filter(|n| !n.is_empty()).take(200) {
        let name = String::from_utf8_lossy(name).into_owned();
        if let Some(data) = git(&["show", &format!("HEAD:{name}")]) {
            files.insert(name, data);
        }
    }
    (!files.is_empty()).then_some(files)
}

/// What there is to read of a recipe: PKGBUILD, then the install script (it runs as root), then
/// the rest; each with what changed since `built`.
fn recipe_files(files: &[(String, Vec<u8>)], built: Option<&HashMap<String, Vec<u8>>>) -> Vec<serde_json::Value> {
    let hidden = |n: &str| matches!(n, ".SRCINFO" | ".gitignore" | ".gitattributes" | ".nvchecker.toml");
    let text = |b: &[u8]| -> Option<String> {
        let cut = &b[..b.len().min(RECIPE_MAX)];
        (!cut.contains(&0)).then(|| String::from_utf8_lossy(cut).into_owned())
    };
    let rank = |n: &str| match n {
        "PKGBUILD" => 0,
        n if n.ends_with(".install") => 1,
        _ => 2,
    };
    let mut all: Vec<(&str, Option<&[u8]>)> = files
        .iter()
        .filter(|(n, _)| !hidden(n))
        .map(|(n, d)| (n.as_str(), Some(d.as_slice())))
        .collect();
    if let Some(old) = built {
        for name in old.keys() {
            if !hidden(name) && !files.iter().any(|(n, _)| n == name) {
                all.push((name, None));
            }
        }
    }
    all.sort_by_key(|(n, _)| (rank(n), *n));
    all.into_iter()
        .take(60)
        .map(|(name, data)| {
            let was = built.and_then(|b| b.get(name)).map(Vec::as_slice);
            let state = match (data, was) {
                (None, _) => "removed",
                (_, _) if built.is_none() => "",
                (Some(_), None) => "new",
                (Some(a), Some(b)) if a == b => "same",
                _ => "changed",
            };
            let diff = match (state, data.and_then(text), was.and_then(text)) {
                ("changed", Some(new), Some(old)) => TextDiff::from_lines(&old, &new)
                    .unified_diff()
                    .context_radius(3)
                    .to_string(),
                _ => String::new(),
            };
            let shown = data.or(was).unwrap_or_default();
            serde_json::json!({
                "name": name,
                "state": state,
                "text": text(shown).unwrap_or_default(),
                "binary": text(shown).is_none(),
                "truncated": shown.len() > RECIPE_MAX,
                "diff": diff,
            })
        })
        .collect()
}

fn self_test() -> i32 {
    let (opts, repos) = parse_pacman_conf_str(
        "[options]\nIgnorePkg = linux\nIgnorePkg = mesa\n[core]\n[extra]\n",
    );
    if opts.get("IgnorePkg").map(String::as_str) != Some("linux mesa")
        || repos != vec!["core", "extra"]
    {
        eprintln!("pacman_conf self-test failed");
        return 1;
    }
    match open_alpm() {
        Ok((alpm, _)) => {
            if alpm.vercmp("2.0-1", "1.0-1") <= 0 || alpm.vercmp("1.0-1", "1.0-1") != 0 {
                eprintln!("vercmp self-test failed");
                return 1;
            }
        }
        Err(e) => {
            eprintln!("libalpm self-test failed: {e}");
            return 1;
        }
    }
    let diff = compute_pacdiff("/etc/hosts", "/etc/hosts.pacnew", "a\n", "a\nb\n");
    if diff.get("critical").and_then(|v| v.as_bool()) != Some(true)
        || diff.get("added").and_then(|v| v.as_array()).map(Vec::len) != Some(1)
    {
        eprintln!("pacdiff self-test failed");
        return 1;
    }
    println!("{{\"selfTest\":\"ok\"}}");
    0
}

pub fn run(args: &[String]) -> i32 {
    if args.is_empty() {
        eprintln!("{USAGE}");
        return 2;
    }
    if args[0] == "--self-test" {
        return self_test();
    }
    if args[0] == "--help" || args[0] == "-h" {
        eprintln!("{USAGE}");
        return 2;
    }
    let cmd = args[0].as_str();
    match cmd {
        "holds" => {
            let (opts, _) = pacman_conf();
            cmd_holds(&opts)
        }
        "news" => cmd_news(),
        "pacnew" => cmd_pacnew(),
        "pacdiff" => cmd_pacdiff(&args[1..]),
        "pkgbuild" => cmd_pkgbuild(&args[1..]),
        "search" | "info" | "installed" | "popular" | "updates" | "versions" | "restart" => {
            let (alpm, opts) = match open_alpm() {
                Ok(v) => v,
                Err(e) => {
                    eprintln!("{e}");
                    return 1;
                }
            };
            match cmd {
                "search" => cmd_search(&alpm, &args[1..]),
                "info" => cmd_info(&alpm, &opts, &args[1..]),
                "installed" => cmd_installed(&alpm, &opts),
                "popular" => cmd_popular(&alpm),
                "updates" => cmd_updates(&alpm, &opts),
                "versions" => cmd_versions(&alpm, &opts, &args[1..]),
                "restart" => cmd_restart(&alpm),
                _ => 2,
            }
        }
        _ => {
            eprintln!("{USAGE}");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pacman_conf_concatenates_ignores_and_lists_repos() {
        let conf = "
# comment
[options]
HoldPkg = pacman glibc
IgnorePkg = foo bar # inline comment
IgnorePkg = baz
IgnoreGroup = base-devel
[cachyos-v3]
Include = /etc/pacman.d/cachyos-v3-mirrorlist
[core]
";
        let (opts, repos) = parse_pacman_conf_str(conf);
        assert_eq!(opts.get("IgnorePkg").map(String::as_str), Some("foo bar baz"));
        assert_eq!(opts.get("IgnoreGroup").map(String::as_str), Some("base-devel"));
        assert_eq!(repos, vec!["cachyos-v3", "core"]);
    }

    #[test]
    fn cache_pkg_version_extracts_correctly() {
        assert_eq!(
            parse_cache_pkg_version("bash-5.3.20-2-x86_64_v3.pkg.tar.zst", "bash"),
            Some("5.3.20-2".to_string())
        );
        assert_eq!(
            parse_cache_pkg_version("python-pyqt5-5.15.11-2-x86_64.pkg.tar.zst", "python-pyqt5"),
            Some("5.15.11-2".to_string())
        );
        assert_eq!(
            parse_cache_pkg_version("python-pyqt5-sip-12.15-1-x86_64.pkg.tar.zst", "python-pyqt5"),
            None
        );
        assert_eq!(
            parse_cache_pkg_version("bash-5.3.20-2-x86_64.pkg.tar.zst.sig", "bash"),
            None
        );
    }

    #[test]
    fn updates_parser_matches_pacman_lines() {
        let txt = "bash 5.3.19-1 -> 5.3.20-2\n[ignored]\nmesa 24.1-1 -> 24.2-1\n";
        let parsed = parse_updates(txt);
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0]["name"], "bash");
        assert_eq!(parsed[0]["from"], "5.3.19-1");
        assert_eq!(parsed[0]["to"], "5.3.20-2");
    }

    #[test]
    fn pacdiff_computes_lost_added_and_critical() {
        let d = compute_pacdiff(
            "/etc/fstab",
            "/etc/fstab.pacnew",
            "# cmt\nUUID=111 / ext4 defaults 0 1\nkeep=yes\n",
            "; comment\nkeep=yes\nadded=true\n",
        );
        assert_eq!(d["critical"], true);
        assert_eq!(d["lost"], serde_json::json!(["UUID=111 / ext4 defaults 0 1"]));
        assert_eq!(d["added"], serde_json::json!(["added=true"]));
        assert!(d["diff"].as_str().unwrap().contains("-UUID=111"));
        assert!(d["diff"].as_str().unwrap().contains("+added=true"));
    }

    #[test]
    fn recipe_files_say_what_changed() {
        let entry = |name: &str, kind: u8, data: &[u8]| {
            let mut h = vec![0u8; 512];
            h[..name.len()].copy_from_slice(name.as_bytes());
            h[124..135].copy_from_slice(format!("{:011o}", data.len()).as_bytes());
            h[156] = kind;
            h.extend_from_slice(data);
            h.resize(h.len().div_ceil(512) * 512, 0);
            h
        };
        let mut tar = entry("pax_global_header", b'g', b"52 comment=abc\n");
        tar.extend(entry("demo/", b'5', b""));
        tar.extend(entry("demo/.SRCINFO", b'0', b"x"));
        tar.extend(entry("demo/fix.patch", b'0', b"p\n"));
        tar.extend(entry("demo/demo.install", b'0', b"post_install() { rm x; }\n"));
        tar.extend(entry("demo/PKGBUILD", b'0', b"pkgver=2\nsame\n"));
        tar.extend(vec![0u8; 1024]);
        let files = untar(&tar);
        assert_eq!(files.len(), 4);
        // cut short anywhere: no crash
        for n in 0..tar.len() {
            untar(&tar[..n]);
        }

        let names = |v: &[serde_json::Value]| -> Vec<String> {
            v.iter().map(|f| format!("{}:{}", f["name"].as_str().unwrap(), f["state"].as_str().unwrap())).collect()
        };
        assert_eq!(names(&recipe_files(&files, None)), ["PKGBUILD:", "demo.install:", "fix.patch:"]);
        let built = HashMap::from([
            ("PKGBUILD".to_string(), b"pkgver=1\nsame\n".to_vec()),
            ("fix.patch".to_string(), b"p\n".to_vec()),
            ("old.patch".to_string(), b"o\n".to_vec()),
        ]);
        let v = recipe_files(&files, Some(&built));
        assert_eq!(names(&v), ["PKGBUILD:changed", "demo.install:new", "fix.patch:same", "old.patch:removed"]);
        let diff = v[0]["diff"].as_str().unwrap();
        assert!(diff.contains("-pkgver=1") && diff.contains("+pkgver=2"));
    }

    #[test]
    fn rss_and_appstream_parsing() {
        let rss = br#"<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0"><channel><item>
<title>Manual intervention needed</title>
<link>https://archlinux.org/news/test/</link>
<pubDate>Sun, 01 Dec 2026 00:00:00 +0000</pubDate>
<description>&lt;p&gt;Run &lt;code&gt;pacman -Syu&lt;/code&gt; &amp;amp; reboot.&lt;/p&gt;</description>
</item></channel></rss>"#;
        let items = parse_news_rss(rss).unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["summary"], "Run pacman -Syu & reboot.");

        let xml = br#"<?xml version="1.0" encoding="utf-8"?>
<components><component type="desktop-application">
  <id>org.example.App.desktop</id>
  <name>Example App</name>
  <name xml:lang="tr">Ornek</name>
  <summary>Nice summary</summary>
  <pkgname>example-app</pkgname>
  <developer><name>Should Not Override</name></developer>
  <icon type="stock">example-icon</icon>
  <categories><category>Utility</category></categories>
  <keywords><keyword>tool</keyword><keyword xml:lang="fr">outil</keyword></keywords>
</component></components>"#;
        let mut apps = HashMap::new();
        appstream::parse_appstream_reader(std::io::BufReader::new(&xml[..]), &mut apps);
        let entry = &apps["example-app"][0];
        assert_eq!(entry.id, "org.example.App");
        assert_eq!(entry.name, "Example App");
        assert_eq!(entry.summary, "Nice summary");
        assert_eq!(entry.icon, "example-icon");
        assert_eq!(entry.categories, vec!["Utility"]);
        assert_eq!(entry.keywords, vec!["tool"]);
    }

    #[test]
    fn libalpm_vercmp_and_word_prefix() {
        assert!(contains_word_prefix("obs studio broadcaster", "obs"));
        assert!(!contains_word_prefix("blobby studio", "obs"));
        if let Ok((alpm, _)) = open_alpm() {
            assert!(alpm.vercmp("1:2.0-1", "9.0-1") > 0);
            assert!(alpm.local_pkg("bash").is_some());
        }
    }
}
