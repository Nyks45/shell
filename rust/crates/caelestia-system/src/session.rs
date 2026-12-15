//! Session selector and launcher for Caelestia's login manager (`caelestia-session`).

use std::collections::{HashMap, HashSet};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::Serialize;

const SESSION_DIRS: [&str; 2] = [
    "/usr/local/share/wayland-sessions",
    "/usr/share/wayland-sessions",
];

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct SessionEntry {
    id: String,
    name: String,
    exec: String,
    desktop_names: String,
    #[serde(rename = "type")]
    stype: String,
}

fn state_file() -> PathBuf {
    let base = std::env::var_os("XDG_STATE_HOME")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| crate::home_dir().join(".local/state"));
    base.join("caelestia/dm-session")
}

fn which_exec(prog: &str) -> bool {
    let p = Path::new(prog);
    if p.components().count() > 1 {
        return fs::metadata(p)
            .map(|m| m.is_file() && (m.permissions().mode() & 0o111) != 0)
            .unwrap_or(false);
    }
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    std::env::split_paths(&path_var).any(|dir| {
        fs::metadata(dir.join(prog))
            .map(|m| m.is_file() && (m.permissions().mode() & 0o111) != 0)
            .unwrap_or(false)
    })
}

fn is_hyprland_session(exec_cmd: &str) -> bool {
    let Some(parts) = shlex::split(exec_cmd) else {
        return false;
    };
    let prog = parts
        .first()
        .and_then(|s| Path::new(s).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("");
    if prog == "start-hyprland" || prog == "Hyprland" {
        return true;
    }
    prog == "uwsm"
        && parts[1..]
            .iter()
            .any(|p| p.to_ascii_lowercase().contains("hyprland"))
}

fn parse_desktop_file(path: &Path) -> Option<SessionEntry> {
    let content = fs::read_to_string(path).ok()?;
    let mut in_entry = false;
    let mut data: HashMap<String, String> = HashMap::new();
    for raw in content.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            if in_entry {
                break;
            }
            in_entry = line == "[Desktop Entry]";
            continue;
        }
        if !in_entry {
            continue;
        }
        if let Some((k, v)) = line.split_once('=') {
            data.entry(k.trim().to_string())
                .or_insert_with(|| v.trim().to_string());
        }
    }

    if data
        .get("Hidden")
        .is_some_and(|v| v.eq_ignore_ascii_case("true"))
        || data
            .get("NoDisplay")
            .is_some_and(|v| v.eq_ignore_ascii_case("true"))
    {
        return None;
    }

    let exec_cmd = data.get("Exec").cloned().unwrap_or_default();
    if exec_cmd.is_empty() || !is_hyprland_session(&exec_cmd) {
        return None;
    }
    if let Some(try_exec) = data.get("TryExec")
        && !try_exec.is_empty()
        && !which_exec(try_exec)
    {
        return None;
    }

    let id = path.file_name()?.to_string_lossy().into_owned();
    let stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| id.clone());
    let name = data
        .get("Name")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or(stem);
    let desktop_names: Vec<&str> = data
        .get("DesktopNames")
        .map(|s| s.split(';').filter(|p| !p.is_empty()).collect())
        .unwrap_or_default();
    let desktop_joined = if desktop_names.is_empty() {
        name.clone()
    } else {
        desktop_names.join(":")
    };

    Some(SessionEntry {
        id,
        name,
        exec: exec_cmd,
        desktop_names: desktop_joined,
        stype: "wayland".to_string(),
    })
}

