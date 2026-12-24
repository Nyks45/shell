//! Spotify helper for Caelestia's media page (PKCE OAuth + Web API).
//!
//! Commands:
//! - `caelestia-spotify login`
//! - `caelestia-spotify logout`
//! - `caelestia-spotify status`
//! - `caelestia-spotify playlists`
//! - `caelestia-spotify tracks <id|liked>`
//! - `caelestia-spotify recent`
//! - `caelestia-spotify search <query>`
//! - `caelestia-spotify --self-test`

use std::collections::HashSet;
use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::Serialize;
use sha2::{Digest, Sha256};

const REDIRECT_URI: &str = "http://127.0.0.1:47811/callback";
const SCOPES: &str = "playlist-read-private playlist-read-collaborative user-library-read user-read-recently-played user-read-private";
const KEYRING_ARGS: [&str; 4] = ["service", "caelestia-spotify", "kind", "refresh-token"];

const EXPIRED: &str = "The Spotify login expired: log in again";
const USAGE: &str = "Spotify for the shell's media page: log in (PKCE, no client secret), then read the library.

  caelestia-spotify login             open the browser to log in; waits for the redirect
  caelestia-spotify logout            forget the login
  caelestia-spotify status            {\"loggedIn\": bool, \"user\": name}
  caelestia-spotify playlists         your playlists (and \"Liked songs\" first)
  caelestia-spotify tracks <id|liked> a playlist's tracks (the first 100)
  caelestia-spotify recent            recently played tracks
  caelestia-spotify search <query>    songs, artists, albums and playlists matching it
";

#[derive(Debug)]
enum SpotifyErr {
    Fatal(String),
    HttpStatus(u16, String),
}

impl SpotifyErr {
    fn message(&self) -> &str {
        match self {
            Self::Fatal(m) | Self::HttpStatus(_, m) => m,
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
struct TrackObj {
    name: String,
    uri: String,
    artist: String,
    image: String,
    ms: u64,
}

fn config_path() -> PathBuf {
    let base = std::env::var("XDG_CONFIG_HOME")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".config")
        });
    base.join("caelestia").join("spotify.json")
}

fn cache_path() -> PathBuf {
    let base = std::env::var("XDG_CACHE_HOME")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".cache")
        });
    base.join("caelestia").join("spotify-token.json")
}

fn now_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn base64url_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = if chunk.len() > 1 {
            u32::from(chunk[1])
        } else {
            0
        };
        let b2 = if chunk.len() > 2 {
            u32::from(chunk[2])
        } else {
            0
        };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        }
    }
    out
}

fn pkce_challenge(verifier: &str) -> String {
    let digest = Sha256::digest(verifier.as_bytes());
    base64url_encode(&digest)
}

fn random_urlsafe(byte_len: usize) -> Result<String, SpotifyErr> {
    let mut buf = vec![0u8; byte_len];
    let mut f = fs::File::open("/dev/urandom")
        .map_err(|e| SpotifyErr::Fatal(format!("urandom: {e}")))?;
    f.read_exact(&mut buf)
        .map_err(|e| SpotifyErr::Fatal(format!("urandom read: {e}")))?;
    Ok(base64url_encode(&buf))
}

