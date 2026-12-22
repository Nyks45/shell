use std::collections::{BTreeMap, HashMap, HashSet};
use std::env;
use std::ffi::CString;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::fd::AsRawFd;
use std::os::unix::fs::symlink;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde_json::Value;

use crate::scan::home_dir;

static SIGNALLED: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_cancel(_sig: libc::c_int) {
    SIGNALLED.store(true, Ordering::SeqCst);
}

#[derive(Clone)]
struct Ctx {
    lib: PathBuf,
    we: PathBuf,
    workshop: PathBuf,
    defaults: PathBuf,
    state: PathBuf,
    current: PathBuf,
    pidfile: PathBuf,
    gui_state: PathBuf,
    settings: PathBuf,
    saver: bool,
    own_only: bool,
}

impl Ctx {
    fn from_env(cmd: &str) -> Self {
        let home = home_dir();
        let lib = env::var_os("LIVE_WALLPAPER_LIBRARY")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/share/caelestia/wallpaper-engine"));
        let steam = env::var_os("STEAM_DIR")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/share/Steam"));
        let we = steam.join("steamapps/common/wallpaper_engine");
        let workshop = steam.join("steamapps/workshop/content/431960");
        let defaults = we.join("projects/defaultprojects");
        let xdg_state = env::var_os("XDG_STATE_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/state"));
        let mut state = xdg_state.join("live-wallpaper");
        let is_ss_cmd = matches!(cmd, "screensaver-start" | "screensaver-stop");
        let saver = is_ss_cmd || !env::var("LIVE_WALLPAPER_SCREENSAVER").unwrap_or_default().is_empty();
        let own_only =
            is_ss_cmd || !env::var("LIVE_WALLPAPER_OWN_ONLY").unwrap_or_default().is_empty();
        if saver {
            state = state.join("screensaver");
        }
        let current = state.join("current");
        let pidfile = state.join("pid");
        let gui_state = home.join(".config/Linux Wallpaper Engine/active-wallpapers.json");
        let xdg_cfg = env::var_os("XDG_CONFIG_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".config"));
        let settings = xdg_cfg.join("caelestia/live-wallpaper.json");
        let _ = fs::create_dir_all(&state);
        Self {
            lib,
            we,
            workshop,
            defaults,
            state,
            current,
            pidfile,
            gui_state,
            settings,
            saver,
            own_only,
        }
    }
}

fn die(msg: &str) -> ! {
    let _ = Command::new("notify-send")
        .args(["-a", "Live wallpaper", "Live wallpaper", msg])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    eprintln!("live-wallpaper: {msg}");
    std::process::exit(1);
}

fn resolve_wall(ctx: &Ctx, arg: &str) -> Option<PathBuf> {
    let p = Path::new(arg);
    if p.is_dir() {
        return fs::canonicalize(p).ok();
    }
    [
        ctx.lib.join("workshop").join(arg),
        ctx.lib.join("projects/defaultprojects").join(arg),
        ctx.workshop.join(arg),
        ctx.defaults.join(arg),
    ]
    .into_iter()
    .find(|cand| cand.is_dir())
}

fn format_now() -> String {
    // SAFETY: localtime_r + strftime on current time_t.
    unsafe {
        let mut t: libc::time_t = 0;
        libc::time(&mut t);
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&t, &mut tm).is_null() {
            return "1970-01-01 00:00:00".into();
        }
        let mut buf = [0u8; 32];
        let fmt = c"%Y-%m-%d %H:%M:%S";
        let n = libc::strftime(buf.as_mut_ptr().cast(), buf.len(), fmt.as_ptr(), &tm);
        String::from_utf8_lossy(&buf[..n]).into_owned()
    }
}

fn log_event(ctx: &Ctx, msg: &str) {
    let mut chain = Vec::new();
    // SAFETY: POSIX getppid().
    let mut p = unsafe { libc::getppid() };
    for _ in 0..3 {
        if p <= 1 {
            break;
        }
        if let Ok(raw) = fs::read(format!("/proc/{p}/cmdline")) {
            let s: String = raw
                .into_iter()
                .map(|b| if b == 0 || b == b'\n' { b' ' } else { b })
                .map(char::from)
                .take(80)
                .collect();
            chain.push(s);
        }
        let next_ppid = fs::read_to_string(format!("/proc/{p}/stat"))
            .ok()
            .and_then(|st| {
                st.rsplit_once(')')
                    .and_then(|(_, rest)| rest.split_whitespace().nth(1))
                    .and_then(|n| n.parse::<libc::pid_t>().ok())
            })
            .unwrap_or(1);
        p = next_ppid;
    }
    let who = if chain.is_empty() {
        "?".into()
    } else {
        chain.join(" < ")
    };
    let own_tag = if ctx.own_only { " [own only]" } else { "" };
    let line = format!("{} {msg} ({who}){own_tag}\n", format_now());
    let _ = fs::create_dir_all(&ctx.state);
    let ev = ctx.state.join("events.log");
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&ev) {
        let _ = f.write_all(line.as_bytes());
    }
    if let Ok(text) = fs::read_to_string(&ev) {
        let lines: Vec<&str> = text.lines().collect();
        if lines.len() > 500 {
            let tail = lines[lines.len() - 500..].join("\n") + "\n";
            let tmp = ctx.state.join("events.log.tmp");
            if fs::write(&tmp, tail).is_ok() {
                let _ = fs::rename(&tmp, &ev);
            }
        }
    }
}

fn session_renderer(pid: i32) -> bool {
    if pid <= 0 {
        return false;
    }
    let Ok(comm) = fs::read_to_string(format!("/proc/{pid}/comm")) else {
        return false;
    };
    if comm.trim() != "linux-wallpaper" {
        return false;
    }
    if let Ok(sig) = env::var("HYPRLAND_INSTANCE_SIGNATURE")
        && !sig.is_empty()
    {
        let Ok(env_bytes) = fs::read(format!("/proc/{pid}/environ")) else {
            return false;
        };
        let target = format!("HYPRLAND_INSTANCE_SIGNATURE={sig}");
        return env_bytes
            .split(|&b| b == 0)
            .any(|entry| entry == target.as_bytes());
    }
    true
}

fn own_pid(ctx: &Ctx) -> Option<i32> {
    let text = fs::read_to_string(&ctx.pidfile).ok()?;
    let pid: i32 = text.trim().parse().ok()?;
    session_renderer(pid).then_some(pid)
}

fn renderer_ready(pid: i32) -> bool {
    let Ok(raw) = fs::read(format!("/proc/{pid}/cmdline")) else {
        return false;
    };
    let parts: Vec<String> = raw
        .split(|&b| b == 0)
        .filter(|s| !s.is_empty())
        .map(|s| String::from_utf8_lossy(s).into_owned())
        .collect();
    for (i, arg) in parts.iter().enumerate() {
        if arg == "--screenshot" {
            return parts
                .get(i + 1)
                .map(|p| fs::metadata(p).map(|m| m.len() > 0).unwrap_or(false))
                .unwrap_or(false);
        }
    }
    !parts.is_empty()
}

