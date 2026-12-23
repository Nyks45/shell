//! rEFInd boot preview, kernel discovery, UEFI firmware, and fwupd checks.

use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use sha2::{Digest, Sha256};

use crate::{out_json, sh, strip_html_collapse};

const BOOT_EXPORT: &str = "/var/lib/caelestia/boot";
const REFIND_REL: &str = "EFI/refind";

fn tool_icon(t: &str) -> &'static str {
    match t {
        "shutdown" => "func_shutdown",
        "reboot" => "func_reset",
        "firmware" => "func_firmware",
        "about" => "func_about",
        "exit" => "func_exit",
        "hidden_tags" => "func_hidden",
        "memtest" => "tool_memtest",
        "shell" => "tool_shell",
        "gdisk" => "tool_part",
        "netboot" => "tool_netboot",
        "mok_tool" => "tool_mok_tool",
        "bootorder" => "func_bootorder",
        "windows_recovery" => "tool_windows_rescue",
        "apple_recovery" => "tool_apple_rescue",
        "fwupdate" => "tool_fwupdate",
        "csr_rotate" => "func_csr_rotate",
        "install" => "func_install",
        _ => "",
    }
}

fn esp_path(p: &str) -> String {
    let clean = p.trim().trim_matches('"').replace('\\', "/");
    let full = if clean.starts_with('/') || clean.to_ascii_uppercase().starts_with("EFI/") {
        Path::new(BOOT_EXPORT).join(clean.trim_start_matches('/'))
    } else {
        Path::new(BOOT_EXPORT).join(REFIND_REL).join(&clean)
    };
    if full.exists() {
        full.display().to_string()
    } else {
        String::new()
    }
}

fn split_words(v: &str) -> Vec<String> {
    v.split(|c: char| c.is_whitespace() || c == ',')
        .filter(|w| !w.is_empty())
        .map(str::to_string)
        .collect()
}

pub fn parse_refind_file(
    boot_export: &Path,
    path: &Path,
    state: &mut HashMap<String, String>,
    included_tools: &mut Vec<String>,
    entries: &mut Vec<serde_json::Value>,
    depth: u32,
) {
    if depth > 4 || !path.exists() {
        return;
    }
    let Ok(bytes) = fs::read(path) else {
        return;
    };
    let text = String::from_utf8_lossy(&bytes);
    let lines: Vec<&str> = text.split('\n').collect();
    let mut i = 0;

    while i < lines.len() {
        let bare = lines[i].trim();
        i += 1;
        if bare.is_empty() || bare.starts_with('#') {
            continue;
        }
        if let Some(rest) = bare.strip_prefix("menuentry")
            && let Some(after_ws) = rest.strip_prefix(char::is_whitespace)
            && let Some(body) = after_ws.strip_suffix('{')
        {
            let name = body.trim().trim_matches('"').trim();
            if !name.is_empty() && !name.contains('{') {
                let mut e = serde_json::Map::new();
                e.insert("name".into(), serde_json::json!(name));
                e.insert("submenus".into(), serde_json::json!(Vec::<String>::new()));
                e.insert("disabled".into(), serde_json::json!(false));
                e.insert("kernels".into(), serde_json::json!(Vec::<String>::new()));

                let mut lvl: usize = 1;
                let mut in_kern = false;
                while i < lines.len() && lvl > 0 {
                    let l = lines[i].trim();
                    i += 1;
                    if l.starts_with("# hidden in Settings") {
                        e.insert("hiddenBySettings".into(), serde_json::json!(true));
                    }
                    if l.starts_with("# BEGIN caelestia-kernels") {
                        in_kern = true;
                    } else if l.starts_with("# END caelestia-kernels") {
                        in_kern = false;
                    }
                    if l.is_empty() || l.starts_with('#') {
                        continue;
                    }
                    if l.ends_with('{') {
                        lvl += 1;
                        if let Some(after_sm) = l.strip_prefix("submenuentry")
                            && let Some(after_ws2) = after_sm.strip_prefix(char::is_whitespace)
                            && let Some(q1) = after_ws2.trim_start().strip_prefix('"')
                            && let Some((sm_name, _)) = q1.split_once('"')
                        {
                            let key = if in_kern { "kernels" } else { "submenus" };
                            if let Some(arr) = e.get_mut(key).and_then(|v| v.as_array_mut()) {
                                arr.push(serde_json::json!(sm_name));
                            }
                        }
                        continue;
                    }
                    if l == "}" {
                        lvl -= 1;
                        continue;
                    }
                    if lvl == 1 {
                        let (k, v) = match l.split_once(' ') {
                            Some((k, v)) => (k, v.trim()),
                            None => (l, ""),
                        };
                        match k {
                            "disabled" => {
                                e.insert("disabled".into(), serde_json::json!(true));
                            }
                            "icon" | "loader" | "volume" | "initrd" => {
                                e.insert(k.to_string(), serde_json::json!(v));
                            }
                            "options" => {
                                e.insert("options".into(), serde_json::json!(v.trim_matches('"')));
                            }
                            _ => {}
                        }
                    }
                }
                let disabled = e.get("disabled").and_then(|v| v.as_bool()).unwrap_or(false);
                let hidden_by_settings = e
                    .get("hiddenBySettings")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                if !disabled || hidden_by_settings {
                    let icon_val = e.get("icon").and_then(|v| v.as_str()).unwrap_or("");
                    let icon_file = if !icon_val.is_empty() {
                        esp_path(icon_val)
                    } else {
                        String::new()
                    };
                    e.insert("iconFile".into(), serde_json::json!(icon_file));
                    e.insert("hidden".into(), serde_json::json!(disabled));
                    entries.push(serde_json::Value::Object(e));
                }
                continue;
            }
        }

        let (k, v) = match bare.split_once(' ') {
            Some((k, v)) => (k, v.trim()),
            None => (bare, ""),
        };
        if k == "include" {
            let inc_path = boot_export.join(REFIND_REL).join(v);
            parse_refind_file(boot_export, &inc_path, state, included_tools, entries, depth + 1);
        } else if k == "showtools" && depth > 0 {
            included_tools.extend(split_words(v));
        } else {
            state.insert(k.to_string(), v.to_string());
        }
    }
}

