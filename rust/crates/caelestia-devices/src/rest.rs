//! Apps nobody sees, resting on battery (services/AppRest.qml decides which may).
//!
//! Reads lines of window process ids on stdin: apps hidden for a while that play and record
//! nothing. Those that still keep the processor busy (and aren't writing much to disk: a download)
//! are paused with their children, with a short breath every two seconds: they still answer
//! Hyprland, the clipboard and messages, only slowly. Taken off the list, they run again at once.
//! Prints "resting PID..." whenever that changes.
//!
//! Nothing stays paused: not when this ends (stdin closed, a signal), nor when it's killed (a
//! second process waits for exactly that).

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Write;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

const PAUSE: Duration = Duration::from_millis(1940);
const BREATH: Duration = Duration::from_millis(60);
/// Processor time worth stopping: this share of one core.
const BUSY: f64 = 0.004;
/// Written to disk per second: more is a download or a save.
const WRITING: f64 = 64.0 * 1024.0;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_stop(_: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}

struct Stat {
    comm: String,
    state: char,
    ppid: i32,
    tty: i32,
    cpu: u64,
}

fn parse(stat: &str) -> Option<Stat> {
    let (open, close) = (stat.find('(')?, stat.rfind(')')?);
    let f: Vec<&str> = stat[close + 1..].split_whitespace().collect();
    Some(Stat {
        comm: stat[open + 1..close].to_string(),
        state: f.first()?.chars().next()?,
        ppid: f.get(1)?.parse().ok()?,
        tty: f.get(4)?.parse().ok()?,
        cpu: f.get(11)?.parse::<u64>().ok()? + f.get(12)?.parse::<u64>().ok()?,
    })
}

fn all() -> HashMap<i32, Stat> {
    fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let pid = e.file_name().to_str()?.parse().ok()?;
            Some((pid, parse(&fs::read_to_string(e.path().join("stat")).ok()?)?))
        })
        .collect()
}

/// A process and everything it started, itself first.
fn tree(root: i32, procs: &HashMap<i32, Stat>) -> Vec<i32> {
    let mut out = vec![root];
    let mut at = 0;
    while at < out.len() {
        let parent = out[at];
        out.extend(procs.iter().filter(|(pid, p)| p.ppid == parent && **pid != parent).map(|(pid, _)| *pid));
        at += 1;
    }
    out
}

/// Never these: started in a terminal, or with one inside where work goes on (an editor's: its
/// shell would take the job for suspended too), paused by someone else, or with a desktop of its
/// own inside.
fn may_rest(tree: &[i32], procs: &HashMap<i32, Stat>) -> bool {
    let Some(root) = tree.first().and_then(|p| procs.get(p)) else { return false };
    root.ppid != 0
        && root.state != 'T'
        && !tree.iter().filter_map(|p| procs.get(p)).any(|p| p.tty != 0 || ["Hyprland", "qs", "quickshell", "gnome-shell", "kwin_wayland", "sway", "systemd"].contains(&p.comm.as_str()))
}

fn written(pids: &[i32]) -> u64 {
    pids.iter()
        .filter_map(|p| fs::read_to_string(format!("/proc/{p}/io")).ok())
        .filter_map(|t| t.lines().find_map(|l| l.strip_prefix("write_bytes: ")?.parse::<u64>().ok()))
        .sum()
}

/// A process held on to: a signal can't reach another that got its number later.
struct Held(OwnedFd);

impl Held {
    fn open(pid: i32) -> Option<Self> {
        // SAFETY: a plain system call; the descriptor it returns is new and owned here.
        unsafe {
            let fd = libc::syscall(libc::SYS_pidfd_open, pid, 0);
            (fd >= 0).then(|| Self(OwnedFd::from_raw_fd(fd as i32)))
        }
    }

    fn signal(&self, sig: libc::c_int) {
        // SAFETY: a valid descriptor, no extra information.
        unsafe { libc::syscall(libc::SYS_pidfd_send_signal, self.0.as_raw_fd(), sig, std::ptr::null::<libc::siginfo_t>(), 0) };
    }
}

#[derive(Default)]
struct App {
    /// When looked at last, with the processor and disk use by then
    seen: Option<(Instant, u64, u64)>,
    /// Quietly busy at the last looks
    busy: u32,
    held: HashMap<i32, Held>,
}

impl App {
    fn signal(&self, sig: libc::c_int) {
        self.held.values().for_each(|h| h.signal(sig));
    }
}

/// The one that makes sure: runs everything again once the pipe closes, however that happens.
struct Guard(fs::File);

