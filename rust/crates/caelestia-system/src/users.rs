//! User enumeration (`users`) and AccountsService mutations via `zbus` + yescrypt.

use std::collections::HashSet;
use std::ffi::{CStr, CString, c_char, c_int, c_ulong, c_void};
use std::io::{BufRead, Write};
use std::process::{Command, Stdio};

use zbus::{Connection, Proxy};
use zbus::proxy::MethodFlags;
use zbus::zvariant::OwnedObjectPath;

use crate::out_json;

const USEFUL_GROUPS: [(&str, &str); 20] = [
    ("wheel", "Administrator (sudo, the password prompt)"),
    ("audio", "Sound devices directly"),
    ("video", "Graphics and camera devices"),
    ("input", "Input devices (keyboards, mice, controllers)"),
    ("storage", "Removable drives"),
    ("lp", "Printers"),
    ("scanner", "Scanners"),
    ("network", "Network settings"),
    ("i2c", "Monitor brightness over the cable (DDC/CI)"),
    ("docker", "Docker containers"),
    ("libvirt", "Virtual machines"),
    ("kvm", "Virtual machine acceleration"),
    ("uucp", "Serial ports"),
    ("rfkill", "Turning radios on and off"),
    ("games", "Shared game data"),
    ("adm", "Reading all system logs"),
    ("systemd-journal", "Reading all system logs"),
    ("realtime", "Real-time audio priority"),
    ("gamemode", "GameMode"),
    ("plugdev", "Pluggable devices"),
];

pub fn cmd_users() -> i32 {
    struct GrEntry {
        name: String,
        members: Vec<String>,
    }
    let mut all_groups = Vec::new();
    let mut existing: HashSet<String> = HashSet::new();
    let mut admins: HashSet<String> = HashSet::new();

    // SAFETY: `libc::getgrent`/`setgrent`/`endgrent` iterate the local group database sequentially on this thread.
    unsafe {
        libc::setgrent();
        loop {
            let g = libc::getgrent();
            if g.is_null() {
                break;
            }
            if (*g).gr_name.is_null() {
                continue;
            }
            let gname = CStr::from_ptr((*g).gr_name).to_string_lossy().into_owned();
            let mut members = Vec::new();
            let mut mem = (*g).gr_mem;
            while !mem.is_null() && !(*mem).is_null() {
                members.push(CStr::from_ptr(*mem).to_string_lossy().into_owned());
                mem = mem.add(1);
            }
            if gname == "wheel" {
                for m in &members {
                    admins.insert(m.clone());
                }
            }
            existing.insert(gname.clone());
            all_groups.push(GrEntry {
                name: gname,
                members,
            });
        }
        libc::endgrent();
    }

    // SAFETY: `libc::getuid` has no preconditions and always succeeds.
    let my_uid = unsafe { libc::getuid() };
    let mut users = Vec::new();
    // SAFETY: `libc::getpwent`/`setpwent`/`endpwent` iterate passwd entries sequentially on this thread.
    unsafe {
        libc::setpwent();
        loop {
            let p = libc::getpwent();
            if p.is_null() {
                break;
            }
            if (*p).pw_name.is_null() || (*p).pw_shell.is_null() || (*p).pw_dir.is_null() {
                continue;
            }
            let uid = (*p).pw_uid;
            let shell = CStr::from_ptr((*p).pw_shell).to_string_lossy();
            if (1000..60000).contains(&uid)
                && !matches!(
                    shell.as_ref(),
                    "/usr/bin/nologin" | "/bin/false" | "/sbin/nologin"
                )
            {
                let name = CStr::from_ptr((*p).pw_name).to_string_lossy().into_owned();
                let gecos = if (*p).pw_gecos.is_null() {
                    String::new()
                } else {
                    CStr::from_ptr((*p).pw_gecos).to_string_lossy().into_owned()
                };
                let full_name = gecos.split(',').next().unwrap_or("");
                let home = CStr::from_ptr((*p).pw_dir).to_string_lossy().into_owned();
                let mut groups: Vec<String> = all_groups
                    .iter()
                    .filter(|g| g.members.iter().any(|m| m == &name))
                    .map(|g| g.name.clone())
                    .collect();
                groups.sort();
                users.push(serde_json::json!({
                    "name": name,
                    "uid": uid,
                    "fullName": full_name,
                    "home": home,
                    "admin": admins.contains(&name),
                    "groups": groups,
                    "me": uid == my_uid,
                }));
            }
        }
        libc::endpwent();
    }

    let groups_out: Vec<serde_json::Value> = USEFUL_GROUPS
        .iter()
        .filter(|(n, _)| existing.contains(*n))
        .map(|(n, a)| serde_json::json!({"name": n, "about": a}))
        .collect();

    out_json(&serde_json::json!({
        "users": users,
        "groups": groups_out,
    }));
    0
}