pub fn cmd_boot() -> i32 {
    let boot_export = Path::new(BOOT_EXPORT);
    let conf = boot_export.join(REFIND_REL).join("refind.conf");
    let setup = Path::new("/etc/systemd/system/caelestia-boot-export.path").exists()
        && Path::new("/etc/pacman.d/hooks/caelestia-refind-kernels.hook").exists();
    if !conf.exists() {
        out_json(&serde_json::json!({"exported": false, "setup": setup}));
        return 0;
    }

    let mut state = HashMap::new();
    let mut included_tools = Vec::new();
    let mut entries = Vec::new();
    parse_refind_file(
        boot_export,
        &conf,
        &mut state,
        &mut included_tools,
        &mut entries,
        0,
    );

    let conf_text = fs::read_to_string(&conf).unwrap_or_default();
    let flavour = conf_text
        .lines()
        .find_map(|l| {
            let trimmed = l.trim_start();
            let rest = trimmed.strip_prefix("include")?;
            let after_ws = rest.strip_prefix(char::is_whitespace)?;
            let sub = after_ws.trim_start().strip_prefix("themes/catppuccin/")?;
            let fname = sub.strip_suffix(".conf")?;
            if !fname.is_empty() && fname.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
            {
                Some(fname.to_string())
            } else {
                None
            }
        })
        .unwrap_or_default();

    let icons_dir = state
        .get("icons_dir")
        .map(String::as_str)
        .unwrap_or("icons");
    let tools_by_default = !state.contains_key("showtools");
    let mut tool_list = if let Some(st) = state.get("showtools") {
        split_words(st)
    } else {
        let has_windows = entries.iter().any(|e| {
            e.get("loader")
                .and_then(|v| v.as_str())
                .is_some_and(|l| l.contains("Microsoft"))
        });
        let mut list = Vec::new();
        if has_windows {
            list.push("windows_recovery".to_string());
        }
        for d in ["about", "hidden_tags", "shutdown", "reboot", "firmware"] {
            list.push(d.to_string());
        }
        list
    };
    tool_list.extend(included_tools);

    let tools: Vec<serde_json::Value> = tool_list
        .iter()
        .map(|t| {
            let name = tool_icon(t);
            let icon = if !name.is_empty() {
                let p1 = esp_path(&format!("{icons_dir}/{name}.png"));
                if !p1.is_empty() {
                    p1
                } else {
                    esp_path(&format!("icons/{name}.png"))
                }
            } else {
                String::new()
            };
            serde_json::json!({"tool": t, "iconFile": icon})
        })
        .collect();

    let main_entry = entries
        .iter()
        .find(|e| {
            e.get("name").and_then(|v| v.as_str()) == Some("CachyOS")
                && e.get("loader")
                    .and_then(|v| v.as_str())
                    .is_some_and(|l| l.contains("vmlinuz"))
        })
        .or_else(|| {
            entries.iter().find(|e| {
                e.get("loader")
                    .and_then(|v| v.as_str())
                    .is_some_and(|l| l.contains("vmlinuz"))
            })
        })
        .or_else(|| {
            entries.iter().find(|e| {
                e.get("options")
                    .and_then(|v| v.as_str())
                    .is_some_and(|o| o.contains("root="))
            })
        })
        .cloned();

    let main_loader = main_entry
        .as_ref()
        .and_then(|e| e.get("loader"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let default_kernel = main_loader
        .strip_prefix("/vmlinuz-")
        .or_else(|| main_loader.strip_prefix("vmlinuz-"))
        .unwrap_or(main_loader)
        .to_string();

    let mut installed_kernels: Vec<String> = Vec::new();
    if let Ok(rd) = fs::read_dir("/boot") {
        let mut found = Vec::new();
        for ent in rd.flatten() {
            let fname_os = ent.file_name();
            let Some(fname) = fname_os.to_str() else {
                continue;
            };
            if let Some(k) = fname.strip_prefix("vmlinuz-")
                && Path::new(&format!("/boot/initramfs-{k}.img")).exists()
            {
                found.push(k.to_string());
            }
        }
        found.sort();
        installed_kernels = found;
    }
    if installed_kernels.is_empty() {
        let mut seen = Vec::new();
        if !default_kernel.is_empty() {
            seen.push(default_kernel.clone());
        }
        if let Some(arr) = main_entry
            .as_ref()
            .and_then(|e| e.get("kernels"))
            .and_then(|v| v.as_array())
        {
            for v in arr {
                if let Some(ks) = v.as_str() {
                    let trimmed = ks.strip_prefix("Kernel").unwrap_or(ks).trim();
                    if !trimmed.is_empty() && !seen.iter().any(|x| x == trimmed) {
                        seen.push(trimmed.to_string());
                    }
                }
            }
        }
        installed_kernels = seen;
    }

    let prev_conf = PathBuf::from(format!("{}.caelestia-prev", conf.display()));
    let exported_at = fs::metadata(&conf).map(|m| m.mtime()).unwrap_or(0);
    let has_backup = prev_conf.exists();
    let backup_at = if has_backup {
        fs::metadata(&prev_conf).map(|m| m.mtime()).unwrap_or(0)
    } else {
        0
    };

    let base = boot_export.join(REFIND_REL);
    let mut flavours = serde_json::Map::new();
    if let Ok(rd) = fs::read_dir(base.join("themes/catppuccin/assets")) {
        let mut dirs: Vec<PathBuf> = rd
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_dir())
            .collect();
        dirs.sort();
        for d in dirs {
            let Some(name) = d.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let mut icons: Vec<String> = fs::read_dir(d.join("icons"))
                .ok()
                .into_iter()
                .flatten()
                .flatten()
                .filter_map(|e| {
                    let n = e.file_name().to_str()?.to_string();
                    n.ends_with(".png").then_some(n)
                })
                .collect();
            icons.sort();
            flavours.insert(
                name.to_string(),
                serde_json::json!({
                    "background": d.join("background.png").display().to_string(),
                    "selectionBig": d.join("selection_big.png").display().to_string(),
                    "selectionSmall": d.join("selection_small.png").display().to_string(),
                    "iconsDir": d.join("icons").display().to_string(),
                    "icons": icons,
                }),
            );
        }
    }

    let mut stock_icons: Vec<String> = fs::read_dir(base.join("icons"))
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let n = e.file_name().to_str()?.to_string();
            (n.starts_with("os_") && n.ends_with(".png")).then_some(n)
        })
        .collect();
    stock_icons.sort();

    let mut local_icons: Vec<String> = fs::read_dir(base.join("themes/local"))
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let n = e.file_name().to_str()?.to_string();
            (n.ends_with(".png") && n != "background.png").then_some(n)
        })
        .collect();
    local_icons.sort();

    let local_bg_path = base.join("themes/local/background.png");
    let local_background = if local_bg_path.exists() {
        local_bg_path.display().to_string()
    } else {
        String::new()
    };

    for e in &mut entries {
        let icon = e
            .get("icon")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .replace('\\', "/");
        let spec = if let Some(idx) = icon.find("/themes/catppuccin/assets/") {
            let after = &icon[idx + "/themes/catppuccin/assets/".len()..];
            if let Some((_, rest)) = after.split_once("/icons/")
                && !rest.is_empty()
                && !rest.contains('/')
            {
                format!("theme:{rest}")
            } else {
                String::new()
            }
        } else if icon.contains("/EFI/refind/icons/") {
            let b = Path::new(&icon)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("");
            format!("stock:{b}")
        } else if icon.contains("/themes/local/") {
            let b = Path::new(&icon)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("");
            format!("local:{b}")
        } else {
            String::new()
        };
        if let Some(obj) = e.as_object_mut() {
            obj.insert("iconSpec".into(), serde_json::json!(spec));
        }
    }

    let get_state_i64 = |k: &str, default: i64| -> i64 {
        state
            .get(k)
            .filter(|s| !s.is_empty())
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(default)
    };

    out_json(&serde_json::json!({
        "exported": true,
        "setup": setup,
        "exportedAt": exported_at,
        // boot-apply refuses a draft made from another state of the file
        "seen": format!("{:x}", Sha256::digest(fs::read(&conf).unwrap_or_default())),
        "linuxEntry": main_entry.as_ref().and_then(|e| e.get("name")).and_then(|v| v.as_str()).unwrap_or(""),
        "defaultKernel": default_kernel,
        "installedKernels": installed_kernels,
        "hasBackup": has_backup,
        "backupAt": backup_at,
        "timeout": get_state_i64("timeout", 20),
        "defaultSelection": state.get("default_selection").map(|s| s.trim_matches('"')).unwrap_or(""),
        "flavour": flavour,
        "banner": state.get("banner").map(|s| esp_path(s)).unwrap_or_default(),
        "bannerScale": state.get("banner_scale").map(String::as_str).unwrap_or("noscale"),
        "selectionBig": state.get("selection_big").map(|s| esp_path(s)).unwrap_or_default(),
        "selectionSmall": state.get("selection_small").map(|s| esp_path(s)).unwrap_or_default(),
        "bigIconSize": get_state_i64("big_icon_size", 128),
        "smallIconSize": get_state_i64("small_icon_size", 48),
        "hideui": split_words(state.get("hideui").map(String::as_str).unwrap_or("")),
        "showtools": tools,
        "resolution": state.get("resolution").map(String::as_str).unwrap_or(""),
        "toolsByDefault": tools_by_default,
        "entries": entries,
        "options": main_entry.as_ref().and_then(|e| e.get("options")).and_then(|v| v.as_str()).unwrap_or(""),
        "flavours": flavours,
        "stockIcons": stock_icons,
        "stockDir": base.join("icons").display().to_string(),
        "localIcons": local_icons,
        "localDir": base.join("themes/local").display().to_string(),
        "localBackground": local_background,
    }));
    0
}