fn list_sessions() -> Vec<SessionEntry> {
    let mut seen = HashSet::new();
    let mut sessions = Vec::new();
    for dir in SESSION_DIRS {
        let Ok(entries) = fs::read_dir(dir) else {
            continue;
        };
        let mut paths: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("desktop"))
            .collect();
        paths.sort();
        for p in paths {
            let Some(name) = p.file_name().map(|n| n.to_string_lossy().into_owned()) else {
                continue;
            };
            if seen.contains(&name) {
                continue;
            }
            if let Some(parsed) = parse_desktop_file(&p) {
                seen.insert(name);
                sessions.push(parsed);
            }
        }
    }
    sessions.sort_by(|a, b| {
        let a_pri = u8::from(a.id != "hyprland.desktop");
        let b_pri = u8::from(b.id != "hyprland.desktop");
        a_pri
            .cmp(&b_pri)
            .then_with(|| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()))
    });
    sessions
}

fn read_current(sessions: &[SessionEntry]) -> String {
    let chosen = fs::read_to_string(state_file())
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if sessions.iter().any(|s| s.id == chosen) {
        return chosen;
    }
    if sessions.iter().any(|s| s.id == "hyprland.desktop") {
        return "hyprland.desktop".to_string();
    }
    sessions
        .first()
        .map(|s| s.id.clone())
        .unwrap_or_else(|| "hyprland.desktop".to_string())
}

fn strip_field_codes(cmd: &str) -> String {
    let mut out = String::with_capacity(cmd.len());
    let mut chars = cmd.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '%'
            && let Some(&next) = chars.peek()
            && matches!(
                next,
                'f' | 'F' | 'u' | 'U' | 'd' | 'D' | 'n' | 'N' | 'i' | 'c' | 'k' | 'v' | 'm'
            )
        {
            chars.next();
            continue;
        }
        out.push(c);
    }
    out.trim().to_string()
}

