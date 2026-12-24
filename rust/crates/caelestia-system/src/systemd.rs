//! systemd services, timers, journal logs, boots, and coredumps.

use std::collections::{BTreeSet, HashMap};
use std::ffi::CString;
use std::thread;

use crate::{opt, out_json, sh};

const PROPS: &[&str] = &[
    "Id",
    "Description",
    "LoadState",
    "ActiveState",
    "SubState",
    "Triggers",
    "UnitFileState",
    "UnitFilePreset",
    "FragmentPath",
    "MainPID",
    "MemoryCurrent",
    "CPUUsageNSec",
    "ActiveEnterTimestamp",
    "InactiveEnterTimestamp",
    "ExecMainStartTimestamp",
    "Restart",
    "Type",
    "User",
    "Documentation",
    "TriggeredBy",
    "Wants",
    "After",
    "Result",
    "NRestarts",
    "CanStart",
    "CanStop",
    "CanReload",
];

fn has_user_flag(args: &[String]) -> bool {
    args.iter().any(|a| a == "--user")
}

fn instance_template_name(name: &str) -> String {
    if let Some(at) = name.find('@')
        && let Some(dot_rel) = name[at + 1..].find('.')
    {
        return format!("{}@{}", &name[..at], &name[at + 1 + dot_rel..]);
    }
    name.to_string()
}

pub fn cmd_units(args: &[String]) -> i32 {
    let user = has_user_flag(args);
    let scope_arg: Vec<&str> = if user { vec!["--user"] } else { Vec::new() };

    let (units_raw, files_raw) = thread::scope(|s| {
        let mut u_args = scope_arg.clone();
        u_args.extend(["list-units", "--type=service", "--all", "-o", "json"]);
        let mut f_args = scope_arg.clone();
        f_args.extend(["list-unit-files", "--type=service", "-o", "json"]);
        let hu = s.spawn(move || sh("systemctl", &u_args));
        let hf = s.spawn(move || sh("systemctl", &f_args));
        (
            hu.join().unwrap_or_default(),
            hf.join().unwrap_or_default(),
        )
    });

    // Neither could be read (there are always some): no answer, not "no services"
    if units_raw.trim().is_empty() && files_raw.trim().is_empty() {
        eprintln!("systemctl gave no answer");
        return 1;
    }

    let units_vec: Vec<serde_json::Value> =
        serde_json::from_str(if units_raw.trim().is_empty() { "[]" } else { &units_raw })
            .unwrap_or_default();
    let files_vec: Vec<serde_json::Value> =
        serde_json::from_str(if files_raw.trim().is_empty() { "[]" } else { &files_raw })
            .unwrap_or_default();

    let mut units: HashMap<String, serde_json::Value> = HashMap::new();
    for u in units_vec {
        if let Some(name) = u.get("unit").and_then(|v| v.as_str()) {
            units.insert(name.to_string(), u);
        }
    }
    let mut files: HashMap<String, String> = HashMap::new();
    for f in files_vec {
        if let Some(name) = f.get("unit_file").and_then(|v| v.as_str()) {
            let st = f.get("state").and_then(|v| v.as_str()).unwrap_or("");
            files.insert(name.to_string(), st.to_string());
        }
    }

    let mut all_names: BTreeSet<String> = units.keys().cloned().collect();
    all_names.extend(files.keys().cloned());

    let mut out = Vec::new();
    for name in all_names {
        if name.ends_with("@.service") && !units.contains_key(&name) {
            continue;
        }
        let u = units.get(&name);
        let enabled = files
            .get(&name)
            .or_else(|| files.get(&instance_template_name(&name)))
            .map(String::as_str)
            .unwrap_or("");
        out.push(serde_json::json!({
            "name": name,
            "description": u.and_then(|v| v.get("description")).and_then(|v| v.as_str()).unwrap_or(""),
            "load": u.and_then(|v| v.get("load")).and_then(|v| v.as_str()).unwrap_or(""),
            "active": u.and_then(|v| v.get("active")).and_then(|v| v.as_str()).unwrap_or("inactive"),
            "sub": u.and_then(|v| v.get("sub")).and_then(|v| v.as_str()).unwrap_or("dead"),
            "enabled": enabled,
        }));
    }
    out_json(&serde_json::Value::Array(out));
    0
}

