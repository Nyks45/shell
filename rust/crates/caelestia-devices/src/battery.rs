//! What used the battery, per app (Settings > Power & sleep > Battery use).
//!
//! Once a minute while on battery: how much energy left the battery, and how much processor and
//! graphics time each app took meanwhile. The part above the laptop's own floor (screen, memory,
//! idle chips) is shared out by that time. An estimate, like every system's battery page: no
//! hardware meters power per app. On the charger it only looks once a minute whether it's unplugged.
//!
//! Kept by the hour for a week in ~/.local/state/caelestia/battery-use.json.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

const EVERY: u64 = 60;
const KEEP_HOURS: u64 = 7 * 24;
/// Samples between writes (also written when the charger comes in and at the end).
const WRITE_EVERY: u32 = 5;
/// A second of the graphics fully busy costs about this many seconds of one processor core.
const GPU_WEIGHT: f64 = 3.0;
/// Until measured: watts with nothing running and the screen on.
const FLOOR_START: f64 = 3.0;
/// Rows an hour keeps; the rest go into "other".
const APPS_PER_HOUR: usize = 25;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop(_: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}

#[derive(Clone, Debug, Default)]
struct Proc {
    ppid: i32,
    started: u64,
    comm: String,
    /// The program's file name (or a script's, for an interpreter)
    name: String,
    mine: bool,
    cpu: f64,
}

#[derive(Default)]
struct Snapshot {
    procs: HashMap<i32, Proc>,
    /// (pid, driver client) -> busy seconds of the graphics
    gpu: HashMap<(i32, String), GpuUse>,
    busy: f64,
}

#[derive(Clone, Copy, Default)]
struct GpuUse {
    /// Engine time in ns (i915), or cycles with their clock (xe)
    ns: u64,
    cycles: u64,
    total: u64,
}

fn seconds(clock: libc::clockid_t) -> f64 {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `t` is a valid timespec for the call to fill in.
    unsafe { libc::clock_gettime(clock, &mut t) };
    t.tv_sec as f64 + t.tv_nsec as f64 / 1e9
}

fn number(path: &Path) -> Option<f64> {
    crate::read_trimmed(path)?.parse().ok()
}

fn battery() -> Option<PathBuf> {
    fs::read_dir("/sys/class/power_supply").ok()?.flatten().map(|e| e.path()).find(|p| {
        crate::read_trimmed(&p.join("type")).as_deref() == Some("Battery")
            && crate::read_trimmed(&p.join("scope")).as_deref() != Some("Device")
            && p.join("energy_now").exists()
    })
}

/// The program's name from its command line: an interpreter's script, else the file run.
fn program(cmdline: &[u8], comm: &str) -> String {
    let base = |s: &str| s.rsplit('/').next().unwrap_or(s).to_string();
    let args: Vec<String> = cmdline.split(|&b| b == 0).filter(|a| !a.is_empty()).map(|a| String::from_utf8_lossy(a).into_owned()).collect();
    let Some(first) = args.first() else { return comm.to_string() };
    // (Chromium and Electron rewrite their command line into one string)
    let name = base(first.split(" --").next().unwrap_or(first));
    let interpreter = ["python", "node", "bun", "perl", "ruby"].iter().any(|i| name.starts_with(i));
    if interpreter && let Some(script) = args.iter().skip(1).find(|a| !a.starts_with('-')) {
        let script = base(script);
        let stem = script.rsplit_once('.').map_or(script.as_str(), |(s, _)| s);
        if !stem.is_empty() {
            return stem.to_string();
        }
    }
    if name.is_empty() { comm.to_string() } else { name }
}

fn parse_stat(stat: &str, hz: f64) -> Option<Proc> {
    let (open, close) = (stat.find('(')?, stat.rfind(')')?);
    let f: Vec<&str> = stat[close + 1..].split_whitespace().collect();
    Some(Proc {
        comm: stat[open + 1..close].to_string(),
        ppid: f.get(1)?.parse().ok()?,
        cpu: (f.get(11)?.parse::<u64>().ok()? + f.get(12)?.parse::<u64>().ok()?) as f64 / hz,
        started: f.get(19)?.parse().ok()?,
        ..Proc::default()
    })
}