fn build_exec_line(exec_cmd: &str) -> String {
    let mut parts = shlex::split(exec_cmd).unwrap_or_default();
    let mut prog = parts
        .first()
        .and_then(|s| Path::new(s).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_string();
    if prog != "start-hyprland" && prog != "Hyprland" {
        parts = vec!["/usr/bin/start-hyprland".to_string()];
        prog = "start-hyprland".to_string();
    }
    let mut final_cmd = exec_cmd.to_string();
    if (prog == "start-hyprland" || prog == "Hyprland")
        && !parts.iter().any(|p| p == "--locked-cmd")
    {
        let boot_splash = "/usr/lib/caelestia/caelestia-boot-splash";
        let shell_run = "/usr/lib/caelestia/caelestia-shell-run";
        let has_splash = fs::metadata(boot_splash)
            .map(|m| m.is_file() && (m.permissions().mode() & 0o111) != 0)
            .unwrap_or(false);
        let has_supervisor = fs::metadata(shell_run)
            .map(|m| m.is_file() && (m.permissions().mode() & 0o111) != 0)
            .unwrap_or(false);
        let shell_exec = if has_supervisor {
            format!("exec {shell_run}")
        } else {
            "exec qs -c caelestia -n".to_string()
        };
        let locked_cmd = if has_splash {
            format!("{boot_splash} & {shell_exec}")
        } else if has_supervisor {
            shell_exec
        } else {
            "qs -c caelestia -n".to_string()
        };
        if prog == "start-hyprland" && !parts.iter().any(|p| p == "--") {
            parts.push("--".to_string());
        }
        parts.push("--locked-cmd".to_string());
        parts.push(locked_cmd);
        final_cmd = parts
            .iter()
            .map(|p| {
                shlex::try_quote(p)
                    .map(|c| c.into_owned())
                    .unwrap_or_else(|_| p.clone())
            })
            .collect::<Vec<_>>()
            .join(" ");
    }
    format!("export PATH=\"$HOME/.local/bin:$PATH\"; exec {final_cmd}")
}

fn exec_session(exec_cmd: &str, managed_lock_env: Option<&[(&str, String)]>) -> i32 {
    let shell_cmd = build_exec_line(exec_cmd);
    let mut cmd = Command::new("/bin/sh");
    cmd.arg0("/bin/sh");
    cmd.args(["-l", "-c", &shell_cmd]);
    if let Some(vars) = managed_lock_env {
        for (k, v) in vars {
            cmd.env(k, v);
        }
    }
    if needs_managed_lock(exec_cmd) {
        cmd.env("CAELESTIA_MANAGED_LOCK", "1");
    }
    let err = cmd.exec();
    eprintln!("caelestia-session: exec /bin/sh failed: {err}");
    1
}

fn needs_managed_lock(exec_cmd: &str) -> bool {
    let parts = shlex::split(exec_cmd).unwrap_or_default();
    let prog = parts
        .first()
        .and_then(|s| Path::new(s).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("");
    !parts.iter().any(|p| p == "--locked-cmd")
        || (prog != "start-hyprland" && prog != "Hyprland")
}

fn cmd_set(session_id: &str) -> i32 {
    let clean = Path::new(session_id.trim())
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("");
    if clean.is_empty() {
        return 1;
    }
    let sf = state_file();
    if let Some(parent) = sf.parent()
        && fs::create_dir_all(parent).is_err()
    {
        return 1;
    }
    let tmp = sf.with_file_name(format!(
        "{}.tmp",
        sf.file_name().and_then(|n| n.to_str()).unwrap_or("dm")
    ));
    if fs::write(&tmp, format!("{clean}\n")).is_err() || fs::rename(&tmp, &sf).is_err() {
        let _ = fs::remove_file(&tmp);
        return 1;
    }
    0
}

fn cmd_launch() -> i32 {
    let sessions = list_sessions();
    if sessions.is_empty() {
        let vars = vec![
            ("CAELESTIA_BOOT_LOCK", "1".to_string()),
            (
                "XDG_SESSION_TYPE",
                std::env::var("XDG_SESSION_TYPE").unwrap_or_else(|_| "wayland".to_string()),
            ),
            (
                "XDG_CURRENT_DESKTOP",
                std::env::var("XDG_CURRENT_DESKTOP").unwrap_or_else(|_| "Hyprland".to_string()),
            ),
            (
                "XDG_SESSION_DESKTOP",
                std::env::var("XDG_SESSION_DESKTOP").unwrap_or_else(|_| "Hyprland".to_string()),
            ),
        ];
        return exec_session("/usr/bin/start-hyprland", Some(&vars));
    }
    let current_id = read_current(&sessions);
    let sess = sessions
        .iter()
        .find(|s| s.id == current_id)
        .unwrap_or(&sessions[0]);
    let stem = sess.id.strip_suffix(".desktop").unwrap_or(&sess.id);
    let first_desktop = sess
        .desktop_names
        .split(':')
        .next()
        .filter(|s| !s.is_empty())
        .unwrap_or(stem);
    let vars = vec![
        ("DESKTOP_SESSION", stem.to_string()),
        ("XDG_SESSION_DESKTOP", first_desktop.to_string()),
        ("XDG_CURRENT_DESKTOP", sess.desktop_names.clone()),
        ("XDG_SESSION_TYPE", sess.stype.clone()),
        ("CAELESTIA_BOOT_LOCK", "1".to_string()),
    ];
    let clean_exec = strip_field_codes(&sess.exec);
    exec_session(&clean_exec, Some(&vars))
}

pub fn run(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        if !is_hyprland_session("/usr/bin/start-hyprland")
            || is_hyprland_session("/usr/bin/sway")
            || strip_field_codes("start-hyprland %U") != "start-hyprland"
        {
            eprintln!("caelestia-session self-test failed");
            return 1;
        }
        println!("{{\"selfTest\":\"ok\"}}");
        return 0;
    }
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["list"] => {
            let sessions = list_sessions();
            let current = read_current(&sessions);
            println!(
                "{}",
                serde_json::json!({ "current": current, "sessions": sessions })
            );
            0
        }
        ["set", id] => cmd_set(id),
        [] => cmd_launch(),
        _ => {
            eprintln!("usage: caelestia-session [list | set <desktop-id>]");
            2
        }
    }
}
