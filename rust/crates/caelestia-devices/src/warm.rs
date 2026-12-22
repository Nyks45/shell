//! The apps used most, ready in memory: on the charger, soon after login, what they load from the
//! disk is read ahead into free memory, so that their first start is as quick as a later one.
//!
//! `warm learn CLASS PID` notes which parts of which files an app that has just started uses (its
//! mappings, by what is really in memory); `warm load` reads those of the most used apps. It is
//! ordinary file cache: Linux drops it the moment anything needs the memory.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

/// Smaller mappings, or ones hardly used, aren't worth a line
const MIN_KB: u64 = 256;
/// All together, and what must stay free besides
const BUDGET_KB: u64 = 1_500_000;
const SPARE_KB: u64 = 5_000_000;
const PER_APP_KB: u64 = 600_000;
const APPS_KEPT: usize = 16;
const APPS_LOADED: usize = 6;
/// An app opened this long ago counts half
const HALF_LIFE_DAYS: f64 = 10.0;

#[derive(Clone, Debug, PartialEq)]
struct Part {
    path: String,
    offset: u64,
    len: u64,
}

fn store() -> PathBuf {
    let base = std::env::var_os("XDG_STATE_HOME")
        .filter(|s| !s.is_empty())
        .map_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".local/state"), PathBuf::from);
    base.join("caelestia/warm.json")
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// The file mappings in a /proc/PID/smaps text that are really in memory
fn parts(smaps: &str) -> Vec<Part> {
    let mut out = Vec::new();
    let mut at: Option<Part> = None;
    for line in smaps.lines() {
        if let Some(kb) = line.strip_prefix("Rss:") {
            let kb: u64 = kb.trim().trim_end_matches("kB").trim().parse().unwrap_or(0);
            if let Some(p) = at.take()
                && kb >= MIN_KB
                && kb * 1024 * 3 >= p.len
            {
                out.push(p);
            }
            continue;
        }
        // 7f..-7f.. r-xp 00000000 00:1b 1234   /usr/lib/x.so
        let mut f = line.split_ascii_whitespace();
        let (Some(range), Some(perms), Some(offset), Some(_), Some(inode)) = (f.next(), f.next(), f.next(), f.next(), f.next()) else {
            continue;
        };
        let Some((a, b)) = range.split_once('-') else { continue };
        let (Ok(a), Ok(b), Ok(offset)) = (u64::from_str_radix(a, 16), u64::from_str_radix(b, 16), u64::from_str_radix(offset, 16)) else {
            continue;
        };
        at = None;
        let path = line.find('/').map_or("", |i| &line[i..]);
        let real = ["/usr/", "/opt/", "/home/", "/var/lib/flatpak/"].iter().any(|d| path.starts_with(d));
        if inode != "0" && perms.starts_with('r') && real && !path.ends_with(" (deleted)") {
            at = Some(Part { path: path.to_owned(), offset, len: b.saturating_sub(a) });
        }
    }
    out
}

/// A process and everything it started
fn family(root: i32) -> Vec<i32> {
    let mut children: HashMap<i32, Vec<i32>> = HashMap::new();
    for e in fs::read_dir("/proc").into_iter().flatten().flatten() {
        let Some(pid) = e.file_name().to_str().and_then(|s| s.parse::<i32>().ok()) else { continue };
        let Ok(stat) = fs::read_to_string(e.path().join("stat")) else { continue };
        let ppid = stat.rsplit_once(')').and_then(|(_, r)| r.split_ascii_whitespace().nth(1)).and_then(|s| s.parse().ok());
        if let Some(ppid) = ppid {
            children.entry(ppid).or_default().push(pid);
        }
    }
    let mut all = vec![root];
    let mut i = 0;
    while i < all.len() && all.len() < 64 {
        if let Some(c) = children.get(&all[i]) {
            all.extend(c);
        }
        i += 1;
    }
    all
}