fn uname_release() -> String {
    // SAFETY: `libc::utsname` is a plain C byte struct; zero-initialization is valid.
    let mut uts: libc::utsname = unsafe { std::mem::zeroed() };
    // SAFETY: `uts` is valid initialized stack storage for `libc::uname`.
    if unsafe { libc::uname(&mut uts) } != 0 {
        return String::new();
    }
    // SAFETY: `libc::uname` returned 0, so `uts.release` is a valid NUL-terminated buffer.
    unsafe { std::ffi::CStr::from_ptr(uts.release.as_ptr()) }
        .to_string_lossy()
        .into_owned()
}

fn is_kernel_pkg_name(n: &str) -> bool {
    if !n.starts_with("linux") {
        return false;
    }
    let rest = &n["linux".len()..];
    if !rest.is_empty() {
        for part in rest.split('-') {
            // leading empty part before the first '-'
            if part.is_empty() && rest.starts_with('-') {
                continue;
            }
            if part.is_empty() || !part.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
            {
                return false;
            }
        }
        if !rest.starts_with('-') {
            return false;
        }
    }
    let excluded = n.ends_with("-headers")
        || n.ends_with("-docs")
        || n.ends_with("-api")
        || n.ends_with("-firmware")
        || n.ends_with("-tools")
        || n.ends_with("-zfs")
        || n.ends_with("-lts-headers")
        || n.rsplit('-').next().is_some_and(|s| s.starts_with("nvidia"));
    !excluded
}

