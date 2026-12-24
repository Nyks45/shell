//! The touchpad's edges. A finger sliding up or down along one is volume or brightness: that itself
//! is caelestia-padedge's (extras/padedge, set in Settings); here the pointer is kept still
//! meanwhile. And like on a Mac: two fingers coming in from the right edge open the notifications.
//!
//! Reads the touchpad's evdev node without grabbing it, so libinput and the compositor see every
//! event as before. The strips used here sit inside libinput's edge palm zone (min(8 mm, 8% of the
//! width) on each side): a touch that starts there and stays there doesn't move the pointer, so a
//! slide along the edge only changes the level. Sleeps in read() until the touchpad is touched.

use std::fs::{self, File};
use std::io::Read;
use std::os::unix::io::AsRawFd;
use std::path::PathBuf;
use std::process::{Command, Stdio};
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
    y0: i32,
    active: bool,
}

impl Slide {
    // Whether it is a slide, or may still become one. false: not until every finger lifts.
    fn advance(&mut self, id: i32, x: i32, y: i32, start: i32) -> bool {
        if id != self.tracking_id {
            return false;
        }
        if !self.active {
            if self.landed.elapsed() > START_WITHIN {
                return false;
            }
            let dy = (self.y0 - y).abs();
            self.active = dy >= start && dy > 2 * (x - self.x0).abs();
        }
        true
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

    if edge <= 0 || start <= 0 {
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
    let mut hold = PointerHold { on: false, sent: None };
    let mut buf = [0u8; 24 * 64];

    loop {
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
                                            y0: y,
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
                                if !s.advance(ids[i], x, y, start) {
                                    slide = None;
                                    cancelled = true;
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
    let mut seen = false;
    let mut missing = 0u32;
    loop {
        if let Some(p) = find_touchpad() {
            seen = true;
            missing = 0;
            run_device(&p);
        } else {
            missing += 1;
            // None since the start: this computer has no touchpad (the service doesn't restart on success)
            if !seen && missing > 30 {
                return 0;
            }
        }
        // The device went away (suspend, reload), or isn't there yet: look again, after a minute less often
        thread::sleep(Duration::from_secs(if missing > 30 { 30 } else { 2 }));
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
            y0: 500,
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
    fn a_slide_starts_after_a_few_millimetres_and_goes_both_ways() {
        let mut s = slide();
        assert!(s.advance(1, 40, 480, 30) && !s.active);
        assert!(s.advance(1, 40, 460, 30) && s.active);
        assert!(s.advance(1, 40, 520, 30) && s.active);
        // Another finger in its place
        assert!(!s.advance(2, 40, 520, 30));
    }

    #[test]
    fn horizontal_or_late_motion_does_not_activate() {
        let mut s = slide();
        assert!(s.advance(1, 70, 440, 30));
        assert!(!s.active);
        s.landed -= START_WITHIN + Duration::from_millis(1);
        assert!(!s.advance(1, 40, 350, 30));
    }
}
