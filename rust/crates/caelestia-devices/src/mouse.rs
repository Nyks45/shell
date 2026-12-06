//! Logitech HID++ 2.0 mouse control with Solaar CLI fallback.

use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use crate::{MOUSE_PATH, load_json, read_trimmed, save_json, sh};

pub const RATES: [&str; 7] = ["8ms", "4ms", "2ms", "1ms", "500us", "250us", "125us"];

fn hidpp(fd: BorrowedFd<'_>, dev: u8, feat: u8, func_id: u8, params: &[u8], wait_secs: f64) -> Option<Vec<u8>> {
    let raw_fd = fd.as_raw_fd();
    let sw: u8 = 0x0C;
    let mut msg = [0u8; 20];
    msg[0] = 0x11;
    msg[1] = dev;
    msg[2] = feat;
    msg[3] = (func_id & 0xF0) | sw;
    let copy_len = params.len().min(msg.len() - 4);
    msg[4..4 + copy_len].copy_from_slice(&params[..copy_len]);

    // SAFETY: `fd` is a valid open descriptor and `msg` is a 20-byte readable buffer.
    let written = unsafe { libc::write(raw_fd, msg.as_ptr() as *const libc::c_void, msg.len()) };
    if written < 0 {
        return None;
    }

    let deadline = Instant::now() + Duration::from_secs_f64(wait_secs);
    let mut pfd = libc::pollfd {
        fd: raw_fd,
        events: libc::POLLIN,
        revents: 0,
    };
    let mut buf = [0u8; 64];
    while Instant::now() < deadline {
        pfd.revents = 0;
        // SAFETY: `pfd` points to a valid initialized `pollfd` struct of length 1.
        let ready = unsafe { libc::poll(&mut pfd, 1, 200) };
        if ready <= 0 {
            continue;
        }
        // SAFETY: `raw_fd` is readable per `poll`, and `buf` is a 64-byte writable buffer.
        let n = unsafe { libc::read(raw_fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
        if n <= 0 {
            continue;
        }
        let d = &buf[..n.cast_unsigned()];
        if d.len() >= 5 && d[1] == dev && d[2] == 0xFF && d[3] == feat {
            return None;
        }
        if d.len() >= 4 && d[1] == dev && d[2] == feat && (d[3] & 0x0F) == sw {
            return Some(d.to_vec());
        }
    }
    None
}

#[derive(Debug, Default)]
pub struct HidppState {
    pub battery: Option<u8>,
    pub charging: bool,
    pub dpi: Option<u16>,
    pub lod: Option<u8>,
    pub rate: Option<String>,
    pub profile: Option<String>,
}

pub fn parse_battery_reply(b: &[u8]) -> Option<(u8, bool)> {
    if b.len() < 3 {
        return None;
    }
    let (soc, level, bstat) = (b[0], b[1], b[2]);
    let pct = if soc > 0 {
        Some(soc)
    } else {
        match level {
            8 => Some(90),
            4 => Some(50),
            2 => Some(20),
            1 => Some(5),
            _ => None,
        }
    }?;
    Some((pct, matches!(bstat, 1..=4)))
}

pub fn parse_dpi_reply(d: &[u8]) -> Option<(u16, u8)> {
    if d.len() < 10 {
        return None;
    }
    Some((u16::from_be_bytes([d[1], d[2]]), d[9]))
}

pub struct Mouse {
    pub fd: Option<OwnedFd>,
    dev: u8,
    idx: HashMap<u16, u8>,
}

impl Mouse {
    pub fn open() -> Self {
        let mut me = Self {
            fd: None,
            dev: 0,
            idx: HashMap::new(),
        };
        let mut hidraws: Vec<PathBuf> = fs::read_dir("/sys/class/hidraw")
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .collect();
        hidraws.sort();

        for h in hidraws {
            let uevent = read_trimmed(&h.join("device/uevent")).unwrap_or_default();
            if !uevent.contains("Receiver") {
                continue;
            }
            let Some(base) = h.file_name() else {
                continue;
            };
            let dev_path = PathBuf::from("/dev").join(base);
            let Ok(cpath) = CString::new(dev_path.as_os_str().as_bytes()) else {
                continue;
            };
            // SAFETY: `cpath` is a valid NUL-terminated path and flags do not require a mode arg.
            let raw_fd = unsafe { libc::open(cpath.as_ptr(), libc::O_RDWR | libc::O_NONBLOCK) };
            if raw_fd < 0 {
                continue;
            }
            // SAFETY: `raw_fd >= 0` is a freshly opened owned descriptor; closing is managed by `OwnedFd`.
            let owned_fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };
            for dev in 1u8..=6 {
                if let Some(r) = hidpp(owned_fd.as_fd(), dev, 0x00, 0x00, &[0x22, 0x02], 0.3)
                    && r.len() > 4
                    && r[4] != 0
                {
                    me.dev = dev;
                    me.idx.insert(0x2202, r[4]);
                    for fid in [0x1004u16, 0x8061, 0x8100] {
                        let params = [(fid >> 8) as u8, (fid & 0xFF) as u8];
                        if let Some(x) = hidpp(owned_fd.as_fd(), dev, 0x00, 0x00, &params, 0.4)
                            && x.len() > 4
                            && x[4] != 0
                        {
                            me.idx.insert(fid, x[4]);
                        }
                    }
                    me.fd = Some(owned_fd);
                    return me;
                }
            }
        }
        me
    }

    fn req(&self, fid: u16, func_id: u8, params: &[u8]) -> Option<Vec<u8>> {
        let fd = self.fd.as_ref()?;
        let feat = *self.idx.get(&fid)?;
        let r = hidpp(fd.as_fd(), self.dev, feat, func_id, params, 1.0)?;
        if r.len() >= 4 {
            Some(r[4..].to_vec())
        } else {
            None
        }
    }

    pub fn state(&self) -> HidppState {
        let mut st = HidppState::default();
        if let Some(b) = self.req(0x1004, 0x10, &[])
            && let Some((pct, chg)) = parse_battery_reply(&b)
        {
            st.battery = Some(pct);
            st.charging = chg;
        }
        if let Some(d) = self.req(0x2202, 0x50, &[0x00])
            && let Some((dpi, lod)) = parse_dpi_reply(&d)
        {
            st.dpi = Some(dpi);
            st.lod = Some(lod);
        }
        if let Some(r) = self.req(0x8061, 0x20, &[0x01])
            && let Some(&idx) = r.first()
            && (idx as usize) < RATES.len()
        {
            st.rate = Some(RATES[idx as usize].to_string());
        }
        if let Some(p) = self.req(0x8100, 0x20, &[])
            && let Some(&v) = p.first()
        {
            st.profile = Some(if v == 0x01 {
                "Profile 1".to_string()
            } else {
                "Disabled".to_string()
            });
        }
        st
    }

    pub fn set_profile(&self, on: bool) {
        if on {
            let _ = self.req(0x8100, 0x10, &[0x01]);
            let _ = self.req(0x8100, 0x30, &[0x00, 0x01]);
        } else {
            let _ = self.req(0x8100, 0x10, &[0x02]);
        }
    }

    pub fn set_dpi(&self, dpi: u16) {
        let lod = self
            .req(0x2202, 0x50, &[0x00])
            .and_then(|d| d.get(9).copied())
            .unwrap_or(2);
        let [hi, lo] = dpi.to_be_bytes();
        let _ = self.req(0x2202, 0x60, &[0, hi, lo, hi, lo, lod]);
    }

    pub fn set_rate(&self, rate: &str) {
        if let Some(pos) = RATES.iter().position(|&r| r == rate)
            && let Ok(code) = u8::try_from(pos)
        {
            let _ = self.req(0x8061, 0x30, &[code]);
        }
    }
}

fn solaar(args: &[&str]) -> String {
    sh("solaar", args, 40)
}

fn hidpp_battery_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = fs::read_dir("/sys/class/power_supply")
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("hidpp_battery_"))
        })
        .collect();
    dirs.sort();
    dirs
}

