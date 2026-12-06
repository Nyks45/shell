//! Multicall binary consolidating Caelestia's Rust daemons and system helpers.
//!
//! Dispatches by `argv[0]` basename when invoked through a symlink
//! (`caelestia-bt-agent`, `caelestia-netd`, `caelestia-fans`, `caelestia-vpn-split`,
//! `caelestia-disks`, `caelestia-spotify`, `caelestia-devices`, `caelestia-packages`,
//! `caelestia-system`), or by first argument when invoked directly as
//! `caelestia-helper <applet> ...`.

use std::path::Path;

const APPLETS: [&str; 16] = [
    "caelestia-adblock",
    "caelestia-dnsd",
    "caelestia-bt-agent",
    "caelestia-netd",
    "caelestia-fans",
    "caelestia-vpn-split",
    "caelestia-disks",
    "caelestia-spotify",
    "caelestia-devices",
    "caelestia-packages",
    "caelestia-system",
    "caelestia-session",
    "caelestia-shell-style",
    "live-wallpaper",
    "caelestia-wpe-scan",
    "caelestia-wpe-steam",
];

fn dispatch(applet: &str, args: &[String]) -> Option<i32> {
    match applet {
        "caelestia-adblock" => Some(caelestia_adblock::run_cli(args)),
        "caelestia-dnsd" => Some(caelestia_adblock::run_daemon(args)),
        "caelestia-bt-agent" => Some(caelestia_bt_agent::run(args)),
        "caelestia-netd" => Some(caelestia_netd::run(args)),
        "caelestia-fans" => Some(caelestia_fans::run(args)),
        "caelestia-vpn-split" => Some(caelestia_vpn_split::run(args)),
        "caelestia-disks" => Some(caelestia_disks::run(args)),
        "caelestia-spotify" => Some(caelestia_spotify::run(args)),
        "caelestia-devices" => Some(caelestia_devices::run(args)),
        "caelestia-packages" => Some(caelestia_packages::run(args)),
        "caelestia-system" => Some(caelestia_system::run(args)),
        "caelestia-session" | "caelestia-session-boot" => Some(caelestia_system::run_session(args)),
        "caelestia-shell-style" => Some(caelestia_system::run_shell_style(args)),
        "live-wallpaper" => Some(caelestia_wpe::run_ctl(args)),
        "caelestia-wpe-scan" => Some(caelestia_wpe::run_scan(args)),
        "caelestia-wpe-steam" => Some(caelestia_wpe::run_steam(args)),
        _ => None,
    }
}

fn main() {
    let mut all_args = std::env::args();
    let argv0 = all_args.next().unwrap_or_default();
    let rest: Vec<String> = all_args.collect();

    let bin_name = Path::new(&argv0)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("");

    if let Some(code) = dispatch(bin_name, &rest) {
        std::process::exit(code);
    }

    match rest.first().map(String::as_str) {
        Some("--list") => {
            for applet in APPLETS {
                println!("{applet}");
            }
        }
        Some("--self-test") => {
            let st_args = [String::from("--self-test")];
            for applet in APPLETS {
                print!("{applet}: ");
                let code = dispatch(applet, &st_args).unwrap_or(1);
                if code != 0 {
                    std::process::exit(code);
                }
            }
        }
        Some(applet) => {
            if let Some(code) = dispatch(applet, &rest[1..]) {
                std::process::exit(code);
            }
            eprintln!(
                "caelestia-helper: unknown applet '{applet}' (supported: {})",
                APPLETS.join(", ")
            );
            std::process::exit(2);
        }
        None => {
            eprintln!(
                "usage: caelestia-helper <applet> [args...]\napplets: {}",
                APPLETS.join(", ")
            );
            std::process::exit(2);
        }
    }
}