fn parse_fdinfo(text: &str) -> Option<(String, GpuUse)> {
    let mut client = None;
    let mut u = GpuUse::default();
    for line in text.lines() {
        let Some((key, value)) = line.split_once(':') else { continue };
        let first = value.split_whitespace().next().unwrap_or("");
        if key == "drm-client-id" {
            client = Some(first.to_string());
        } else if key.starts_with("drm-total-cycles-") {
            u.total = u.total.max(first.parse().unwrap_or(0));
        } else if key.starts_with("drm-cycles-") {
            u.cycles += first.parse::<u64>().unwrap_or(0);
        } else if key.starts_with("drm-engine-") && !key.starts_with("drm-engine-capacity-") {
            u.ns += first.parse::<u64>().unwrap_or(0);
        }
    }
    Some((client?, u))
}

fn snapshot(known: &HashMap<i32, Proc>, uid: u32, hz: f64) -> Snapshot {
    let mut snap = Snapshot::default();
    if let Ok(stat) = fs::read_to_string("/proc/stat")
        && let Some(line) = stat.lines().next()
    {
        let f: Vec<f64> = line.split_whitespace().skip(1).filter_map(|x| x.parse().ok()).collect();
        // everything but idle and waiting for a disk (guests are already in user and nice)
        snap.busy = f.iter().take(8).enumerate().filter(|(i, _)| *i != 3 && *i != 4).map(|(_, v)| v).sum::<f64>() / hz;
    }
    for entry in fs::read_dir("/proc").into_iter().flatten().flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|s| s.parse::<i32>().ok()) else { continue };
        let dir = entry.path();
        let Some(mut p) = fs::read_to_string(dir.join("stat")).ok().and_then(|s| parse_stat(&s, hz)) else { continue };
        match known.get(&pid) {
            // The same process running the same program: its name is known
            Some(old) if old.started == p.started && old.comm == p.comm => {
                p.name = old.name.clone();
                p.mine = old.mine;
            }
            _ => {
                p.mine = fs::metadata(&dir).is_ok_and(|m| m.uid() == uid);
                p.name = program(&fs::read(dir.join("cmdline")).unwrap_or_default(), &p.comm);
            }
        }
        if p.mine {
            for fd in fs::read_dir(dir.join("fd")).into_iter().flatten().flatten() {
                if !fs::read_link(fd.path()).is_ok_and(|t| t.starts_with("/dev/dri")) {
                    continue;
                }
                if let Some((client, u)) = fs::read_to_string(dir.join("fdinfo").join(fd.file_name())).ok().and_then(|t| parse_fdinfo(&t)) {
                    snap.gpu.insert((pid, client), u);
                }
            }
        }
        snap.procs.insert(pid, p);
    }
    snap
}

/// The app a process belongs to: the first program under the session, past the shells and
/// terminals around it (a terminal's own work counts as the terminal's).
fn app_of(pid: i32, procs: &HashMap<i32, Proc>) -> String {
    const SESSION: &[&str] = &["systemd", "init", "start-hyprland", "Hyprland", "caelestia-shell-run", "qs", "quickshell", "sddm-helper", "login"];
    const WRAPPERS: &[&str] = &["sh", "bash", "dash", "zsh", "fish", "-fish", "-bash", "foot", "footclient", "kitty", "alacritty", "ghostty", "sudo", "env", "uwsm"];
    let Some(own) = procs.get(&pid) else { return "system".into() };
    if !own.mine {
        return "system".into();
    }
    let mut chain = vec![own];
    let mut at = own;
    while let Some(parent) = procs.get(&at.ppid)
        && chain.len() < 64
        && parent.mine
        && !SESSION.contains(&parent.name.as_str())
        && !SESSION.contains(&parent.comm.as_str())
    {
        chain.push(parent);
        at = parent;
    }
    chain.iter().rev().find(|p| !WRAPPERS.contains(&p.name.as_str())).unwrap_or(&own).name.trim_start_matches('-').to_string()
}