fn url_encode_component(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for &b in s.as_bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

fn form_encode(pairs: &[(&str, &str)]) -> String {
    pairs
        .iter()
        .map(|(k, v)| format!("{}={}", url_encode_component(k), url_encode_component(v)))
        .collect::<Vec<_>>()
        .join("&")
}

fn url_decode_component(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(h), Some(l)) = (
                (bytes[i + 1] as char).to_digit(16).and_then(|v| u8::try_from(v).ok()),
                (bytes[i + 2] as char).to_digit(16).and_then(|v| u8::try_from(v).ok()),
            )
        {
            out.push((h << 4) | l);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn parse_query(query: &str) -> Vec<(String, String)> {
    query
        .split('&')
        .filter(|part| !part.is_empty())
        .map(|part| match part.split_once('=') {
            Some((k, v)) => (url_decode_component(k), url_decode_component(v)),
            None => (url_decode_component(part), String::new()),
        })
        .collect()
}

fn client_id() -> Result<String, SpotifyErr> {
    let raw = fs::read_to_string(config_path())
        .map_err(|_| SpotifyErr::Fatal("no client id: set it in Settings".into()))?;
    let val: serde_json::Value = serde_json::from_str(&raw)
        .map_err(|_| SpotifyErr::Fatal("no client id: set it in Settings".into()))?;
    val.get("clientId")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .ok_or_else(|| SpotifyErr::Fatal("no client id: set it in Settings".into()))
}

fn keyring_get() -> Option<String> {
    let out = Command::new("secret-tool")
        .arg("lookup")
        .args(KEYRING_ARGS)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if s.is_empty() { None } else { Some(s) }
}

fn keyring_set(token: &str) -> Result<(), SpotifyErr> {
    let mut child = Command::new("secret-tool")
        .args(["store", "--label", "Caelestia: Spotify"])
        .args(KEYRING_ARGS)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| SpotifyErr::Fatal(format!("secret-tool: {e}")))?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(token.as_bytes());
    }
    let out = child
        .wait_with_output()
        .map_err(|e| SpotifyErr::Fatal(format!("secret-tool: {e}")))?;
    if out.status.success() {
        Ok(())
    } else {
        Err(SpotifyErr::Fatal("secret-tool store failed".into()))
    }
}

fn keyring_clear() {
    let _ = Command::new("secret-tool")
        .arg("clear")
        .args(KEYRING_ARGS)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

fn http_agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(20)))
        .build()
        .into()
}

fn map_ureq_err(err: ureq::Error) -> SpotifyErr {
    match err {
        ureq::Error::StatusCode(code) => SpotifyErr::HttpStatus(code, format!("spotify: {code}")),
        other => SpotifyErr::Fatal(format!("spotify: {other}")),
    }
}

fn token_request(pairs: &[(&str, &str)]) -> Result<serde_json::Value, SpotifyErr> {
    let body = form_encode(pairs);
    let resp = http_agent()
        .post("https://accounts.spotify.com/api/token")
        .header("Content-Type", "application/x-www-form-urlencoded")
        .send(&body)
        .map_err(map_ureq_err)?;
    let text = resp
        .into_body()
        .read_to_string()
        .map_err(|e| SpotifyErr::Fatal(format!("spotify: {e}")))?;
    serde_json::from_str(&text).map_err(|e| SpotifyErr::Fatal(format!("spotify: {e}")))
}

/// The stored pass, while it is good for another minute.
fn cached_token(cache: &std::path::Path) -> Option<String> {
    let val: serde_json::Value = serde_json::from_str(&fs::read_to_string(cache).ok()?).ok()?;
    let good = val.get("expires")?.as_f64()? > now_secs() + 60.0;
    good.then(|| val.get("token")?.as_str().map(str::to_string)).flatten()
}

fn access_token() -> Result<String, SpotifyErr> {
    let cache = cache_path();
    if let Some(tok) = cached_token(&cache) {
        return Ok(tok);
    }

    // Each login key is good for one renewal: two helpers renewing at once would lose the login.
    // The second one waits here and finds the new pass (held until this returns).
    if let Some(parent) = cache.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let gate = fs::File::create(cache.with_extension("lock")).ok();
    if let Some(g) = &gate {
        let _ = g.lock();
        if let Some(tok) = cached_token(&cache) {
            return Ok(tok);
        }
    }

    // A new key the keyring didn't take (locked) waits in the cache file
    let kept = fs::read_to_string(&cache)
        .ok()
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(&raw).ok())
        .and_then(|v| v.get("refresh")?.as_str().map(str::to_string));
    let refresh = kept
        .or_else(keyring_get)
        .ok_or_else(|| SpotifyErr::Fatal("not logged in".into()))?;
    let cid = client_id()?;
    let t = token_request(&[
        ("grant_type", "refresh_token"),
        ("refresh_token", &refresh),
        ("client_id", &cid),
    ])
    .map_err(|e| match e {
        // The login was withdrawn or ran out
        SpotifyErr::HttpStatus(400 | 401, _) => SpotifyErr::Fatal(EXPIRED.into()),
        other => other,
    })?;

    let new_rt = t.get("refresh_token").and_then(|v| v.as_str()).unwrap_or(&refresh);
    let stored = new_rt.is_empty() || keyring_set(new_rt).is_ok();

    let tok = t
        .get("access_token")
        .and_then(|v| v.as_str())
        .ok_or_else(|| SpotifyErr::Fatal("spotify: missing access_token".into()))?
        .to_string();
    let expires_in = t.get("expires_in").and_then(|v| v.as_f64()).unwrap_or(3600.0);

    let mut payload = serde_json::json!({
        "token": tok,
        "expires": now_secs() + expires_in,
    });
    if !stored {
        payload["refresh"] = serde_json::Value::String(new_rt.to_string());
    }
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&cache)
        .map_err(|e| SpotifyErr::Fatal(format!("cache write: {e}")))?;
    let _ = f.write_all(payload.to_string().as_bytes());

    Ok(tok)
}

