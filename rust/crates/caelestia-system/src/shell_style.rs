//! Caelestia shell style switcher (`caelestia-shell-style`).

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const SHELL_DIRS: [&str; 2] = [
    "/etc/xdg/quickshell/caelestia",
    "/usr/share/quickshell/caelestia",
];

fn branch_for_style(style: &str) -> Option<&'static str> {
    match style {
        "compact" => Some("pill"),
        "full" => Some("main"),
        _ => None,
    }
}

fn pkgbuild_dir() -> PathBuf {
    let cfg_home = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| crate::home_dir().join(".config"));
    let cfg_path = cfg_home.join("caelestia/shell-style.json");
    if let Ok(raw) = fs::read_to_string(cfg_path)
        && let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw)
        && let Some(p) = val.get("pkgbuild").and_then(|v| v.as_str())
        && !p.is_empty()
    {
        if let Some(rest) = p.strip_prefix("~/") {
            return crate::home_dir().join(rest);
        }
        return PathBuf::from(p);
    }
    crate::home_dir().join("dotfiles/aur-local/caelestia-shell-nyks45")
}

fn current_style_from(dirs: &[&str]) -> &'static str {
    for d in dirs {
        let p = Path::new(d);
        if p.is_dir() {
            return if p.join("modules/dashboard/mini").is_dir() {
                "compact"
            } else {
                "full"
            };
        }
    }
    "full"
}

fn cmd_build(args: &[String]) -> i32 {
    let Some(style) = args.first().map(String::as_str) else {
        eprintln!("usage: build compact|full");
        return 1;
    };
    let Some(branch) = branch_for_style(style) else {
        eprintln!("usage: build compact|full");
        return 1;
    };
    let dir = pkgbuild_dir();
    if !dir.join("PKGBUILD").is_file() {
        eprintln!("no PKGBUILD in {}", dir.display());
        return 1;
    }
    let status = match Command::new("makepkg")
        .args(["-f", "--noconfirm", "--noprogressbar"])
        .current_dir(&dir)
        .env("CAELESTIA_SHELL_BRANCH", branch)
        .stdout(Stdio::from(std::io::stderr()))
        .status()
    {
        Ok(s) => s,
        Err(e) => {
            eprintln!("makepkg failed: {e}");
            return 1;
        }
    };
    if !status.success() {
        eprintln!("makepkg failed ({})", status.code().unwrap_or(1));
        return 1;
    }
    let Ok(out) = Command::new("makepkg")
        .arg("--packagelist")
        .current_dir(&dir)
        .env("CAELESTIA_SHELL_BRANCH", branch)
        .output()
    else {
        eprintln!("built, but failed to query makepkg --packagelist");
        return 1;
    };
    let text = String::from_utf8_lossy(&out.stdout);
    let pkg = text.split_whitespace().find(|f| {
        let p = Path::new(f);
        p.is_file()
            && !p
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.contains("-debug-"))
    });
    match pkg {
        Some(path) => {
            println!("{path}");
            0
        }
        None => {
            eprintln!("built, but the package file isn't where makepkg says");
            1
        }
    }
}

pub fn run(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        if branch_for_style("compact") != Some("pill")
            || branch_for_style("full") != Some("main")
            || branch_for_style("other").is_some()
        {
            eprintln!("caelestia-shell-style self-test failed");
            return 1;
        }
        println!("{{\"selfTest\":\"ok\"}}");
        return 0;
    }
    match args.first().map(String::as_str) {
        Some("current") => {
            println!("{}", current_style_from(&SHELL_DIRS));
            0
        }
        Some("build") => cmd_build(&args[1..]),
        _ => {
            eprintln!("usage: caelestia-shell-style <current | build compact|full>");
            1
        }
    }
}