impl Guard {
    fn start() -> Option<Self> {
        let mut fds = [0; 2];
        // SAFETY: fork while there is one thread; the child only reads, signals and exits.
        unsafe {
            if libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) != 0 {
                return None;
            }
            match libc::fork() {
                -1 => None,
                0 => {
                    libc::close(fds[1]);
                    libc::setsid();
                    for s in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
                        libc::signal(s, libc::SIG_IGN);
                    }
                    // (stdout closed: whoever reads it must see the end when the other one ends)
                    libc::close(0);
                    libc::close(1);
                    let mut held: Vec<i32> = Vec::new();
                    let mut word = [0u8; 4];
                    let read = |word: &mut [u8; 4]| libc::read(fds[0], word.as_mut_ptr().cast(), 4) == 4;
                    // A list each time: how many, then the ids
                    while read(&mut word) {
                        let n = i32::from_ne_bytes(word);
                        let mut next = Vec::new();
                        for _ in 0..n {
                            if !read(&mut word) {
                                break;
                            }
                            next.push(i32::from_ne_bytes(word));
                        }
                        // (cut short: the old ones too, to be sure)
                        if next.len() < n as usize {
                            held.extend(next);
                            break;
                        }
                        held = next;
                    }
                    for pid in held {
                        libc::kill(pid, libc::SIGCONT);
                    }
                    libc::_exit(0);
                }
                _ => {
                    libc::close(fds[0]);
                    Some(Self(fs::File::from_raw_fd(fds[1])))
                }
            }
        }
    }

    fn tell(&mut self, pids: &[i32]) -> bool {
        let mut buf = (pids.len() as i32).to_ne_bytes().to_vec();
        pids.iter().for_each(|p| buf.extend(p.to_ne_bytes()));
        self.0.write_all(&buf).is_ok()
    }
}

/// Lines from stdin, without blocking longer than asked. None: closed.
struct Lines {
    buf: Vec<u8>,
}

impl Lines {
    fn wait(&mut self, ms: u64) -> Option<Option<String>> {
        let mut p = libc::pollfd { fd: 0, events: libc::POLLIN, revents: 0 };
        // SAFETY: one valid pollfd; reads into a buffer of the size given.
        unsafe {
            if libc::poll(&mut p, 1, ms.min(60_000) as i32) <= 0 {
                return Some(None);
            }
            let mut chunk = [0u8; 4096];
            let n = libc::read(0, chunk.as_mut_ptr().cast(), chunk.len());
            if n <= 0 {
                return None;
            }
            self.buf.extend(&chunk[..n as usize]);
        }
        // Only the newest whole line counts
        let end = match self.buf.iter().rposition(|b| *b == b'\n') {
            Some(i) => i,
            None => return Some(None),
        };
        let rest = self.buf.split_off(end + 1);
        let done = std::mem::replace(&mut self.buf, rest);
        let text = String::from_utf8_lossy(&done);
        Some(Some(text.trim_end_matches('\n').rsplit('\n').next().unwrap_or("").to_string()))
    }
}

/// Runs again at once whatever has a window of its own by now that isn't resting itself (a link
/// opened from a hidden app: the browser is that app's child).
fn free(apps: &mut HashMap<i32, App>, others: &HashSet<i32>) {
    if others.is_empty() || apps.values().all(|a| a.held.is_empty()) {
        return;
    }
    let procs = all();
    for (root, app) in apps.iter_mut().filter(|(_, a)| !a.held.is_empty()) {
        if tree(*root, &procs).iter().any(|p| others.contains(p)) {
            app.signal(libc::SIGCONT);
            *app = App::default();
        }
    }
}

fn look(apps: &mut HashMap<i32, App>, others: &HashSet<i32>, hz: f64) {
    let procs = all();
    for (root, app) in apps.iter_mut() {
        let pids = tree(*root, &procs);
        if !app.held.is_empty() {
            // Resting: what it started meanwhile rests with it; what isn't its any more runs on
            app.held.retain(|pid, held| {
                let stays = pids.contains(pid);
                if !stays {
                    held.signal(libc::SIGCONT);
                }
                stays
            });
            for pid in pids {
                if let std::collections::hash_map::Entry::Vacant(e) = app.held.entry(pid)
                    && let Some(h) = Held::open(pid)
                {
                    e.insert(h);
                }
            }
            continue;
        }
        if !may_rest(&pids, &procs) || pids.iter().any(|p| others.contains(p)) {
            app.seen = None;
            app.busy = 0;
            continue;
        }
        let cpu = pids.iter().filter_map(|p| procs.get(p)).map(|p| p.cpu).sum::<u64>();
        let disk = written(&pids);
        let now = Instant::now();
        if let Some((then, c, d)) = app.seen {
            let secs = now.duration_since(then).as_secs_f64().max(0.1);
            let busy = cpu.saturating_sub(c) as f64 / hz / secs >= BUSY && disk.saturating_sub(d) as f64 / secs < WRITING;
            app.busy = if busy { app.busy + 1 } else { 0 };
        }
        app.seen = Some((now, cpu, disk));
        // Twice in a row: it goes on like that
        if app.busy >= 2 {
            app.held = pids.into_iter().filter_map(|p| Some((p, Held::open(p)?))).collect();
        }
    }
}