fn api(path: &str) -> Result<serde_json::Value, SpotifyErr> {
    let tok = access_token()?;
    let url = format!("https://api.spotify.com/v1{path}");
    let resp = http_agent()
        .get(&url)
        .header("Authorization", &format!("Bearer {tok}"))
        .call()
        .map_err(map_ureq_err)?;
    let text = resp
        .into_body()
        .read_to_string()
        .map_err(|e| SpotifyErr::Fatal(format!("spotify: {e}")))?;
    serde_json::from_str(&text).map_err(|e| SpotifyErr::Fatal(format!("spotify: {e}")))
}

fn pick_image(images: &[serde_json::Value]) -> String {
    if images.is_empty() {
        return String::new();
    }
    let mut best: Vec<(i64, &str)> = images
        .iter()
        .filter_map(|img| {
            let url = img.get("url").and_then(|v| v.as_str())?;
            let width = img.get("width").and_then(|v| v.as_i64()).unwrap_or(640);
            Some((width, url))
        })
        .collect();
    if best.is_empty() {
        return String::new();
    }
    best.sort_by_key(|(w, _)| *w);
    for (w, url) in &best {
        if *w >= 64 {
            return (*url).to_string();
        }
    }
    best.last().expect("non-empty").1.to_string()
}

fn track_obj(t: &serde_json::Value) -> TrackObj {
    let name = t
        .get("name")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let uri = t
        .get("uri")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let artist = t
        .get("artists")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|a| a.get("name").and_then(|v| v.as_str()))
                .collect::<Vec<_>>()
                .join(", ")
        })
        .unwrap_or_default();
    let images = t
        .get("album")
        .and_then(|a| a.get("images"))
        .and_then(|v| v.as_array())
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let ms = t.get("duration_ms").and_then(|v| v.as_u64()).unwrap_or(0);
    TrackObj {
        name,
        uri,
        artist,
        image: pick_image(images),
        ms,
    }
}

