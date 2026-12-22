use std::env;
use std::ffi::{CStr, CString};
use std::fs;
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::{Engine as _, engine::general_purpose};
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use serde_json::{Map, Value, json};

use crate::scan::{home_dir, library_dir};

const API: &str = "https://api.steampowered.com";
const APPID: &str = "431960";
const DEPOT_LOGINID: &str = "48151623";
const KEYRING_ATTRS: &[&str] = &["service", "caelestia-steam", "kind", "workshop-session"];
const DEPOT_KEYRING_ATTRS: &[&str] = &["service", "caelestia-steam", "kind", "depot-session"];
const QUERY_ENCODE: &AsciiSet = &NON_ALPHANUMERIC.remove(b'-').remove(b'_').remove(b'.').remove(b'~');

static TERMINATED: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_sigterm(_sig: libc::c_int) {
    TERMINATED.store(true, Ordering::SeqCst);
}

fn install_sigterm_handler() {
    // SAFETY: installing a simple async-signal-safe atomic-store handler for SIGTERM.
    unsafe {
        libc::signal(
            libc::SIGTERM,
            handle_sigterm as *const () as libc::sighandler_t,
        );
    }
}

fn depot_store_dir() -> PathBuf {
    home_dir().join(".local/share/IsolatedStorage")
}

fn runtime_dir() -> PathBuf {
    env::var_os("XDG_RUNTIME_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn now_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn emit(val: Value) {
    println!("{val}");
    let _ = std::io::stdout().flush();
}

#[derive(Debug)]
enum PostError {
    HttpStatus(u16),
    Other(String),
}

fn post_form(method: &str, fields: &[(&str, &str)]) -> Result<Value, PostError> {
    let cfg = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(20)))
        .http_status_as_error(false)
        .build();
    let agent = ureq::Agent::new_with_config(cfg);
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
    let url = format!("{API}/{method}");
    let mut resp = agent
        .post(&url)
        .header("User-Agent", "Mozilla/5.0")
        .header("Accept", "application/json, text/plain, */*")
        .header("Origin", "https://steamcommunity.com")
        .header("Referer", "https://steamcommunity.com/")
        .header("Content-Type", "application/x-www-form-urlencoded")
        .send(body)
        .map_err(|e| PostError::Other(e.to_string()))?;
    let code = resp.status().as_u16();
    if code >= 400 {
        return Err(PostError::HttpStatus(code));
    }
    let text = resp
        .body_mut()
        .read_to_string()
        .map_err(|e| PostError::Other(e.to_string()))?;
    if text.trim().is_empty() {
        return Ok(json!({}));
    }
    let parsed: Value = serde_json::from_str(&text).unwrap_or_else(|_| json!({}));
    Ok(parsed.get("response").cloned().unwrap_or_else(|| json!({})))
}

fn jwt_payload(token: &str) -> Value {
    let Some(part) = token.split('.').nth(1) else {
        return json!({});
    };
    let mut padded = part.to_string();
    while padded.len() % 4 != 0 {
        padded.push('=');
    }
    let Ok(bytes) = general_purpose::URL_SAFE.decode(padded.as_bytes()) else {
        return json!({});
    };
    serde_json::from_slice(&bytes).unwrap_or_else(|_| json!({}))
}

fn jwt_exp(token: &str) -> i64 {
    jwt_payload(token)
        .get("exp")
        .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
        .unwrap_or(0)
}

fn keyring_load(attrs: &[&str]) -> Map<String, Value> {
    let mut cmd = Command::new("secret-tool");
    cmd.arg("lookup").args(attrs);
    let Ok(out) = cmd.output() else {
        return Map::new();
    };
    if !out.status.success() {
        return Map::new();
    }
    let text = String::from_utf8_lossy(&out.stdout);
    if text.trim().is_empty() {
        return Map::new();
    }
    serde_json::from_str::<Value>(&text)
        .ok()
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

fn keyring_save(session: &Map<String, Value>, attrs: &[&str], label: &str) -> bool {
    let Ok(json_str) = serde_json::to_string(session) else {
        return false;
    };
    let Ok(mut child) = Command::new("secret-tool")
        .arg("store")
        .arg(format!("--label={label}"))
        .args(attrs)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(json_str.as_bytes());
    }
    child.wait().map(|s| s.success()).unwrap_or(false)
}