fn decode_journal_message(v: Option<&serde_json::Value>) -> String {
    match v {
        Some(serde_json::Value::String(s)) => s.clone(),
        Some(serde_json::Value::Array(arr)) => {
            let bytes: Vec<u8> = arr
                .iter()
                .filter_map(|x| x.as_u64().and_then(|n| u8::try_from(n).ok()))
                .collect();
            String::from_utf8_lossy(&bytes).into_owned()
        }
        _ => String::new(),
    }
}

fn parse_realtime_us(e: &serde_json::Value) -> i64 {
    match e.get("__REALTIME_TIMESTAMP") {
        Some(serde_json::Value::String(s)) => s.parse().unwrap_or(0),
        Some(serde_json::Value::Number(n)) => n.as_i64().unwrap_or(0),
        _ => 0,
    }
}

fn format_local_time(epoch_secs: i64) -> String {
    let t: libc::time_t = epoch_secs as libc::time_t;
    // SAFETY: `libc::tm` is a plain C struct; zero-initialization is valid.
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    // SAFETY: `t` and `tm` are valid stack locals for `localtime_r`.
    if unsafe { libc::localtime_r(&t, &mut tm) }.is_null() {
        return String::new();
    }
    let fmt = CString::new("%d %b %H:%M:%S").expect("static");
    let mut buf = [0u8; 64];
    // SAFETY: `buf` is 64 bytes writable, `fmt` is NUL-terminated, and `tm` was initialized above.
    let n = unsafe {
        libc::strftime(
            buf.as_mut_ptr() as *mut libc::c_char,
            buf.len(),
            fmt.as_ptr(),
            &tm,
        )
    };
    String::from_utf8_lossy(&buf[..n]).into_owned()
}

pub fn cmd_unit(args: &[String]) -> Result<i32, &'static str> {
    let name = args.first().ok_or("unit")?;
    let user = has_user_flag(&args[1..]);
    let props_csv = PROPS.join(",");

    let mut show_args = Vec::new();
    if user {
        show_args.push("--user");
    }
    show_args.extend(["show", name.as_str(), "-p", &props_csv]);

    let mut out = serde_json::Map::new();
    for line in sh("systemctl", &show_args).lines() {
        if let Some((k, v)) = line.split_once('=') {
            out.insert(k.to_string(), serde_json::json!(v));
        }
    }

    let mut j_args = Vec::new();
    if user {
        j_args.extend(["--user", "--user-unit"]);
    } else {
        j_args.push("-u");
    }
    j_args.extend([name.as_str(), "-n", "40", "-o", "json", "--no-pager"]);

    let mut lines = Vec::new();
    for line in sh("journalctl", &j_args).lines() {
        let Ok(e) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        let msg = decode_journal_message(e.get("MESSAGE"));
        let ts_secs = parse_realtime_us(&e) / 1_000_000;
        lines.push(format!("{}  {}", format_local_time(ts_secs), msg));
    }
    let start = lines.len().saturating_sub(40);
    out.insert("log".into(), serde_json::json!(&lines[start..]));
    out_json(&serde_json::Value::Object(out));
    Ok(0)
}

