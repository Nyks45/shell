//! Caelestia settings: the fan service (`caelestia-fans.service`, root).
//!
//! Follows `/etc/caelestia/fans.json` (or `CAELESTIA_FANS_CONF`): controls
//! `nct6687` board PWM channels via hwmon and NVIDIA GPUs lazily via `libnvidia-ml.so.1`.

use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString, c_char, c_int, c_uint, c_void};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime};

use serde::{Deserialize, Serialize};

const INTERVAL_MS: u64 = 2000;
const LEASE: i64 = 15;
const STEP_DOWN: f64 = 3.0;

static STOP_FLAG: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_signal(_sig: c_int) {
    STOP_FLAG.store(true, Ordering::SeqCst);
}

#[derive(Debug, Clone, Deserialize, Serialize)]
struct FanConfig {
    #[serde(default)]
    mode: String,
    source: Option<String>,
    percent: Option<f64>,
    #[serde(default)]
    curve: Vec<[f64; 2]>,
}

#[derive(Debug, Clone, Deserialize)]
struct FansFile {
    #[serde(default)]
    fans: HashMap<String, FanConfig>,
}

fn read_trimmed(path: &Path) -> Option<String> {
    fs::read_to_string(path).ok().map(|s| s.trim().to_string())
}

fn write_sys(path: &Path, value: &str) -> bool {
    match fs::write(path, value) {
        Ok(()) => true,
        Err(err) => {
            println!("write {}: {}", path.display(), err);
            false
        }
    }
}

fn hwmon(name: &str) -> Option<PathBuf> {
    let entries = fs::read_dir("/sys/class/hwmon").ok()?;
    let mut dirs: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    dirs.sort();
    dirs.into_iter()
        .find(|dir| read_trimmed(&dir.join("name")).as_deref() == Some(name))
}

fn cpu_temp() -> Option<f64> {
    let dir = hwmon("k10temp").or_else(|| hwmon("coretemp"))?;
    let mut labels: Vec<PathBuf> = fs::read_dir(&dir)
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
        let lbl = read_trimmed(&label_path);
        if matches!(lbl.as_deref(), Some("Tctl" | "Package id 0")) {
            let input_name = label_path
                .file_name()
                .and_then(|n| n.to_str())?
                .replace("_label", "_input");
            let val = read_trimmed(&dir.join(input_name))?.parse::<f64>().ok()?;
            return Some(val / 1000.0);
        }
    }

    let val = read_trimmed(&dir.join("temp1_input"))?
        .parse::<f64>()
        .ok()?;
    Some(val / 1000.0)
}

type NvmlInitFn = unsafe extern "C" fn() -> c_int;
type NvmlDeviceByIndexFn = unsafe extern "C" fn(c_uint, *mut *mut c_void) -> c_int;
type NvmlGetNumFansFn = unsafe extern "C" fn(*mut c_void, *mut c_uint) -> c_int;
type NvmlGetMinMaxFn = unsafe extern "C" fn(*mut c_void, *mut c_uint, *mut c_uint) -> c_int;
type NvmlGetTempFn = unsafe extern "C" fn(*mut c_void, c_uint, *mut c_uint) -> c_int;
type NvmlSetFanSpeedFn = unsafe extern "C" fn(*mut c_void, c_uint, c_uint) -> c_int;
type NvmlSetDefaultFanFn = unsafe extern "C" fn(*mut c_void, c_uint) -> c_int;

struct DynLib(*mut c_void);

impl Drop for DynLib {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was opened via `libc::dlopen` and has not yet been closed.
            unsafe {
                libc::dlclose(self.0);
            }
        }
    }
}

struct NvmlApi {
    _lib: DynLib,
    dev: *mut c_void,
    fans: u32,
    lo: u32,
    hi: u32,
    get_temp: NvmlGetTempFn,
    set_speed: NvmlSetFanSpeedFn,
    set_default: NvmlSetDefaultFanFn,
}

