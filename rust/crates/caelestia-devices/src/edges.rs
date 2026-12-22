//! Touchpad edge slides, like ASUS Smart Gesture on Windows: slide a finger up or down along the
//! touchpad's left edge for volume, the right edge for brightness. And like on a Mac: two fingers
//! coming in from the right edge open the notifications.
//!
//! Reads the touchpad's evdev node without grabbing it, so libinput and the compositor see every
//! event as before. The strips used here sit inside libinput's edge palm zone (min(8 mm, 8% of the
//! width) on each side): a touch that starts there and stays there doesn't move the pointer, so a
//! slide along the edge only changes the level. Sleeps in read() until the touchpad is touched.

use std::fs::{self, File};
use std::io::Read;
use std::os::unix::io::AsRawFd;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const EV_SYN: u16 = 0x00;
const EV_KEY: u16 = 0x01;
const EV_ABS: u16 = 0x03;
const SYN_REPORT: u16 = 0;
const SYN_DROPPED: u16 = 3;
const BTN_LEFT: u16 = 0x110;
const ABS_MT_SLOT: u16 = 0x2f;
const ABS_MT_POSITION_X: u16 = 0x35;
const ABS_MT_POSITION_Y: u16 = 0x36;
const ABS_MT_TRACKING_ID: u16 = 0x39;
const SLOTS: usize = 10;

/// Strip width, a little inside libinput's 8 mm palm zone.
const EDGE_MM: f64 = 7.0;
/// Vertical travel before a slide counts (a resting palm doesn't move this far).
const START_MM: f64 = 3.0;
/// Travel per step, and the step in percent.
const STEP_MM: f64 = 2.5;
const STEP_PCT: i32 = 2;
/// A slide must begin within this long after the finger lands.
const START_WITHIN: Duration = Duration::from_millis(700);

/// Two fingers from the right edge: how far in the outer one may land, how soon after each other
/// they land, and how far they travel left before the notifications open.
const PAIR_EDGE_MM: f64 = 12.0;
const PAIR_WITHIN: Duration = Duration::from_millis(150);
const PAIR_TRAVEL_MM: f64 = 14.0;
/// Up or down this far first (or more than sideways): a scroll, let through.
const PAIR_SCROLL_MM: f64 = 2.5;

#[repr(C)]
#[derive(Default)]
struct AbsInfo {
    value: i32,
    minimum: i32,
    maximum: i32,
    fuzz: i32,
    flat: i32,
    resolution: i32,
}

fn abs_info(fd: i32, code: u16) -> Option<AbsInfo> {
    // EVIOCGABS(code) = _IOR('E', 0x40 + code, struct input_absinfo)
    let req = (2u64 << 30) | ((std::mem::size_of::<AbsInfo>() as u64) << 16) | ((b'E' as u64) << 8) | (0x40 + code as u64);
    let mut info = AbsInfo::default();
    // SAFETY: `info` is a valid, writable input_absinfo for the duration of the call.
    let r = unsafe { libc::ioctl(fd, req as _, &mut info as *mut AbsInfo) };
    (r == 0).then_some(info)
}

fn find_touchpad() -> Option<PathBuf> {
    let mut found: Vec<PathBuf> = fs::read_dir("/sys/class/input")
        .ok()?
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("event"))
        .filter(|e| {
            fs::read_to_string(e.path().join("device/name"))
                .map(|n| n.to_lowercase().contains("touchpad"))
                .unwrap_or(false)
        })
        .map(|e| PathBuf::from("/dev/input").join(e.file_name()))
        .collect();
    found.sort();
    found.into_iter().next()
}

#[derive(Clone, Copy, PartialEq)]
enum Edge {
    Left,
    Right,
}

struct Slide {
    edge: Edge,
    tracking_id: i32,
    landed: Instant,
    x0: i32,
    y_anchor: i32,
    active: bool,
}

impl Slide {
    // None cancels the gesture until lift. Keep any motion beyond the activation
    // threshold, even when a fast slide arrives in a single report.
    fn advance(&mut self, id: i32, x: i32, y: i32, start: i32, step: i32) -> Option<i32> {
        if id != self.tracking_id {
            return None;
        }
        if !self.active {
            if self.landed.elapsed() > START_WITHIN {
                return None;
            }
            let dy = self.y_anchor - y;
            if dy.abs() < start || dy.abs() <= 2 * (x - self.x0).abs() {
                return Some(0);
            }
            self.active = true;
            self.y_anchor -= dy.signum() * start;
        }
        let steps = (self.y_anchor - y) / step;
        self.y_anchor -= steps * step;
        Some(steps)
    }
}

#[derive(Debug, PartialEq)]
enum PairStep {
    /// Still coming in: keep the scroll from the app
    Hold,
    /// Far enough: open the notifications
    Fire,
    /// A scroll or something else
    Cancel,
}