pub fn online_hidpp_batteries() -> std::collections::HashSet<PathBuf> {
    hidpp_battery_dirs()
        .into_iter()
        .filter(|p| read_trimmed(&p.join("online")).as_deref() == Some("1"))
        .collect()
}

pub fn mouse_info() -> Vec<serde_json::Map<String, serde_json::Value>> {
    let mut mice = Vec::new();
    for ps in hidpp_battery_dirs() {
        let name = read_trimmed(&ps.join("model_name")).unwrap_or_default();
        if name.is_empty() {
            continue;
        }
        let cap = read_trimmed(&ps.join("capacity"));
        let status = read_trimmed(&ps.join("status")).unwrap_or_default();
        let cap_lvl = read_trimmed(&ps.join("capacity_level")).unwrap_or_default();
        let mut bat: Option<i64> = cap
            .as_deref()
            .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
            .and_then(|s| s.parse().ok());
        if bat == Some(0) && (status.is_empty() || status == "Unknown") {
            bat = match cap_lvl.as_str() {
                "Full" => Some(100),
                "High" => Some(90),
                "Normal" => Some(50),
                "Low" => Some(20),
                "Critical" => Some(5),
                _ => None,
            };
        }
        let mut m = serde_json::Map::new();
        m.insert("name".into(), serde_json::json!(name));
        m.insert("battery".into(), serde_json::json!(bat));
        m.insert(
            "charging".into(),
            serde_json::json!(matches!(status.as_str(), "Charging" | "Full")),
        );
        m.insert("awake".into(), serde_json::json!(false));

        let mo = Mouse::open();
        let st = mo.state();
        drop(mo);

        if let Some(sb) = st.battery {
            m.insert("battery".into(), serde_json::json!(sb));
            m.insert("charging".into(), serde_json::json!(st.charging));
        }
        if let Some(dpi) = st.dpi {
            m.insert("dpi".into(), serde_json::json!(dpi));
            if let Some(lod) = st.lod {
                m.insert("lod".into(), serde_json::json!(lod));
            }
            if let Some(rate) = st.rate {
                m.insert("rate".into(), serde_json::json!(rate));
            }
            if let Some(profile) = st.profile {
                m.insert("profile".into(), serde_json::json!(profile));
            }
            m.insert("awake".into(), serde_json::json!(true));
        } else {
            for line in solaar(&["config", &name]).lines() {
                if let Some(rest) = line.strip_prefix("onboard_profiles = ") {
                    m.insert("profile".into(), serde_json::json!(rest.trim()));
                    m.insert("awake".into(), serde_json::json!(true));
                } else if let Some(dpi) = parse_solaar_dpi_line(line) {
                    m.insert("dpi".into(), serde_json::json!(dpi));
                    m.insert("awake".into(), serde_json::json!(true));
                }
            }
        }
        mice.push(m);
    }
    mice
}

