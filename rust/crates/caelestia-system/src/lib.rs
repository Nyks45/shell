//! Caelestia settings: services, logs, users, boot, firmware, storage, security (`caelestia-system`).

mod boot;
mod security;
mod session;
mod shell_style;
mod systemd;
mod users;

pub fn run_session(args: &[String]) -> i32 {
    session::run(args)
}

pub fn run_shell_style(args: &[String]) -> i32 {
    shell_style::run(args)
}

use std::io::Read;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const USAGE: &str = "Caelestia settings: services, scheduled tasks, logs, crash reports and
users, read as JSON for the settings app (runs as the user).

    caelestia-system units [--user]          services: state, enabled, description
    caelestia-system unit NAME [--user]      one service's details
    caelestia-system timers [--user]         scheduled tasks: next/last run
    caelestia-system logs [--boot N] [--priority P] [--unit U] [--grep TEXT] [--lines N] [--user]
    caelestia-system boots                   the recorded boots
    caelestia-system crashes                 crash reports (coredumpctl)
    caelestia-system crash PID               one crash report as text (for bug reports)
    caelestia-system users                   people's accounts and the groups they can join
    caelestia-system user-add NAME FULLNAME admin|standard   (password on stdin)
    caelestia-system user-delete NAME [--remove-files]
    caelestia-system user-type NAME admin|standard
    caelestia-system user-password NAME      (password on stdin)
    caelestia-system boot                    the boot menu (rEFInd) as it shows, for the preview
    caelestia-system kernels                 installed kernels and the ones to install
    caelestia-system firmware                UEFI boot entries, Secure Boot, firmware updates
    caelestia-system fwupd [--refresh]       updatable devices and available firmware updates
    caelestia-system storage-overview        byte totals by category (apps, games, caches, logs, snapshots)
    caelestia-system locales                 system language, regional format, enabled & available locales
    caelestia-system security-status         firewall, Secure Boot / sbctl, TPM, LUKS, portal permissions
    caelestia-system portal-permission-set   TABLE ID APP VALUE (set XDG portal permission)
    caelestia-system portal-permission-delete TABLE ID [APP] (revoke stored portal permission)
    caelestia-system portal-permission-reset clear stored XDG portal / Flatpak permissions
    caelestia-system video-streams           active PipeWire camera & screen-capture streams
    caelestia-system video-disconnect ID     disconnect an active PipeWire video/screen stream node
";

pub(crate) fn out_json(val: &serde_json::Value) {
    if let Ok(s) = serde_json::to_string(val) {
        println!("{s}");
    }
}

pub(crate) fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub(crate) fn opt<'a>(args: &'a [String], name: &str) -> Option<&'a str> {
    args.iter()
        .position(|a| a == name)
        .and_then(|i| args.get(i + 1))
        .map(String::as_str)
}

pub(crate) fn sh(bin: &str, args: &[&str]) -> String {
    match Command::new(bin)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
    {
        Ok(o) => String::from_utf8_lossy(&o.stdout).into_owned(),
        Err(_) => String::new(),
    }
}

pub(crate) fn sh_timeout(bin: &str, args: &[&str], timeout_secs: u64) -> Result<(i32, String), ()> {
    let Ok(mut child) = Command::new(bin)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return Err(());
    };
    let mut out_pipe = child.stdout.take();
    let reader = thread::spawn(move || {
        let mut s = String::new();
        if let Some(ref mut p) = out_pipe {
            let _ = p.read_to_string(&mut s);
        }
        s
    });
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    let mut timed_out = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break Some(st),
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                timed_out = true;
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            Err(_) => break None,
        }
    };
    let out = reader.join().unwrap_or_default();
    if timed_out {
        return Err(());
    }
    let code = status.and_then(|s| s.code()).unwrap_or(1);
    Ok((code, out))
}