fn desktop_renderer_pids() -> Vec<i32> {
    let mut out = Vec::new();
    let Ok(rd) = fs::read_dir("/proc") else {
        return out;
    };
    for entry in rd.flatten() {
        let name = entry.file_name();
        let s = name.to_string_lossy();
        let Ok(pid) = s.parse::<i32>() else {
            continue;
        };
        if !session_renderer(pid) {
            continue;
        }
        let is_ss = fs::read(format!("/proc/{pid}/environ"))
            .map(|b| {
                b.split(|&c| c == 0)
                    .any(|e| e == b"LIVE_WALLPAPER_SCREENSAVER=1")
            })
            .unwrap_or(false);
        if !is_ss {
            out.push(pid);
        }
    }
    out
}

fn kill_sig(pid: i32, sig: i32) {
    // SAFETY: sending POSIX signal to known PID.
    unsafe {
        libc::kill(pid, sig);
    }
}

fn pid_alive(pid: i32) -> bool {
    // SAFETY: kill(pid, 0) checks process existence.
    unsafe { libc::kill(pid, 0) == 0 }
}

/// Whether PID runs: a crashed child stays in /proc as a zombie until it's waited for.
fn running(pid: i32) -> bool {
    fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|s| {
        s.rsplit_once(')')
            .is_some_and(|(_, rest)| !matches!(rest.trim_start().chars().next(), Some('Z' | 'X') | None))
    })
}