fn parse_solaar_dpi_line(line: &str) -> Option<u32> {
    let rest = if let Some(r) = line.strip_prefix("dpi = ") {
        r
    } else {
        line.strip_prefix("dpi_extended = ")?
    };
    let s = rest.trim_start_matches(['{', 'X', ':', ' ']);
    let digits: String = s.chars().take_while(|c| c.is_ascii_digit()).collect();
    if digits.is_empty() {
        None
    } else {
        digits.parse().ok()
    }
}

pub fn cmd_mouse() -> i32 {
    let mut mice = mouse_info();
    let saved = load_json(&MOUSE_PATH(), serde_json::json!({}));
    for m in &mut mice {
        let name = m
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_string();
        let rates: Vec<&str> = RATES.to_vec();
        let saved_entry = saved
            .get(&name)
            .cloned()
            .unwrap_or_else(|| serde_json::json!({}));
        let host = m.get("profile").and_then(|v| v.as_str()) == Some("Disabled");
        m.insert("rates".into(), serde_json::json!(rates));
        m.insert("saved".into(), saved_entry);
        m.insert("host".into(), serde_json::json!(host));
    }
    crate::out_json(&serde_json::json!({"installed": true, "mice": mice}));
    0
}

pub fn mouse_apply(
    name: &str,
    st: &serde_json::Map<String, serde_json::Value>,
    only: Option<&str>,
) {
    let mo = Mouse::open();
    let profile_val = st.get("profile").and_then(|v| v.as_str());
    let dpi_val = st
        .get("dpi")
        .and_then(|v| v.as_u64())
        .and_then(|v| u16::try_from(v).ok());
    let rate_val = st.get("rate").and_then(|v| v.as_str());

    if mo.fd.is_none() {
        drop(mo);
        if let Some(pv) = profile_val
            && matches!(only, None | Some("profile"))
        {
            let target = if pv == "off" { "Disabled" } else { "Profile 1" };
            let _ = solaar(&["config", name, "onboard_profiles", target]);
        }
        if profile_val == Some("off") {
            if let Some(dpi) = dpi_val
                && matches!(only, None | Some("dpi"))
            {
                let d = dpi.to_string();
                let _ = solaar(&["config", name, "dpi_extended", "X", &d]);
                let _ = solaar(&["config", name, "dpi_extended", "Y", &d]);
            }
            if let Some(rate) = rate_val
                && matches!(only, None | Some("rate"))
            {
                let _ = solaar(&["config", name, "report_rate_extended", rate]);
            }
        }
        return;
    }

    if let Some(pv) = profile_val
        && matches!(only, None | Some("profile") | Some("dpi") | Some("rate"))
    {
        let cur = mo.state().profile;
        let want = if pv == "off" { "Disabled" } else { "Profile 1" };
        if cur.as_deref() != Some(want) {
            mo.set_profile(pv != "off");
        }
    }
    if profile_val == Some("off") {
        if let Some(dpi) = dpi_val
            && matches!(only, None | Some("dpi") | Some("profile"))
        {
            mo.set_dpi(dpi);
        }
        if let Some(rate) = rate_val
            && matches!(only, None | Some("rate") | Some("profile"))
        {
            mo.set_rate(rate);
        }
    }
}

