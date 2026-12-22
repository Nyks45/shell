//! Caelestia settings: a Logitech mouse's own settings (`caelestia-devices`).
//!
//! The Zenbook S 14 branch keeps only the mouse: lighting (OpenRGB, MSI) and the
//! desktop board's fans were removed with that hardware.

mod battery;
mod edges;
mod mouse;
mod rest;
mod warm;

use std::collections::HashSet;
use std::fs;
use std::io::Read;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const USAGE: &str = "Caelestia settings: a Logitech mouse (runs as the user; JSON out).

    caelestia-devices mouse                the Logitech mouse (Solaar): DPI, report rate, onboard profile, battery
    caelestia-devices mouse-set KEY VALUE  profile on|off, dpi N, rate 1ms|... (saved; applied again on reconnect)
    caelestia-devices keep                 stay running: apply the mouse's saved settings when it connects
    caelestia-devices touchpad-edges       stay running: slide along the touchpad's left edge for volume, right for brightness;
                                           two fingers in from the right edge open the notifications
    caelestia-devices battery-record       stay running: on battery, note what each app uses (hourly, for a week)
    caelestia-devices battery-use [HOURS]  what used the battery over the last HOURS (24)
    caelestia-devices app-rest             stay running: pause the apps whose process ids come on stdin while they're busy
    caelestia-devices warm learn CLASS PID note which files an app that just started uses
    caelestia-devices warm load [--now]    on the charger, read the most used apps' files into free memory
    caelestia-devices warm forget          what it learnt
";


#[allow(non_snake_case)]
pub(crate) fn MOUSE_PATH() -> PathBuf {
    config_dir().join("mouse.json")
}

fn config_dir() -> PathBuf {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let home = std::env::var_os("HOME").unwrap_or_else(|| "/tmp".into());
            PathBuf::from(home).join(".config")
        });
    base.join("caelestia")
}

pub(crate) fn read_trimmed(path: &Path) -> Option<String> {
    fs::read_to_string(path).ok().map(|s| s.trim().to_string())
}

pub(crate) fn out_json(val: &serde_json::Value) {
    if let Ok(s) = serde_json::to_string(val) {
        println!("{s}");
    }
}

pub(crate) fn load_json(path: &Path, default: serde_json::Value) -> serde_json::Value {
    fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or(default)
}

pub(crate) fn save_json(path: &Path, data: &serde_json::Value) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let tmp = PathBuf::from(format!("{}.tmp", path.display()));
    let body = serde_json::to_string_pretty(data).map_err(|e| e.to_string())?;
    fs::write(&tmp, body).map_err(|e| e.to_string())?;
    fs::rename(&tmp, path).map_err(|e| e.to_string())
}

pub(crate) fn sh(bin: &str, args: &[&str], timeout_secs: u64) -> String {
    let Ok(mut child) = Command::new(bin)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return String::new();
    };
    let mut stdout_pipe = child.stdout.take();
    let reader = thread::spawn(move || {
        let mut buf = String::new();
        if let Some(ref mut out) = stdout_pipe {
            let _ = out.read_to_string(&mut buf);
        }
        buf
    });
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break;
            }
        }
    }
    reader.join().unwrap_or_default()
}

fn keep_mouse() -> bool {
    let saved = load_json(&MOUSE_PATH(), serde_json::json!({}));
    let mut want = false;
    for m in mouse::mouse_info() {
        let name = m.get("name").and_then(|v| v.as_str()).unwrap_or_default();
        if let Some(st) = saved.get(name).and_then(|v| v.as_object())
            && st.get("profile").and_then(|v| v.as_str()) == Some("off")
        {
            want = true;
            mouse::mouse_apply(name, st, None);
        }
    }
    if !want {
        return true;
    }
    let mo = mouse::Mouse::open();
    mo.state().profile.as_deref() == Some("Disabled")
}