/// # Safety
///
/// `T` must be an `extern "C"` function pointer matching `name`'s ABI signature in `lib`.
unsafe fn load_sym<T>(lib: &DynLib, name: &CStr) -> Option<T> {
    // SAFETY: `lib.0` is a live `dlopen` handle and `name` is NUL-terminated.
    let ptr = unsafe { libc::dlsym(lib.0, name.as_ptr() as *const c_char) };
    if ptr.is_null() {
        None
    } else {
        // SAFETY: Caller guarantees `T` matches the symbol's C function pointer ABI.
        Some(unsafe { std::mem::transmute_copy(&ptr) })
    }
}

impl NvmlApi {
    fn open() -> Option<Self> {
        let lib_name = CString::new("libnvidia-ml.so.1").ok()?;
        // SAFETY: `lib_name` is NUL-terminated; `RTLD_LAZY` has no extra preconditions.
        let raw_lib = unsafe { libc::dlopen(lib_name.as_ptr(), libc::RTLD_LAZY) };
        if raw_lib.is_null() {
            return None;
        }
        let lib = DynLib(raw_lib);

        // SAFETY: Each symbol name and `extern "C"` signature matches NVIDIA NVML C headers.
        let (init, by_idx, num_fans_fn, min_max_fn, get_temp, set_speed, set_default) = unsafe {
            let init: NvmlInitFn = load_sym(&lib, c"nvmlInit_v2")?;
            let by_idx: NvmlDeviceByIndexFn =
                load_sym(&lib, c"nvmlDeviceGetHandleByIndex_v2")?;
            let num_fans_fn: NvmlGetNumFansFn = load_sym(&lib, c"nvmlDeviceGetNumFans")?;
            let min_max_fn: NvmlGetMinMaxFn = load_sym(&lib, c"nvmlDeviceGetMinMaxFanSpeed")?;
            let get_temp: NvmlGetTempFn = load_sym(&lib, c"nvmlDeviceGetTemperature")?;
            let set_speed: NvmlSetFanSpeedFn = load_sym(&lib, c"nvmlDeviceSetFanSpeed_v2")?;
            let set_default: NvmlSetDefaultFanFn =
                load_sym(&lib, c"nvmlDeviceSetDefaultFanSpeed_v2")?;
            (init, by_idx, num_fans_fn, min_max_fn, get_temp, set_speed, set_default)
        };

        // SAFETY: `nvmlInit_v2` initializes NVML state; on failure `DynLib` closes `lib` on return.
        if unsafe { init() } != 0 {
            return None;
        }
        let mut dev: *mut c_void = std::ptr::null_mut();
        // SAFETY: `nvmlInit_v2` succeeded and `dev` is initialized stack storage.
        if unsafe { by_idx(0, &mut dev) } != 0 || dev.is_null() {
            return None;
        }

        let mut fans: c_uint = 0;
        // SAFETY: `dev` and `fans` are valid.
        let _ = unsafe { num_fans_fn(dev, &mut fans) };
        let mut lo: c_uint = 30;
        let mut hi: c_uint = 100;
        // SAFETY: `dev`, `lo`, and `hi` are valid stack locals.
        if unsafe { min_max_fn(dev, &mut lo, &mut hi) } != 0 {
            lo = 30;
            hi = 100;
        }

        Some(Self {
            _lib: lib,
            dev,
            fans,
            lo,
            hi,
            get_temp,
            set_speed,
            set_default,
        })
    }

    fn temp(&self) -> Option<f64> {
        let mut t: c_uint = 0;
        // SAFETY: `self.dev` is a valid NVML device handle for `&_self` (`_lib` kept live).
        if unsafe { (self.get_temp)(self.dev, 0, &mut t) } == 0 {
            Some(f64::from(t))
        } else {
            None
        }
    }

    fn set(&self, pct: f64) {
        let rounded = if pct.is_finite() { pct.round() } else { 100.0 };
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        let clamped = (rounded.clamp(f64::from(self.lo), f64::from(self.hi))) as u32;
        for i in 0..self.fans {
            // SAFETY: `self.dev` is live and `i < self.fans`.
            let rc = unsafe { (self.set_speed)(self.dev, i, clamped) };
            if rc != 0 {
                println!("gpu fan {i}: NVML error {rc}");
            }
        }
    }

