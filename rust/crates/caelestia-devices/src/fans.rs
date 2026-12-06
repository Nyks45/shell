//! Board (nct6687) and NVIDIA GPU (NVML) fan & temperature reader.

use std::ffi::{CStr, CString, c_char, c_int, c_uint, c_void};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use crate::{load_json, read_trimmed, sh};

const FANS_CONF: &str = "/etc/caelestia/fans.json";

fn hwmon(name: &str) -> Option<PathBuf> {
    let mut dirs: Vec<PathBuf> = fs::read_dir("/sys/class/hwmon")
        .ok()?
        .flatten()
        .map(|e| e.path())
        .collect();
    dirs.sort();
    for dir in dirs {
        if read_trimmed(&dir.join("name")).as_deref() == Some(name) {
            return Some(dir);
        }
    }
    None
}

fn cpu_temp() -> Option<f64> {
    let h = hwmon("k10temp").or_else(|| hwmon("coretemp"))?;
    let mut labels: Vec<PathBuf> = fs::read_dir(&h)
        .ok()?
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("temp") && n.ends_with("_label"))
        })
        .collect();
    labels.sort();
    for label_path in labels {
        if matches!(
            read_trimmed(&label_path).as_deref(),
            Some("Tctl" | "Package id 0")
        ) {
            let input_path = PathBuf::from(
                label_path
                    .to_string_lossy()
                    .replacen("_label", "_input", 1),
            );
            let raw = read_trimmed(&input_path)?;
            return raw.parse::<f64>().ok().map(|v| v / 1000.0);
        }
    }
    read_trimmed(&h.join("temp1_input"))?
        .parse::<f64>()
        .ok()
        .map(|v| v / 1000.0)
}

type NvmlReturn = c_int;
type NvmlDevice = *mut c_void;

struct Nvml {
    lib: *mut c_void,
    handle: NvmlDevice,
    get_temp: unsafe extern "C" fn(NvmlDevice, c_uint, *mut c_uint) -> NvmlReturn,
    get_min_max_fan: unsafe extern "C" fn(NvmlDevice, *mut c_uint, *mut c_uint) -> NvmlReturn,
    get_num_fans: unsafe extern "C" fn(NvmlDevice, *mut c_uint) -> NvmlReturn,
    get_fan_speed_v2: unsafe extern "C" fn(NvmlDevice, c_uint, *mut c_uint) -> NvmlReturn,
    get_fan_policy_v2: unsafe extern "C" fn(NvmlDevice, c_uint, *mut c_uint) -> NvmlReturn,
    shutdown: Option<unsafe extern "C" fn() -> NvmlReturn>,
}

impl Drop for Nvml {
    fn drop(&mut self) {
        if let Some(shutdown) = self.shutdown {
            unsafe {
                shutdown();
            }
        }
        unsafe {
            libc::dlclose(self.lib);
        }
    }
}

unsafe fn load_sym<T>(lib: *mut c_void, name: &[u8]) -> Option<T> {
    let cname = CStr::from_bytes_with_nul(name).ok()?;
    let ptr = unsafe { libc::dlsym(lib, cname.as_ptr() as *const c_char) };
    if ptr.is_null() {
        None
    } else {
        Some(unsafe { std::mem::transmute_copy(&ptr) })
    }
}

impl Nvml {
    fn open() -> Option<Self> {
        let soname = CString::new("libnvidia-ml.so.1").ok()?;
        let lib = unsafe { libc::dlopen(soname.as_ptr(), libc::RTLD_LAZY) };
        if lib.is_null() {
            return None;
        }
        unsafe {
            let init: Option<unsafe extern "C" fn() -> NvmlReturn> =
                load_sym(lib, b"nvmlInit_v2\0");
            let get_handle: Option<unsafe extern "C" fn(c_uint, *mut NvmlDevice) -> NvmlReturn> =
                load_sym(lib, b"nvmlDeviceGetHandleByIndex_v2\0");
            let get_temp = load_sym(lib, b"nvmlDeviceGetTemperature\0");
            let get_min_max_fan = load_sym(lib, b"nvmlDeviceGetMinMaxFanSpeed\0");
            let get_num_fans = load_sym(lib, b"nvmlDeviceGetNumFans\0");
            let get_fan_speed_v2 = load_sym(lib, b"nvmlDeviceGetFanSpeed_v2\0");
            let get_fan_policy_v2 = load_sym(lib, b"nvmlDeviceGetFanControlPolicy_v2\0");
            let shutdown: Option<unsafe extern "C" fn() -> NvmlReturn> =
                load_sym(lib, b"nvmlShutdown\0");

            let (
                Some(init),
                Some(get_handle),
                Some(get_temp),
                Some(get_min_max_fan),
                Some(get_num_fans),
                Some(get_fan_speed_v2),
                Some(get_fan_policy_v2),
            ) = (
                init,
                get_handle,
                get_temp,
                get_min_max_fan,
                get_num_fans,
                get_fan_speed_v2,
                get_fan_policy_v2,
            )
            else {
                libc::dlclose(lib);
                return None;
            };

            if init() != 0 {
                libc::dlclose(lib);
                return None;
            }
            let mut handle: NvmlDevice = std::ptr::null_mut();
            if get_handle(0, &mut handle) != 0 || handle.is_null() {
                if let Some(sh) = shutdown {
                    sh();
                }
                libc::dlclose(lib);
                return None;
            }
            Some(Self {
                lib,
                handle,
                get_temp,
                get_min_max_fan,
                get_num_fans,
                get_fan_speed_v2,
                get_fan_policy_v2,
                shutdown,
            })
        }
    }
}