/// The kernel's package name from `initrd=\initramfs-NAME.img` on the command line.
fn initrd_kernel(cmdline: &str) -> Option<String> {
    let file = cmdline
        .split_whitespace()
        .find_map(|w| w.strip_prefix("initrd="))?
        .rsplit(['/', '\\'])
        .next()?;
    let name = file.strip_prefix("initramfs-")?.strip_suffix(".img")?;
    let name = name.strip_suffix("-fallback").unwrap_or(name);
    name.starts_with("linux").then(|| name.to_string())
}

pub fn cmd_kernels() -> i32 {
    let running_rel = uname_release();
    let (q_out, l_out) = std::thread::scope(|s| {
        let fq = s.spawn(|| sh("pacman", &["-Q"]));
        let fl = s.spawn(|| sh("pacman", &["-Sl"]));
        (fq.join().unwrap_or_default(), fl.join().unwrap_or_default())
    });

    let mut q_vers: HashMap<String, String> = HashMap::new();
    for line in q_out.lines() {
        let mut it = line.split_whitespace();
        if let (Some(name), Some(ver)) = (it.next(), it.next()) {
            q_vers.insert(name.to_string(), ver.to_string());
        }
    }

    let mut pkgbase_files: Vec<PathBuf> = fs::read_dir("/usr/lib/modules")
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path().join("pkgbase"))
        .filter(|p| p.is_file())
        .collect();
    pkgbase_files.sort();

    // After an update without a restart the running kernel's folder is gone: go by the
    // initramfs it started with
    let running_name = if pkgbase_files
        .iter()
        .any(|p| p.parent().is_some_and(|d| d.ends_with(&running_rel)))
    {
        None
    } else {
        fs::read_to_string("/proc/cmdline")
            .ok()
            .and_then(|c| initrd_kernel(&c))
    };

    let mut installed = Vec::new();
    let mut names: BTreeSet<String> = BTreeSet::new();
    for d in pkgbase_files {
        let Ok(raw_base) = fs::read_to_string(&d) else {
            continue;
        };
        let base = raw_base.trim().to_string();
        let rel = d
            .parent()
            .and_then(|p| p.file_name())
            .and_then(|n| n.to_str())
            .unwrap_or("")
            .to_string();
        let nv_open = format!("{base}-nvidia-open");
        let nv_prop = format!("{base}-nvidia");
        let nv = if q_vers.contains_key(&nv_open) {
            nv_open
        } else if q_vers.contains_key(&nv_prop) {
            nv_prop
        } else {
            String::new()
        };
        let headers = q_vers.contains_key(&format!("{base}-headers"));
        let ver = q_vers.get(&base).map(String::as_str).unwrap_or("");
        names.insert(base.clone());
        installed.push(serde_json::json!({
            "name": base,
            "version": ver,
            "release": rel,
            "running": rel == running_rel || running_name.as_ref() == Some(&base),
            "headers": headers,
            "nvidia": nv,
        }));
    }

    let mut pkgs: HashMap<String, (String, String)> = HashMap::new();
    for line in l_out.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() >= 3 {
            pkgs.entry(f[1].to_string())
                .or_insert_with(|| (f[0].to_string(), f[2].to_string()));
        }
    }

    let mut sorted_names: Vec<String> = pkgs.keys().cloned().collect();
    sorted_names.sort();

    struct AvailEntry {
        name: String,
        version: String,
        repo: String,
        installed: bool,
    }
    let mut avail: Vec<AvailEntry> = Vec::new();
    for n in sorted_names {
        if is_kernel_pkg_name(&n) && pkgs.contains_key(&format!("{n}-headers")) {
            let (repo, ver) = &pkgs[&n];
            avail.push(AvailEntry {
                installed: names.contains(&n),
                name: n,
                version: ver.clone(),
                repo: repo.clone(),
            });
        }
    }

    let mut descs: HashMap<String, String> = HashMap::new();
    if !avail.is_empty() {
        let mut si_args = vec!["-Si"];
        for a in &avail {
            si_args.push(a.name.as_str());
        }
        let info = sh("pacman", &si_args);
        let mut cur: Option<String> = None;
        for line in info.lines() {
            if let Some(rest) = line.strip_prefix("Name")
                && let Some((_, val)) = rest.split_once(':')
            {
                cur = Some(val.trim().to_string());
            } else if let Some(rest) = line.strip_prefix("Description")
                && let Some((_, val)) = rest.split_once(':')
                && let Some(ref c) = cur
            {
                descs
                    .entry(c.clone())
                    .or_insert_with(|| val.trim().to_string());
            }
        }
    }

    let avail_json: Vec<serde_json::Value> = avail
        .into_iter()
        .map(|a| {
            let desc = descs.get(&a.name).map(String::as_str).unwrap_or("");
            serde_json::json!({
                "name": a.name,
                "version": a.version,
                "repo": a.repo,
                "installed": a.installed,
                "desc": desc,
            })
        })
        .collect();

    out_json(&serde_json::json!({
        "installed": installed,
        "available": avail_json,
    }));
    0
}