fn keyring_clear() {
    let _ = Command::new("secret-tool")
        .arg("clear")
        .args(KEYRING_ATTRS)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let _ = Command::new("secret-tool")
        .arg("clear")
        .args(DEPOT_KEYRING_ATTRS)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let _ = fs::remove_dir_all(depot_store_dir());
    let _ = fs::remove_file(library_dir().join(".depot-account"));
}

fn secure_depot_store() {
    let root = depot_store_dir();
    let mut stack = vec![root];
    while let Some(dir) = stack.pop() {
        let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in rd.flatten() {
            let p = entry.path();
            if p.is_dir() {
                stack.push(p);
            } else {
                let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o600));
            }
        }
    }
}

fn depot_restore() {
    let files = keyring_load(DEPOT_KEYRING_ATTRS);
    let store = depot_store_dir();
    for (rel, data_val) in files {
        let Some(b64) = data_val.as_str() else {
            continue;
        };
        if rel.starts_with('/') || rel.split('/').any(|c| c == "..") {
            continue;
        }
        let path = store.join(&rel);
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
        if let Ok(decoded) = general_purpose::STANDARD.decode(b64.as_bytes())
            && let Ok(mut f) = fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&path)
        {
            let _ = f.write_all(&decoded);
        }
    }
    secure_depot_store();
}

fn depot_stash() {
    let store = depot_store_dir();
    let mut files = Map::new();
    let mut stack = vec![store.clone()];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in rd.flatten() {
            let p = entry.path();
            if p.is_dir() {
                stack.push(p);
            } else if let Ok(data) = fs::read(&p)
                && let Ok(rel) = p.strip_prefix(&store)
            {
                files.insert(
                    rel.to_string_lossy().into_owned(),
                    json!(general_purpose::STANDARD.encode(data)),
                );
            }
        }
    }
    if !files.is_empty() {
        keyring_save(
            &files,
            DEPOT_KEYRING_ATTRS,
            "Steam download session (Caelestia live wallpapers)",
        );
    }
    let _ = fs::remove_dir_all(&store);
}

fn qr_image(url: &str) -> Result<PathBuf, String> {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let path = runtime_dir().join(format!("caelestia-steam-qr-{}-{ms}.png", std::process::id()));
    let status = Command::new("qrencode")
        .arg("-o")
        .arg(&path)
        .args(["-s", "10", "-m", "2", url])
        .status()
        .map_err(|e| e.to_string())?;
    if !status.success() {
        return Err(format!("qrencode failed with {status}"));
    }
    Ok(path)
}