fn fetch_timers(user: bool) -> Vec<serde_json::Value> {
    let scope_arg: Vec<&str> = if user { vec!["--user"] } else { Vec::new() };
    let (t_raw, f_raw, u_raw) = thread::scope(|s| {
        let mut a1 = scope_arg.clone();
        a1.extend(["list-timers", "--all", "-o", "json"]);
        let mut a2 = scope_arg.clone();
        a2.extend(["list-unit-files", "--type=timer", "-o", "json"]);
        let mut a3 = scope_arg.clone();
        a3.extend(["list-units", "--type=timer", "--all", "-o", "json"]);
        let h1 = s.spawn(move || sh("systemctl", &a1));
        let h2 = s.spawn(move || sh("systemctl", &a2));
        let h3 = s.spawn(move || sh("systemctl", &a3));
        (
            h1.join().unwrap_or_default(),
            h2.join().unwrap_or_default(),
            h3.join().unwrap_or_default(),
        )
    });

    let mut timers: Vec<serde_json::Value> =
        serde_json::from_str(if t_raw.trim().is_empty() { "[]" } else { &t_raw })
            .unwrap_or_default();
    let files_vec: Vec<serde_json::Value> =
        serde_json::from_str(if f_raw.trim().is_empty() { "[]" } else { &f_raw })
            .unwrap_or_default();
    let units_vec: Vec<serde_json::Value> =
        serde_json::from_str(if u_raw.trim().is_empty() { "[]" } else { &u_raw })
            .unwrap_or_default();

    let mut files: HashMap<String, String> = HashMap::new();
    for f in files_vec {
        if let Some(name) = f.get("unit_file").and_then(|v| v.as_str()) {
            let st = f.get("state").and_then(|v| v.as_str()).unwrap_or("");
            files.insert(name.to_string(), st.to_string());
        }
    }
    let mut descs: HashMap<String, String> = HashMap::new();
    for u in units_vec {
        if let Some(name) = u.get("unit").and_then(|v| v.as_str()) {
            let d = u.get("description").and_then(|v| v.as_str()).unwrap_or("");
            descs.insert(name.to_string(), d.to_string());
        }
    }

    let missing: Vec<String> = timers
        .iter()
        .filter_map(|t| t.get("unit").and_then(|v| v.as_str()))
        .filter(|u| !descs.contains_key(*u))
        .map(str::to_string)
        .collect();
    if !missing.is_empty() {
        let mut s_args = scope_arg.clone();
        s_args.push("show");
        for m in &missing {
            s_args.push(m.as_str());
        }
        s_args.push("--property=Id,Description");
        let mut cur_id = String::new();
        for line in sh("systemctl", &s_args).lines() {
            if let Some(id) = line.strip_prefix("Id=") {
                cur_id = id.trim().to_string();
            } else if let Some(desc) = line.strip_prefix("Description=")
                && !cur_id.is_empty()
            {
                descs.insert(cur_id.clone(), desc.trim().to_string());
            }
        }
    }

    for t in &mut timers {
        let unit = t
            .get("unit")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if let Some(obj) = t.as_object_mut() {
            obj.insert(
                "enabled".into(),
                serde_json::json!(files.get(&unit).map(String::as_str).unwrap_or("")),
            );
            obj.insert(
                "description".into(),
                serde_json::json!(descs.get(&unit).map(String::as_str).unwrap_or("")),
            );
            obj.insert("user".into(), serde_json::json!(user));
        }
    }
    timers
}