pub fn read_efivar_byte(name: &str) -> Option<u8> {
    let prefix = format!("{name}-");
    let mut matches: Vec<PathBuf> = fs::read_dir("/sys/firmware/efi/efivars")
        .ok()?
        .flatten()
        .filter(|e| e.file_name().to_str().is_some_and(|n| n.starts_with(&prefix)))
        .map(|e| e.path())
        .collect();
    matches.sort();
    let first = matches.first()?;
    let data = fs::read(first).ok()?;
    data.last().copied()
}

pub fn parse_efibootmgr(text: &str) -> serde_json::Value {
    let mut boot_current = String::new();
    let mut boot_next = String::new();
    let mut order: Vec<String> = Vec::new();
    let mut entries: Vec<serde_json::Value> = Vec::new();

    for line in text.split('\n') {
        if let Some(rest) = line.strip_prefix("BootCurrent:") {
            boot_current = rest.trim().to_string();
        } else if let Some(rest) = line.strip_prefix("BootNext:") {
            boot_next = rest.trim().to_string();
        } else if let Some(rest) = line.strip_prefix("BootOrder:") {
            order = rest.trim().split(',').map(str::to_string).collect();
        } else if let Some(after) = line.strip_prefix("Boot")
            && after.len() >= 4
            && after[..4].bytes().all(|b| b.is_ascii_hexdigit())
        {
            let num = &after[..4];
            let mut rest = &after[4..];
            let active = if let Some(r) = rest.strip_prefix('*') {
                rest = r;
                true
            } else {
                false
            };
            if rest.starts_with(char::is_whitespace) {
                let with_tab = format!("{rest}\t");
                if let Some((label, _)) = with_tab.split_once('\t') {
                    let lbl = label.trim();
                    if !lbl.is_empty() {
                        entries.push(serde_json::json!({
                            "num": num,
                            "active": active,
                            "label": lbl,
                        }));
                    }
                }
            }
        }
    }
    serde_json::json!({
        "bootCurrent": boot_current,
        "bootNext": boot_next,
        "order": order,
        "entries": entries,
    })
}