fn value_as_string(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn login() {
    let mut old_qrs: Vec<PathBuf> = Vec::new();
    let result: Result<(), String> = (|| {
        let input_json = json!({
            "device_details": {
                "device_friendly_name": "Caelestia live wallpapers",
                "platform_type": 2
            }
        })
        .to_string();
        let begin = post_form(
            "IAuthenticationService/BeginAuthSessionViaQR/v1/",
            &[("input_json", &input_json)],
        )
        .map_err(|e| format!("{e:?}"))?;

        let mut client_id = value_as_string(begin.get("client_id"));
        let request_id = value_as_string(begin.get("request_id"));
        let mut url = value_as_string(begin.get("challenge_url"));
        if client_id.is_empty() || request_id.is_empty() || url.is_empty() {
            return Err("Steam returned incomplete QR auth response".into());
        }
        let interval = begin
            .get("interval")
            .and_then(|v| v.as_f64())
            .filter(|&f| f > 0.0)
            .unwrap_or(5.0);

        let qr = qr_image(&url)?;
        old_qrs.push(qr.clone());
        emit(json!({"state": "scan", "qr": qr.to_string_lossy(), "url": url}));

        let deadline = now_secs() + 180.0;
        let mut confirming = false;
        while now_secs() < deadline {
            if TERMINATED.load(Ordering::SeqCst) {
                return Ok(());
            }
            std::thread::sleep(Duration::from_secs_f64(interval));
            let r = match post_form(
                "IAuthenticationService/PollAuthSessionStatus/v1/",
                &[("client_id", &client_id), ("request_id", &request_id)],
            ) {
                Ok(r) => r,
                // A hiccup of the network while the code is being scanned: ask again
                Err(PostError::Other(_)) => continue,
                Err(e) => return Err(format!("{e:?}")),
            };

            let refresh = value_as_string(r.get("refresh_token"));
            if !refresh.is_empty() {
                let steamid = value_as_string(jwt_payload(&refresh).get("sub"));
                let account = value_as_string(r.get("account_name"));
                let access = value_as_string(r.get("access_token"));
                let mut session = Map::new();
                session.insert("account".into(), json!(account));
                session.insert("steamid".into(), json!(steamid));
                session.insert("access".into(), json!(access));
                session.insert("refresh".into(), json!(refresh));
                if steamid.is_empty()
                    || !keyring_save(
                        &session,
                        KEYRING_ATTRS,
                        "Steam sign-in (Caelestia live wallpapers)",
                    )
                {
                    emit(json!({"state": "error", "error": "Couldn't save the sign-in to the keyring"}));
                    return Ok(());
                }
                emit(json!({"state": "done", "account": account}));
                return Ok(());
            }

            let new_cid = value_as_string(r.get("new_client_id"));
            if !new_cid.is_empty() && new_cid != "0" {
                client_id = new_cid;
            }
            let new_url = value_as_string(r.get("new_challenge_url"));
            if !new_url.is_empty() && new_url != url {
                url = new_url;
                let qr = qr_image(&url)?;
                old_qrs.push(qr.clone());
                emit(json!({"state": "scan", "qr": qr.to_string_lossy(), "url": url}));
            } else if r
                .get("had_remote_interaction")
                .and_then(Value::as_bool)
                .unwrap_or(false)
                && !confirming
            {
                confirming = true;
                emit(json!({"state": "confirm"}));
            }
        }
        emit(json!({"state": "expired"}));
        Ok(())
    })();

    if let Err(e) = result {
        emit(json!({"state": "error", "error": e}));
    }
    for p in old_qrs {
        let _ = fs::remove_file(p);
    }
}

fn access_token() -> Result<String, String> {
    let mut s = keyring_load(KEYRING_ATTRS);
    let refresh = value_as_string(s.get("refresh"));
    if refresh.is_empty() {
        return Err("Not signed in to Steam".into());
    }
    let now = now_secs() as i64;
    if jwt_exp(&refresh) <= now + 60 {
        return Err("The Steam sign-in expired".into());
    }
    let access = value_as_string(s.get("access"));
    if jwt_exp(&access) > now + 60 {
        return Ok(access);
    }
    let steamid = value_as_string(s.get("steamid"));
    let r = post_form(
        "IAuthenticationService/GenerateAccessTokenForApp/v1/",
        &[("refresh_token", &refresh), ("steamid", &steamid)],
    )
    .map_err(|e| format!("Couldn't renew the Steam sign-in: {e:?}"))?;
    let new_access = value_as_string(r.get("access_token"));
    if new_access.is_empty() {
        return Err("Steam didn't renew the sign-in".into());
    }
    s.insert("access".into(), json!(new_access));
    let new_refresh = value_as_string(r.get("refresh_token"));
    if !new_refresh.is_empty() {
        s.insert("refresh".into(), json!(new_refresh));
    }
    keyring_save(
        &s,
        KEYRING_ATTRS,
        "Steam sign-in (Caelestia live wallpapers)",
    );
    Ok(new_access)
}

fn subscription(item: &str, subscribe: bool) {
    let token = match access_token() {
        Ok(t) => t,
        Err(why) => {
            emit(json!({"error": why, "signin": true}));
            return;
        }
    };
    let endpoint = if subscribe {
        "IPublishedFileService/Subscribe/v1/"
    } else {
        "IPublishedFileService/Unsubscribe/v1/"
    };
    match post_form(
        endpoint,
        &[
            ("access_token", &token),
            ("publishedfileid", item),
            ("list_type", "1"),
            ("appid", APPID),
            ("notify_client", "1"),
        ],
    ) {
        Ok(_) => emit(json!({"ok": true})),
        Err(PostError::HttpStatus(code)) => emit(json!({
            "error": format!("Steam refused it (HTTP {code})"),
            "signin": code == 401 || code == 403,
        })),
        Err(PostError::Other(e)) => emit(json!({"error": e})),
    }
}

fn qr_from_text(lines: &[String]) -> Option<PathBuf> {
    let rows: Vec<Vec<u8>> = lines
        .iter()
        .map(|line| {
            let chars: Vec<char> = line.chars().collect();
            let mut row = Vec::with_capacity(chars.len() / 2);
            let mut idx = 0;
            while idx + 1 < chars.len() {
                row.push(if chars[idx] == '█' && chars[idx + 1] == '█' {
                    1
                } else {
                    0
                });
                idx += 2;
            }
            row
        })
        .collect();
    let width = rows.iter().map(Vec::len).max().unwrap_or(0);
    if width == 0 || rows.is_empty() {
        return None;
    }
    let path = runtime_dir().join(format!("caelestia-depot-qr-{}.pbm", std::process::id()));
    let mut out = format!("P1\n{width} {}\n", rows.len());
    for r in &rows {
        for i in 0..width {
            if i > 0 {
                out.push(' ');
            }
            out.push(if r.get(i).copied().unwrap_or(0) != 0 {
                '1'
            } else {
                '0'
            });
        }
        out.push('\n');
    }
    if fs::write(&path, out).is_ok() {
        Some(path)
    } else {
        None
    }
}

fn rename_exchange(src: &Path, dst: &Path) -> bool {
    let Ok(c_src) = CString::new(src.as_os_str().as_encoded_bytes()) else {
        return false;
    };
    let Ok(c_dst) = CString::new(dst.as_os_str().as_encoded_bytes()) else {
        return false;
    };
    // SAFETY: Linux renameat2 syscall with valid NUL-terminated path pointers and RENAME_EXCHANGE = 2.
    let rc = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            c_src.as_ptr(),
            libc::AT_FDCWD,
            c_dst.as_ptr(),
            2 as libc::c_uint,
        )
    };
    rc == 0
}