/// The larger files in the program's own folder (a browser's or an Electron app's archives): read,
/// not mapped, so its mappings don't show them
fn own_folder(exe: &Path) -> Vec<Part> {
    let shared = ["/usr/bin", "/usr/lib", "/usr/lib64", "/usr/local/bin", "/bin"];
    let Some(dir) = exe.parent().filter(|d| !shared.iter().any(|s| *d == Path::new(s)) && ["/usr", "/opt"].iter().any(|r| d.starts_with(r))) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut dirs = vec![(dir.to_owned(), 0)];
    while let Some((d, depth)) = dirs.pop() {
        for e in fs::read_dir(&d).into_iter().flatten().flatten().take(400) {
            let (Ok(kind), path) = (e.file_type(), e.path()) else { continue };
            if kind.is_dir() && depth < 1 {
                dirs.push((path, depth + 1));
            } else if kind.is_file()
                && path.extension().is_some_and(|x| ["ja", "asar", "pak", "dat", "bin"].iter().any(|k| x == *k))
                && let Ok(len) = e.metadata().map(|m| m.len())
                && (MIN_KB * 1024..80 << 20).contains(&len)
                && let Some(path) = path.to_str()
            {
                out.push(Part { path: path.to_owned(), offset: 0, len });
            }
        }
    }
    out
}

/// An app's weight: one more use, the ones before fading with time
fn used(count: f64, at: u64, now: u64) -> f64 {
    count * 0.5f64.powf(now.saturating_sub(at) as f64 / 86400.0 / HALF_LIFE_DAYS)
}

fn number(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn learn(class: &str, pid: i32) -> Result<i32, String> {
    let mut data = crate::load_json(&store(), json!({}));
    let Some(apps) = data.as_object_mut() else { return Err("warm.json isn't an object".into()) };
    let t = now();
    let old = apps.get(class).cloned().unwrap_or_else(|| json!({}));
    let count = used(old.get("count").and_then(Value::as_f64).unwrap_or(0.0), number(&old, "at"), t) + 1.0;
    // Its files once a day (an update changes them)
    let mut files = old.get("files").cloned().unwrap_or_else(|| json!([]));
    let mut learnt = number(&old, "learnt");
    if t.saturating_sub(learnt) > 86400 {
        let mut seen = HashSet::new();
        let mut all: Vec<Part> = family(pid)
            .iter()
            .filter_map(|p| fs::read_to_string(format!("/proc/{p}/smaps")).ok())
            .flat_map(|s| parts(&s))
            .chain(fs::read_link(format!("/proc/{pid}/exe")).map(|e| own_folder(&e)).unwrap_or_default())
            .filter(|p| seen.insert((p.path.clone(), p.offset)))
            .collect();
        all.sort_by(|a, b| b.len.cmp(&a.len));
        if !all.is_empty() {
            files = all.iter().take(200).map(|p| json!([p.path, p.offset, p.len])).collect();
            learnt = t;
        }
    }
    apps.insert(class.to_owned(), json!({ "count": count, "at": t, "learnt": learnt, "files": files }));
    while apps.len() > APPS_KEPT {
        let weakest = apps
            .iter()
            .min_by(|a, b| weight(a.1, t).total_cmp(&weight(b.1, t)))
            .map(|(k, _)| k.clone());
        let Some(k) = weakest else { break };
        apps.remove(&k);
    }
    crate::save_json(&store(), &data)?;
    Ok(0)
}

fn weight(app: &Value, t: u64) -> f64 {
    used(app.get("count").and_then(Value::as_f64).unwrap_or(0.0), number(app, "at"), t)
}

/// What to read, the most used apps first, within the budget; opened only once doesn't count
fn plan(data: &Value, t: u64, budget_kb: u64) -> Vec<Part> {
    let mut apps: Vec<&Value> = data.as_object().into_iter().flat_map(|o| o.values()).filter(|a| weight(a, t) > 1.0).collect();
    apps.sort_by(|a, b| weight(b, t).total_cmp(&weight(a, t)));
    let (mut out, mut seen, mut total) = (Vec::new(), HashSet::new(), 0);
    for app in apps.into_iter().take(APPS_LOADED) {
        let mut mine = 0;
        for f in app.get("files").and_then(Value::as_array).into_iter().flatten() {
            let (Some(path), Some(offset), Some(len)) = (f[0].as_str(), f[1].as_u64(), f[2].as_u64()) else { continue };
            if seen.contains(&(path, offset)) || mine + len / 1024 > PER_APP_KB || total + len / 1024 > budget_kb {
                continue;
            }
            seen.insert((path, offset));
            mine += len / 1024;
            total += len / 1024;
            out.push(Part { path: path.to_owned(), offset, len });
        }
    }
    out
}

fn available_kb() -> u64 {
    fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|s| s.lines().find_map(|l| l.strip_prefix("MemAvailable:")?.trim().trim_end_matches("kB").trim().parse().ok()))
        .unwrap_or(0)
}