pub fn cmd_firmware() -> i32 {
    let raw = sh("efibootmgr", &[]);
    let mut out = parse_efibootmgr(&raw);
    out["secureBoot"] = serde_json::json!(read_efivar_byte("SecureBoot"));
    out["setupMode"] = serde_json::json!(read_efivar_byte("SetupMode"));
    out["fwupd"] = serde_json::json!(Path::new("/usr/bin/fwupdmgr").exists());
    out_json(&out);
    0
}

fn run_capture(bin: &str, args: &[&str]) -> (i32, String, String) {
    match Command::new(bin)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
    {
        Ok(o) => (
            o.status.code().unwrap_or(1),
            String::from_utf8_lossy(&o.stdout).into_owned(),
            String::from_utf8_lossy(&o.stderr).into_owned(),
        ),
        Err(e) => (1, String::new(), e.to_string()),
    }
}

/// The line of a program's error output that says something: the last one with words in it
/// (fwupdmgr may end with a lone bracket), or a JSON answer's own message.
fn said(out: &str) -> String {
    if let Some(m) = serde_json::from_str::<serde_json::Value>(out.trim())
        .ok()
        .as_ref()
        .and_then(|v| v.pointer("/Error/Message"))
        .and_then(|v| v.as_str())
    {
        return m.to_string();
    }
    out.lines()
        .rev()
        .map(str::trim)
        .find(|l| l.chars().filter(|c| c.is_alphabetic()).count() > 3)
        .unwrap_or("fwupd gave no answer")
        .to_string()
}