fn swap_dir(src: &Path, dst: &Path, backup_dir: &Path) -> Result<(), String> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    if fs::symlink_metadata(dst).is_err() {
        return fs::rename(src, dst).map_err(|e| e.to_string());
    }
    if rename_exchange(src, dst) {
        let _ = fs::remove_dir_all(src);
        return Ok(());
    }
    fs::create_dir_all(backup_dir).map_err(|e| e.to_string())?;
    let name = dst
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| "item".into());
    let backup = backup_dir.join(format!("{name}.old.{}", std::process::id()));
    let _ = fs::remove_dir_all(&backup);
    fs::rename(dst, &backup).map_err(|e| e.to_string())?;
    if let Err(e) = fs::rename(src, dst) {
        let _ = fs::rename(&backup, dst);
        return Err(e.to_string());
    }
    let _ = fs::remove_dir_all(&backup);
    Ok(())
}

fn which_bin(name: &str) -> bool {
    let Some(path_var) = env::var_os("PATH") else {
        return false;
    };
    for dir in env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if candidate.is_file()
            && let Ok(meta) = fs::metadata(&candidate)
            && meta.permissions().mode() & 0o111 != 0
        {
            return true;
        }
    }
    false
}

fn strip_ansi(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' && chars.peek() == Some(&'[') {
            chars.next();
            for ch in chars.by_ref() {
                if ch.is_ascii_alphabetic() {
                    break;
                }
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn spawn_pty(cmd: &[String]) -> Result<(libc::pid_t, libc::c_int), String> {
    // SAFETY: POSIX PTY creation (`posix_openpt`, `grantpt`, `unlockpt`, `ptsname`) + `fork` + `execvp`.
    unsafe {
        let master = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
        if master < 0 {
            return Err("posix_openpt failed".into());
        }
        if libc::grantpt(master) != 0 || libc::unlockpt(master) != 0 {
            libc::close(master);
            return Err("grantpt/unlockpt failed".into());
        }
        let slave_ptr = libc::ptsname(master);
        if slave_ptr.is_null() {
            libc::close(master);
            return Err("ptsname failed".into());
        }
        let slave_name = CStr::from_ptr(slave_ptr).to_owned();
        let pid = libc::fork();
        if pid < 0 {
            libc::close(master);
            return Err("fork failed".into());
        }
        if pid == 0 {
            libc::close(master);
            libc::setsid();
            let slave = libc::open(slave_name.as_ptr(), libc::O_RDWR);
            if slave >= 0 {
                libc::ioctl(slave, libc::TIOCSCTTY as _, 0);
                libc::dup2(slave, 0);
                libc::dup2(slave, 1);
                libc::dup2(slave, 2);
                if slave > 2 {
                    libc::close(slave);
                }
            }
            let c_args: Vec<CString> = cmd
                .iter()
                .filter_map(|s| CString::new(s.as_str()).ok())
                .collect();
            let mut ptrs: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
            ptrs.push(std::ptr::null());
            libc::execvp(ptrs[0], ptrs.as_ptr());
            libc::_exit(127);
        }
        Ok((pid, master))
    }
}

fn download(item: &str) {
    if !which_bin("depotdownloader") {
        emit(json!({"state": "error", "error": "DepotDownloader isn't installed"}));
        return;
    }

    let lib = library_dir();
    let marker = lib.join(".depot-account");
    let account = fs::read_to_string(&marker)
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let target = lib.join("workshop").join(item);
    let tmp = lib.join(".downloading").join(item);
    let _ = fs::remove_dir_all(&tmp);
    if let Err(e) = fs::create_dir_all(&tmp) {
        emit(json!({"state": "error", "error": e.to_string()}));
        return;
    }

    let mut cmd = vec![
        "depotdownloader".to_string(),
        "-app".into(),
        APPID.into(),
        "-pubfile".into(),
        item.into(),
        "-dir".into(),
        tmp.to_string_lossy().into_owned(),
        "-loginid".into(),
        DEPOT_LOGINID.into(),
        "-remember-password".into(),
    ];
    if account.is_empty() {
        cmd.push("-qr".into());
    } else {
        cmd.push("-username".into());
        cmd.push(account.clone());
    }

    depot_restore();
    let (pid, fd) = match spawn_pty(&cmd) {
        Ok(pair) => pair,
        Err(e) => {
            depot_stash();
            let _ = fs::remove_dir_all(&tmp);
            emit(json!({"state": "error", "error": e}));
            return;
        }
    };

    let mut qr_lines: Vec<String> = Vec::new();
    let mut in_qr = false;
    let mut buf = String::new();
    let mut qr_path: Option<PathBuf> = None;
    let mut asked_password = false;
    let mut reaped = false;
    let mut exit_code: i32 = 1;
    let mut raw_buf = [0u8; 4096];

    loop {
        if TERMINATED.load(Ordering::SeqCst) {
            break;
        }
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: polling valid PTY master file descriptor with 1000ms timeout.
        let rc = unsafe { libc::poll(&mut pfd, 1, 1000) };
        if rc < 0 {
            break;
        }
        if rc == 0 {
            if in_qr {
                in_qr = false;
                if !qr_lines.is_empty() {
                    qr_path = qr_from_text(&qr_lines);
                    if let Some(ref qp) = qr_path {
                        emit(json!({"state": "qr", "qr": qp.to_string_lossy()}));
                    }
                }
            }
            continue;
        }
        // SAFETY: reading into stack buffer from valid PTY master fd.
        let n = unsafe { libc::read(fd, raw_buf.as_mut_ptr().cast(), raw_buf.len()) };
        if n <= 0 {
            break;
        }
        let chunk = String::from_utf8_lossy(&raw_buf[..n as usize]);
        buf.push_str(&chunk);
        if !account.is_empty() && buf.to_ascii_lowercase().contains("password") {
            asked_password = true;
            break;
        }
        while let Some(nl) = buf.find('\n') {
            let raw_line = buf[..nl].to_string();
            buf.drain(..=nl);
            let line = strip_ansi(&raw_line).trim_end_matches('\r').to_string();
            if line.contains("sign in with this QR code") {
                in_qr = true;
                qr_lines.clear();
                continue;
            }
            if in_qr {
                if line.trim().is_empty() {
                    continue;
                }
                if line.contains("██") {
                    qr_lines.push(line);
                    continue;
                }
                in_qr = false;
                if !qr_lines.is_empty() {
                    qr_path = qr_from_text(&qr_lines);
                    if let Some(ref qp) = qr_path {
                        emit(json!({"state": "qr", "qr": qp.to_string_lossy()}));
                    }
                }
            }
            let trimmed = line.trim_start();
            if let Some(pct_idx) = trimmed.find('%')
                && let Ok(pct) = trimmed[..pct_idx].parse::<f64>()
            {
                emit(json!({"state": "progress", "percent": pct}));
            } else {
                let low = line.to_ascii_lowercase();
                if ["error", "failed", "denied", "not available", "invalid"]
                    .iter()
                    .any(|w| low.contains(w))
                {
                    let clipped: String = line.trim().chars().take(300).collect();
                    emit(json!({"state": "log", "line": clipped}));
                }
            }
        }
    }

    // SAFETY: closing PTY master fd and waiting/terminating child PID cleanly.
    unsafe {
        libc::close(fd);
        if !asked_password && !TERMINATED.load(Ordering::SeqCst) {
            let mut status: libc::c_int = 0;
            if libc::waitpid(pid, &mut status, 0) == pid {
                reaped = true;
                exit_code = if libc::WIFEXITED(status) {
                    libc::WEXITSTATUS(status)
                } else {
                    1
                };
            }
        }
        if !reaped {
            libc::kill(pid, libc::SIGTERM);
            let mut status: libc::c_int = 0;
            libc::waitpid(pid, &mut status, 0);
            let _ = fs::remove_dir_all(&tmp);
        }
    }
    if let Some(qp) = qr_path {
        let _ = fs::remove_file(qp);
    }
    depot_stash();

    if TERMINATED.load(Ordering::SeqCst) {
        return;
    }
    if asked_password {
        let _ = fs::remove_file(&marker);
        emit(json!({
            "state": "error",
            "error": "Steam needs you to sign in again: download it once more to get a new code",
            "signin": true,
        }));
        return;
    }

    let _ = fs::remove_dir_all(tmp.join(".DepotDownloader"));
    let pj = tmp.join("project.json");
    if exit_code != 0 || !pj.is_file() {
        let _ = fs::remove_dir_all(&tmp);
        emit(json!({
            "state": "error",
            "error": "The download failed (does this account own Wallpaper Engine?)",
        }));
        return;
    }
    let _ = fs::OpenOptions::new()
        .write(true)
        .open(&pj)
        .and_then(|f| f.set_modified(SystemTime::now()));

    if let Err(e) = swap_dir(&tmp, &target, &lib.join(".downloading")) {
        let _ = fs::remove_dir_all(&tmp);
        emit(json!({"state": "error", "error": format!("Could not install wallpaper update: {e}")}));
        return;
    }

    if account.is_empty() {
        let name = value_as_string(keyring_load(KEYRING_ATTRS).get("account"));
        if !name.is_empty() {
            let _ = fs::write(&marker, name);
        }
    }
    emit(json!({"state": "done", "path": target.to_string_lossy()}));
}

fn remove_item(item: &str) {
    let workshop_dir = library_dir().join("workshop");
    let Ok(workshop_real) = fs::canonicalize(&workshop_dir) else {
        emit(json!({"error": "Not in the library"}));
        return;
    };
    let Ok(target) = fs::canonicalize(workshop_dir.join(item)) else {
        emit(json!({"error": "Not in the library"}));
        return;
    };
    if target.parent() != Some(workshop_real.as_path()) || !target.is_dir() {
        emit(json!({"error": "Not in the library"}));
        return;
    }
    if let Err(e) = fs::remove_dir_all(&target) {
        emit(json!({"error": e.to_string()}));
        return;
    }
    emit(json!({"ok": true}));
}

pub fn run(args: &[String]) -> i32 {
    install_sigterm_handler();
    let cmd = args.first().map(String::as_str).unwrap_or("");
    let arg2 = args.get(1).map(String::as_str).unwrap_or("");
    let is_digits = !arg2.is_empty() && arg2.bytes().all(|b| b.is_ascii_digit());
    match cmd {
        "login" => login(),
        "status" => {
            let s = keyring_load(KEYRING_ATTRS);
            let refresh = value_as_string(s.get("refresh"));
            let exp = jwt_exp(&refresh);
            let signed_in = !refresh.is_empty() && (exp as f64) > now_secs();
            emit(json!({
                "signedIn": signed_in,
                "account": value_as_string(s.get("account")),
                "expires": exp,
            }));
        }
        "logout" => {
            keyring_clear();
            emit(json!({"ok": true}));
        }
        "download" if is_digits => download(arg2),
        "remove" if is_digits => remove_item(arg2),
        "subscribe" | "unsubscribe" if is_digits => subscription(arg2, cmd == "subscribe"),
        _ => {
            eprintln!("usage: caelestia-wpe-steam login|status|logout|subscribe|unsubscribe|download|remove [ID]");
            return 2;
        }
    }
    0
}