pub fn cmd_timers(args: &[String]) -> i32 {
    let timers = if args.iter().any(|a| a == "--all-scopes") {
        let (mut sys_t, usr_t) = thread::scope(|s| {
            let h1 = s.spawn(|| fetch_timers(false));
            let h2 = s.spawn(|| fetch_timers(true));
            (h1.join().unwrap_or_default(), h2.join().unwrap_or_default())
        });
        sys_t.extend(usr_t);
        sys_t.sort_by(|a, b| {
            let na = a.get("next").and_then(|v| v.as_i64()).unwrap_or(0);
            let nb = b.get("next").and_then(|v| v.as_i64()).unwrap_or(0);
            let ua = a.get("unit").and_then(|v| v.as_str()).unwrap_or("");
            let ub = b.get("unit").and_then(|v| v.as_str()).unwrap_or("");
            na.cmp(&nb).then_with(|| ua.cmp(ub))
        });
        sys_t
    } else {
        fetch_timers(has_user_flag(args))
    };
    out_json(&serde_json::Value::Array(timers));
    0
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

pub fn cmd_logs(args: &[String]) -> i32 {
    let lines_n = opt(args, "--lines").unwrap_or("400");
    let boot = opt(args, "--boot").unwrap_or("0");
    let mut cmd_args: Vec<String> = vec![
        "-o".into(),
        "json".into(),
        "--no-pager".into(),
        "-n".into(),
        lines_n.into(),
    ];
    if has_user_flag(args) {
        cmd_args.push("--user".into());
    }
    cmd_args.push("-b".into());
    cmd_args.push(boot.into());

    if let Some(pri) = opt(args, "--priority")
        && !pri.is_empty()
    {
        if pri.len() != 1 || !matches!(pri.as_bytes()[0], b'0'..=b'7') {
            eprintln!("bad priority");
            return 1;
        }
        cmd_args.push("-p".into());
        cmd_args.push(pri.into());
    }
    if let Some(unit) = opt(args, "--unit")
        && !unit.is_empty()
    {
        cmd_args.push("-u".into());
        cmd_args.push(unit.into());
    }
    if let Some(text) = opt(args, "--grep")
        && !text.is_empty()
    {
        cmd_args.push("--case-sensitive=false".into());
        cmd_args.push("-g".into());
        cmd_args.push(regex_escape(text));
    }

    let arg_refs: Vec<&str> = cmd_args.iter().map(String::as_str).collect();
    let raw = sh("journalctl", &arg_refs);
    let mut out = Vec::new();
    for line in raw.lines() {
        let Ok(e) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        let msg: String = decode_journal_message(e.get("MESSAGE"))
            .chars()
            .take(2000)
            .collect();
        let pri: i64 = match e.get("PRIORITY") {
            Some(serde_json::Value::String(s)) => s.parse().unwrap_or(6),
            Some(serde_json::Value::Number(n)) => n.as_i64().unwrap_or(6),
            _ => 6,
        };
        let unit = e
            .get("_SYSTEMD_UNIT")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .or_else(|| {
                e.get("_SYSTEMD_USER_UNIT")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or("");
        let ident = e
            .get("SYSLOG_IDENTIFIER")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .or_else(|| {
                e.get("_COMM")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or("");
        out.push(serde_json::json!({
            "time": parse_realtime_us(&e) / 1000,
            "priority": pri,
            "unit": unit,
            "ident": ident,
            "message": msg,
        }));
    }
    out.reverse();
    out_json(&serde_json::Value::Array(out));
    0
}

pub fn cmd_boots() -> i32 {
    let raw = sh("journalctl", &["--list-boots", "-o", "json"]);
    if raw.is_empty() {
        println!("[]");
    } else {
        print!("{raw}");
    }
    0
}

pub fn cmd_crashes() -> i32 {
    let raw = sh("coredumpctl", &["list", "--json=short", "--no-pager"]);
    let mut items: Vec<serde_json::Value> =
        serde_json::from_str(if raw.trim().is_empty() { "[]" } else { &raw })
            .unwrap_or_default();
    items.sort_by(|a, b| {
        let ta = a.get("time").and_then(|v| v.as_i64()).unwrap_or(0);
        let tb = b.get("time").and_then(|v| v.as_i64()).unwrap_or(0);
        tb.cmp(&ta)
    });
    items.truncate(200);
    out_json(&serde_json::Value::Array(items));
    0
}

pub fn cmd_crash(args: &[String]) -> i32 {
    let Some(pid) = args.first() else {
        eprintln!("crash PID");
        return 1;
    };
    if pid.is_empty() || !pid.bytes().all(|b| b.is_ascii_digit()) {
        eprintln!("crash PID");
        return 1;
    }
    print!("{}", sh("coredumpctl", &["info", "--no-pager", pid]));
    0
}