pub fn cmd_fans() -> i32 {
    let mut board = Vec::new();
    let h = hwmon("nct6687");
    let mut writable = false;
    if let Some(ref dir) = h {
        if let Ok(meta) = fs::metadata(dir.join("pwm1")) {
            writable = (meta.mode() & 0o200) != 0;
        }
        let mut fan_inputs: Vec<(u32, PathBuf)> = fs::read_dir(dir)
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|e| {
                let name = e.file_name();
                let s = name.to_str()?;
                let num = s.strip_prefix("fan")?.strip_suffix("_input")?.parse::<u32>().ok()?;
                Some((num, e.path()))
            })
            .collect();
        fan_inputs.sort_by_key(|(n, _)| *n);

        for (i, f) in fan_inputs {
            let pwm = read_trimmed(&dir.join(format!("pwm{i}")));
            let label = read_trimmed(&dir.join(format!("fan{i}_label")))
                .unwrap_or_else(|| format!("Fan {i}"));
            let rpm: u64 = read_trimmed(&f)
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
            let percent: Option<u64> = pwm
                .as_deref()
                .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
                .and_then(|s| s.parse::<f64>().ok())
                .map(|p| (p * 100.0 / 255.0).round_ties_even() as u64);
            let auto = read_trimmed(&dir.join(format!("pwm{i}_enable")))
                .unwrap_or_else(|| "2".to_string())
                != "1";
            board.push(serde_json::json!({
                "id": format!("board:{i}"),
                "label": label,
                "rpm": rpm,
                "percent": percent,
                "auto": auto,
                "controllable": pwm.is_some(),
            }));
        }
    }

    let mut gpu = Vec::new();
    let mut gtemp: Option<u32> = None;
    if let Some(nv) = Nvml::open() {
        let mut t: c_uint = 0;
        if unsafe { (nv.get_temp)(nv.handle, 0, &mut t) } == 0 {
            gtemp = Some(t);
        }
        let mut mn: c_uint = 0;
        let mut mx: c_uint = 0;
        unsafe { (nv.get_min_max_fan)(nv.handle, &mut mn, &mut mx) };
        let mut cnt: c_uint = 0;
        if unsafe { (nv.get_num_fans)(nv.handle, &mut cnt) } == 0 {
            for i in 0..cnt {
                let mut s: c_uint = 0;
                let mut pol: c_uint = 0;
                unsafe {
                    (nv.get_fan_speed_v2)(nv.handle, i, &mut s);
                    (nv.get_fan_policy_v2)(nv.handle, i, &mut pol);
                }
                gpu.push(serde_json::json!({
                    "id": format!("gpu:{i}"),
                    "label": format!("Graphics card fan {}", i + 1),
                    "percent": s,
                    "auto": pol == 0,
                    "min": mn,
                    "max": mx,
                    "controllable": true,
                }));
            }
        }
    }

    let active = sh("systemctl", &["is-active", "caelestia-fans.service"], 30).trim() == "active";
    let config = load_json(Path::new(FANS_CONF), serde_json::json!({"fans": {}}));

    crate::out_json(&serde_json::json!({
        "board": board,
        "boardWritable": writable,
        "boardDriver": if h.is_some() { "nct6687" } else { "" },
        "gpu": gpu,
        "temps": {
            "cpu": cpu_temp(),
            "gpu": gtemp,
        },
        "config": config,
        "service": active,
    }));
    0
}