    fn auto(&self) {
        for i in 0..self.fans {
            // SAFETY: `self.dev` is live and `i < self.fans`.
            let _ = unsafe { (self.set_default)(self.dev, i) };
        }
    }
}

fn interp(curve: &[[f64; 2]], temp: f64) -> f64 {
    if curve.is_empty() {
        return 100.0;
    }
    let mut pts: Vec<(f64, f64)> = curve.iter().map(|p| (p[0], p[1])).collect();
    pts.sort_by(|a, b| a.0.total_cmp(&b.0));

    if temp <= pts[0].0 {
        return pts[0].1;
    }
    for win in pts.windows(2) {
        let (t0, p0) = win[0];
        let (t1, p1) = win[1];
        if temp <= t1 {
            return if t1 > t0 {
                p0 + (p1 - p0) * (temp - t0) / (t1 - t0)
            } else {
                p1
            };
        }
    }
    pts.last().expect("non-empty").1
}

fn smooth(current: Option<f64>, mut pct: f64) -> f64 {
    if let Some(cur) = current
        && pct < cur
    {
        pct = pct.max(cur - STEP_DOWN);
    }
    pct.clamp(0.0, 100.0)
}

fn parse_board_channel(fid: &str) -> Option<char> {
    let rest = fid.strip_prefix("board:")?;
    let mut chars = rest.chars();
    let ch = chars.next()?;
    if chars.next().is_none() && ch.is_ascii_digit() {
        Some(ch)
    } else {
        None
    }
}

struct Service {
    conf_path: PathBuf,
    board: Option<PathBuf>,
    gpu_init_attempted: bool,
    gpu: Option<NvmlApi>,
    conf: HashMap<String, FanConfig>,
    mtime: Option<SystemTime>,
    current: HashMap<String, f64>,
    manual: HashSet<char>,
    gpu_manual: bool,
    last_assert: Option<Instant>,
}

impl Service {
    fn new(conf_path: PathBuf) -> Self {
        Self {
            conf_path,
            board: hwmon("nct6687"),
            gpu_init_attempted: false,
            gpu: None,
            conf: HashMap::new(),
            mtime: None,
            current: HashMap::new(),
            manual: HashSet::new(),
            gpu_manual: false,
            last_assert: None,
        }
    }

    fn ensure_gpu(&mut self) -> Option<&NvmlApi> {
        if !self.gpu_init_attempted {
            self.gpu_init_attempted = true;
            self.gpu = NvmlApi::open();
        }
        self.gpu.as_ref()
    }

    fn gpu_wanted(&self) -> bool {
        self.gpu.is_some()
            || self
                .conf
                .get("gpu")
                .is_some_and(|c| !c.mode.is_empty() && c.mode != "auto")
    }

    fn load(&mut self) {
        let cur_mtime = fs::metadata(&self.conf_path)
            .and_then(|m| m.modified())
            .ok();
        if cur_mtime != self.mtime {
            self.mtime = cur_mtime;
            match fs::read_to_string(&self.conf_path) {
                Ok(raw) => match serde_json::from_str::<FansFile>(&raw) {
                    Ok(parsed) => {
                        self.conf = parsed.fans;
                    }
                    Err(err) => {
                        println!(
                            "{}: {}; keeping the last settings",
                            self.conf_path.display(),
                            err
                        );
                    }
                },
                Err(err) => {
                    println!(
                        "{}: {}; keeping the last settings",
                        self.conf_path.display(),
                        err
                    );
                }
            }
            if let Ok(s) = serde_json::to_string(&self.conf) {
                println!("settings: {s}");
            }
            self.current.clear();
        }
    }

