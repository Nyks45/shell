//! MSI Mystic Light 185-byte HID feature report helper (`0x52`).

use std::ffi::CString;
use std::fs;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::openrgb::{RawController, device_id};

pub const MSI_MODES: [(&str, u8); 25] = [
    ("Static", 1),
    ("Breathing", 2),
    ("Flashing", 3),
    ("Double flashing", 4),
    ("Lightning", 5),
    ("Meteor", 7),
    ("Color ring", 15),
    ("Planetary", 16),
    ("Double meteor", 17),
    ("Energy", 18),
    ("Blink", 19),
    ("Clock", 20),
    ("Color pulse", 21),
    ("Color shift", 22),
    ("Color wave", 23),
    ("Marquee", 24),
    ("Rainbow", 25),
    ("Rainbow wave", 26),
    ("Visor", 27),
    ("Rainbow flashing", 29),
    ("Color ring double flashing", 35),
    ("Stack", 36),
    ("Fire", 38),
    ("Lava", 39),
    ("Off", 0),
];

const MSI_RAINBOW: [&str; 13] = [
    "Color ring",
    "Planetary",
    "Double meteor",
    "Energy",
    "Clock",
    "Rainbow",
    "Rainbow wave",
    "Rainbow flashing",
    "Color ring double flashing",
    "Stack",
    "Fire",
    "Lava",
    "Visor",
];

const MSI_NO_SPEED: [&str; 2] = ["Static", "Off"];

pub const MSI_ZONES: [(usize, &str); 3] = [
    (31, "ARGB 1 (JARGB_V2_1)"),
    (42, "ARGB 2 (JARGB_V2_2)"),
    (1, "RGB (JRGB1)"),
];

pub fn msi_other_offsets() -> Vec<usize> {
    let mut v = vec![11, 21];
    v.extend((74..174).step_by(10));
    v
}

pub fn is_msi_mode(name: &str) -> bool {
    MSI_MODES.iter().any(|(k, _)| *k == name)
}

fn mode_code(name: &str) -> u8 {
    MSI_MODES
        .iter()
        .find(|(k, _)| *k == name)
        .map(|(_, v)| *v)
        .unwrap_or(1)
}

fn mode_name(code: u8) -> &'static str {
    MSI_MODES
        .iter()
        .find(|(_, v)| *v == code)
        .map(|(k, _)| *k)
        .unwrap_or("Rainbow wave")
}

pub fn msi_path() -> Option<PathBuf> {
    let mut entries: Vec<PathBuf> = fs::read_dir("/sys/class/hidraw")
        .ok()?
        .flatten()
        .map(|e| e.path())
        .collect();
    entries.sort();
    for h in entries {
        let uevent = fs::read_to_string(h.join("device/uevent")).unwrap_or_default();
        if uevent
            .to_ascii_uppercase()
            .contains("HID_ID=0003:00000DB0:00000076")
            && let Some(base) = h.file_name()
        {
            return Some(PathBuf::from("/dev").join(base));
        }
    }
    None
}

fn msi_ioctl(write: bool, n: u32) -> libc::Ioctl {
    let dir: u32 = 3;
    let req = (dir << 30) | (n << 16) | ((b'H' as u32) << 8) | if write { 0x06 } else { 0x07 };
    req as libc::Ioctl
}

fn open_hidraw_rw(path: &Path) -> Result<OwnedFd, String> {
    let cpath = CString::new(path.as_os_str().as_bytes()).map_err(|e| e.to_string())?;
    // SAFETY: `cpath` is a valid NUL-terminated path and `O_RDWR` takes no mode argument.
    let raw = unsafe { libc::open(cpath.as_ptr(), libc::O_RDWR) };
    if raw < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    // SAFETY: `raw >= 0` is a freshly opened owned file descriptor.
    Ok(unsafe { OwnedFd::from_raw_fd(raw) })
}

pub fn msi_read(path: &Path) -> Result<[u8; 185], String> {
    let fd = open_hidraw_rw(path)?;
    let mut buf = [0u8; 185];
    buf[0] = 0x52;
    // SAFETY: `fd` is open for read/write and `buf` is a 185-byte buffer matching `msi_ioctl(false, 185)`.
    let rc = unsafe { libc::ioctl(fd.as_raw_fd(), msi_ioctl(false, 185), buf.as_mut_ptr()) };
    if rc < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    Ok(buf)
}