/// Processor and weighted graphics seconds per app between two snapshots.
fn work(before: &Snapshot, now: &Snapshot, elapsed: f64) -> HashMap<String, f64> {
    let mut out: HashMap<String, f64> = HashMap::new();
    let mut names: HashMap<i32, String> = HashMap::new();
    let mut accounted = 0.0;
    for (&pid, p) in &now.procs {
        let used = match before.procs.get(&pid) {
            Some(old) if old.started == p.started => p.cpu - old.cpu,
            _ => p.cpu,
        }
        .max(0.0);
        accounted += used;
        if used > 0.0 {
            let app = names.entry(pid).or_insert_with(|| app_of(pid, &now.procs)).clone();
            *out.entry(app).or_default() += used;
        }
    }
    let mut seen = HashSet::new();
    for (key @ (pid, client), u) in &now.gpu {
        let Some(old) = before.gpu.get(key) else { continue };
        if !seen.insert(client) {
            continue; // one client handed to several processes
        }
        let mut busy = u.ns.saturating_sub(old.ns) as f64 / 1e9;
        let total = u.total.saturating_sub(old.total);
        if total > 0 {
            busy += (u.cycles.saturating_sub(old.cycles) as f64 / total as f64).min(1.0) * elapsed;
        }
        if busy > 0.0 {
            let app = names.entry(*pid).or_insert_with(|| app_of(*pid, &now.procs)).clone();
            *out.entry(app).or_default() += busy.min(elapsed) * GPU_WEIGHT;
        }
    }
    // Processes that came and went in between, and interrupts
    let rest = now.busy - before.busy - accounted;
    if rest > 0.0 {
        *out.entry("system".into()).or_default() += rest;
    }
    out
}

/// Shares `wh` out: the floor to the screen and idle hardware, the rest by work done.
fn share(wh: f64, floor_wh: f64, work: &HashMap<String, f64>) -> (f64, HashMap<String, f64>) {
    let total: f64 = work.values().sum();
    if total <= 0.0 {
        return (wh, HashMap::new());
    }
    let idle = wh.min(floor_wh);
    (idle, work.iter().map(|(k, v)| (k.clone(), (wh - idle) * v / total)).collect())
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Hour {
    /// Seconds on battery, awake and asleep
    awake: f64,
    asleep: f64,
    wh: f64,
    idle: f64,
    sleep: f64,
    apps: BTreeMap<String, f64>,
}

#[derive(Default)]
struct Store {
    floor: f64,
    hours: BTreeMap<u64, Hour>,
}

impl Store {
    fn path() -> PathBuf {
        let base = std::env::var_os("XDG_STATE_HOME").filter(|s| !s.is_empty()).map(PathBuf::from).unwrap_or_else(|| {
            PathBuf::from(std::env::var_os("HOME").unwrap_or_else(|| "/tmp".into())).join(".local/state")
        });
        base.join("caelestia/battery-use.json")
    }

    fn from_json(v: &Value) -> Store {
        let n = |v: &Value, k: &str| v[k].as_f64().unwrap_or(0.0);
        let hours = v["hours"].as_object().into_iter().flatten().filter_map(|(k, h)| {
            let apps = h["apps"].as_object().into_iter().flatten().filter_map(|(a, w)| Some((a.clone(), w.as_f64()?))).collect();
            Some((k.parse().ok()?, Hour { awake: n(h, "awake"), asleep: n(h, "asleep"), wh: n(h, "wh"), idle: n(h, "idle"), sleep: n(h, "sleep"), apps }))
        });
        Store { floor: v["floor"].as_f64().filter(|f| (0.3..20.0).contains(f)).unwrap_or(FLOOR_START), hours: hours.collect() }
    }

    fn to_json(&self) -> Value {
        let r = |x: f64| (x * 1e5).round() / 1e5;
        let hours: serde_json::Map<String, Value> = self
            .hours
            .iter()
            .map(|(k, h)| {
                let apps: serde_json::Map<String, Value> = h.apps.iter().map(|(a, w)| (a.clone(), json!(r(*w)))).collect();
                (k.to_string(), json!({"awake": h.awake.round(), "asleep": h.asleep.round(), "wh": r(h.wh), "idle": r(h.idle), "sleep": r(h.sleep), "apps": apps}))
            })
            .collect();
        json!({"floor": r(self.floor), "hours": hours})
    }

    fn save(&mut self, hour: u64) {
        self.hours.retain(|&h, _| h + KEEP_HOURS > hour && h <= hour + 1);
        for h in self.hours.values_mut().filter(|h| h.apps.len() > APPS_PER_HOUR) {
            let mut by: Vec<_> = std::mem::take(&mut h.apps).into_iter().collect();
            by.sort_by(|a, b| b.1.total_cmp(&a.1));
            let rest: f64 = by.split_off(APPS_PER_HOUR - 1).iter().map(|x| x.1).sum();
            h.apps = by.into_iter().collect();
            *h.apps.entry("other".into()).or_default() += rest;
        }
        if let Err(e) = crate::save_json(&Store::path(), &self.to_json()) {
            eprintln!("battery-use: {e}");
        }
    }

    /// The least the laptop draws: follows a lower reading at once, a higher one slowly (a
    /// brighter screen raises it over hours).
    fn learn_floor(&mut self, watts: f64) {
        if watts > 0.3 {
            self.floor = if watts < self.floor { watts } else { (self.floor * 1.002).min(watts) };
        }
    }
}

fn this_hour() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() / 3600)
}