pub fn cmd_fwupd(args: &[String]) -> i32 {
    if !Path::new("/usr/bin/fwupdmgr").exists() {
        out_json(&serde_json::json!({
            "installed": false,
            "devices": [],
            "updates": [],
            "needsReboot": false,
            "error": "",
        }));
        return 0;
    }

    let mut error = String::new();
    if args.iter().any(|a| a == "--refresh") {
        let (rc, stdout, stderr) = run_capture("fwupdmgr", &["refresh", "--force"]);
        if rc != 0 && rc != 2 {
            let msg = if !stderr.trim().is_empty() { stderr } else { stdout };
            error = said(&msg);
        }
    }

    let mut devices = Vec::new();
    let mut needs_reboot = false;
    let (dev_rc, dev_out, dev_err) = run_capture("fwupdmgr", &["get-devices", "--json"]);
    if dev_rc == 0 && !dev_out.trim().is_empty() {
        match serde_json::from_str::<serde_json::Value>(&dev_out) {
            Ok(val) => {
                if let Some(arr) = val.get("Devices").and_then(|v| v.as_array()) {
                    for d in arr {
                        let mut name = d
                            .get("Name")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .trim()
                            .to_string();
                        let flags = d.get("Flags").and_then(|v| v.as_array());
                        let updatable = flags.is_some_and(|f| {
                            f.iter().any(|x| x.as_str() == Some("updatable"))
                        });
                        if name.is_empty() || !updatable {
                            continue;
                        }
                        let vendor = d
                            .get("Vendor")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .trim()
                            .to_string();
                        if name.starts_with('-') && !vendor.is_empty() {
                            name = format!("{vendor}{name}");
                        }
                        let state = d.get("UpdateState");
                        let dev_reboot = matches!(
                            state,
                            Some(serde_json::Value::Number(n)) if n.as_i64() == Some(3)
                        ) || matches!(
                            state.and_then(|v| v.as_str()),
                            Some("needs-reboot" | "needs-shutdown")
                        );
                        needs_reboot = needs_reboot || dev_reboot;
                        let is_internal = flags.is_some_and(|f| {
                            f.iter().any(|x| x.as_str() == Some("internal"))
                        });
                        devices.push(serde_json::json!({
                            "id": d.get("DeviceId").and_then(|v| v.as_str()).unwrap_or(""),
                            "name": name,
                            "vendor": vendor,
                            "version": d.get("Version").and_then(|v| v.as_str()).unwrap_or(""),
                            "summary": d.get("Summary").and_then(|v| v.as_str()).unwrap_or(""),
                            "needsReboot": dev_reboot,
                            "isInternal": is_internal,
                        }));
                    }
                }
            }
            Err(e) => {
                if error.is_empty() {
                    error = e.to_string();
                }
            }
        }
    } else if !dev_err.trim().is_empty() && error.is_empty() {
        error = said(&dev_err);
    }

    let mut updates = Vec::new();
    let (upd_rc, upd_out, upd_err) = run_capture("fwupdmgr", &["get-updates", "--json"]);
    if (upd_rc == 0 || upd_rc == 2) && !upd_out.trim().is_empty() {
        match serde_json::from_str::<serde_json::Value>(&upd_out) {
            Ok(val) => {
                if let Some(arr) = val.get("Devices").and_then(|v| v.as_array()) {
                    for d in arr {
                        let Some(rels) = d.get("Releases").and_then(|v| v.as_array()) else {
                            continue;
                        };
                        let Some(rel) = rels.first() else {
                            continue;
                        };
                        let mut name = d
                            .get("Name")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .trim()
                            .to_string();
                        let vendor = d
                            .get("Vendor")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .trim()
                            .to_string();
                        if name.starts_with('-') && !vendor.is_empty() {
                            name = format!("{vendor}{name}");
                        }
                        let raw_desc = rel
                            .get("Description")
                            .and_then(|v| v.as_str())
                            .filter(|s| !s.is_empty())
                            .or_else(|| rel.get("Summary").and_then(|v| v.as_str()))
                            .unwrap_or("");
                        updates.push(serde_json::json!({
                            "id": d.get("DeviceId").and_then(|v| v.as_str()).unwrap_or(""),
                            "name": name,
                            "vendor": vendor,
                            "currentVersion": d.get("Version").and_then(|v| v.as_str()).unwrap_or(""),
                            "newVersion": rel.get("Version").and_then(|v| v.as_str()).unwrap_or(""),
                            "summary": d.get("Summary").and_then(|v| v.as_str()).unwrap_or(""),
                            "description": strip_html_collapse(raw_desc),
                        }));
                    }
                }
            }
            Err(e) => {
                if error.is_empty() {
                    error = e.to_string();
                }
            }
        }
    } else if upd_rc != 0 && upd_rc != 2 && error.is_empty() {
        let msg = if !upd_err.trim().is_empty() {
            upd_err
        } else {
            upd_out
        };
        error = if msg.trim().is_empty() {
            "Failed to check firmware updates".to_string()
        } else {
            said(&msg)
        };
    }

    out_json(&serde_json::json!({
        "installed": true,
        "devices": devices,
        "updates": updates,
        "needsReboot": needs_reboot,
        "error": error,
    }));
    0
}

#[cfg(test)]
mod tests {
    use super::{initrd_kernel, said};

    #[test]
    fn kernel_name_from_the_command_line() {
        let k = |c: &str| initrd_kernel(c);
        assert_eq!(k("rw quiet initrd=\\initramfs-linux-cachyos.img").as_deref(), Some("linux-cachyos"));
        assert_eq!(k("initrd=/boot/initramfs-linux-lts-fallback.img rw").as_deref(), Some("linux-lts"));
        assert_eq!(k("rw quiet"), None);
        assert_eq!(k("initrd=\\intel-ucode.img"), None);
    }

    #[test]
    fn error_line_with_words() {
        assert_eq!(said("Failed to connect to daemon: denied\n(\n)\n"), "Failed to connect to daemon: denied");
        assert_eq!(said("{\"Error\": {\"Message\": \"No daemon\"}}"), "No daemon");
        assert_eq!(said(")\n"), "fwupd gave no answer");
    }
}