    fn target(cfg: &FanConfig, cpu: Option<f64>, gpu: Option<f64>) -> Option<f64> {
        match cfg.mode.as_str() {
            "fixed" => Some(cfg.percent.unwrap_or(100.0)),
            "curve" => {
                let src = cfg.source.as_deref().unwrap_or("cpu");
                let temp = if src == "gpu" { gpu } else { cpu };
                Some(match temp {
                    Some(t) => interp(&cfg.curve, t),
                    None => 100.0,
                })
            }
            _ => None,
        }
    }

    fn round(&mut self) {
        self.load();
        let uses_gpu = self.gpu_wanted()
            || self
                .conf
                .values()
                .any(|c| c.mode == "curve" && c.source.as_deref() == Some("gpu"));

        let cpu = cpu_temp();
        let gpu = if uses_gpu {
            self.ensure_gpu().and_then(NvmlApi::temp)
        } else {
            None
        };

        let hot_cpu = cpu.is_some_and(|t| t >= 95.0);
        let hot_gpu = gpu.is_some_and(|t| t >= 90.0);

        let now = Instant::now();
        let reassert = self
            .last_assert
            .is_none_or(|prev| now.duration_since(prev) > Duration::from_secs(30));
        if reassert {
            self.last_assert = Some(now);
        }

        if let Some(board) = self.board.clone() {
            let entries: Vec<(String, FanConfig)> =
                self.conf.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
            for (fid, c) in entries {
                let Some(ch) = parse_board_channel(&fid) else {
                    continue;
                };
                let Some(raw_pct) = Self::target(&c, cpu, gpu) else {
                    if self.manual.remove(&ch) {
                        write_sys(&board.join(format!("pwm{ch}_enable")), "2");
                        self.current.remove(&fid);
                    }
                    continue;
                };
                let pct = if hot_cpu {
                    100.0
                } else {
                    smooth(self.current.get(&fid).copied(), raw_pct)
                };
                if (!self.manual.contains(&ch) || reassert)
                    && write_sys(&board.join(format!("pwm{ch}_enable")), "1")
                {
                    self.manual.insert(ch);
                }
                let need_pwm = reassert
                    || self
                        .current
                        .get(&fid)
                        .is_none_or(|prev| (*prev - pct).abs() >= 1.0);
                if need_pwm {
                    let scaled = (pct * 255.0 / 100.0).clamp(0.0, 255.0).round();
                    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
                    let pwm = scaled as u8;
                    write_sys(&board.join(format!("pwm{ch}")), &pwm.to_string());
                    self.current.insert(fid, pct);
                }
            }

            let manual_list: Vec<char> = self.manual.iter().copied().collect();
            for ch in manual_list {
                let key = format!("board:{ch}");
                let keep = self
                    .conf
                    .get(&key)
                    .is_some_and(|c| !c.mode.is_empty() && c.mode != "auto");
                if !keep {
                    write_sys(&board.join(format!("pwm{ch}_enable")), "2");
                    self.manual.remove(&ch);
                }
            }

            let lease = if self.manual.is_empty() { 0 } else { LEASE };
            write_sys(&board.join("fan_control_watchdog"), &lease.to_string());
        }

        if self.gpu_wanted()
            && self.ensure_gpu().is_some()
            && let Some(c) = self.conf.get("gpu").cloned()
        {
            match Self::target(&c, cpu, gpu) {
                None => {
                    if self.gpu_manual {
                        if let Some(g) = &self.gpu {
                            g.auto();
                        }
                        self.gpu_manual = false;
                        self.current.remove("gpu");
                    }
                }
                Some(raw_pct) => {
                    let pct = if hot_gpu {
                        100.0
                    } else {
                        smooth(self.current.get("gpu").copied(), raw_pct)
                    };
                    let prev = self.current.get("gpu").copied().unwrap_or(-10.0);
                    if !self.gpu_manual || (prev - pct).abs() >= 1.0 || reassert {
                        if let Some(g) = &self.gpu {
                            g.set(pct);
                        }
                        self.gpu_manual = true;
                        self.current.insert("gpu".to_string(), pct);
                    }
                }
            }
        }
    }