pub(crate) fn cmd_record() -> i32 {
    // SAFETY: the handler only stores to an atomic; a sleep() it interrupts is taken up again below.
    unsafe {
        libc::signal(libc::SIGTERM, on_stop as *const () as libc::sighandler_t);
        libc::signal(libc::SIGINT, on_stop as *const () as libc::sighandler_t);
    }
    let Some(bat) = battery() else { return 0 };
    // SAFETY: no arguments to get wrong.
    let (uid, hz) = unsafe { (libc::getuid(), libc::sysconf(libc::_SC_CLK_TCK).max(1) as f64) };
    let mut store = Store::from_json(&crate::load_json(&Store::path(), Value::Null));
    // (snapshot, energy in Wh, awake clock, clock that counts sleep)
    let mut last: Option<(Snapshot, f64, f64, f64)> = None;
    let mut unsaved = 0;
    loop {
        let on_battery = crate::read_trimmed(&bat.join("status")).as_deref() == Some("Discharging");
        let energy = number(&bat.join("energy_now")).map(|e| e / 1e6);
        if let (true, Some(energy)) = (on_battery, energy) {
            let (awake, boot) = (seconds(libc::CLOCK_MONOTONIC), seconds(libc::CLOCK_BOOTTIME));
            let empty = HashMap::new();
            let snap = snapshot(last.as_ref().map_or(&empty, |l| &l.0.procs), uid, hz);
            if let Some((before, energy_before, awake_before, boot_before)) = &last {
                let elapsed = (awake - awake_before).max(0.001);
                let asleep = (boot - boot_before - elapsed).max(0.0);
                let used = (energy_before - energy).max(0.0);
                let hour = store.hours.entry(this_hour()).or_default();
                hour.wh += used;
                hour.awake += elapsed;
                if asleep > 5.0 {
                    // Slept in between: the awake part at the floor, the rest is what sleeping cost
                    let up = used.min(store.floor * elapsed / 3600.0);
                    hour.asleep += asleep;
                    hour.idle += up;
                    hour.sleep += used - up;
                } else {
                    let (idle, apps) = share(used, store.floor * elapsed / 3600.0, &work(before, &snap, elapsed));
                    hour.idle += idle;
                    for (app, wh) in apps.into_iter().filter(|(_, wh)| *wh > 0.0) {
                        *hour.apps.entry(app).or_default() += wh;
                    }
                    if elapsed > EVERY as f64 * 0.5 {
                        store.learn_floor(used * 3600.0 / elapsed);
                    }
                }
                unsaved += 1;
            }
            last = Some((snap, energy, awake, boot));
        } else {
            last = None;
        }
        let stop = STOP.load(Ordering::Relaxed);
        if unsaved >= WRITE_EVERY || (unsaved > 0 && (last.is_none() || stop)) {
            store.save(this_hour());
            unsaved = 0;
        }
        if stop {
            return 0;
        }
        // (not thread::sleep: that goes on after a signal)
        let t = libc::timespec { tv_sec: EVERY as libc::time_t, tv_nsec: 0 };
        // SAFETY: `t` is a valid timespec; the remaining time isn't asked for.
        unsafe { libc::nanosleep(&t, std::ptr::null_mut()) };
        if STOP.load(Ordering::Relaxed) && last.is_none() {
            return 0;
        }
    }
}