fn stop_renderers(ctx: &Ctx) {
    if let Some(pid) = own_pid(ctx) {
        log_event(ctx, &format!("stop: renderer {pid}"));
        kill_sig(pid, libc::SIGTERM);
        kill_sig(pid, libc::SIGCONT);
        for _ in 0..100 {
            if !pid_alive(pid) {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        // Hung: it would stay under the next one, and keep the graphics busy
        if session_renderer(pid) {
            log_event(ctx, &format!("renderer {pid} did not exit after SIGTERM"));
            kill_sig(pid, libc::SIGKILL);
        }
    } else if !ctx.own_only {
        let pids = desktop_renderer_pids();
        if !pids.is_empty() {
            let joined = pids
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join(" ");
            log_event(
                ctx,
                &format!("stop: renderers in this session without a pid file ({joined})"),
            );
            for &p in &pids {
                kill_sig(p, libc::SIGTERM);
                kill_sig(p, libc::SIGCONT);
            }
            for _ in 0..100 {
                if !pids.iter().any(|&p| pid_alive(p)) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    }
    let _ = fs::remove_file(&ctx.pidfile);
    let _ = fs::remove_file(ctx.state.join("ready.bmp"));
}

fn signal_renderers(ctx: &Ctx, sig: i32) {
    if let Some(pid) = own_pid(ctx) {
        kill_sig(pid, sig);
    } else if !ctx.own_only {
        for pid in desktop_renderer_pids() {
            kill_sig(pid, sig);
        }
    }
}

fn signal_coverage(ctx: &Ctx, sig: i32) {
    if env::var("HYPRLAND_INSTANCE_SIGNATURE")
        .unwrap_or_default()
        .is_empty()
    {
        return;
    }
    let Some(pid) = own_pid(ctx) else {
        return;
    };
    let Ok(status) = fs::read_to_string(format!("/proc/{pid}/status")) else {
        return;
    };
    let Some(hex_str) = status
        .lines()
        .find_map(|l| l.strip_prefix("SigCgt:"))
        .map(str::trim)
    else {
        return;
    };
    let Ok(caught) = u64::from_str_radix(hex_str, 16) else {
        return;
    };
    if sig <= 0 || sig > 64 {
        return;
    }
    if caught & (1u64 << (sig - 1)) != 0 {
        kill_sig(pid, sig);
    }
}

fn rotate_renderer_log(ctx: &Ctx) {
    for i in [2u8, 1u8] {
        let src = ctx.state.join(format!("log.{i}"));
        let dst = ctx.state.join(format!("log.{}", i + 1));
        if src.is_file() {
            let _ = fs::rename(src, dst);
        }
    }
    let log = ctx.state.join("log");
    if log.is_file() {
        let _ = fs::rename(log, ctx.state.join("log.1"));
    }
}

fn is_digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

fn prepare_transition(ctx: &Ctx, transition: &str) {
    if !is_digits(transition) {
        return;
    }
    let _ = fs::write(
        ctx.state.join(format!("transition-prepare-{transition}")),
        "prepared\n",
    );
    for _ in 0..15 {
        if !ctx
            .state
            .join(format!("transition-drawn-{transition}"))
            .is_file()
        {
            return;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn discard_handoff(ctx: &Ctx, dir: &Path, pid: libc::pid_t) {
    kill_sig(pid, libc::SIGTERM);
    kill_sig(pid, libc::SIGCONT);
    for _ in 0..25 {
        if !running(pid) {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    if running(pid) {
        kill_sig(pid, libc::SIGKILL);
    }
    // SAFETY: reaping spawned child PID.
    unsafe {
        let mut st = 0;
        libc::waitpid(pid, &mut st, 0);
    }
    let cand_log = dir.join("log");
    if cand_log.is_file() {
        let _ = fs::rename(&cand_log, ctx.state.join("log.handoff-failed"));
    }
    let _ = fs::remove_file(ctx.state.join("handoff-pending"));
    for f in ["prepared", "prepared.tmp", "show", "shown", "shown.tmp", "active", "cancel"] {
        let _ = fs::remove_file(dir.join(f));
    }
    let _ = fs::remove_dir(dir);
}

fn cancel_handoff(ctx: &Ctx) {
    let Ok(dir_str) = fs::read_to_string(ctx.state.join("handoff-pending")) else {
        return;
    };
    let dir = Path::new(dir_str.trim());
    if dir.parent() == Some(ctx.state.as_path())
        && dir
            .file_name()
            .and_then(|n| n.to_str())
            .map(|n| n.starts_with("handoff."))
            .unwrap_or(false)
        && dir.is_dir()
        && !dir.join("shown").exists()
    {
        let _ = fs::write(dir.join("cancel"), "");
    }
}

fn spawn_renderer(args: &[String], log_path: &Path) -> Result<libc::pid_t, String> {
    let mut cmd = Command::new("linux-wallpaperengine");
    cmd.args(args);
    cmd.stdin(Stdio::null());
    let log_file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(log_path)
        .map_err(|e| e.to_string())?;
    let log_err = log_file.try_clone().map_err(|e| e.to_string())?;
    cmd.stdout(Stdio::from(log_file));
    cmd.stderr(Stdio::from(log_err));
    // SAFETY: setsid() in child before exec.
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    let child = cmd.spawn().map_err(|e| e.to_string())?;
    let pid = child.id() as libc::pid_t;
    std::mem::forget(child);
    Ok(pid)
}

fn make_temp_handoff_dir(state: &Path) -> Result<PathBuf, String> {
    let pat = state.join("handoff.XXXXXX");
    let c_pat = CString::new(pat.as_os_str().as_encoded_bytes()).map_err(|e| e.to_string())?;
    let mut buf = c_pat.into_bytes_with_nul();
    // SAFETY: mkdtemp mutates valid NUL-terminated buffer ending in XXXXXX.
    let res = unsafe { libc::mkdtemp(buf.as_mut_ptr().cast()) };
    if res.is_null() {
        return Err("mkdtemp failed".into());
    }
    let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    Ok(PathBuf::from(String::from_utf8_lossy(&buf[..len]).into_owned()))
}

fn start_handoff(
    ctx: &Ctx,
    previous: i32,
    transition: &str,
    log_path: &Path,
    args: &[String],
) -> bool {
    let Ok(cand_dir) = make_temp_handoff_dir(&ctx.state) else {
        return false;
    };
    let cand_log = if log_path == Path::new("/dev/null") {
        PathBuf::from("/dev/null")
    } else {
        cand_dir.join("log")
    };
    let mut full_args = args.to_vec();
    full_args.push("--prepare-handoff".into());
    full_args.push(cand_dir.to_string_lossy().into_owned());
    let Ok(cand_pid) = spawn_renderer(&full_args, &cand_log) else {
        let _ = fs::remove_dir_all(&cand_dir);
        return false;
    };
    let _ = fs::write(
        ctx.state.join("handoff-pending"),
        format!("{}\n", cand_dir.display()),
    );

    SIGNALLED.store(false, Ordering::SeqCst);
    // SAFETY: registering SIGINT/SIGTERM cancel flag while waiting on handoff markers.
    unsafe {
        libc::signal(libc::SIGINT, handle_cancel as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, handle_cancel as *const () as libc::sighandler_t);
    }

    for marker in ["prepared", "shown"] {
        for _ in 0..750 {
            if SIGNALLED.load(Ordering::SeqCst) {
                discard_handoff(ctx, &cand_dir, cand_pid);
                std::process::exit(130);
            }
            let cur_pid = fs::read_to_string(&ctx.pidfile)
                .ok()
                .and_then(|s| s.trim().parse::<i32>().ok())
                .unwrap_or(-1);
            if cur_pid != previous
                || !running(cand_pid)
                || cand_dir.join("cancel").exists()
            {
                break;
            }
            if cand_dir.join(marker).is_file() {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let cur_pid = fs::read_to_string(&ctx.pidfile)
            .ok()
            .and_then(|s| s.trim().parse::<i32>().ok())
            .unwrap_or(-1);
        if !cand_dir.join(marker).is_file()
            || cand_dir.join("cancel").exists()
            || cur_pid != previous
        {
            discard_handoff(ctx, &cand_dir, cand_pid);
            // SAFETY: restoring default signal disposition.
            unsafe {
                libc::signal(libc::SIGINT, libc::SIG_DFL);
                libc::signal(libc::SIGTERM, libc::SIG_DFL);
            }
            log_event(
                ctx,
                &format!("handoff failed before {marker}: renderer {cand_pid}"),
            );
            return false;
        }
        if marker == "prepared" {
            prepare_transition(ctx, transition);
            let _ = fs::write(cand_dir.join("show"), "");
        }
    }

    let _ = fs::write(cand_dir.join("pid"), format!("{cand_pid}\n"));
    let _ = fs::rename(cand_dir.join("pid"), &ctx.pidfile);
    // SAFETY: restoring default signal disposition.
    unsafe {
        libc::signal(libc::SIGINT, libc::SIG_DFL);
        libc::signal(libc::SIGTERM, libc::SIG_DFL);
    }
    let _ = fs::remove_file(ctx.state.join("handoff-pending"));

    if session_renderer(previous) {
        kill_sig(previous, libc::SIGTERM);
        kill_sig(previous, libc::SIGCONT);
    }
    rotate_renderer_log(ctx);
    if cand_log == Path::new("/dev/null") {
        let _ = fs::write(ctx.state.join("log"), "");
    } else {
        let _ = fs::rename(&cand_log, ctx.state.join("log"));
    }
    if is_digits(transition) {
        let _ = fs::write(
            ctx.state.join(format!("transition-ready-{transition}")),
            "ready\n",
        );
    }
    log_event(ctx, &format!("handoff: renderer {previous} -> {cand_pid}"));
    for _ in 0..40 {
        if !session_renderer(previous) {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    if session_renderer(previous) {
        log_event(
            ctx,
            &format!("handed-off renderer {previous} did not exit after SIGTERM"),
        );
        kill_sig(previous, libc::SIGKILL);
    }
    let _ = fs::remove_file(ctx.state.join("ready.bmp"));
    let _ = fs::write(cand_dir.join("active"), "");
    for _ in 0..20 {
        if !cand_dir.join("active").exists() {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    if !cand_dir.join("active").exists() {
        for f in ["prepared", "show", "shown"] {
            let _ = fs::remove_file(cand_dir.join(f));
        }
        let _ = fs::remove_dir(&cand_dir);
    }
    true
}

fn val_to_prop_str(v: &Value) -> String {
    match v {
        Value::Bool(b) => if *b { "1" } else { "0" }.into(),
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        Value::Null => "None".into(),
        other => other.to_string(),
    }
}

fn shlex_split(s: &str) -> Result<Vec<String>, ()> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut in_token = false;
    let mut quote: Option<char> = None;
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if let Some(q) = quote {
            if c == q {
                quote = None;
            } else if c == '\\' && q == '"' {
                if let Some(next) = chars.next() {
                    cur.push(next);
                } else {
                    return Err(());
                }
            } else {
                cur.push(c);
            }
        } else if c.is_whitespace() {
            if in_token {
                out.push(std::mem::take(&mut cur));
                in_token = false;
            }
        } else if c == '\'' || c == '"' {
            quote = Some(c);
            in_token = true;
        } else if c == '\\' {
            if let Some(next) = chars.next() {
                cur.push(next);
                in_token = true;
            } else {
                return Err(());
            }
        } else {
            cur.push(c);
            in_token = true;
        }
    }
    if quote.is_some() {
        return Err(());
    }
    if in_token {
        out.push(cur);
    }
    Ok(out)
}

fn valid_cef_switch_name(name: &str) -> bool {
    let Some(rest) = name.strip_prefix("--") else {
        return false;
    };
    !rest.is_empty()
        && rest
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

fn hyprctl_monitors() -> Vec<Value> {
    let Ok(out) = Command::new("hyprctl").args(["monitors", "-j"]).output() else {
        return Vec::new();
    };
    serde_json::from_slice::<Value>(&out.stdout)
        .ok()
        .and_then(|v| v.as_array().cloned())
        .unwrap_or_default()
}

fn monitor_identity(m: &Value, mode: &str) -> Option<String> {
    match mode {
        "serial" => {
            let serial = m.get("serial").and_then(Value::as_str).unwrap_or("");
            if serial.is_empty() {
                None
            } else {
                let make = m.get("make").and_then(Value::as_str).unwrap_or("");
                let model = m.get("model").and_then(Value::as_str).unwrap_or("");
                Some(format!("{make}\0{model}\0{serial}"))
            }
        }
        "layout" => {
            let x = m.get("x").and_then(Value::as_i64)?;
            let y = m.get("y").and_then(Value::as_i64)?;
            Some(format!("{x},{y}"))
        }
        _ => m
            .get("description")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string),
    }
}

struct ParsedConfig {
    first_dir: String,
    assets_dir: String,
    paused: bool,
    args: Vec<String>,
}

fn config_args(ctx: &Ctx) -> Option<ParsedConfig> {
    let text = fs::read_to_string(&ctx.settings).ok()?;
    let mut c: Value = serde_json::from_str(&text).ok()?;
    let c_obj = c.as_object_mut()?;

    if let Ok(rule_str) = env::var("LIVE_WALLPAPER_RULE_SELECTION")
        && !rule_str.is_empty()
    {
        let has_ss_wall = c_obj
            .get("screensaverWallpaper")
            .and_then(Value::as_str)
            .map(|s| !s.is_empty())
            .unwrap_or(false);
        if (!ctx.saver || !has_ss_wall)
            && let Ok(rule) = serde_json::from_str::<Value>(&rule_str)
        {
            if let Some(s) = rule.get("screens") {
                c_obj.insert("screens".into(), s.clone());
            }
            if let Some(sp) = rule.get("span") {
                c_obj.insert("span".into(), sp.clone());
            }
        }
    }

    if ctx.saver
        && let Some(target) = c_obj
            .get("screensaverWallpaper")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
    {
        if let Some(prof_name) = target.strip_prefix("profile:") {
            let prof = c_obj
                .get("profiles")
                .and_then(Value::as_array)
                .and_then(|arr| {
                    arr.iter()
                        .find(|p| p.get("name").and_then(Value::as_str) == Some(prof_name))
                })
                .cloned();
            if let Some(p) = prof {
                if let Some(s) = p.get("screens") {
                    c_obj.insert("screens".into(), s.clone());
                }
                if let Some(sp) = p.get("span") {
                    c_obj.insert("span".into(), sp.clone());
                }
            }
        } else if target.starts_with("playlist:") || Path::new(&target).join("project.json").is_file() {
            let mut m = serde_json::Map::new();
            m.insert("*".into(), Value::String(target));
            c_obj.insert("screens".into(), Value::Object(m));
            c_obj.insert("span".into(), Value::Bool(false));
        }
    }

    let raw_screens: Vec<(String, String)> = c_obj
        .get("screens")
        .and_then(Value::as_object)
        .map(|m| {
            m.iter()
                .filter_map(|(k, v)| {
                    v.as_str()
                        .filter(|s| !s.is_empty())
                        .map(|s| (k.clone(), s.to_string()))
                })
                .collect()
        })
        .unwrap_or_default();

    let mode = c_obj
        .get("monitorIdentification")
        .and_then(Value::as_str)
        .unwrap_or("connector")
        .to_string();
    let metadata = c_obj.get("monitorIdentities").and_then(Value::as_object);
    let env_mons: Vec<String> = env::var("LIVE_WALLPAPER_MONITORS")
        .unwrap_or_default()
        .split(',')
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .collect();
    let has_star = raw_screens.iter().any(|(k, _)| k == "*");
    let monitors = if mode != "connector" || (has_star && env_mons.is_empty()) {
        hyprctl_monitors()
    } else {
        Vec::new()
    };

    let resolve_display = |name: &str| -> String {
        if mode == "connector" || name == "*" {
            return name.to_string();
        }
        let Some(meta_val) = metadata.and_then(|m| m.get(name)).filter(|v| v.is_object()) else {
            return name.to_string();
        };
        let Some(key) = monitor_identity(meta_val, &mode) else {
            return name.to_string();
        };
        let matches: Vec<&str> = monitors
            .iter()
            .filter(|m| monitor_identity(m, &mode).as_deref() == Some(key.as_str()))
            .filter_map(|m| m.get("name").and_then(Value::as_str))
            .collect();
        if matches.len() == 1 {
            matches[0].to_string()
        } else {
            name.to_string()
        }
    };

    let mut pairs: Vec<(String, String, bool)> = raw_screens
        .iter()
        .map(|(k, v)| {
            let resolved = resolve_display(k);
            let same = resolved == *k;
            (resolved, v.clone(), same)
        })
        .collect();
    pairs.sort_by(|a, b| a.0.cmp(&b.0));

    // Stable partition matching Python's sorted(..., key=lambda e: resolve(e[0]) == e[0])
    let mut screens: BTreeMap<String, String> = BTreeMap::new();
    for (k, v, same) in &pairs {
        if !same {
            screens.insert(k.clone(), v.clone());
        }
    }
    for (k, v, same) in &pairs {
        if *same {
            screens.insert(k.clone(), v.clone());
        }
    }

    if let Some(star_val) = screens.get("*").cloned() {
        let mons: Vec<String> = if !env_mons.is_empty() {
            env_mons
        } else {
            monitors
                .iter()
                .filter_map(|m| m.get("name").and_then(Value::as_str))
                .map(ToString::to_string)
                .collect()
        };
        if !mons.is_empty() {
            let mut expanded = BTreeMap::new();
            for m in mons {
                let v = screens
                    .get(&m)
                    .cloned()
                    .unwrap_or_else(|| star_val.clone());
                expanded.insert(m, v);
            }
            screens = expanded;
        }
    }

    let lists: HashMap<String, &Value> = c_obj
        .get("playlists")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|p| {
                    p.get("name")
                        .and_then(Value::as_str)
                        .map(|n| (n.to_string(), p))
                })
                .collect()
        })
        .unwrap_or_default();
    let now_map = c_obj.get("playlistNow").and_then(Value::as_object);

    let resolve_target = |v: &str| -> String {
        let Some(pl_name) = v.strip_prefix("playlist:") else {
            return v.to_string();
        };
        let items: Vec<&str> = lists
            .get(pl_name)
            .and_then(|p| p.get("items"))
            .and_then(Value::as_array)
            .map(|arr| arr.iter().filter_map(Value::as_str).collect())
            .unwrap_or_default();
        let cur = now_map
            .and_then(|m| m.get(pl_name))
            .and_then(|p| p.get("path"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if !cur.is_empty() && items.contains(&cur) {
            cur.to_string()
        } else {
            items.first().copied().unwrap_or("").to_string()
        }
    };

    screens = screens
        .into_iter()
        .map(|(k, v)| (k, resolve_target(&v)))
        .filter(|(_, v)| !v.is_empty())
        .collect();

    if screens.is_empty() {
        return None;
    }

    let walls: Vec<String> = screens.values().cloned().collect();
    let first_dir = walls.first().cloned().unwrap_or_default();
    let assets_dir = c_obj
        .get("assetsDir")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let paused = c_obj.get("paused").and_then(Value::as_bool).unwrap_or(false);

    let overrides = c_obj.get("overrides").and_then(Value::as_object);
    let o0 = overrides
        .and_then(|m| m.get(&first_dir))
        .and_then(Value::as_object);
    let opt = |key: &str| -> Option<&Value> {
        o0.and_then(|o| o.get(key)).or_else(|| c_obj.get(key))
    };

    let output_opts = |path: &str| -> Vec<String> {
        let mut out = Vec::new();
        let o = overrides.and_then(|m| m.get(path)).and_then(Value::as_object);
        let scaling = o
            .and_then(|m| m.get("scaling"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                c_obj
                    .get("scaling")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or("fill");
        if scaling != "default" {
            out.push("--scaling".into());
            out.push(scaling.into());
        }
        if let Some(clamp) = c_obj.get("clamp").and_then(Value::as_str)
            && !clamp.is_empty()
        {
            out.push("--clamp".into());
            out.push(clamp.into());
        }
        out
    };

    let mut args = Vec::new();
    let unique_walls: HashSet<&String> = walls.iter().collect();
    if c_obj.get("span").and_then(Value::as_bool).unwrap_or(false)
        && screens.len() > 1
        && unique_walls.len() == 1
    {
        let joined = screens.keys().cloned().collect::<Vec<_>>().join(",");
        args.push("--screen-span".into());
        args.push(joined);
        args.push("--bg".into());
        args.push(first_dir.clone());
        args.extend(output_opts(&first_dir));
    } else {
        for (screen, path) in &screens {
            args.push("--screen-root".into());
            args.push(screen.clone());
            args.push("--bg".into());
            args.push(path.clone());
            args.extend(output_opts(path));
        }
    }

    let fps = c_obj
        .get("fps")
        .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
        .filter(|&n| n != 0)
        .unwrap_or(60);
    args.push("--fps".into());
    args.push(fps.to_string());

    if let Some(hwdec) = c_obj.get("hwdec").and_then(Value::as_str)
        && matches!(
            hwdec,
            "auto-safe" | "nvdec" | "nvdec-copy" | "vaapi" | "vaapi-copy" | "vulkan" | "vulkan-copy" | "no"
        )
    {
        args.push("--hwdec".into());
        args.push(hwdec.into());
    }
    if c_obj.get("videoLoading").and_then(Value::as_str) == Some("memory") {
        args.push("--video-loading".into());
        args.push("memory".into());
    }
    if let Some(msaa) = c_obj.get("msaaSamples").and_then(Value::as_i64)
        && matches!(msaa, 2 | 4 | 8)
    {
        args.push("--msaa".into());
        args.push(msaa.to_string());
    }
    if let Some(ll) = c_obj.get("logLevel").and_then(Value::as_str)
        && matches!(ll, "none" | "error" | "verbose")
    {
        args.push("--log-level".into());
        args.push(ll.into());
    }
    if c_obj.get("pauseOnLowVram").and_then(Value::as_bool) == Some(true) {
        args.push("--pause-on-low-vram".into());
    }
    if c_obj.get("highPrecisionTimer").and_then(Value::as_bool) == Some(true) {
        args.push("--high-precision-timer".into());
    }
    if !ctx.saver && c_obj.get("cefDevTools").and_then(Value::as_bool) == Some(true) {
        let port = c_obj
            .get("cefDevToolsPort")
            .and_then(Value::as_i64)
            .filter(|&p| (1024..=65535).contains(&p))
            .unwrap_or(9222);
        args.push("--cef-devtools-port".into());
        args.push(port.to_string());
    }
    if let Some(sw_str) = c_obj.get("cefSwitches").and_then(Value::as_str)
        && let Ok(switches) = shlex_split(sw_str)
    {
        for sw in switches {
            let name = sw.split('=').next().unwrap_or("");
            if valid_cef_switch_name(name)
                && !name.starts_with("--remote-debugging-")
                && name != "--type"
                && name != "--wp-schemes"
                && !sw.contains('\n')
                && !sw.contains('\r')
            {
                args.push("--cef-switch".into());
                args.push(sw[2..].to_string());
            }
        }
    }

    let pp = c_obj
        .get("postProcessing")
        .and_then(Value::as_str)
        .filter(|q| matches!(*q, "off" | "normal" | "ultra"))
        .unwrap_or("ultra");
    args.push("--post-processing".into());
    args.push(pp.into());

    for (key, flag) in [
        ("shadowQuality", "--shadows"),
        ("volumetricQuality", "--volumetrics"),
    ] {
        let q = c_obj
            .get(key)
            .and_then(Value::as_str)
            .unwrap_or("medium");
        if matches!(q, "off" | "low" | "high" | "ultra") {
            args.push(flag.into());
            args.push(q.into());
        }
    }
    if c_obj.get("hdrOutput").and_then(Value::as_bool) == Some(true) {
        args.push("--hdr-output".into());
    }
    if c_obj.get("reflections").and_then(Value::as_bool) == Some(false) {
        args.push("--no-reflections".into());
    }
    if let Some(tr) = c_obj.get("textureResolution").and_then(Value::as_str)
        && matches!(tr, "half" | "auto")
    {
        args.push("--texture-resolution".into());
        args.push(tr.into());
    }
    if c_obj.get("processPriority").and_then(Value::as_str) == Some("belowNormal") {
        args.push("--below-normal-priority".into());
    }
    if c_obj.get("mediaIntegration").and_then(Value::as_bool) == Some(false) {
        args.push("--no-media-integration".into());
    }
    if let Some(arr) = c_obj.get("ignoredMediaPlayers").and_then(Value::as_array) {
        for p in arr {
            if let Some(s) = p.as_str()
                && !s.is_empty()
                && !s.contains('\n')
                && !s.contains('\r')
            {
                args.push("--ignore-media-player".into());
                args.push(s.into());
            }
        }
    }
    if let Some(src) = c_obj.get("audioRecordingSource").and_then(Value::as_str)
        && !src.is_empty()
        && !src.contains('\n')
        && !src.contains('\r')
    {
        args.push("--audio-recording-source".into());
        args.push(src.into());
    }
    if let Some(muted) = c_obj.get("mutedOutputs").and_then(Value::as_array) {
        let muted_names: HashSet<String> = muted
            .iter()
            .filter_map(Value::as_str)
            .map(&resolve_display)
            .collect();
        for output in screens.keys() {
            if muted_names.contains(output) {
                args.push("--mute-output".into());
                args.push(output.clone());
            }
        }
    }
    if let Some(iv) = c_obj.get("audioRecordingVolume").and_then(Value::as_i64)
        && (0..=200).contains(&iv)
        && iv != 50
    {
        args.push("--audio-input-volume".into());
        args.push(iv.to_string());
    }
    if let Some(th) = c_obj
        .get("audioRecordingThreshold")
        .and_then(|v| v.as_f64())
        && th > 0.0
        && th <= 10.0
    {
        args.push("--audio-input-threshold".into());
        args.push(th.to_string());
    }

    let silent = if ctx.saver {
        !c_obj
            .get("screensaverSound")
            .and_then(Value::as_bool)
            .unwrap_or(false)
    } else {
        c_obj
            .get("silent")
            .and_then(Value::as_bool)
            .unwrap_or(true)
    };
    if silent {
        args.push("--silent".into());
    } else {
        let vol = opt("volume").map(val_to_prop_str).unwrap_or_else(|| "50".into());
        args.push("--volume".into());
        args.push(vol);
    }

    let rules = c_obj.get("playbackRules").and_then(Value::as_object);
    let app_rules = c_obj.get("appRules").and_then(Value::as_array);
    let has_monitor_rule = rules
        .map(|m| {
            m.values()
                .any(|v| matches!(v.as_str(), Some("pauseMonitor" | "stopMonitor")))
        })
        .unwrap_or(false)
        || app_rules
            .map(|arr| {
                arr.iter().any(|r| {
                    matches!(
                        r.get("action").and_then(Value::as_str),
                        Some("pauseMonitor" | "stopMonitor")
                    )
                })
            })
            .unwrap_or(false);
    if !ctx.saver && has_monitor_rule {
        let base_state = env::var_os("XDG_STATE_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home_dir().join(".local/state"));
        args.push("--output-playback-file".into());
        args.push(
            base_state
                .join("live-wallpaper/output-playback.json")
                .to_string_lossy()
                .into_owned(),
        );
    }

    let has_audio_rule = rules.map(|m| m.contains_key("audio")).unwrap_or(false)
        || app_rules
            .map(|arr| {
                arr.iter()
                    .any(|r| r.get("when").and_then(Value::as_str) == Some("audio"))
            })
            .unwrap_or(false);
    if opt("noAutomute").and_then(Value::as_bool).unwrap_or(false) || has_audio_rule {
        args.push("--noautomute".into());
    }
    for (key, flag) in [
        ("disableMouse", "--disable-mouse"),
        ("disableParallax", "--disable-parallax"),
        ("disableParticles", "--disable-particles"),
    ] {
        if opt(key).and_then(Value::as_bool).unwrap_or(false) {
            args.push(flag.into());
        }
    }
    if opt("audioProcessing").and_then(Value::as_bool) == Some(false) {
        args.push("--no-audio-processing".into());
    }
    let has_fs_rule = rules.map(|m| m.contains_key("fullscreen")).unwrap_or(false)
        || app_rules.map(|a| !a.is_empty()).unwrap_or(false);
    if ctx.saver
        || has_fs_rule
        || c_obj.get("pauseOnFullscreen").and_then(Value::as_bool) == Some(false)
    {
        args.push("--no-fullscreen-pause".into());
    } else if c_obj
        .get("pauseOnlyActive")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        args.push("--fullscreen-pause-only-active".into());
    }
    if let Some(ignores) = c_obj.get("pauseIgnore").and_then(Value::as_array) {
        for app in ignores {
            if let Some(s) = app.as_str() {
                args.push("--fullscreen-pause-ignore-appid".into());
                args.push(s.into());
            }
        }
    }

    let mut seen_props = HashSet::new();
    for path in &walls {
        if let Some(props) = overrides
            .and_then(|m| m.get(path))
            .and_then(|o| o.get("properties"))
            .and_then(Value::as_object)
        {
            for (name, val) in props {
                if seen_props.insert(name.clone()) {
                    args.push("--set-property".into());
                    args.push(format!("{name}={}", val_to_prop_str(val)));
                }
            }
        }
    }

    Some(ParsedConfig {
        first_dir,
        assets_dir,
        paused,
        args,
    })
}

fn gui_args(ctx: &Ctx) -> Option<(String, Vec<String>)> {
    let text = fs::read_to_string(&ctx.gui_state).ok()?;
    let data: Value = serde_json::from_str(&text).ok()?;
    let active = data.get("activeWallpapers")?.as_object()?;
    let mut args = Vec::new();
    let mut first_dir = String::new();
    let mut first_val: Option<&Value> = None;
    for (screen, w) in active {
        let Some(bg) = w
            .get("backgroundId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        if first_val.is_none() {
            first_val = Some(w);
            first_dir = bg.to_string();
        }
        let scr = w
            .get("screen")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(screen.as_str());
        let scaling = w
            .get("scaling")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or("fill");
        args.extend([
            "--screen-root".into(),
            scr.into(),
            "--bg".into(),
            bg.into(),
            "--scaling".into(),
            scaling.into(),
        ]);
    }
    let first = first_val?;
    let fps = first
        .get("fps")
        .and_then(Value::as_i64)
        .filter(|&n| n != 0)
        .unwrap_or(60);
    args.push("--fps".into());
    args.push(fps.to_string());
    if first.get("silent").and_then(Value::as_bool).unwrap_or(false) {
        args.push("--silent".into());
    } else {
        let vol = first.get("volume").and_then(Value::as_i64).unwrap_or(15);
        args.push("--volume".into());
        args.push(vol.to_string());
    }
    for (key, flag) in [
        ("noAutomute", "--noautomute"),
        ("noAudioProcessing", "--no-audio-processing"),
        ("disableMouse", "--disable-mouse"),
        ("disableParallax", "--disable-parallax"),
        ("disableParticles", "--disable-particles"),
        ("noFullscreenPause", "--no-fullscreen-pause"),
    ] {
        if first.get(key).and_then(Value::as_bool).unwrap_or(false) {
            args.push(flag.into());
        }
    }
    Some((first_dir, args))
}

fn feature_check_flag(arg: &str) -> bool {
    matches!(
        arg,
        "--shadows"
            | "--volumetrics"
            | "--hdr-output"
            | "--no-reflections"
            | "--texture-resolution"
            | "--below-normal-priority"
            | "--no-media-integration"
            | "--ignore-media-player"
            | "--audio-recording-source"
            | "--audio-input-volume"
            | "--audio-input-threshold"
            | "--video-loading"
            | "--msaa"
            | "--log-level"
            | "--mute-output"
            | "--pause-on-low-vram"
            | "--high-precision-timer"
            | "--output-playback-file"
            | "--cef-devtools-port"
            | "--cef-switch"
            | "--wallpaper-ready-file"
    )
}

fn renderer_help() -> Result<String, String> {
    let out = Command::new("linux-wallpaperengine")
        .arg("--help")
        .output()
        .map_err(|_| "Cannot read the renderer's supported settings".to_string())?;
    let mut s = String::from_utf8_lossy(&out.stdout).into_owned();
    s.push_str(&String::from_utf8_lossy(&out.stderr));
    if out.status.success() || !s.is_empty() {
        Ok(s)
    } else {
        Err("Cannot read the renderer's supported settings".into())
    }
}

fn caelestia_available() -> bool {
    env::var_os("PATH")
        .map(|pv| env::split_paths(&pv).any(|d| d.join("caelestia").is_file()))
        .unwrap_or(false)
}

fn file_nonempty(p: &Path) -> bool {
    fs::metadata(p).map(|m| m.len() > 0).unwrap_or(false)
}

fn sync_caelestia_wallpaper(ctx: &Ctx, dir: &str, frame: &Path, had_frame: bool) {
    if !caelestia_available() || dir.is_empty() || !Path::new(dir).is_dir() {
        return;
    }
    if let Ok(text) = fs::read_to_string(&ctx.settings)
        && let Ok(v) = serde_json::from_str::<Value>(&text)
        && v.get("wallpaperColors").and_then(Value::as_bool) == Some(false)
    {
        return;
    }
    let home = home_dir();
    let xdg_state = env::var_os("XDG_STATE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/state"));
    let cael_wall_state = xdg_state.join("caelestia/wallpaper/path.txt");
    if had_frame {
        if fs::read_to_string(&cael_wall_state)
            .map(|s| s == frame.to_string_lossy().as_ref())
            .unwrap_or(false)
        {
            return;
        }
        let _ = Command::new("caelestia")
            .arg("wallpaper")
            .arg("-f")
            .arg(frame)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
        return;
    }

    let mut preview: Option<PathBuf> = None;
    if let Ok(rd) = fs::read_dir(dir) {
        let mut candidates: Vec<PathBuf> = rd
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                let n = p
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_ascii_lowercase();
                n.starts_with("preview.")
                    && (n.ends_with(".jpg")
                        || n.ends_with(".jpeg")
                        || n.ends_with(".png")
                        || n.ends_with(".gif"))
            })
            .collect();
        candidates.sort();
        preview = candidates.into_iter().next();
    }
    if let Some(prev) = preview {
        let prev_to_use = if prev
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| e.eq_ignore_ascii_case("gif"))
            .unwrap_or(false)
        {
            let out = ctx.state.join("preview.png");
            let spec = format!("{}[0]", prev.display());
            if Command::new("magick")
                .arg(&spec)
                .arg(&out)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
            {
                Some(out)
            } else {
                None
            }
        } else {
            Some(prev)
        };
        if let Some(p) = prev_to_use {
            let _ = Command::new("caelestia")
                .arg("wallpaper")
                .arg("-f")
                .arg(p)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }
    }

    // Detached background poll until frame is written (up to 30s)
    // SAFETY: fork detached child to wait for frame PNG and apply caelestia wallpaper.
    let pid = unsafe { libc::fork() };
    if pid == 0 {
        // SAFETY: post-fork child in dedicated threadless state detaches session and redirects stdio to /dev/null.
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
        for _ in 0..60 {
            std::thread::sleep(Duration::from_millis(500));
            if !file_nonempty(frame) {
                continue;
            }
            std::thread::sleep(Duration::from_millis(500));
            let _ = Command::new("caelestia")
                .arg("wallpaper")
                .arg("-f")
                .arg(frame)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            break;
        }
        // SAFETY: exiting detached child process cleanly.
        unsafe { libc::_exit(0) };
    }
}

fn start(ctx: &Ctx) {
    let lock_path = ctx.state.join("launch.lock");
    let Ok(lock_file) = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
    else {
        die("Cannot open launch lock");
    };
    let lock_fd = lock_file.as_raw_fd();
    // SAFETY: exclusive advisory flock on valid lock_fd (closed automatically when lock_file drops).
    unsafe {
        libc::flock(lock_fd, libc::LOCK_EX);
    }

    let cfg = config_args(ctx);
    if ctx.saver && cfg.is_none() {
        return;
    }
    let gui = if !ctx.settings.is_file() {
        gui_args(ctx)
    } else {
        None
    };

    let mut assets = String::new();
    let mut paused = false;
    if let Some(ref c) = cfg {
        if c.assets_dir != "-" {
            assets = c.assets_dir.clone();
        }
        paused = c.paused;
    }
    if assets.is_empty() || !Path::new(&assets).is_dir() {
        assets = ctx.lib.join("assets").to_string_lossy().into_owned();
    }
    if !Path::new(&assets).is_dir() {
        assets = ctx.we.join("assets").to_string_lossy().into_owned();
    }
    if !Path::new(&assets).is_dir() {
        die("No Wallpaper Engine assets: get them in Settings > Wallpaper > Live");
    }

    let layer = if ctx.saver { "overlay" } else { "background" };
    let mut args = vec![
        "--assets-dir".to_string(),
        assets,
        "--layer".into(),
        layer.into(),
    ];
    let dir: String;

    if let Some(c) = cfg {
        dir = if c.first_dir == "-" {
            String::new()
        } else {
            c.first_dir
        };
        args.extend(c.args);
    } else if ctx.settings.is_file() {
        let _ = fs::remove_file(ctx.state.join("current-frame.png"));
        stop_renderers(ctx);
        return;
    } else if let Some((gdir, gargs)) = gui {
        dir = gdir;
        args.extend(gargs);
    } else {
        let Ok(cur_text) = fs::read_to_string(&ctx.current) else {
            return;
        };
        dir = cur_text.trim().to_string();
        if !Path::new(&dir).is_dir() {
            die(&format!("Wallpaper folder is gone: {dir}"));
        }
        let fps = env::var("LIVE_WALLPAPER_FPS")
            .ok()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "60".into());
        args.extend(["--scaling".into(), "fill".into(), "--fps".into(), fps]);
        if env::var("LIVE_WALLPAPER_SOUND").unwrap_or_default() != "1" {
            args.push("--silent".into());
        }
        let mons: Vec<String> = match env::var("LIVE_WALLPAPER_MONITORS") {
            Ok(m) if !m.is_empty() => m
                .split(',')
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .collect(),
            _ => hyprctl_monitors()
                .iter()
                .filter_map(|m| m.get("name").and_then(Value::as_str))
                .map(ToString::to_string)
                .collect(),
        };
        for mon in mons {
            args.extend(["--screen-root".into(), mon, "--bg".into(), dir.clone()]);
        }
    }

    let transition = env::var("LIVE_WALLPAPER_TRANSITION_ID").unwrap_or_default();
    if is_digits(&transition)
        && let Ok(rd) = fs::read_dir(&ctx.state)
    {
        for e in rd.flatten() {
            if e.file_name().to_string_lossy().starts_with("transition-ready-") {
                let _ = fs::remove_file(e.path());
            }
        }
    }

    let mut help_cache: Option<String> = None;
    let mut log_path = ctx.state.join("log");
    for (idx, arg) in args.iter().enumerate() {
        if feature_check_flag(arg) {
            if help_cache.is_none() {
                match renderer_help() {
                    Ok(h) => help_cache = Some(h),
                    Err(e) => die(&e),
                }
            }
            if !help_cache.as_deref().unwrap_or("").contains(arg.as_str()) {
                die(&format!("Update linux-wallpaperengine to use {arg}"));
            }
        }
        if arg == "--log-level" && args.get(idx + 1).map(String::as_str) == Some("none") {
            log_path = PathBuf::from("/dev/null");
        }
    }

    let dir_base = Path::new(&dir)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let frame = ctx.state.join(format!("frame-{dir_base}.png"));
    let mut had_frame = false;
    if !ctx.saver {
        if file_nonempty(&frame) && transition.is_empty() {
            had_frame = true;
            args.extend([
                "--screenshot".into(),
                ctx.state.join("ready.bmp").to_string_lossy().into_owned(),
                "--screenshot-delay".into(),
                "1".into(),
            ]);
        } else {
            args.extend(["--screenshot".into(), frame.to_string_lossy().into_owned()]);
        }
    }

    let debug_port = args
        .iter()
        .position(|a| a == "--cef-devtools-port")
        .and_then(|i| args.get(i + 1))
        .cloned()
        .unwrap_or_default();
    let is_wayland = !env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty()
        && env::var("XDG_SESSION_TYPE").unwrap_or_else(|_| "wayland".into()) == "wayland";

    let mut staged = false;
    if !ctx.saver
        && is_wayland
        && let Some(prev) = own_pid(ctx)
    {
        if help_cache.is_none() {
            help_cache = renderer_help().ok();
        }
        let supports_handoff = help_cache
            .as_deref()
            .unwrap_or("")
            .contains("--prepare-handoff");
        let port_matches = if debug_port.is_empty() {
            false
        } else {
            fs::read(format!("/proc/{prev}/cmdline"))
                .map(|b| {
                    b.split(|&c| c == 0)
                        .any(|part| part == debug_port.as_bytes())
                })
                .unwrap_or(false)
        };
        if supports_handoff && !port_matches {
            if !start_handoff(ctx, prev, &transition, &log_path, &args) {
                std::process::exit(1);
            }
            staged = true;
        }
    }

    if !staged {
        if is_digits(&transition) {
            prepare_transition(ctx, &transition);
            args.push("--wallpaper-ready-file".into());
            args.push(
                ctx.state
                    .join(format!("transition-ready-{transition}"))
                    .to_string_lossy()
                    .into_owned(),
            );
        }
        stop_renderers(ctx);
        rotate_renderer_log(ctx);
        if log_path == Path::new("/dev/null") {
            let _ = fs::write(ctx.state.join("log"), "");
        }
        match spawn_renderer(&args, &log_path) {
            Ok(pid) => {
                let _ = fs::write(&ctx.pidfile, format!("{pid}\n"));
            }
            Err(e) => die(&format!("Failed to start linux-wallpaperengine: {e}")),
        }
    }

    let _ = fs::remove_file(ctx.state.join("crash-hold.json"));
    if is_digits(&transition) {
        let _ = fs::remove_file(ctx.state.join(format!("transition-prepare-{transition}")));
        let _ = fs::remove_file(ctx.state.join(format!("transition-drawn-{transition}")));
    }
    if !ctx.saver {
        if let Ok(rd) = fs::read_dir(&ctx.state) {
            for e in rd.flatten() {
                let name = e.file_name().to_string_lossy().into_owned();
                if name.starts_with("frame-") && name.ends_with(".png") && e.path() != frame {
                    let _ = fs::remove_file(e.path());
                }
            }
        }
        if !dir.is_empty() {
            let link = ctx.state.join("current-frame.png");
            let _ = fs::remove_file(&link);
            if let Some(fname) = frame.file_name() {
                let _ = symlink(fname, &link);
            }
        }
    }
    drop(lock_file);

    let pid_text = fs::read_to_string(&ctx.pidfile)
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let label = if dir_base.is_empty() { "?" } else { dir_base };
    log_event(ctx, &format!("start: renderer {pid_text} ({label})"));
    if ctx.saver {
        return;
    }

    if paused {
        let ctx_clone = ctx.clone();
        // SAFETY: fork detached child to send SIGSTOP after initial 3s frame settle.
        let pid = unsafe { libc::fork() };
        if pid == 0 {
            // SAFETY: post-fork child detaches session, sends SIGSTOP after settle, and exits immediately.
            unsafe { libc::setsid() };
            std::thread::sleep(Duration::from_secs(3));
            // (unless it was resumed meanwhile)
            if config_args(&ctx_clone).is_none_or(|c| c.paused) {
                signal_renderers(&ctx_clone, libc::SIGSTOP);
            }
            // SAFETY: terminate forked child without running parent destructors or flushing shared stdio buffers.
            unsafe { libc::_exit(0) };
        }
    }

    sync_caelestia_wallpaper(ctx, &dir, &frame, had_frame);
}

fn set_wallpaper(ctx: &Ctx, target: &str) {
    let Some(dir) = resolve_wall(ctx, target) else {
        die(&format!(
            "No wallpaper '{target}' (Workshop ID, built-in name or folder)"
        ));
    };
    if !dir.join("project.json").is_file() {
        die(&format!(
            "Not a Wallpaper Engine wallpaper: {}",
            dir.display()
        ));
    }
    let _ = fs::write(&ctx.current, format!("{}\n", dir.display()));
    start(ctx);
}

fn pick(ctx: &Ctx) {
    let roots = [
        (ctx.lib.join("workshop"), "workshop"),
        (ctx.lib.join("projects/defaultprojects"), "built-in"),
        (ctx.workshop.clone(), "workshop"),
        (ctx.defaults.clone(), "built-in"),
    ];
    let mut seen = HashSet::new();
    let mut rows: Vec<(String, PathBuf)> = Vec::new();
    for (root, src) in &roots {
        let Ok(rd) = fs::read_dir(root) else {
            continue;
        };
        let mut entries: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
        entries.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
        for d in entries {
            let Some(name) = d.file_name().and_then(|n| n.to_str()).map(ToString::to_string)
            else {
                continue;
            };
            if !seen.insert(name.clone()) {
                continue;
            }
            let Ok(text) = fs::read_to_string(d.join("project.json")) else {
                continue;
            };
            let Ok(p) = serde_json::from_str::<Value>(&text) else {
                continue;
            };
            let kind = p
                .get("type")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or("?")
                .to_ascii_lowercase();
            let title = p
                .get("title")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or(&name);
            rows.push((format!("{title}  ·  {kind}, {src}"), d));
        }
    }
    if rows.is_empty() {
        die("No wallpapers yet: subscribe to some in Steam's Wallpaper Engine Workshop");
    }
    let menu_input = rows
        .iter()
        .map(|(label, _)| label.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    let Ok(mut child) = Command::new("fuzzel")
        .args(["--dmenu", "--prompt", "Wallpaper  ", "--width", "60"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
    else {
        return;
    };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(menu_input.as_bytes());
    }
    let Ok(out) = child.wait_with_output() else {
        return;
    };
    if !out.status.success() {
        return;
    }
    let choice = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if let Some((_, dir)) = rows.into_iter().find(|(label, _)| label == &choice) {
        set_wallpaper(ctx, &dir.to_string_lossy());
    }
}

pub fn run(args: &[String]) -> i32 {
    let cmd = args.first().map(String::as_str).unwrap_or("");
    let ctx = Ctx::from_env(cmd);
    match cmd {
        "pick" => pick(&ctx),
        "set" => {
            let Some(target) = args.get(1).filter(|s| !s.is_empty()) else {
                die("usage: live-wallpaper set ID|NAME|PATH");
            };
            set_wallpaper(&ctx, target);
        }
        "start" | "screensaver-start" => start(&ctx),
        "stop" | "screensaver-stop" => stop_renderers(&ctx),
        "pause" => signal_renderers(&ctx, libc::SIGSTOP),
        "resume" => signal_renderers(&ctx, libc::SIGCONT),
        "ready" => {
            let ok = own_pid(&ctx).map(renderer_ready).unwrap_or(false);
            return if ok { 0 } else { 1 };
        }
        "pause-ready" => {
            let Some(pid) = own_pid(&ctx) else {
                return 1;
            };
            if !renderer_ready(pid) {
                return 1;
            }
            kill_sig(pid, libc::SIGSTOP);
        }
        "cancel-handoff" => cancel_handoff(&ctx),
        "cover" => signal_coverage(&ctx, libc::SIGUSR1),
        "uncover" => signal_coverage(&ctx, libc::SIGUSR2),
        _ => {
            eprintln!(
                "  live-wallpaper start | stop | pause | resume | pick | set ID|PATH"
            );
            return 1;
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shlex_and_switch_validation() {
        assert_eq!(
            shlex_split("--foo='bar baz' --x=1").unwrap(),
            vec!["--foo=bar baz", "--x=1"]
        );
        assert!(valid_cef_switch_name("--autoplay-policy"));
        assert!(!valid_cef_switch_name("-bad"));
        assert!(!valid_cef_switch_name("--Bad"));
    }
}