fn cmd_login() -> Result<(), SpotifyErr> {
    let cid = client_id()?;
    let mut verifier = random_urlsafe(72)?;
    verifier.truncate(96);
    let challenge = pkce_challenge(&verifier);
    let state = random_urlsafe(16)?;

    let listener = TcpListener::bind("127.0.0.1:47811")
        .map_err(|e| SpotifyErr::Fatal(format!("spotify login bind: {e}")))?;
    let _ = listener.set_nonblocking(true);

    let auth_query = form_encode(&[
        ("client_id", &cid),
        ("response_type", "code"),
        ("redirect_uri", REDIRECT_URI),
        ("scope", SCOPES),
        ("code_challenge_method", "S256"),
        ("code_challenge", &challenge),
        ("state", &state),
    ]);
    let url = format!("https://accounts.spotify.com/authorize?{auth_query}");
    let _ = Command::new("xdg-open")
        .arg(&url)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();

    let deadline = Instant::now() + Duration::from_secs(300);
    let mut got_code: Option<String> = None;
    let mut got_error: Option<String> = None;

    while Instant::now() < deadline {
        match listener.accept() {
            Ok((mut stream, _)) => {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let first_line = req.lines().next().unwrap_or("");
                let target = first_line.split_whitespace().nth(1).unwrap_or("/");
                let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
                let params = parse_query(query);
                let param = |key: &str| -> String {
                    params
                        .iter()
                        .find(|(k, _)| k == key)
                        .map(|(_, v)| v.clone())
                        .unwrap_or_default()
                };
                if param("state") == state {
                    let c = param("code");
                    let e = param("error");
                    if !c.is_empty() {
                        got_code = Some(c);
                    }
                    if !e.is_empty() {
                        got_error = Some(e);
                    }
                }

                let ok = got_code.is_some();
                let msg = if ok {
                    "Logged in to Spotify. You can close this tab."
                } else {
                    "Spotify login failed. You can close this tab."
                };
                let body = format!(
                    "<html><body style='font-family:sans-serif;background:#111;color:#eee;display:grid;place-items:center;height:100vh'><h2>{msg}</h2></body></html>"
                );
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = stream.write_all(resp.as_bytes());
                let _ = stream.flush();
                if got_code.is_some() || got_error.is_some() {
                    break;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(100));
            }
            Err(_) => {
                std::thread::sleep(Duration::from_millis(100));
            }
        }
    }

    let code = got_code.ok_or_else(|| {
        if got_error.is_some() {
            SpotifyErr::Fatal("login cancelled".into())
        } else {
            SpotifyErr::Fatal("login timed out".into())
        }
    })?;

    let t = token_request(&[
        ("grant_type", "authorization_code"),
        ("code", &code),
        ("redirect_uri", REDIRECT_URI),
        ("client_id", &cid),
        ("code_verifier", &verifier),
    ])?;
    let rt = t
        .get("refresh_token")
        .and_then(|v| v.as_str())
        .ok_or_else(|| SpotifyErr::Fatal("spotify: missing refresh_token".into()))?;
    keyring_set(rt)?;
    let _ = fs::remove_file(cache_path());
    cmd_status()
}

fn cmd_logout() -> Result<(), SpotifyErr> {
    keyring_clear();
    let _ = fs::remove_file(cache_path());
    println!("{}", serde_json::json!({ "loggedIn": false }));
    Ok(())
}

fn cmd_status() -> Result<(), SpotifyErr> {
    if keyring_get().is_none() {
        println!("{}", serde_json::json!({ "loggedIn": false }));
        return Ok(());
    }
    let me = match api("/me") {
        Err(SpotifyErr::Fatal(m)) if m == EXPIRED => {
            println!("{}", serde_json::json!({ "loggedIn": false }));
            return Ok(());
        }
        // No network: the login is there all the same
        Err(_) => {
            println!("{}", serde_json::json!({ "loggedIn": true, "offline": true }));
            return Ok(());
        }
        Ok(v) => v,
    };
    let user = me
        .get("display_name")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| me.get("id").and_then(|v| v.as_str()))
        .unwrap_or("");
    println!("{}", serde_json::json!({ "loggedIn": true, "user": user }));
    Ok(())
}

fn cmd_playlists() -> Result<(), SpotifyErr> {
    let liked_total = api("/me/tracks?limit=1")?
        .get("total")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);

    let mut res = vec![serde_json::json!({
        "id": "liked",
        "name": "Liked songs",
        "uri": "spotify:collection:tracks",
        "image": "",
        "count": liked_total,
    })];

    let mut next_path: Option<String> = Some("/me/playlists?limit=50".to_string());
    while let Some(path) = next_path.take()
        && res.len() < 200
    {
        let page = api(&path)?;
        if let Some(items) = page.get("items").and_then(|v| v.as_array()) {
            for p in items {
                if p.is_null() {
                    continue;
                }
                let images = p
                    .get("images")
                    .and_then(|v| v.as_array())
                    .map(Vec::as_slice)
                    .unwrap_or(&[]);
                let count = p
                    .get("tracks")
                    .or_else(|| p.get("items"))
                    .and_then(|o| o.get("total"))
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                res.push(serde_json::json!({
                    "id": p.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                    "name": p.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                    "uri": p.get("uri").and_then(|v| v.as_str()).unwrap_or(""),
                    "image": pick_image(images),
                    "count": count,
                }));
            }
        }
        if let Some(n) = page.get("next").and_then(|v| v.as_str()) {
            next_path = n
                .strip_prefix("https://api.spotify.com/v1")
                .map(str::to_string);
        }
    }

    println!("{}", serde_json::to_string(&res).unwrap());
    Ok(())
}