pub fn cmd_mouse_set(args: &[String]) -> Result<i32, String> {
    if args.len() < 2 {
        eprintln!("usage: see caelestia-devices --help");
        return Ok(2);
    }
    let key = &args[0];
    let val = &args[1];

    let mut names: Vec<String> = hidpp_battery_dirs()
        .into_iter()
        .filter_map(|p| read_trimmed(&p.join("model_name")))
        .filter(|n| !n.is_empty())
        .collect();
    if names.is_empty() {
        return Err("no Logitech mouse found (is it on?)".to_string());
    }
    let name = names.remove(0);

    let mut saved = load_json(&MOUSE_PATH(), serde_json::json!({}));
    if !saved.is_object() {
        saved = serde_json::json!({});
    }
    let root = saved.as_object_mut().expect("object");
    let st = root
        .entry(name.clone())
        .or_insert_with(|| serde_json::json!({}))
        .as_object_mut()
        .ok_or_else(|| "invalid mouse config".to_string())?;

    match key.as_str() {
        "profile" if val == "on" || val == "off" => {
            st.insert("profile".into(), serde_json::json!(val));
        }
        "dpi" if !val.is_empty() && val.bytes().all(|b| b.is_ascii_digit()) => {
            let n: u64 = val.parse().map_err(|_| "not a mouse setting".to_string())?;
            if !(100..=44000).contains(&n) {
                return Err("not a mouse setting".to_string());
            }
            st.insert("dpi".into(), serde_json::json!(n));
        }
        "rate" if RATES.contains(&val.as_str()) => {
            st.insert("rate".into(), serde_json::json!(val));
        }
        _ => return Err("not a mouse setting".to_string()),
    }
    if key != "profile" {
        st.insert("profile".into(), serde_json::json!("off"));
    }
    let st_snapshot = st.clone();
    mouse_apply(&name, &st_snapshot, Some(key));
    save_json(&MOUSE_PATH(), &saved)?;
    println!("Saved");
    Ok(0)
}