/// `battery-use HOURS`: totals over the last HOURS, in Wh, and what a full charge holds.
pub(crate) fn cmd_show(hours: &str) -> Result<i32, String> {
    let span: u64 = hours.parse().ok().filter(|h| (1..=KEEP_HOURS).contains(h)).ok_or("HOURS: 1 to 168")?;
    let store = Store::from_json(&crate::load_json(&Store::path(), Value::Null));
    let mut out = summary(&store, span, this_hour());
    out["full"] = json!(battery().and_then(|b| number(&b.join("energy_full"))).map_or(0.0, |e| e / 1e6));
    crate::out_json(&out);
    Ok(0)
}

fn summary(store: &Store, span: u64, now: u64) -> Value {
    let from = (now + 1).saturating_sub(span);
    let mut sum = Hour::default();
    for h in store.hours.range(from..=now).map(|(_, h)| h) {
        sum.awake += h.awake;
        sum.asleep += h.asleep;
        sum.wh += h.wh;
        sum.idle += h.idle;
        sum.sleep += h.sleep;
        for (a, w) in &h.apps {
            *sum.apps.entry(a.clone()).or_default() += w;
        }
    }
    let mut apps: Vec<_> = sum.apps.into_iter().filter(|a| a.1 > 0.0).collect();
    apps.sort_by(|a, b| b.1.total_cmp(&a.1));
    json!({
        "wh": sum.wh, "idle": sum.idle, "sleep": sum.sleep, "awake": sum.awake, "asleep": sum.asleep,
        "apps": apps.into_iter().map(|(name, wh)| json!({"name": name, "wh": wh})).collect::<Vec<_>>(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(ppid: i32, name: &str, cpu: f64) -> Proc {
        Proc { ppid, started: 1, comm: name.chars().take(15).collect(), name: name.into(), mine: true, cpu }
    }

    fn tree() -> HashMap<i32, Proc> {
        HashMap::from([
            (1, Proc { mine: false, ..p(0, "systemd", 0.0) }),
            (10, p(1, "Hyprland", 1.0)),
            (11, p(10, "caelestia-shell-run", 0.0)),
            (12, p(11, "qs", 1.0)),
            (20, p(10, "foot", 1.0)),
            (21, p(20, "fish", 0.0)),
            (22, p(21, "claude", 2.0)),
            (23, p(22, "bash", 0.0)),
            (24, p(23, "grep", 1.0)),
            (30, p(12, "zen-bin", 3.0)),
            (31, p(30, "Isolated Web Co", 4.0)),
            (40, Proc { mine: false, ..p(1, "asusd", 0.5) }),
        ])
    }

    #[test]
    fn processes_go_to_their_app() {
        let t = tree();
        for (pid, app) in [(10, "Hyprland"), (12, "qs"), (20, "foot"), (21, "fish"), (22, "claude"), (24, "claude"), (31, "zen-bin"), (40, "system"), (99, "system")] {
            assert_eq!(app_of(pid, &t), app, "{pid}");
        }
    }

    #[test]
    fn energy_is_shared_by_work_and_adds_up() {
        let mut later = tree();
        later.get_mut(&31).unwrap().cpu += 6.0;
        later.get_mut(&22).unwrap().cpu += 2.0;
        later.insert(50, Proc { started: 9, ..p(23, "cargo", 1.0) });
        let gpu = |c| HashMap::from([((30, "5".to_string()), GpuUse { ns: 0, cycles: c, total: c * 4 + 100 })]);
        let before = Snapshot { procs: tree(), gpu: gpu(0), busy: 100.0 };
        let now = Snapshot { procs: later, gpu: gpu(1000), busy: 110.0 };
        let w = work(&before, &now, 60.0);
        assert!((w["claude"] - 3.0).abs() < 1e-9);
        assert!((w["system"] - 1.0).abs() < 1e-9);
        assert!((w["zen-bin"] - (6.0 + 15.0 * GPU_WEIGHT)).abs() < 1e-6);
        let (idle, apps) = share(0.1, 0.04, &w);
        assert!((idle + apps.values().sum::<f64>() - 0.1).abs() < 1e-9);
        assert_eq!(share(0.03, 0.04, &w).0, 0.03);
        assert_eq!(share(0.1, 0.04, &HashMap::new()), (0.1, HashMap::new()));
    }

    #[test]
    fn names_from_command_lines() {
        assert_eq!(program(b"/usr/bin/python3\0-I\0/opt/x/tool.py\0a", "python3"), "tool");
        assert_eq!(program(b"/opt/zen/zen-bin\0", "zen-bin"), "zen-bin");
        assert_eq!(program(b"/usr/lib/electron/electron --type=gpu-process --x=/a/b", "electron"), "electron");
        assert_eq!(program(b"", "kworker/0:1"), "kworker/0:1");
    }

    #[test]
    fn xe_and_i915_graphics_time() {
        let xe = "pos:\t0\ndrm-driver:\txe\ndrm-client-id:\t42\ndrm-cycles-rcs:\t10\ndrm-total-cycles-rcs:\t100\ndrm-cycles-vcs:\t5\ndrm-total-cycles-vcs:\t100\n";
        let (id, u) = parse_fdinfo(xe).unwrap();
        assert_eq!((id.as_str(), u.cycles, u.total, u.ns), ("42", 15, 100, 0));
        let i915 = "drm-client-id: 7\ndrm-engine-render: 900 ns\ndrm-engine-capacity-video: 2\n";
        assert_eq!(parse_fdinfo(i915).unwrap().1.ns, 900);
        assert!(parse_fdinfo("pos: 0").is_none());
    }

    #[test]
    fn store_survives_a_round_trip_and_sums_a_span() {
        let mut s = Store { floor: 2.5, hours: BTreeMap::new() };
        for h in [100, 101, 130] {
            s.hours.insert(h, Hour { awake: 60.0, wh: 1.0, idle: 0.4, apps: BTreeMap::from([("zen-bin".into(), 0.6)]), ..Hour::default() });
        }
        let back = Store::from_json(&s.to_json());
        assert_eq!((back.floor, &back.hours), (2.5, &s.hours));
        let v = summary(&back, 30, 130);
        assert_eq!(v["wh"], 2.0);
        assert_eq!(v["apps"][0]["name"], "zen-bin");
        assert_eq!(Store::from_json(&Value::Null).floor, FLOOR_START);
    }

    #[test]
    fn floor_drops_at_once_and_rises_slowly() {
        let mut s = Store { floor: 3.0, ..Store::default() };
        s.learn_floor(2.0);
        assert_eq!(s.floor, 2.0);
        s.learn_floor(10.0);
        assert!(s.floor > 2.0 && s.floor < 2.01);
        s.learn_floor(0.0);
        assert!(s.floor > 2.0);
    }
}
