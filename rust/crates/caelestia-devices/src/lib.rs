//! Caelestia settings: lighting, fans and the gaming mouse (`caelestia-devices`).

mod fans;
mod mouse;
mod msi;
mod openrgb;

use std::collections::HashSet;
use std::fs;
use std::io::Read;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use msi::{is_msi_mode, msi_apply, msi_device_json, msi_path, msi_state};
use openrgb::{
    COLOR_MODE_SPECIFIC, COLOR_PER_LED, COLOR_RANDOM, MODE_HAS_BRIGHTNESS, MODE_HAS_SPEED,
    MODE_MANUAL_SAVE, MODE_PER_LED, RawController, RawMode, Sdk, device_id, device_type_name,
    parse_hex_rgb,
};

const USAGE: &str = "Caelestia settings: lighting, fans and the gaming mouse (runs as the user; JSON out).

    caelestia-devices lighting             RGB devices (OpenRGB's server), their modes, and the saved choices
    caelestia-devices lighting-set         change one device (JSON on stdin: {device, mode, colors|color, brightness, speed})
    caelestia-devices lighting-restore     apply the saved choices (at login: the keyboard forgets its colours)
    caelestia-devices mouse                the Logitech mouse (Solaar): DPI, report rate, onboard profile, battery
    caelestia-devices mouse-set KEY VALUE  profile on|off, dpi N, rate 1ms|... (saved; applied again on reconnect)
    caelestia-devices fans                 fans (board and graphics card), temperatures, the fan settings
    caelestia-devices keep                 stay running: restore lighting and the mouse at login and on reconnect
";

#[allow(non_snake_case)]
pub(crate) fn LIGHTING_PATH() -> PathBuf {
    config_dir().join("lighting.json")
}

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

fn connect_wait(wait_secs: u64) -> Option<Sdk> {
    let end = Instant::now() + Duration::from_secs(wait_secs);
    loop {
        if let Ok(sdk) = Sdk::connect_once(Duration::from_secs(3)) {
            return Some(sdk);
        }
        if Instant::now() >= end {
            return None;
        }
        thread::sleep(Duration::from_secs(1));
    }
}

fn server_state() -> (bool, bool) {
    let active = sh(
        "systemctl",
        &["--user", "is-active", "caelestia-openrgb.service"],
        30,
    )
    .trim()
        == "active";
    let enabled = sh(
        "systemctl",
        &["--user", "is-enabled", "caelestia-openrgb.service"],
        30,
    )
    .trim()
        == "enabled";
    (active, enabled)
}

fn is_msi_controller(c: &RawController) -> bool {
    c.vendor == "MSI" && c.kind == 0 && c.description.contains("185")
}

fn cmd_lighting() -> i32 {
    let (active, enabled) = server_state();
    let saved = load_json(&LIGHTING_PATH(), serde_json::json!({}));
    let mut sdk = connect_wait(if active { 8 } else { 0 });
    let mut devices = Vec::new();
    let server_up = sdk.is_some();

    if let Some(ref mut client) = sdk
        && let Ok(ctrls) = client.controllers()
    {
        for c in ctrls {
            if is_msi_controller(&c)
                && let Ok(v) = msi_device_json(&c)
            {
                devices.push(v);
                continue;
            }
            let did = device_id(&c);
            let st = saved
                .get("devices")
                .and_then(|d| d.get(&did))
                .cloned()
                .unwrap_or_else(|| serde_json::json!({}));

            let modes: Vec<serde_json::Value> = c
                .modes
                .iter()
                .map(|m| {
                    serde_json::json!({
                        "name": m.name,
                        "flags": m.flags,
                        "colorMode": m.color_mode,
                        "speed": (m.flags & MODE_HAS_SPEED) != 0,
                        "brightness": (m.flags & MODE_HAS_BRIGHTNESS) != 0,
                        "perLed": m.color_mode == COLOR_PER_LED || (m.flags & MODE_PER_LED) != 0,
                        "colors": m.color_mode == COLOR_MODE_SPECIFIC,
                        "colorsMax": m.colors_max,
                        "saves": (m.flags & MODE_MANUAL_SAVE) != 0,
                    })
                })
                .collect();

            let active_mode_name = usize::try_from(c.active_mode)
                .ok()
                .and_then(|i| c.modes.get(i))
                .map(|m| m.name.as_str())
                .unwrap_or("");

            let zones: Vec<&openrgb::RawZone> = c.zones.iter().filter(|z| z.leds > 0).collect();
            let empty_zones: Vec<&str> = c
                .zones
                .iter()
                .filter(|z| z.leds == 0)
                .map(|z| z.name.as_str())
                .collect();

            devices.push(serde_json::json!({
                "id": did,
                "name": c.name,
                "type": device_type_name(c.kind),
                "vendor": c.vendor,
                "mode": active_mode_name,
                "modes": modes,
                "zones": zones,
                "emptyZones": empty_zones,
                "leds": c.leds,
                "colors": c.colors,
                "saved": st,
            }));
        }
    }

    let follow_accent = saved
        .get("followAccent")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    out_json(&serde_json::json!({
        "server": server_up,
        "service": active,
        "enabled": enabled,
        "installed": Path::new("/usr/bin/openrgb").exists(),
        "devices": devices,
        "followAccent": follow_accent,
    }));
    0
}

fn pick_static_mode(c: &RawController, fallback: &str) -> String {
    if let Some(m) = c
        .modes
        .iter()
        .find(|m| m.name.eq_ignore_ascii_case("static") && m.color_mode == COLOR_PER_LED)
    {
        return m.name.clone();
    }
    if let Some(m) = c.modes.iter().find(|m| m.color_mode == COLOR_PER_LED) {
        return m.name.clone();
    }
    fallback.to_string()
}

fn apply_controller(
    sdk: &mut Sdk,
    c: &RawController,
    st: &serde_json::Map<String, serde_json::Value>,
) -> Result<(), String> {
    let want_mode = st.get("mode").and_then(|v| v.as_str());
    let Some(found) = c.modes.iter().find(|x| Some(x.name.as_str()) == want_mode) else {
        return Err(format!(
            "{} has no mode {}",
            c.name,
            want_mode.unwrap_or("None")
        ));
    };
    let mut m: RawMode = found.clone();
    if (m.flags & MODE_HAS_BRIGHTNESS) != 0
        && let Some(b) = st.get("brightness").and_then(|v| v.as_f64())
    {
        let b = b.clamp(0.0, 100.0);
        let span = (m.brightness_max.saturating_sub(m.brightness_min)) as f64;
        let v = (m.brightness_min as f64 + span * b / 100.0).round_ties_even();
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        {
            m.brightness = v.max(0.0) as u32;
        }
    }
    if (m.flags & MODE_HAS_SPEED) != 0
        && let Some(s) = st.get("speed").and_then(|v| v.as_f64())
    {
        let s = s.clamp(0.0, 100.0);
        let lo = m.speed_min as f64;
        let hi = m.speed_max as f64;
        let v = (lo + (hi - lo) * s / 100.0).round_ties_even();
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        {
            m.speed = v.max(0.0) as u32;
        }
    }
    let mut colors: Vec<String> = Vec::new();
    if let Some(arr) = st.get("colors").and_then(|v| v.as_array()) {
        for x in arr {
            if let Some(s) = x.as_str() {
                colors.push(s.to_string());
            }
        }
    }
    if colors.is_empty()
        && let Some(cstr) = st.get("color").and_then(|v| v.as_str())
        && !cstr.is_empty()
    {
        colors.push(cstr.to_string());
    }

    if m.color_mode == COLOR_MODE_SPECIFIC && !colors.is_empty() {
        let clamped = colors.len().max(m.colors_min as usize).min(m.colors_max as usize);
        let n = clamped.max(1);
        let last = colors.last().expect("non-empty").clone();
        let mut padded = colors.clone();
        padded.resize(n, last);
        m.colors = padded;
        m.color_mode = COLOR_MODE_SPECIFIC;
    } else if m.color_mode == COLOR_RANDOM && !colors.is_empty() && (m.flags & MODE_PER_LED) != 0 {
        m.color_mode = COLOR_PER_LED;
    }

    sdk.update_mode(c.index, &m, false)?;
    if m.color_mode == COLOR_PER_LED && !colors.is_empty() && !c.leds.is_empty() {
        let last = colors.last().expect("non-empty").clone();
        let mut leds = colors;
        leds.resize(c.leds.len(), last);
        sdk.update_leds(c.index, &leds)?;
    }
    if (m.flags & MODE_MANUAL_SAVE) != 0 {
        thread::sleep(Duration::from_millis(100));
        sdk.update_mode(c.index, &m, true)?;
    }
    Ok(())
}

fn is_valid_hex(s: &str) -> bool {
    let h = s.strip_prefix('#').unwrap_or(s);
    h.len() == 6 && h.bytes().all(|b| b.is_ascii_hexdigit())
}

fn cmd_lighting_set() -> Result<i32, String> {
    let mut stdin_str = String::new();
    std::io::stdin()
        .read_to_string(&mut stdin_str)
        .map_err(|e| e.to_string())?;
    let req: serde_json::Value = serde_json::from_str(&stdin_str).map_err(|e| e.to_string())?;
    let req_obj = req
        .as_object()
        .ok_or_else(|| "invalid JSON object".to_string())?;

    let mut sdk = connect_wait(3).ok_or_else(|| "the lighting service isn't running".to_string())?;
    let mut saved = load_json(&LIGHTING_PATH(), serde_json::json!({}));
    if !saved.is_object() {
        saved = serde_json::json!({});
    }

    if let Some(fa) = req_obj.get("followAccent").and_then(|v| v.as_bool()) {
        saved
            .as_object_mut()
            .expect("object")
            .insert("followAccent".into(), serde_json::json!(fa));
    }

    let req_dev = req_obj.get("device").and_then(|v| v.as_str());
    let all_devs = req_dev.is_none() || req_dev == Some("*");
    let ctrls = sdk.controllers()?;
    let targets: Vec<RawController> = ctrls
        .into_iter()
        .filter(|c| all_devs || Some(device_id(c).as_str()) == req_dev)
        .collect();
    if !all_devs && targets.is_empty() {
        return Err("no such lighting device".to_string());
    }

    let apply_change = req_obj.contains_key("mode")
        || req_obj.contains_key("color")
        || req_obj.contains_key("colors");
    if apply_change {
        for c in &targets {
            let did = device_id(c);
            let mut st = saved
                .get("devices")
                .and_then(|d| d.get(&did))
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();

            for k in ["mode", "brightness", "speed"] {
                if let Some(v) = req_obj.get(k) {
                    st.insert(k.to_string(), v.clone());
                }
            }
            if let Some(cols_val) = req_obj.get("colors") {
                let arr = cols_val
                    .as_array()
                    .ok_or_else(|| "not a colour".to_string())?;
                let mut norm = Vec::with_capacity(arr.len());
                for x in arr {
                    let s = x.as_str().ok_or_else(|| "not a colour".to_string())?;
                    if !is_valid_hex(s) {
                        return Err("not a colour".to_string());
                    }
                    let _ = parse_hex_rgb(s)?;
                    norm.push(serde_json::json!(s.trim_start_matches('#').to_ascii_lowercase()));
                }
                st.insert("colors".into(), serde_json::Value::Array(norm));
                st.remove("color");
            } else if let Some(col_val) = req_obj.get("color") {
                let s = col_val
                    .as_str()
                    .ok_or_else(|| "not a colour".to_string())?;
                if !is_valid_hex(s) {
                    return Err("not a colour".to_string());
                }
                st.insert(
                    "color".into(),
                    serde_json::json!(s.trim_start_matches('#').to_ascii_lowercase()),
                );
                st.remove("colors");
            }

            if !st.contains_key("mode") {
                let default_name = c.modes.first().map(|m| m.name.as_str()).unwrap_or("");
                let picked = pick_static_mode(c, default_name);
                st.insert("mode".into(), serde_json::json!(picked));
            }

            if is_msi_controller(c) {
                let path = msi_path()
                    .ok_or_else(|| "the board's lighting device wasn't found".to_string())?;
                if all_devs {
                    st.insert("mode".into(), serde_json::json!("Static"));
                } else if st
                    .get("mode")
                    .and_then(|v| v.as_str())
                    .is_none_or(|m| !is_msi_mode(m))
                {
                    let cur = msi_state(&path)?;
                    st.insert("mode".into(), serde_json::json!(cur.mode));
                }
                msi_apply(&path, &st)?;
                let devices_map = saved
                    .as_object_mut()
                    .expect("object")
                    .entry("devices")
                    .or_insert_with(|| serde_json::json!({}))
                    .as_object_mut()
                    .ok_or_else(|| "invalid lighting config".to_string())?;
                devices_map.insert(did, serde_json::Value::Object(st));
                continue;
            }

            if all_devs {
                let cur = st.get("mode").and_then(|v| v.as_str()).unwrap_or("");
                let picked = pick_static_mode(c, cur);
                st.insert("mode".into(), serde_json::json!(picked));
            }

            apply_controller(&mut sdk, c, &st)?;
            let devices_map = saved
                .as_object_mut()
                .expect("object")
                .entry("devices")
                .or_insert_with(|| serde_json::json!({}))
                .as_object_mut()
                .ok_or_else(|| "invalid lighting config".to_string())?;
            devices_map.insert(did, serde_json::Value::Object(st));
        }
    }

    save_json(&LIGHTING_PATH(), &saved)?;
    println!("Saved");
    Ok(0)
}

fn lighting_restore_wait(wait_secs: u64) -> Result<(), String> {
    let saved = load_json(&LIGHTING_PATH(), serde_json::json!({}));
    let Some(saved_devs) = saved.get("devices").and_then(|v| v.as_object()) else {
        return Ok(());
    };
    if saved_devs.is_empty() {
        return Ok(());
    }
    let mut sdk = connect_wait(wait_secs)
        .ok_or_else(|| "the lighting service isn't running".to_string())?;

    let end = Instant::now() + Duration::from_secs(wait_secs);
    let mut cs: Vec<RawController> = Vec::new();
    let mut stable: u32 = 0;
    let saved_ids: HashSet<&str> = saved_devs.keys().map(String::as_str).collect();
    loop {
        let now = sdk.controllers().unwrap_or_default();
        if !now.is_empty() && now.len() == cs.len() {
            stable += 1;
        } else {
            stable = 0;
        }
        cs = now;
        let seen_ids: HashSet<String> = cs.iter().map(device_id).collect();
        let all_present = saved_ids.iter().all(|id| seen_ids.contains(*id));
        if all_present || stable >= 6 || Instant::now() >= end {
            break;
        }
        thread::sleep(Duration::from_secs(1));
    }

    for c in &cs {
        if is_msi_controller(c) {
            continue;
        }
        let did = device_id(c);
        if let Some(st) = saved_devs.get(&did).and_then(|v| v.as_object())
            && let Err(e) = apply_controller(&mut sdk, c, st)
        {
            eprintln!("{}: {e}", c.name);
        }
    }
    Ok(())
}

fn cmd_lighting_restore(args: &[String]) -> Result<i32, String> {
    let wait = if let Some(a) = args.first() {
        a.parse::<u64>().map_err(|_| "usage: see caelestia-devices --help".to_string())?
    } else {
        30
    };
    lighting_restore_wait(wait)?;
    Ok(0)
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

fn cmd_keep() -> i32 {
    let Ok(mut mon) = Command::new("udevadm")
        .args(["monitor", "--udev", "--subsystem-match=hidraw"])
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

    let _ = lighting_restore_wait(40);

    let mut seen: HashSet<PathBuf> = HashSet::new();
    let mut retry = Instant::now();
    let mut last = Instant::now();
    let mut buf = [0u8; 65536];

    loop {
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: `pfd` points to an initialized `pollfd` array of length 1 whose fd stays open.
        let ready = unsafe { libc::poll(&mut pfd, 1, 3000) };
        if ready > 0 {
            let n: usize = out_pipe.read(&mut buf).unwrap_or_default();
            if n == 0 {
                let _ = mon.wait();
                return 1;
            }
            if buf[..n].windows(5).any(|w| w == b" add ")
                && last.elapsed() >= Duration::from_secs(3)
            {
                thread::sleep(Duration::from_secs(2));
                last = Instant::now();
                let _ = lighting_restore_wait(40);
                seen.clear();
            }
        }
        let now = mouse::online_hidpp_batteries();
        if now.difference(&seen).next().is_some() && Instant::now() >= retry {
            if keep_mouse() {
                seen = now.clone();
            } else {
                retry = Instant::now() + Duration::from_secs(10);
            }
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
    let mut msi_buf = [0u8; 185];
    if msi::encode_msi_apply(&mut msi_buf, "Static", 80.0, 50.0, &["aabbcc".to_string()]).is_err()
    {
        eprintln!("msi encode failed");
        return 1;
    }
    let decoded = msi::decode_msi_state(&msi_buf);
    if decoded.mode != "Static" || decoded.brightness != 80 || decoded.colors[0] != "aabbcc" {
        eprintln!("msi roundtrip mismatch: {decoded:?}");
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
        "lighting" => Ok(cmd_lighting()),
        "lighting-set" => cmd_lighting_set(),
        "lighting-restore" => cmd_lighting_restore(&args[1..]),
        "mouse" => Ok(mouse::cmd_mouse()),
        "mouse-set" => mouse::cmd_mouse_set(&args[1..]),
        "fans" => Ok(fans::cmd_fans()),
        "keep" => Ok(cmd_keep()),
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
    use openrgb::{Parser, serialize_mode};

    fn sample_mode_bytes(proto: u32) -> Vec<u8> {
        let m = RawMode {
            index: 0,
            name: "Static".to_string(),
            value: 1,
            flags: MODE_HAS_SPEED | MODE_HAS_BRIGHTNESS | MODE_PER_LED,
            speed_min: 0,
            speed_max: 100,
            brightness_min: 0,
            brightness_max: 255,
            colors_min: 1,
            colors_max: 4,
            speed: 50,
            brightness: 128,
            direction: 0,
            color_mode: COLOR_PER_LED,
            colors: vec!["ff00aa".to_string()],
        };
        serialize_mode(&m, proto).unwrap()
    }

    #[test]
    fn openrgb_controller_parse_roundtrip() {
        let mut body = Vec::new();
        body.extend_from_slice(&0u32.to_le_bytes()); // total len
        body.extend_from_slice(&5i32.to_le_bytes()); // keyboard
        for s in ["Keychron", "Vendor", "Desc", "1.0", "SER123", "HID"] {
            let mut b = s.as_bytes().to_vec();
            b.push(0);
            body.extend_from_slice(&u16::try_from(b.len()).unwrap().to_le_bytes());
            body.extend_from_slice(&b);
        }
        body.extend_from_slice(&1u16.to_le_bytes()); // nm = 1
        body.extend_from_slice(&0i32.to_le_bytes()); // activeMode = 0
        body.extend_from_slice(&sample_mode_bytes(3));
        body.extend_from_slice(&1u16.to_le_bytes()); // nz = 1
        let z = b"Keys\0";
        body.extend_from_slice(&u16::try_from(z.len()).unwrap().to_le_bytes());
        body.extend_from_slice(z);
        body.extend_from_slice(&1i32.to_le_bytes());
        body.extend_from_slice(&1u32.to_le_bytes());
        body.extend_from_slice(&10u32.to_le_bytes());
        body.extend_from_slice(&2u32.to_le_bytes());
        body.extend_from_slice(&0u16.to_le_bytes()); // no matrix
        body.extend_from_slice(&1u16.to_le_bytes()); // nl = 1
        let l = b"Key 1\0";
        body.extend_from_slice(&u16::try_from(l.len()).unwrap().to_le_bytes());
        body.extend_from_slice(l);
        body.extend_from_slice(&0u32.to_le_bytes());
        body.extend_from_slice(&1u16.to_le_bytes()); // nc = 1
        body.extend_from_slice(&[0x11, 0x22, 0x33, 0]);

        let c = Parser::new(&body, 3).controller(2).unwrap();
        assert_eq!(device_id(&c), "Keychron|SER123");
        assert_eq!(device_type_name(c.kind), "keyboard");
        assert_eq!(c.modes[0].colors, vec!["ff00aa"]);
        assert_eq!(c.colors, vec!["112233"]);
    }

    #[test]
    fn msi_roundtrip_preserves_other_bits() {
        let mut buf = [0u8; 185];
        buf[35] = 0x80; // existing bit 7
        buf[39] = 0x15; // existing bits 0..6 at +8
        msi::encode_msi_apply(
            &mut buf,
            "Breathing",
            60.0,
            100.0,
            &["123456".to_string(), "abcdef".to_string()],
        )
        .unwrap();
        assert_eq!(buf[184], 1);
        assert_eq!(buf[35] & 0x80, 0x80);
        assert_eq!(buf[39] & 0x95, 0x95);
        let st = msi::decode_msi_state(&buf);
        assert_eq!(st.mode, "Breathing");
        assert_eq!(st.brightness, 60);
        assert_eq!(st.speed, 100);
        assert_eq!(st.colors, vec!["123456", "abcdef", "abcdef"]);
    }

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