fn valid_username(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() > 32 {
        return false;
    }
    (bytes[0].is_ascii_lowercase() || bytes[0] == b'_')
        && bytes[1..]
            .iter()
            .all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
}

fn lookup_uid(name: &str) -> Result<u32, i32> {
    let Ok(cname) = CString::new(name) else {
        eprintln!("usage: see caelestia-system --help");
        return Err(2);
    };
    // SAFETY: `cname` is a valid NUL-terminated string for `libc::getpwnam`.
    let pw = unsafe { libc::getpwnam(cname.as_ptr()) };
    if pw.is_null() {
        eprintln!("usage: see caelestia-system --help");
        return Err(2);
    }
    // SAFETY: `pw` was checked non-null immediately above.
    Ok(unsafe { (*pw).pw_uid })
}

fn hash_yescrypt(password: &str) -> Result<String, (i32, String)> {
    if password.is_empty() || password.contains(['\n', '\r', '\0']) {
        return Err((1, "no password given".to_string()));
    }
    if let Some(h) = try_libcrypt_yescrypt(password) {
        return Ok(h);
    }
    let mut child = Command::new("openssl")
        .args(["passwd", "-6", "-stdin"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|e| (1, e.to_string()))?;
    if let Some(ref mut stdin) = child.stdin {
        let _ = writeln!(stdin, "{password}");
    }
    let output = child.wait_with_output().map_err(|e| (1, e.to_string()))?;
    if !output.status.success() {
        return Err((1, "openssl passwd failed".to_string()));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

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

fn try_libcrypt_yescrypt(password: &str) -> Option<String> {
    let cso = CString::new("libcrypt.so.2").ok()?;
    let cpw = CString::new(password).ok()?;
    // SAFETY: `cso` is NUL-terminated; `RTLD_LAZY` needs no other preconditions.
    let raw_lib = unsafe { libc::dlopen(cso.as_ptr(), libc::RTLD_LAZY) };
    if raw_lib.is_null() {
        return None;
    }
    let lib = DynLib(raw_lib);
    // SAFETY: Symbols `crypt_gensalt_rn` and `crypt_r` come from `libcrypt.so.2` (`<crypt.h>`)
    // and match those exact C ABI signatures; `salt` (256B) and `data` (64KiB) are valid buffers.
    unsafe {
        let s_gensalt = libc::dlsym(lib.0, c"crypt_gensalt_rn".as_ptr());
        let s_crypt = libc::dlsym(lib.0, c"crypt_r".as_ptr());
        if s_gensalt.is_null() || s_crypt.is_null() {
            return None;
        }
        let crypt_gensalt_rn: unsafe extern "C" fn(
            *const c_char,
            c_ulong,
            *const c_char,
            c_int,
            *mut c_char,
            c_int,
        ) -> *const c_char = std::mem::transmute_copy(&s_gensalt);
        let crypt_r: unsafe extern "C" fn(
            *const c_char,
            *const c_char,
            *mut c_void,
        ) -> *const c_char = std::mem::transmute_copy(&s_crypt);

        let mut salt = [0u8; 256];
        let gs = crypt_gensalt_rn(
            c"$y$".as_ptr(),
            0,
            std::ptr::null(),
            0,
            salt.as_mut_ptr() as *mut c_char,
            256,
        );
        if gs.is_null() {
            return None;
        }
        let mut data = vec![0u8; 65536];
        let out = crypt_r(
            cpw.as_ptr(),
            salt.as_ptr() as *const c_char,
            data.as_mut_ptr() as *mut c_void,
        );
        if out.is_null() {
            None
        } else {
            let s = CStr::from_ptr(out).to_string_lossy().into_owned();
            if s.starts_with("$y$") { Some(s) } else { None }
        }
    }
}

fn map_dbus_err(err: zbus::Error) -> (i32, String) {
    let (is_auth, msg) = match &err {
        zbus::Error::MethodError(name, desc, _) => {
            let n = name.as_str();
            let auth = n.contains("NotAuthorized") || n.contains("PermissionDenied");
            let text = desc
                .as_deref()
                .unwrap_or(n)
                .rsplit(':')
                .next()
                .unwrap_or(n)
                .trim()
                .to_string();
            (auth, text)
        }
        _ => (false, err.to_string()),
    };
    (if is_auth { 126 } else { 1 }, msg)
}

async fn system_acc_proxy<'a>(
    conn: &'a Connection,
    path: &'a str,
    iface: &'a str,
) -> Result<Proxy<'a>, (i32, String)> {
    Proxy::new(conn, "org.freedesktop.Accounts", path, iface)
        .await
        .map_err(map_dbus_err)
}

async fn accounts_conn() -> Result<Connection, (i32, String)> {
    Connection::system().await.map_err(map_dbus_err)
}

async fn find_user_path(conn: &Connection, name: &str) -> Result<OwnedObjectPath, (i32, String)> {
    let proxy =
        system_acc_proxy(conn, "/org/freedesktop/Accounts", "org.freedesktop.Accounts").await?;
    tokio::time::timeout(
        std::time::Duration::from_secs(120),
        proxy.call_with_flags::<_, _, OwnedObjectPath>(
            "FindUserByName",
            MethodFlags::AllowInteractiveAuth.into(),
            &(name,),
        ),
    )
    .await
    .map_err(|_| (1, "D-Bus timeout".to_string()))?
    .map_err(map_dbus_err)?
    .ok_or_else(|| (1, "empty D-Bus reply".to_string()))
}

fn block_on_dbus<F: std::future::Future<Output = Result<i32, (i32, String)>>>(
    fut: F,
) -> Result<i32, (i32, String)> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| (1, e.to_string()))?;
    rt.block_on(fut)
}