// Stays running (caelestia-devices.service): when a Logitech receiver or mouse
// appears (hidraw add, or a new HID++ battery comes online), applies its saved
// DPI and report rate again.
fn cmd_keep() -> i32 {
    let Ok(mut mon) = Command::new("udevadm")
        .args([
            "monitor",
            "--udev",
            "--subsystem-match=hidraw",
            "--subsystem-match=power_supply",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return 1;
    };
    let Some(mut out_pipe) = mon.stdout.take() else {
        let _ = mon.kill();
        let _ = mon.wait();
        return 1;
    };
    let fd = out_pipe.as_raw_fd();

    let mut seen: HashSet<PathBuf> = HashSet::new();
    let mut retry_at: Option<Instant> = None;
    let mut buf = [0u8; 65536];

    // Initial check before blocking on udev events.
    let now = mouse::online_hidpp_batteries();
    if !now.is_empty() {
        if keep_mouse() {
            seen = now;
        } else {
            seen.clear();
            retry_at = Some(Instant::now() + Duration::from_secs(10));
        }
    }

    loop {
        let timeout_ms = match retry_at {
            Some(at) => {
                let rem = at.saturating_duration_since(Instant::now());
                rem.as_nanos().div_ceil(1_000_000).min(i32::MAX as u128) as i32
            }
            None => -1,
        };
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: `pfd` points to an initialized `pollfd` array of length 1 whose fd stays open.
        let ready = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
        if ready > 0 {
            let n: usize = out_pipe.read(&mut buf).unwrap_or_default();
            if n == 0 {
                let _ = mon.wait();
                return 1;
            }
            // Laptop battery changes share the power_supply monitor. Only skip
            // complete unrelated reports, and never skip an outstanding retry.
            let events = String::from_utf8_lossy(&buf[..n]);
            if events.ends_with('\n')
                && !events.contains("(hidraw)")
                && !events.contains("hidpp_battery_")
                && retry_at.is_none_or(|at| Instant::now() < at)
            {
                continue;
            }
            if events.contains(" add ") {
                // A receiver plugged in: its mouse comes online a moment later
                thread::sleep(Duration::from_secs(2));
                seen.clear();
                retry_at = None;
            }
        }
        let now = mouse::online_hidpp_batteries();
        if now.difference(&seen).next().is_some() {
            if retry_at.map_or(true, |at| Instant::now() >= at) {
                if keep_mouse() {
                    seen = now.clone();
                    retry_at = None;
                } else {
                    retry_at = Some(Instant::now() + Duration::from_secs(10));
                }
            }
        } else {
            retry_at = None;
        }
        seen.retain(|p| now.contains(p));
    }
}

fn self_test() -> i32 {
    let raw = [0x01, 0x05, 0x80, 0x0a, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02];
    if mouse::parse_dpi_reply(&raw) != Some((1408, 2)) {
        eprintln!("parse_dpi_reply self-test failed");
        return 1;
    }
    if mouse::parse_battery_reply(&[0, 8, 1]) != Some((90, true)) {
        eprintln!("parse_battery_reply self-test failed");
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
    let res = match args[0].as_str() {
        "mouse" => Ok(mouse::cmd_mouse()),
        "mouse-set" => mouse::cmd_mouse_set(&args[1..]),
        "keep" => Ok(cmd_keep()),
        "touchpad-edges" => Ok(edges::cmd_touchpad_edges()),
        "app-rest" => Ok(rest::cmd_rest()),
        "warm" => warm::cmd_warm(&args[1..]),
        "battery-record" => Ok(battery::cmd_record()),
        "battery-use" => battery::cmd_show(args.get(1).map_or("24", String::as_str)),
        _ => {
            eprintln!("{USAGE}");
            return 2;
        }
    };
    match res {
        Ok(code) => code,
        Err(msg) => {
            eprintln!("{msg}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hidpp_reply_parsing() {
        assert_eq!(mouse::parse_battery_reply(&[75, 0, 0]), Some((75, false)));
        assert_eq!(mouse::parse_battery_reply(&[0, 4, 2]), Some((50, true)));
        assert_eq!(mouse::parse_battery_reply(&[0, 0, 0]), None);
        assert_eq!(
            mouse::parse_dpi_reply(&[0, 0x06, 0x40, 0, 0, 0, 0, 0, 0, 3]),
            Some((1600, 3))
        );
    }
}