pub fn msi_write(path: &Path, buf: &[u8; 185]) -> Result<(), String> {
    let fd = open_hidraw_rw(path)?;
    // SAFETY: `fd` is open for read/write and `buf` is a 185-byte buffer matching `msi_ioctl(true, 185)`.
    let rc = unsafe { libc::ioctl(fd.as_raw_fd(), msi_ioctl(true, 185), buf.as_ptr()) };
    if rc < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct MsiState {
    pub mode: String,
    pub brightness: i64,
    pub speed: i64,
    pub colors: Vec<String>,
}

pub fn decode_msi_state(b: &[u8; 185]) -> MsiState {
    let mode = mode_name(b[31]).to_string();
    let sb = b[35];
    let brightness = i64::from((sb & 0x7C) >> 2) * 10;
    let speed = i64::from(sb & 0x03) * 50;
    let colors = MSI_ZONES
        .iter()
        .map(|(off, _)| format!("{:02x}{:02x}{:02x}", b[*off + 1], b[*off + 2], b[*off + 3]))
        .collect();
    MsiState {
        mode,
        brightness,
        speed,
        colors,
    }
}

pub fn msi_state(path: &Path) -> Result<MsiState, String> {
    let b = msi_read(path)?;
    Ok(decode_msi_state(&b))
}

fn decode_hex3(hex: &str) -> Result<[u8; 3], String> {
    let h = hex.trim().trim_start_matches('#');
    if h.len() != 6 || !h.bytes().all(|x| x.is_ascii_hexdigit()) {
        return Err("not a colour".to_string());
    }
    let r = u8::from_str_radix(&h[0..2], 16).map_err(|e| e.to_string())?;
    let g = u8::from_str_radix(&h[2..4], 16).map_err(|e| e.to_string())?;
    let b = u8::from_str_radix(&h[4..6], 16).map_err(|e| e.to_string())?;
    Ok([r, g, b])
}

pub fn encode_msi_apply(
    b: &mut [u8; 185],
    mode: &str,
    brightness_pct: f64,
    speed_pct: f64,
    colors: &[String],
) -> Result<(), String> {
    let code = mode_code(mode);
    let bright_pct = brightness_pct.clamp(0.0, 100.0);
    let speed_pct = speed_pct.clamp(0.0, 100.0);
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let bright = ((bright_pct / 10.0).round_ties_even() as u8).min(10);
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let speed = ((speed_pct / 50.0).round_ties_even() as u8).min(2);
    let is_rainbow = MSI_RAINBOW.contains(&mode);

    let put = |buf: &mut [u8; 185], off: usize, rgb: [u8; 3]| {
        buf[off] = code;
        buf[off + 1] = rgb[0];
        buf[off + 2] = rgb[1];
        buf[off + 3] = rgb[2];
        buf[off + 4] = (buf[off + 4] & 0x80) | ((bright << 2) & 0x7C) | (speed & 0x03);
        buf[off + 8] = (buf[off + 8] & 0x7F) | if is_rainbow { 0 } else { 0x80 };
    };

    for (i, (off, _)) in MSI_ZONES.iter().enumerate() {
        let rgb = if !colors.is_empty() {
            let idx = i.min(colors.len() - 1);
            decode_hex3(&colors[idx])?
        } else {
            [b[*off + 1], b[*off + 2], b[*off + 3]]
        };
        put(b, *off, rgb);
    }

    for off in msi_other_offsets() {
        let rgb = if !colors.is_empty() {
            decode_hex3(&colors[0])?
        } else {
            [b[off + 1], b[off + 2], b[off + 3]]
        };
        put(b, off, rgb);
    }
    b[184] = 1;
    Ok(())
}

pub fn msi_apply(path: &Path, st: &serde_json::Map<String, serde_json::Value>) -> Result<(), String> {
    let mut b = msi_read(path)?;
    let mode = st
        .get("mode")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("Static");
    let brightness = st
        .get("brightness")
        .and_then(|v| v.as_f64())
        .unwrap_or(100.0);
    let speed = st.get("speed").and_then(|v| v.as_f64()).unwrap_or(50.0);
    let mut colors = Vec::new();
    if let Some(arr) = st.get("colors").and_then(|v| v.as_array()) {
        for v in arr {
            if let Some(s) = v.as_str() {
                colors.push(s.to_string());
            }
        }
    }
    if colors.is_empty()
        && let Some(c) = st.get("color").and_then(|v| v.as_str())
        && !c.is_empty()
    {
        colors.push(c.to_string());
    }
    encode_msi_apply(&mut b, mode, brightness, speed, &colors)?;
    msi_write(path, &b)
}

pub fn msi_device_json(c: &RawController) -> Result<serde_json::Value, String> {
    let path = msi_path().ok_or_else(|| "no Mystic Light device".to_string())?;
    let st = msi_state(&path)?;
    let modes: Vec<serde_json::Value> = MSI_MODES
        .iter()
        .map(|(k, _)| {
            let rainbow = MSI_RAINBOW.contains(k);
            let no_speed = MSI_NO_SPEED.contains(k);
            serde_json::json!({
                "name": k,
                "flags": 0,
                "colorMode": if rainbow { 0 } else { 1 },
                "speed": !no_speed,
                "brightness": *k != "Off",
                "perLed": !rainbow && *k != "Off",
                "colors": false,
                "colorsMax": 0,
                "saves": true,
            })
        })
        .collect();
    let zones: Vec<serde_json::Value> = MSI_ZONES
        .iter()
        .map(|(_, n)| serde_json::json!({"name": n, "leds": 1}))
        .collect();
    let leds: Vec<&str> = MSI_ZONES.iter().map(|(_, n)| *n).collect();
    Ok(serde_json::json!({
        "id": device_id(c),
        "name": c.name,
        "type": "motherboard",
        "vendor": "MSI",
        "msi": path.display().to_string(),
        "mode": st.mode,
        "modes": modes,
        "zones": zones,
        "emptyZones": [],
        "leds": leds,
        "colors": st.colors,
        "saved": {
            "mode": st.mode,
            "brightness": st.brightness,
            "speed": st.speed,
            "colors": st.colors,
        }
    }))
}