fn cmd_tracks(args: &[String]) -> Result<(), SpotifyErr> {
    let pid = args
        .first()
        .ok_or_else(|| SpotifyErr::Fatal(USAGE.into()))?;
    let (context, items) = if pid == "liked" {
        let data = api("/me/tracks?limit=50")?;
        let arr = data
            .get("items")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        ("spotify:collection:tracks".to_string(), arr)
    } else {
        let context = format!("spotify:playlist:{pid}");
        match api(&format!("/playlists/{pid}/items?limit=100")) {
            Ok(data) => {
                let arr = data
                    .get("items")
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                (context, arr)
            }
            Err(SpotifyErr::HttpStatus(403, _)) => {
                println!(
                    "{}",
                    serde_json::json!({ "context": context, "tracks": [], "restricted": true })
                );
                return Ok(());
            }
            Err(e) => return Err(e),
        }
    };

    let mut tracks = Vec::new();
    for item in items {
        let t = item
            .get("item")
            .filter(|v| !v.is_null())
            .or_else(|| item.get("track").filter(|v| !v.is_null()));
        if let Some(track) = t
            && track.is_object()
            && track
                .get("uri")
                .and_then(|v| v.as_str())
                .is_some_and(|s| !s.is_empty())
            && track.get("type").and_then(|v| v.as_str()).unwrap_or("track") == "track"
        {
            tracks.push(track_obj(track));
        }
    }

    println!(
        "{}",
        serde_json::json!({ "context": context, "tracks": tracks })
    );
    Ok(())
}

fn cmd_recent() -> Result<(), SpotifyErr> {
    let data = api("/me/player/recently-played?limit=30")?;
    let items = data
        .get("items")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let mut seen = HashSet::new();
    let mut res = Vec::new();
    for item in items {
        if let Some(t) = item.get("track")
            && let Some(uri) = t.get("uri").and_then(|v| v.as_str())
            && !uri.is_empty()
            && seen.insert(uri.to_string())
        {
            res.push(track_obj(t));
        }
    }
    println!("{}", serde_json::to_string(&res).unwrap());
    Ok(())
}