fn read_stdin_line() -> String {
    let stdin = std::io::stdin();
    let mut line = String::new();
    let _ = stdin.lock().read_line(&mut line);
    line.trim_end_matches('\n').to_string()
}

pub fn cmd_user_add(args: &[String]) -> Result<i32, (i32, String)> {
    if args.len() < 3 {
        return Err((2, "usage: see caelestia-system --help (user-add)".to_string()));
    }
    let (name, full, kind) = (&args[0], &args[1], &args[2]);
    if !valid_username(name) || !matches!(kind.as_str(), "admin" | "standard") {
        return Err((1, "bad name or type".to_string()));
    }
    let pw = read_stdin_line();
    let role: i32 = if kind == "admin" { 1 } else { 0 };
    block_on_dbus(async move {
        let conn = accounts_conn().await?;
        let acc = system_acc_proxy(
            &conn,
            "/org/freedesktop/Accounts",
            "org.freedesktop.Accounts",
        )
        .await?;
        let path: OwnedObjectPath = tokio::time::timeout(
            std::time::Duration::from_secs(120),
            acc.call_with_flags(
                "CreateUser",
                MethodFlags::AllowInteractiveAuth.into(),
                &(name.as_str(), full.as_str(), role),
            ),
        )
        .await
        .map_err(|_| (1, "D-Bus timeout".to_string()))?
        .map_err(map_dbus_err)?
        .ok_or_else(|| (1, "empty D-Bus reply".to_string()))?;
        if !pw.is_empty() {
            let h = hash_yescrypt(&pw)?;
            let usr =
                system_acc_proxy(&conn, path.as_str(), "org.freedesktop.Accounts.User").await?;
            tokio::time::timeout(
                std::time::Duration::from_secs(120),
                usr.call_with_flags::<_, _, ()>(
                    "SetPassword",
                    MethodFlags::AllowInteractiveAuth.into(),
                    &(h.as_str(), ""),
                ),
            )
            .await
            .map_err(|_| (1, "D-Bus timeout".to_string()))?
            .map_err(map_dbus_err)?;
        }
        println!("{path}");
        Ok(0)
    })
}