pub(crate) fn cmd_rest() -> i32 {
    // SAFETY: handlers that only set a flag.
    unsafe {
        for s in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
            libc::signal(s, on_stop as extern "C" fn(libc::c_int) as libc::sighandler_t);
        }
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
    let Some(mut guard) = Guard::start() else {
        eprintln!("app-rest: no guard, nothing is paused");
        return 1;
    };
    // SAFETY: asks for a constant.
    let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) }.max(1) as f64;
    let every = Duration::from_secs(std::env::var("CAELESTIA_REST_EVERY").ok().and_then(|s| s.parse().ok()).unwrap_or(30));
    let mut apps: HashMap<i32, App> = HashMap::new();
    let mut lines = Lines { buf: Vec::new() };
    let mut last_look = Instant::now();
    let mut told: HashSet<i32> = HashSet::new();
    let mut others: HashSet<i32> = HashSet::new();
    let mut guarded: Vec<i32> = Vec::new();

    while !STOP.load(Ordering::Relaxed) {
        let resting = apps.values().any(|a| !a.held.is_empty());
        // (with nobody on the list there is nothing to wake up for)
        let wait = if resting { PAUSE } else if apps.is_empty() { Duration::from_secs(60) } else { every.saturating_sub(last_look.elapsed()) };
        let Some(line) = lines.wait(wait.as_millis() as u64 + 1) else { break };
        if let Some(line) = line {
            // "<may rest>... - <every other window's>..."
            let ids = |s: &str| -> HashSet<i32> { s.split_whitespace().filter_map(|w| w.parse().ok()).filter(|p| *p > 1).collect() };
            let (want, rest) = line.split_once('-').unwrap_or((&line, ""));
            let want = ids(want);
            others = ids(rest);
            apps.retain(|pid, app| {
                let stays = want.contains(pid);
                if !stays {
                    app.signal(libc::SIGCONT);
                }
                stays
            });
            if apps.is_empty() && !want.is_empty() {
                last_look = Instant::now();
            }
            for pid in want {
                apps.entry(pid).or_default();
            }
            free(&mut apps, &others);
        } else if resting {
            // The breath
            apps.values().for_each(|a| a.signal(libc::SIGCONT));
            std::thread::sleep(BREATH);
        }
        if !apps.is_empty() && last_look.elapsed() >= every {
            last_look = Instant::now();
            look(&mut apps, &others, hz);
        }
        let mut held: Vec<i32> = apps.values().flat_map(|a| a.held.keys().copied()).collect();
        held.sort_unstable();
        if held != guarded {
            if !guard.tell(&held) {
                break; // no guard any more: rather nothing paused
            }
            guarded = held;
        }
        apps.values().for_each(|a| a.signal(libc::SIGSTOP));
        let now: HashSet<i32> = apps.iter().filter(|(_, a)| !a.held.is_empty()).map(|(p, _)| *p).collect();
        if now != told {
            let mut list: Vec<String> = now.iter().map(ToString::to_string).collect();
            list.sort();
            println!("resting {}", list.join(" "));
            let _ = std::io::stdout().flush();
            told = now;
        }
    }
    apps.values().for_each(|a| a.signal(libc::SIGCONT));
    guard.tell(&[]);
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(comm: &str, ppid: i32, tty: i32) -> Stat {
        Stat { comm: comm.into(), state: 'S', ppid, tty, cpu: 0 }
    }

    #[test]
    fn reads_a_stat_line_with_spaces_and_brackets_in_the_name() {
        let s = parse("12 (Web (x) Content) S 7 12 12 0 -1 4194560 1 2 3 4 50 25 0 0 20 0 1 0 99 1 2").unwrap();
        assert_eq!((s.comm.as_str(), s.state, s.ppid, s.tty, s.cpu), ("Web (x) Content", 'S', 7, 0, 75));
    }

    #[test]
    fn takes_the_whole_tree_and_leaves_terminals_and_desktops_alone() {
        let procs: HashMap<i32, Stat> = [(10, p("app", 1, 0)), (11, p("child", 10, 0)), (12, p("grandchild", 11, 0)), (20, p("other", 1, 0)), (30, p("app", 1, 34816)), (40, p("sh", 1, 0)), (41, p("Hyprland", 40, 0))].into();
        let mut t = tree(10, &procs);
        t.sort_unstable();
        assert_eq!(t, [10, 11, 12]);
        assert!(may_rest(&t, &procs));
        assert!(!may_rest(&tree(30, &procs), &procs));
        assert!(!may_rest(&tree(40, &procs), &procs));
        assert!(!may_rest(&tree(99, &procs), &procs));
    }

    #[test]
    fn leaves_an_app_with_a_terminal_inside_alone() {
        let procs: HashMap<i32, Stat> = [(10, p("zeditor", 1, 0)), (11, p("fish", 10, 34817)), (12, p("cargo", 11, 34817))].into();
        assert!(!may_rest(&tree(10, &procs), &procs));
    }
}