    fn restore(&mut self) {
        if let Some(board) = self.board.clone() {
            for ch in self.manual.drain() {
                write_sys(&board.join(format!("pwm{ch}_enable")), "2");
            }
            write_sys(&board.join("fan_control_watchdog"), "0");
        } else {
            self.manual.clear();
        }
        if let Some(g) = &self.gpu
            && self.gpu_manual
        {
            g.auto();
            self.gpu_manual = false;
        }
        println!("fans back to automatic");
    }
}

fn self_test() -> Result<(), String> {
    let curve = [[40.0, 30.0], [60.0, 45.0], [75.0, 70.0], [85.0, 100.0]];
    if (interp(&curve, 50.0) - 37.5).abs() > 1e-6 {
        return Err("interp midpoint mismatch".into());
    }
    if (smooth(Some(70.0), 50.0) - 67.0).abs() > 1e-6 {
        return Err("smooth step-down mismatch".into());
    }
    let parsed: FansFile = serde_json::from_str(
        r#"{"fans":{"board:1":{"mode":"curve","source":"cpu","curve":[[40,30],[85,100]]}}}"#,
    )
    .map_err(|e| e.to_string())?;
    if !parsed.fans.contains_key("board:1") {
        return Err("config parse mismatch".into());
    }
    println!("{}", serde_json::json!({ "selfTest": "ok" }));
    Ok(())
}

/// Entry point used by both the standalone binary and multicall `caelestia-helper`.
pub fn run(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        if let Err(err) = self_test() {
            eprintln!("self-test failed: {err}");
            return 1;
        }
        return 0;
    }

    // SAFETY: `libc::geteuid` has no preconditions and always succeeds.
    if unsafe { libc::geteuid() } != 0 {
        eprintln!("caelestia-fans runs as root (caelestia-fans.service)");
        return 1;
    }

    let conf_path = std::env::var("CAELESTIA_FANS_CONF")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/etc/caelestia/fans.json".to_string());

    STOP_FLAG.store(false, Ordering::SeqCst);
    // SAFETY: `handle_signal` only performs an atomic store (`STOP_FLAG.store`), which is async-signal-safe.
    unsafe {
        libc::signal(libc::SIGTERM, handle_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGINT, handle_signal as *const () as libc::sighandler_t);
    }

    let mut svc = Service::new(PathBuf::from(conf_path));
    println!(
        "board: {}",
        svc.board
            .as_ref()
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| "none".to_string())
    );

    while !STOP_FLAG.load(Ordering::SeqCst) {
        svc.round();
        let mut slept = 0u64;
        while slept < INTERVAL_MS && !STOP_FLAG.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(200));
            slept += 200;
        }
    }

    svc.restore();
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn interp_clamps_and_interpolates() {
        let curve = [[40.0, 30.0], [60.0, 50.0], [80.0, 100.0]];
        assert_eq!(interp(&[], 50.0), 100.0);
        assert_eq!(interp(&curve, 20.0), 30.0);
        assert!((interp(&curve, 50.0) - 40.0).abs() < 1e-6);
        assert!((interp(&curve, 70.0) - 75.0).abs() < 1e-6);
        assert_eq!(interp(&curve, 95.0), 100.0);
    }

    #[test]
    fn smooth_limits_step_down_and_clamps() {
        assert_eq!(smooth(Some(70.0), 40.0), 67.0);
        assert_eq!(smooth(Some(50.0), 80.0), 80.0);
        assert_eq!(smooth(None, 120.0), 100.0);
        assert_eq!(smooth(None, -5.0), 0.0);
    }

    #[test]
    fn thermal_safety_forces_100_on_missing_temp() {
        let cfg = FanConfig {
            mode: "curve".into(),
            source: Some("cpu".into()),
            percent: None,
            curve: vec![[40.0, 30.0], [80.0, 80.0]],
        };
        assert_eq!(Service::target(&cfg, None, None), Some(100.0));
        assert_eq!(Service::target(&cfg, Some(40.0), None), Some(30.0));
    }

    #[test]
    fn self_test_ok() {
        assert!(self_test().is_ok());
    }
}