pub fn cmd_user_delete(args: &[String]) -> Result<i32, (i32, String)> {
    let Some(name) = args.first() else {
        return Err((2, "usage: see caelestia-system --help (user-delete)".to_string()));
    };
    let uid = lookup_uid(name).map_err(|c| (c, String::new()))?;
    // SAFETY: `libc::getuid` has no preconditions and always succeeds.
    if uid == unsafe { libc::getuid() } {
        return Err((1, "not your own account".to_string()));
    }
    let remove_files = args.iter().any(|a| a == "--remove-files");
    block_on_dbus(async move {
        let conn = accounts_conn().await?;
        let acc = system_acc_proxy(
            &conn,
            "/org/freedesktop/Accounts",
            "org.freedesktop.Accounts",
        )
        .await?;
        tokio::time::timeout(
            std::time::Duration::from_secs(120),
            acc.call_with_flags::<_, _, ()>(
                "DeleteUser",
                MethodFlags::AllowInteractiveAuth.into(),
                &(uid as i64, remove_files),
            ),
        )
        .await
        .map_err(|_| (1, "D-Bus timeout".to_string()))?
        .map_err(map_dbus_err)?;
        Ok(0)
    })
}

pub fn cmd_user_type(args: &[String]) -> Result<i32, (i32, String)> {
    if args.len() < 2 {
        return Err((2, "usage: see caelestia-system --help (user-type)".to_string()));
    }
    let (name, kind) = (&args[0], &args[1]);
    if !matches!(kind.as_str(), "admin" | "standard") {
        return Err((1, "admin or standard".to_string()));
    }
    let uid = lookup_uid(name).map_err(|c| (c, String::new()))?;
    // SAFETY: `libc::getuid` has no preconditions and always succeeds.
    if uid == unsafe { libc::getuid() } && kind == "standard" {
        return Err((
            1,
            "you can't take away your own administrator rights here".to_string(),
        ));
    }
    let role: i32 = if kind == "admin" { 1 } else { 0 };
    block_on_dbus(async move {
        let conn = accounts_conn().await?;
        let path = find_user_path(&conn, name).await?;
        let usr =
            system_acc_proxy(&conn, path.as_str(), "org.freedesktop.Accounts.User").await?;
        tokio::time::timeout(
            std::time::Duration::from_secs(120),
            usr.call_with_flags::<_, _, ()>(
                "SetAccountType",
                MethodFlags::AllowInteractiveAuth.into(),
                &(role,),
            ),
        )
        .await
        .map_err(|_| (1, "D-Bus timeout".to_string()))?
        .map_err(map_dbus_err)?;
        Ok(0)
    })
}

pub fn cmd_user_password(args: &[String]) -> Result<i32, (i32, String)> {
    let Some(name) = args.first() else {
        return Err((2, "usage: see caelestia-system --help (user-password)".to_string()));
    };
    let h = hash_yescrypt(&read_stdin_line())?;
    block_on_dbus(async move {
        let conn = accounts_conn().await?;
        let path = find_user_path(&conn, name).await?;
        let usr =
            system_acc_proxy(&conn, path.as_str(), "org.freedesktop.Accounts.User").await?;
        tokio::time::timeout(
            std::time::Duration::from_secs(120),
            usr.call_with_flags::<_, _, ()>(
                "SetPassword",
                MethodFlags::AllowInteractiveAuth.into(),
                &(h.as_str(), ""),
            ),
        )
        .await
        .map_err(|_| (1, "D-Bus timeout".to_string()))?
        .map_err(map_dbus_err)?;
        Ok(0)
    })
}