pub(crate) fn html_unescape(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp..];
        if let Some(semi) = after.find(';')
            && semi <= 12
        {
            let entity = &after[1..semi];
            let decoded = match entity {
                "amp" => Some('&'),
                "lt" => Some('<'),
                "gt" => Some('>'),
                "quot" => Some('"'),
                "apos" => Some('\''),
                "nbsp" => Some('\u{00A0}'),
                _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                    u32::from_str_radix(&entity[2..], 16)
                        .ok()
                        .and_then(char::from_u32)
                }
                _ if entity.starts_with('#') => entity[1..].parse::<u32>().ok().and_then(char::from_u32),
                _ => None,
            };
            if let Some(ch) = decoded {
                out.push(ch);
                rest = &after[semi + 1..];
                continue;
            }
        }
        out.push('&');
        rest = &rest[amp + 1..];
    }
    out.push_str(rest);
    out
}

pub(crate) fn strip_html_collapse(text: &str) -> String {
    let unescaped = html_unescape(text);
    let mut plain = String::with_capacity(unescaped.len());
    let mut in_tag = false;
    for ch in unescaped.chars() {
        if ch == '<' {
            in_tag = true;
            plain.push(' ');
        } else if ch == '>' {
            in_tag = false;
        } else if !in_tag {
            plain.push(ch);
        }
    }
    plain.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn self_test() -> i32 {
    if security::normalize_utf8_locale("tr_TR.utf8").as_deref() != Some("tr_TR.UTF-8") {
        eprintln!("locale normalization self-test failed");
        return 1;
    }
    let blocker = security::rollback_blocker_from(
        "quiet rootflags=subvol=/@rw",
        "UUID=123 / btrfs defaults 0 0",
    );
    if !blocker.contains("subvol=/@rw") {
        eprintln!("rollback blocker self-test failed");
        return 1;
    }
    let efi = boot::parse_efibootmgr(
        "BootCurrent: 0000\nBootOrder: 0000,0001\nBoot0000* CachyOS\tHD(1)\nBoot0001  Fallback\tHD(1)\n",
    );
    if efi["bootCurrent"] != "0000" || efi["entries"][0]["active"] != true {
        eprintln!("efibootmgr parse self-test failed");
        return 1;
    }
    let streams = security::parse_video_streams(
        r#"[{"id":42,"type":"PipeWire:Interface:Node","info":{"state":"running","props":{"media.class":"Video/Source","application.name":"OBS","node.description":"Screen Cast"}}}]"#,
    );
    if streams.len() != 1 || streams[0]["kind"] != "screen" {
        eprintln!("pw-dump parse self-test failed");
        return 1;
    }
    println!("{{\"selfTest\":\"ok\"}}");
    0
}

pub fn run(args: &[String]) -> i32 {
    if args.is_empty() || args[0] == "--help" || args[0] == "-h" {
        eprintln!("{USAGE}");
        return 2;
    }
    if args[0] == "--self-test" {
        return self_test();
    }
    let cmd = args[0].as_str();
    let rest = &args[1..];
    match cmd {
        "units" => systemd::cmd_units(rest),
        "unit" => match systemd::cmd_unit(rest) {
            Ok(c) => c,
            Err(which) => {
                eprintln!("usage: see caelestia-system --help ({which})");
                2
            }
        },
        "timers" => systemd::cmd_timers(rest),
        "logs" => systemd::cmd_logs(rest),
        "boots" => systemd::cmd_boots(),
        "crashes" => systemd::cmd_crashes(),
        "crash" => systemd::cmd_crash(rest),
        "users" => users::cmd_users(),
        "user-add" => match users::cmd_user_add(rest) {
            Ok(c) => c,
            Err((c, msg)) => {
                if !msg.is_empty() {
                    eprintln!("{msg}");
                }
                c
            }
        },
        "user-delete" => match users::cmd_user_delete(rest) {
            Ok(c) => c,
            Err((c, msg)) => {
                if !msg.is_empty() {
                    eprintln!("{msg}");
                }
                c
            }
        },
        "user-type" => match users::cmd_user_type(rest) {
            Ok(c) => c,
            Err((c, msg)) => {
                if !msg.is_empty() {
                    eprintln!("{msg}");
                }
                c
            }
        },
        "user-password" => match users::cmd_user_password(rest) {
            Ok(c) => c,
            Err((c, msg)) => {
                if !msg.is_empty() {
                    eprintln!("{msg}");
                }
                c
            }
        },
        "boot" => boot::cmd_boot(),
        "kernels" => boot::cmd_kernels(),
        "firmware" => boot::cmd_firmware(),
        "fwupd" => boot::cmd_fwupd(rest),
        "storage-overview" => security::cmd_storage_overview(),
        "locales" => security::cmd_locales(),
        "security-status" => security::cmd_security_status(),
        "portal-permission-set" => security::cmd_portal_permission_set(rest),
        "portal-permission-delete" => security::cmd_portal_permission_delete(rest),
        "portal-permission-reset" => security::cmd_portal_permission_reset(),
        "video-streams" => security::cmd_video_streams(),
        "video-disconnect" => security::cmd_video_disconnect(rest),
        "rollback-status" => security::cmd_rollback_status(),
        _ => {
            eprintln!("{USAGE}");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::fs;

    #[test]
    fn refind_parser_handles_menuentries_and_includes() {
        let dir = std::env::temp_dir().join("caelestia-sys-refind-test");
        let refind_dir = dir.join("EFI/refind");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&refind_dir).unwrap();
        fs::write(refind_dir.join("extra.conf"), "showtools memtest\n").unwrap();
        fs::write(
            refind_dir.join("refind.conf"),
            r#"
timeout 5
include extra.conf
menuentry "CachyOS" {
    icon EFI/refind/icons/os_arch.png
    loader /vmlinuz-linux-cachyos
    options "root=UUID=abc rw"
    # BEGIN caelestia-kernels
    submenuentry "Kernel linux-cachyos" {
        loader /vmlinuz-linux-cachyos
    }
    # END caelestia-kernels
}
"#,
        )
        .unwrap();
        let mut state = HashMap::new();
        let mut included = Vec::new();
        let mut entries = Vec::new();
        boot::parse_refind_file(
            &dir,
            &refind_dir.join("refind.conf"),
            &mut state,
            &mut included,
            &mut entries,
            0,
        );
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(state.get("timeout").map(String::as_str), Some("5"));
        assert_eq!(included, vec!["memtest"]);
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0]["name"], "CachyOS");
        assert_eq!(entries[0]["kernels"][0], "Kernel linux-cachyos");
    }

    #[test]
    fn locale_and_rollback_helpers() {
        assert_eq!(
            security::normalize_utf8_locale("en_US.utf8").as_deref(),
            Some("en_US.UTF-8")
        );
        assert_eq!(
            security::normalize_utf8_locale("tr_TR.UTF-8").as_deref(),
            Some("tr_TR.UTF-8")
        );
        assert_eq!(security::normalize_utf8_locale("C.UTF-8"), None);

        assert_eq!(
            security::rollback_blocker_from(
                "rw quiet",
                "UUID=1 / btrfs subvol=/@,compress=zstd 0 0\n"
            ),
            "/etc/fstab names the system's subvolume (subvol=/@)"
        );
        assert_eq!(
            security::rollback_blocker_from("rw quiet", "UUID=1 / btrfs defaults 0 0\n"),
            ""
        );
    }

    #[test]
    fn lsblk_and_pw_dump_parsing() {
        let mut out = Vec::new();
        let tree = serde_json::json!({
            "name": "nvme0n1p2",
            "type": "part",
            "fstype": "crypto_LUKS",
            "mountpoints": [null],
            "children": [{
                "name": "cryptroot",
                "type": "crypt",
                "fstype": "btrfs",
                "mountpoints": ["/"]
            }]
        });
        security::walk_lsblk_encrypted(&tree, &mut out);
        assert_eq!(out, vec!["/dev/nvme0n1p2", "/"]);

        let streams = security::parse_video_streams(
            r#"[
              {"id": 10, "type": "PipeWire:Interface:Node", "info": {"state": "running", "props": {"media.class": "Stream/Input/Video", "application.name": "firefox", "node.name": "v4l2_input"}}},
              {"id": 11, "type": "PipeWire:Interface:Node", "info": {"state": "suspended", "props": {"media.class": "Video/Source", "application.name": "obs"}}}
            ]"#,
        );
        assert_eq!(streams.len(), 1);
        assert_eq!(streams[0]["kind"], "camera");
    }
}