fn cmd_search(args: &[String]) -> Result<(), SpotifyErr> {
    let q = args.join(" ").trim().to_string();
    if q.is_empty() {
        println!(
            "{}",
            serde_json::json!({ "tracks": [], "artists": [], "albums": [], "playlists": [] })
        );
        return Ok(());
    }

    let qs = form_encode(&[("q", &q), ("type", "track,artist,album,playlist"), ("limit", "8")]);
    let r = api(&format!("/search?{qs}"))?;

    let items_of = |key: &str| -> Vec<serde_json::Value> {
        r.get(key)
            .and_then(|v| v.get("items"))
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter(|x| !x.is_null()).cloned().collect())
            .unwrap_or_default()
    };

    let tracks: Vec<TrackObj> = items_of("tracks").iter().map(track_obj).collect();
    let artists: Vec<serde_json::Value> = items_of("artists")
        .into_iter()
        .take(4)
        .map(|a| {
            let imgs = a
                .get("images")
                .and_then(|v| v.as_array())
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            serde_json::json!({
                "name": a.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                "uri": a.get("uri").and_then(|v| v.as_str()).unwrap_or(""),
                "image": pick_image(imgs),
                "kind": "artist",
            })
        })
        .collect();
    let albums: Vec<serde_json::Value> = items_of("albums")
        .into_iter()
        .take(4)
        .map(|a| {
            let imgs = a
                .get("images")
                .and_then(|v| v.as_array())
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let artist = a
                .get("artists")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.get("name").and_then(|v| v.as_str()))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_default();
            serde_json::json!({
                "name": a.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                "uri": a.get("uri").and_then(|v| v.as_str()).unwrap_or(""),
                "image": pick_image(imgs),
                "kind": "album",
                "artist": artist,
            })
        })
        .collect();
    let playlists: Vec<serde_json::Value> = items_of("playlists")
        .into_iter()
        .take(4)
        .map(|p| {
            let imgs = p
                .get("images")
                .and_then(|v| v.as_array())
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let owner = p
                .get("owner")
                .and_then(|o| o.get("display_name"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            serde_json::json!({
                "name": p.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                "uri": p.get("uri").and_then(|v| v.as_str()).unwrap_or(""),
                "image": pick_image(imgs),
                "kind": "playlist",
                "artist": owner,
            })
        })
        .collect();

    println!(
        "{}",
        serde_json::json!({
            "tracks": tracks,
            "artists": artists,
            "albums": albums,
            "playlists": playlists,
        })
    );
    Ok(())
}

fn self_test() -> Result<(), String> {
    if base64url_encode(b"foobar") != "Zm9vYmFy" {
        return Err("base64url mismatch".into());
    }
    if pkce_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        != "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    {
        return Err("pkce_challenge RFC 7636 vector mismatch".into());
    }
    let imgs = vec![
        serde_json::json!({ "url": "https://img/300", "width": 300 }),
        serde_json::json!({ "url": "https://img/64", "width": 64 }),
        serde_json::json!({ "url": "https://img/32", "width": 32 }),
    ];
    if pick_image(&imgs) != "https://img/64" {
        return Err("pick_image mismatch".into());
    }
    println!("{}", serde_json::json!({ "selfTest": "ok" }));
    Ok(())
}

/// Entry point used by both the standalone binary and multicall `caelestia-helper`.
pub fn run(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        if let Err(err) = self_test() {
            eprintln!("self-test failed: {err}");
            return 1;
        }
        return 0;
    }

    let Some(cmd) = args.first().map(String::as_str) else {
        eprint!("{USAGE}");
        return 1;
    };

    let res = match cmd {
        "login" => cmd_login(),
        "logout" => cmd_logout(),
        "status" => cmd_status(),
        "playlists" => cmd_playlists(),
        "tracks" => cmd_tracks(&args[1..]),
        "recent" => cmd_recent(),
        "search" => cmd_search(&args[1..]),
        _ => {
            eprint!("{USAGE}");
            return 1;
        }
    };

    if let Err(err) = res {
        eprintln!("{}", err.message());
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pkce_and_base64url_match_rfc7636() {
        assert_eq!(base64url_encode(b""), "");
        assert_eq!(base64url_encode(b"f"), "Zg");
        assert_eq!(base64url_encode(b"fo"), "Zm8");
        assert_eq!(base64url_encode(b"foo"), "Zm9v");
        assert_eq!(
            pkce_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        );
    }

    #[test]
    fn image_selection_and_track_mapping() {
        let small_only = vec![serde_json::json!({ "url": "https://32", "width": 32 })];
        assert_eq!(pick_image(&small_only), "https://32");

        let multi = vec![
            serde_json::json!({ "url": "https://640", "width": 640 }),
            serde_json::json!({ "url": "https://64", "width": 64 }),
            serde_json::json!({ "url": "https://32", "width": 32 }),
        ];
        assert_eq!(pick_image(&multi), "https://64");

        let t = serde_json::json!({
            "name": "Track",
            "uri": "spotify:track:123",
            "duration_ms": 180000,
            "artists": [{ "name": "A" }, { "name": "B" }],
            "album": { "images": multi }
        });
        assert_eq!(
            track_obj(&t),
            TrackObj {
                name: "Track".into(),
                uri: "spotify:track:123".into(),
                artist: "A, B".into(),
                image: "https://64".into(),
                ms: 180_000,
            }
        );
    }

    #[test]
    fn self_test_ok() {
        assert!(self_test().is_ok());
    }
}