fn on_charger() -> bool {
    fs::read_dir("/sys/class/power_supply").into_iter().flatten().flatten().any(|e| {
        let read = |n: &str| fs::read_to_string(e.path().join(n)).unwrap_or_default();
        read("type").trim() != "Battery" && read("online").trim() == "1"
    })
}

fn load(force: bool) -> Result<i32, String> {
    if !force && !on_charger() {
        println!("{{\"loaded\":0,\"why\":\"battery\"}}");
        return Ok(0);
    }
    let budget = available_kb().saturating_sub(SPARE_KB).min(BUDGET_KB);
    let todo = plan(&crate::load_json(&store(), json!({})), now(), budget);
    // Behind everything else that wants the disk
    unsafe {
        libc::syscall(libc::SYS_ioprio_set, 1, 0, 3 << 13);
        libc::nice(19);
    }
    let mut bytes = 0;
    let mut buf = vec![0u8; 1 << 20];
    for p in &todo {
        let Ok(file) = File::open(Path::new(&p.path)) else { continue };
        // Really read: the kernel takes POSIX_FADV_WILLNEED as a hint and here often left half of it
        let mut at = 0;
        while at < p.len {
            let want = (p.len - at).min(buf.len() as u64) as usize;
            match file.read_at(&mut buf[..want], p.offset + at) {
                Ok(n) if n > 0 => at += n as u64,
                _ => break,
            }
            // (in small helpings: no burst of work, no heat)
            thread::sleep(Duration::from_millis(2));
        }
        bytes += at;
    }
    println!("{}", json!({ "loaded": todo.len(), "mb": bytes >> 20 }));
    Ok(0)
}

pub fn cmd_warm(args: &[String]) -> Result<i32, String> {
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["learn", class, pid] if !class.is_empty() => learn(class, pid.parse().map_err(|_| "not a process id")?),
        ["load"] => load(false),
        ["load", "--now"] => load(true),
        ["forget"] => crate::save_json(&store(), &json!({})).map(|()| 0),
        _ => Err("usage: caelestia-devices warm learn CLASS PID | load [--now] | forget".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SMAPS: &str = "7f0000000000-7f0000400000 r-xp 00001000 00:1b 77   /usr/lib/big lib.so\nSize: 4096 kB\nRss:                3000 kB\nPss: 1 kB\n\
7f0000400000-7f0000800000 r--p 00000000 00:1b 78   /usr/lib/idle.so\nRss:                 300 kB\n\
7f0000800000-7f0000c00000 rw-p 00000000 00:00 0\nRss:                4096 kB\n\
7f0001000000-7f0001400000 r--p 00000000 00:1b 79   /usr/lib/gone.so (deleted)\nRss:                4096 kB\n\
7f0002000000-7f0002400000 r--s 00000000 00:1b 80   /dev/shm/x\nRss:                4096 kB\n";

    #[test]
    fn only_file_parts_in_use() {
        assert_eq!(parts(SMAPS), vec![Part { path: "/usr/lib/big lib.so".into(), offset: 0x1000, len: 0x40_0000 }]);
    }

    #[test]
    fn most_used_first_within_budget() {
        let t = 100 * 86400;
        let app = |count: f64, days: u64, file: &str, mb: u64| json!({ "count": count, "at": t - days * 86400, "files": [[file, 0, mb << 20]] });
        let data = json!({ "often": app(9.0, 0, "/a", 100), "once": app(1.0, 0, "/b", 1), "old": app(9.0, 60, "/c", 1), "some": app(4.0, 1, "/d", 50), "same": app(3.0, 0, "/a", 100) });
        let names = |kb| plan(&data, t, kb).into_iter().map(|p| p.path).collect::<Vec<_>>();
        assert_eq!(names(BUDGET_KB), ["/a", "/d"]);
        assert_eq!(names(60 * 1024), ["/d"]);
        assert!(names(0).is_empty());
    }
}