/// Two fingers that landed together, the outer one at the right edge.
struct Pair {
    slots: [usize; 2],
    ids: [i32; 2],
    from: [(i32, i32); 2],
}

impl Pair {
    /// Lengths in device units, `mm` = (x, y) units per millimetre.
    fn advance(&self, ids: &[i32], xs: &[i32], ys: &[i32], mm: (f64, f64)) -> PairStep {
        let mut left = f64::MAX;
        let mut drift: f64 = 0.0;
        for (n, &slot) in self.slots.iter().enumerate() {
            if ids[slot] != self.ids[n] {
                return PairStep::Cancel;
            }
            left = left.min((self.from[n].0 - xs[slot]) as f64 / mm.0);
            drift = drift.max((ys[slot] - self.from[n].1).abs() as f64 / mm.1);
        }
        if (drift > PAIR_SCROLL_MM && drift > left) || left < -PAIR_SCROLL_MM {
            PairStep::Cancel
        } else if left >= PAIR_TRAVEL_MM {
            PairStep::Fire
        } else {
            PairStep::Hold
        }
    }
}

fn open_notifications() {
    // (waited for on a thread of its own: no zombie, and the touchpad isn't held up)
    thread::spawn(|| {
        let _ = Command::new("qs")
            .args(["-c", "caelestia", "ipc", "call", "drawers", "toggle", "sidebar"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    });
}

/// Runs one level command at a time; steps that arrive meanwhile are added up and sent next.
struct Applier {
    child: Option<Child>,
    volume: i32,
    brightness: i32,
}

impl Applier {
    fn busy(&mut self) -> bool {
        if let Some(c) = self.child.as_mut() {
            match c.try_wait() {
                Ok(None) => return true,
                _ => self.child = None,
            }
        }
        false
    }

    fn flush(&mut self) {
        if self.busy() {
            return;
        }
        let cmd = if self.volume != 0 {
            let v = std::mem::take(&mut self.volume);
            // Through the shell, like the volume keys: its volume bar shows for the user's own
            // changes only, and it keeps the configured maximum
            format!("qs -c caelestia ipc call audio adjust {}", v * STEP_PCT)
        } else if self.brightness != 0 {
            let b = std::mem::take(&mut self.brightness);
            let pct = b.abs() * STEP_PCT;
            // Through the shell, like the brightness keys: its indicator shows and automatic
            // brightness learns from the change.
            let val = if b > 0 { format!("+{pct}%") } else { format!("{pct}%-") };
            format!("qs -c caelestia ipc call brightness set '{val}'")
        } else {
            return;
        };
        self.child = Command::new("sh")
            .args(["-c", &cmd])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .ok();
    }

    fn pending(&self) -> bool {
        self.volume != 0 || self.brightness != 0 || self.child.is_some()
    }
}

/// Tells hyprflow (`hyprctl hyprflow-edgeslide on|off`) to drop the touchpad's pointer motion while
/// a finger is in an edge strip. hyprflow forgets an "on" after 300 ms, so it's repeated meanwhile.
struct PointerHold {
    on: bool,
    sent: Option<Instant>,
}

impl PointerHold {
    fn set(&mut self, on: bool) {
        let due = self.sent.is_none_or(|t| t.elapsed() >= Duration::from_millis(120));
        if on == self.on && !(on && due) {
            return;
        }
        self.on = on;
        self.sent = on.then(Instant::now);
        hypr_command(if on { "hyprflow-edgeslide on" } else { "hyprflow-edgeslide off" });
    }
}

fn hypr_socket() -> Option<PathBuf> {
    let run = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from)?.join("hypr");
    if let Some(sig) = std::env::var_os("HYPRLAND_INSTANCE_SIGNATURE") {
        let p = run.join(sig).join(".socket.sock");
        if p.exists() {
            return Some(p);
        }
    }
    // Hyprland restarted since this service started: the newest instance
    fs::read_dir(&run)
        .ok()?
        .flatten()
        .map(|e| e.path().join(".socket.sock"))
        .filter(|p| p.exists())
        .max_by_key(|p| fs::metadata(p).and_then(|m| m.modified()).ok())
}

fn hypr_command(cmd: &str) {
    use std::io::Write;
    use std::os::unix::net::UnixStream;
    let Some(path) = hypr_socket() else { return };
    let Ok(mut s) = UnixStream::connect(path) else { return };
    let _ = s.set_write_timeout(Some(Duration::from_millis(50)));
    let _ = s.set_read_timeout(Some(Duration::from_millis(50)));
    if s.write_all(cmd.as_bytes()).is_ok() {
        let mut reply = [0u8; 64];
        let _ = s.read(&mut reply);
    }
}

fn run_device(path: &PathBuf) {
    let Ok(mut file) = File::open(path) else { return };
    let fd = file.as_raw_fd();
    let (Some(ax), Some(ay)) = (abs_info(fd, ABS_MT_POSITION_X), abs_info(fd, ABS_MT_POSITION_Y)) else {
        return;
    };
    let res_x = if ax.resolution > 0 { ax.resolution as f64 } else { (ax.maximum - ax.minimum) as f64 / 100.0 };
    let res_y = if ay.resolution > 0 { ay.resolution as f64 } else { (ay.maximum - ay.minimum) as f64 / 70.0 };
    let edge = (EDGE_MM * res_x) as i32;
    let start = (START_MM * res_y) as i32;
    let step = (STEP_MM * res_y) as i32;

    if edge <= 0 || start <= 0 || step <= 0 {
        return;
    }
    let mut ids = [-1i32; SLOTS];
    let mut xs = [0i32; SLOTS];
    let mut ys = [0i32; SLOTS];
    let mut slot = 0usize;
    let mut was_lifted = true; // no finger in the last report
    let mut cancelled = false;
    let mut slide: Option<Slide> = None;
    let mut pair: Option<Pair> = None;
    let mut pair_tried = false; // one chance per touch
    let mut landed_at = Instant::now();
    let pair_edge = ax.maximum - (PAIR_EDGE_MM * res_x) as i32;
    let mut applier = Applier { child: None, volume: 0, brightness: 0 };
    let mut hold = PointerHold { on: false, sent: None };
    let mut buf = [0u8; 24 * 64];

    loop {
        // Block until the touchpad reports; while a level change is still running, wake to send
        // the steps that came in meanwhile.
        let timeout = if applier.pending() { 15 } else { -1 };
        let mut pfd = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        // SAFETY: `pfd` is one initialized pollfd whose fd stays open.
        let ready = unsafe { libc::poll(&mut pfd, 1, timeout) };
        if ready < 0 {
            return;
        }
        if ready == 0 {
            applier.flush();
            continue;
        }
        let n = match file.read(&mut buf) {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        for ev in buf[..n - n % 24].chunks_exact(24) {
            let typ = u16::from_ne_bytes([ev[16], ev[17]]);
            let code = u16::from_ne_bytes([ev[18], ev[19]]);
            let value = i32::from_ne_bytes([ev[20], ev[21], ev[22], ev[23]]);
            match (typ, code) {
                (EV_ABS, ABS_MT_SLOT) => slot = (value.max(0) as usize).min(SLOTS - 1),
                (EV_ABS, ABS_MT_TRACKING_ID) => ids[slot] = value,
                (EV_ABS, ABS_MT_POSITION_X) => xs[slot] = value,
                (EV_ABS, ABS_MT_POSITION_Y) => ys[slot] = value,
                (EV_KEY, BTN_LEFT) if value != 0 => cancelled = true,
                // Reopen after an overrun. Slot identities and positions may be stale.
                (EV_SYN, SYN_DROPPED) => {
                    hold.set(false);
                    return;
                }
                (EV_SYN, SYN_REPORT) => {
                    'report: {
                        let down: Vec<usize> = (0..SLOTS).filter(|&i| ids[i] >= 0).collect();
                        if down.is_empty() {
                            slide = None;
                            pair = None;
                            pair_tried = false;
                            cancelled = false;
                            was_lifted = true;
                            break 'report;
                        }
                        let landed = std::mem::replace(&mut was_lifted, false);
                        if landed {
                            landed_at = Instant::now();
                        }
                        if let Some(p) = &pair {
                            let step = if down.len() == 2 && !cancelled {
                                p.advance(&ids, &xs, &ys, (res_x, res_y))
                            } else {
                                PairStep::Cancel
                            };
                            if step != PairStep::Hold {
                                pair = None;
                                cancelled = true;
                            }
                            if step == PairStep::Fire {
                                open_notifications();
                            }
                            break 'report;
                        }
                        // The second finger of two that come in from the right edge together
                        if down.len() == 2
                            && !pair_tried
                            && landed_at.elapsed() <= PAIR_WITHIN
                            && slide.as_ref().is_none_or(|s| !s.active)
                            && down.iter().any(|&i| xs[i] >= pair_edge)
                        {
                            let two = [down[0], down[1]];
                            pair = Some(Pair { slots: two, ids: two.map(|i| ids[i]), from: two.map(|i| (xs[i], ys[i])) });
                            pair_tried = true;
                            slide = None;
                            cancelled = false;
                            break 'report;
                        }
                        if down.len() > 1 || cancelled {
                            // Two fingers (scrolling) or a click: not a slide, until every finger lifts
                            slide = None;
                            cancelled = true;
                            break 'report;
                        }
                        let i = down[0];
                        let (x, y) = (xs[i], ys[i]);
                        match slide.as_mut() {
                            None if landed => {
                                let e = if x <= ax.minimum + edge {
                                    Some(Edge::Left)
                                } else if x >= ax.maximum - edge {
                                    Some(Edge::Right)
                                } else {
                                    None
                                };
                                match e {
                                    Some(edge) => {
                                        slide = Some(Slide {
                                            edge,
                                            tracking_id: ids[i],
                                            landed: Instant::now(),
                                            x0: x,
                                            y_anchor: y,
                                            active: false,
                                        })
                                    }
                                    // Landed in the middle: never a slide until lifted
                                    None => cancelled = true,
                                }
                            }
                            None => {}
                            Some(s) => {
                                let in_strip = match s.edge {
                                    Edge::Left => x <= ax.minimum + edge + (res_x as i32),
                                    Edge::Right => x >= ax.maximum - edge - (res_x as i32),
                                };
                                if !in_strip {
                                    // Moved into the touchpad: libinput moves the pointer now, so stop
                                    slide = None;
                                    cancelled = true;
                                    break 'report;
                                }
                                let Some(steps) = s.advance(ids[i], x, y, start, step) else {
                                    slide = None;
                                    cancelled = true;
                                    break 'report;
                                };
                                if steps != 0 {
                                    match s.edge {
                                        Edge::Left => applier.volume += steps,
                                        Edge::Right => applier.brightness += steps,
                                    }
                                    applier.flush();
                                }
                            }
                        }
                                    }
                    // While a finger is in an edge strip (or two come in from it), hyprflow drops the
                    // touchpad's pointer motion and scrolling
                    hold.set(slide.is_some() || pair.is_some());
                }
                _ => {}
            }
        }
    }
}

/// `caelestia-devices touchpad-edges`: stays running (caelestia-touchpad-edges.service).
pub(crate) fn cmd_touchpad_edges() -> i32 {
    loop {
        match find_touchpad() {
            Some(p) => run_device(&p),
            None => return 0, // no touchpad: nothing to do (the service doesn't restart on success)
        }
        // The device went away (suspend, reload): look for it again
        thread::sleep(Duration::from_secs(2));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn slide() -> Slide {
        Slide {
            edge: Edge::Left,
            tracking_id: 1,
            landed: Instant::now(),
            x0: 40,
            y_anchor: 500,
            active: false,
        }
    }

    #[test]
    fn two_fingers_from_the_right_edge() {
        let p = Pair { slots: [0, 1], ids: [7, 8], from: [(1000, 300), (800, 320)] };
        let mm = (10.0, 10.0);
        let at = |dx: i32, dy: i32| p.advance(&[7, 8], &[1000 + dx, 800 + dx], &[300 + dy, 320 + dy], mm);
        assert_eq!(at(0, 0), PairStep::Hold);
        assert_eq!(at(-80, 10), PairStep::Hold);
        assert_eq!(at(-140, 20), PairStep::Fire);
        // Scrolling up or down, moving right, another finger in its place, one finger staying
        assert_eq!(at(-5, 30), PairStep::Cancel);
        assert_eq!(at(30, 0), PairStep::Cancel);
        assert_eq!(p.advance(&[7, 9], &[850, 650], &[300, 320], mm), PairStep::Cancel);
        assert_eq!(p.advance(&[7, 8], &[800, 800], &[300, 320], mm), PairStep::Hold);
    }

    #[test]
    fn travel_is_independent_of_report_rate() {
        for direction in [-1, 1] {
            for chunk in [1, 5, 25, 50, 150] {
                let mut s = slide();
                let steps: i32 = (1..=150 / chunk)
                    .map(|i| s.advance(1, 40, 500 - direction * chunk * i, 30, 25).unwrap())
                    .sum();
                assert_eq!(steps, 4 * direction);
            }
        }
    }

    #[test]
    fn keeps_remainder_and_allows_reversal() {
        let mut s = slide();
        assert_eq!(s.advance(1, 40, 446, 30, 25), Some(0));
        assert_eq!(s.advance(1, 40, 445, 30, 25), Some(1));
        assert_eq!(s.advance(1, 40, 470, 30, 25), Some(-1));
        assert_eq!(s.advance(2, 40, 350, 30, 25), None);
    }

    #[test]
    fn horizontal_or_late_motion_does_not_activate() {
        let mut s = slide();
        assert_eq!(s.advance(1, 70, 440, 30, 25), Some(0));
        assert!(!s.active);
        s.landed -= START_WITHIN + Duration::from_millis(1);
        assert_eq!(s.advance(1, 40, 350, 30, 25), None);
    }
}
