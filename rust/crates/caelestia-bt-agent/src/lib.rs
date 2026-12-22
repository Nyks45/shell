//! Caelestia Bluetooth pairing agent (`org.bluez.Agent1`).
//!
//! Runs in the user session alongside Quickshell. Registers an `Agent1` object
//! on the system bus with `KeyboardDisplay` capability whenever `bluetoothd` is
//! present, and exchanges single-line JSON messages over stdin/stdout with
//! Quickshell so pairing prompts render natively in Caelestia's UI.

use std::collections::HashMap;
use std::io::Write;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::{mpsc, oneshot};
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Value};

const AGENT_PATH: &str = "/org/caelestia/BluetoothAgent";
const CAPABILITY: &str = "KeyboardDisplay";

const AGENT_METHODS: [&str; 9] = [
    "AuthorizeService",
    "Cancel",
    "DisplayPasskey",
    "DisplayPinCode",
    "Release",
    "RequestAuthorization",
    "RequestConfirmation",
    "RequestPasskey",
    "RequestPinCode",
];

const UUID_NAMES: [(&str, &str); 12] = [
    ("1105", "File Transfer (OBEX)"),
    ("1108", "Headset"),
    ("110a", "Audio Source"),
    ("110b", "Audio Output"),
    ("110c", "Media Remote Control"),
    ("110d", "Advanced Audio"),
    ("110e", "Media Control"),
    ("1115", "Network Access (PAN)"),
    ("1116", "Network Sharing (NAP)"),
    ("111e", "Handsfree Calling"),
    ("1124", "Input Device (HID)"),
    ("1812", "Bluetooth Low Energy Input"),
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RequestKind {
    Confirm,
    Pin,
    Passkey,
    Authorize,
    AuthorizeService,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ReplyValue {
    Unit,
    Pin(String),
    Passkey(u32),
}

#[derive(Debug, zbus::DBusError)]
#[zbus(prefix = "org.bluez.Error")]
enum BluezError {
    #[zbus(error)]
    ZBus(zbus::Error),
    Rejected(String),
    Canceled(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct DeviceInfo {
    name: String,
    address: String,
    icon: String,
    trusted: bool,
}

impl DeviceInfo {
    fn fallback(path: &str) -> Self {
        let fallback_name = path.rsplit('/').next().unwrap_or("").to_string();
        Self {
            name: fallback_name,
            address: String::new(),
            icon: String::new(),
            trusted: false,
        }
    }
}

#[derive(Debug, Deserialize)]
struct IncomingReply {
    id: Option<u64>,
    #[serde(default)]
    ok: bool,
    value: Option<serde_json::Value>,
    reason: Option<String>,
}

#[derive(Debug, Serialize)]
struct SelfTestOutput<'a> {
    #[serde(rename = "selfTest")]
    self_test: &'a str,
    methods: Vec<&'a str>,
    #[serde(rename = "passkeySample")]
    passkey_sample: String,
}

#[derive(Clone)]
struct EventSink {
    tx: mpsc::UnboundedSender<String>,
}

impl EventSink {
    fn new() -> (Self, mpsc::UnboundedReceiver<String>) {
        let (tx, rx) = mpsc::unbounded_channel();
        (Self { tx }, rx)
    }

    fn emit(&self, payload: &serde_json::Value) {
        if let Ok(line) = serde_json::to_string(payload) {
            let _ = self.tx.send(line);
        }
    }
}

struct PendingRequest {
    id: u64,
    kind: RequestKind,
    responder: oneshot::Sender<Result<ReplyValue, BluezError>>,
}

#[derive(Default)]
struct AgentState {
    next_id: u64,
    pending: Option<PendingRequest>,
}

impl AgentState {
    fn clear_pending(&mut self, reason: &str) -> Option<u64> {
        let req = self.pending.take()?;
        let _ = req
            .responder
            .send(Err(BluezError::Canceled(reason.to_string())));
        Some(req.id)
    }

    fn start_request(
        &mut self,
        kind: RequestKind,
    ) -> (
        u64,
        Option<u64>,
        oneshot::Receiver<Result<ReplyValue, BluezError>>,
    ) {
        let cancelled = self.clear_pending("Superseded");
        self.next_id += 1;
        let req_id = self.next_id;
        let (tx, rx) = oneshot::channel();
        self.pending = Some(PendingRequest {
            id: req_id,
            kind,
            responder: tx,
        });
        (req_id, cancelled, rx)
    }

    fn resolve_reply(&mut self, msg: IncomingReply) {
        let Some(req_id) = msg.id else {
            return;
        };
        let Some(current_id) = self.pending.as_ref().map(|p| p.id) else {
            return;
        };
        if req_id != current_id {
            return;
        }

        let req = self.pending.take().expect("pending checked above");
        if !msg.ok {
            let reason = msg
                .reason
                .filter(|r| !r.is_empty())
                .unwrap_or_else(|| "User rejected".to_string());
            let _ = req.responder.send(Err(BluezError::Rejected(reason)));
            return;
        }

        match validate_reply(req.kind, msg.value.as_ref()) {
            Ok(val) => {
                let _ = req.responder.send(Ok(val));
            }
            Err(()) => {
                let _ = req
                    .responder
                    .send(Err(BluezError::Rejected("Invalid input".to_string())));
            }
        }
    }
}

#[derive(Clone)]
struct SharedAgent {
    state: Arc<Mutex<AgentState>>,
    sink: EventSink,
    connection: Option<zbus::Connection>,
}

impl SharedAgent {
    fn new(sink: EventSink, connection: Option<zbus::Connection>) -> Self {
        Self {
            state: Arc::new(Mutex::new(AgentState::default())),
            sink,
            connection,
        }
    }

    fn clear_pending(&self, reason: &str) {
        let cancelled_id = {
            let mut guard = self.state.lock().expect("agent state mutex poisoned");
            guard.clear_pending(reason)
        };
        if let Some(id) = cancelled_id {
            self.sink
                .emit(&serde_json::json!({ "kind": "cancel", "id": id }));
        }
    }

    fn handle_reply_line(&self, line: &str) {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return;
        }
        let Ok(msg) = serde_json::from_str::<IncomingReply>(trimmed) else {
            return;
        };
        let mut guard = self.state.lock().expect("agent state mutex poisoned");
        guard.resolve_reply(msg);
    }

    async fn fetch_device_info(&self, device_path: &str) -> DeviceInfo {
        let mut info = DeviceInfo::fallback(device_path);
        if device_path.is_empty() {
            return info;
        }
        let Some(conn) = &self.connection else {
            return info;
        };

        let call = tokio::time::timeout(
            Duration::from_millis(1500),
            conn.call_method(
                Some("org.bluez"),
                device_path,
                Some("org.freedesktop.DBus.Properties"),
                "GetAll",
                &("org.bluez.Device1",),
            ),
        )
        .await;

        let Ok(Ok(reply)) = call else {
            return info;
        };

        let Ok(props) = reply.body().deserialize::<HashMap<String, OwnedValue>>() else {
            return info;
        };

        let get_str = |key: &str| -> Option<String> {
            props.get(key).and_then(|v| match v.downcast_ref::<&str>() {
                Ok(s) if !s.is_empty() => Some(s.to_string()),
                _ => None,
            })
        };

        let alias = get_str("Alias");
        let name = get_str("Name");
        let address = get_str("Address");
        let icon = get_str("Icon");

        if let Some(best) = alias.or(name).or_else(|| address.clone()) {
            info.name = best;
        }
        if let Some(addr) = address {
            info.address = addr;
        }
        if let Some(ic) = icon {
            info.icon = ic;
        }
        if let Some(trusted_val) = props.get("Trusted")
            && let Ok(trusted) = <&Value<'_>>::from(trusted_val).downcast_ref::<bool>()
        {
            info.trusted = trusted;
        }

        info
    }

    async fn begin_and_await(
        &self,
        kind: RequestKind,
        kind_str: &str,
        dev: &DeviceInfo,
        extra: serde_json::Map<String, serde_json::Value>,
    ) -> Result<ReplyValue, BluezError> {
        let (req_id, cancelled, rx) = {
            let mut guard = self.state.lock().expect("agent state mutex poisoned");
            guard.start_request(kind)
        };

        if let Some(old_id) = cancelled {
            self.sink
                .emit(&serde_json::json!({ "kind": "cancel", "id": old_id }));
        }

        let mut payload = serde_json::Map::new();
        payload.insert("id".to_string(), serde_json::json!(req_id));
        payload.insert("kind".to_string(), serde_json::json!(kind_str));
        payload.insert("device".to_string(), serde_json::json!(dev.name));
        payload.insert("address".to_string(), serde_json::json!(dev.address));
        payload.insert("icon".to_string(), serde_json::json!(dev.icon));
        for (k, v) in extra {
            payload.insert(k, v);
        }
        self.sink.emit(&serde_json::Value::Object(payload));

        match rx.await {
            Ok(res) => res,
            Err(_) => Err(BluezError::Canceled("Cancelled".to_string())),
        }
    }
}

struct BluezAgentInterface {
    agent: SharedAgent,
}

#[zbus::interface(name = "org.bluez.Agent1")]
impl BluezAgentInterface {
    #[zbus(name = "Release")]
    async fn release(&self) -> Result<(), BluezError> {
        self.agent.clear_pending("Agent released");
        Ok(())
    }

    #[zbus(name = "Cancel")]
    async fn cancel(&self) -> Result<(), BluezError> {
        self.agent.clear_pending("Pairing cancelled");
        // A code that is only shown (id 0) has nothing pending: take it off the screen too
        self.agent
            .sink
            .emit(&serde_json::json!({ "kind": "cancel", "id": 0 }));
        Ok(())
    }

    #[zbus(name = "DisplayPinCode")]
    async fn display_pin_code(
        &self,
        device: OwnedObjectPath,
        pincode: String,
    ) -> Result<(), BluezError> {
        let dev = self.agent.fetch_device_info(device.as_str()).await;
        self.agent.sink.emit(&serde_json::json!({
            "id": 0,
            "kind": "displayPin",
            "device": dev.name,
            "address": dev.address,
            "icon": dev.icon,
            "pin": pincode,
        }));
        Ok(())
    }

    #[zbus(name = "DisplayPasskey")]
    async fn display_passkey(
        &self,
        device: OwnedObjectPath,
        passkey: u32,
        entered: u16,
    ) -> Result<(), BluezError> {
        let dev = self.agent.fetch_device_info(device.as_str()).await;
        self.agent.sink.emit(&serde_json::json!({
            "id": 0,
            "kind": "displayPasskey",
            "device": dev.name,
            "address": dev.address,
            "icon": dev.icon,
            "passkey": format_passkey(passkey),
            "entered": entered,
        }));
        Ok(())
    }

    #[zbus(name = "RequestConfirmation")]
    async fn request_confirmation(
        &self,
        device: OwnedObjectPath,
        passkey: u32,
    ) -> Result<(), BluezError> {
        let dev = self.agent.fetch_device_info(device.as_str()).await;
        let mut extra = serde_json::Map::new();
        extra.insert(
            "passkey".to_string(),
            serde_json::json!(format_passkey(passkey)),
        );
        self.agent
            .begin_and_await(RequestKind::Confirm, "confirm", &dev, extra)
            .await?;
        Ok(())
    }

    #[zbus(name = "RequestPinCode")]
    async fn request_pin_code(&self, device: OwnedObjectPath) -> Result<String, BluezError> {
        let dev = self.agent.fetch_device_info(device.as_str()).await;
        match self
            .agent
            .begin_and_await(RequestKind::Pin, "pin", &dev, serde_json::Map::new())
            .await?
        {
            ReplyValue::Pin(pin) => Ok(pin),
            _ => Err(BluezError::Rejected("Invalid input".to_string())),
        }
    }

    #[zbus(name = "RequestPasskey")]
    async fn request_passkey(&self, device: OwnedObjectPath) -> Result<u32, BluezError> {
        let dev = self.agent.fetch_device_info(device.as_str()).await;
        match self
            .agent
            .begin_and_await(
                RequestKind::Passkey,
                "passkey",
                &dev,
                serde_json::Map::new(),
            )
            .await?
        {
            ReplyValue::Passkey(num) => Ok(num),
            _ => Err(BluezError::Rejected("Invalid input".to_string())),
        }
    }

    #[zbus(name = "RequestAuthorization")]
    async fn request_authorization(&self, device: OwnedObjectPath) -> Result<(), BluezError> {
        let dev = self.agent.fetch_device_info(device.as_str()).await;
        self.agent
            .begin_and_await(
                RequestKind::Authorize,
                "authorize",
                &dev,
                serde_json::Map::new(),
            )
            .await?;
        Ok(())
    }

    #[zbus(name = "AuthorizeService")]
    async fn authorize_service(
        &self,
        device: OwnedObjectPath,
        uuid: String,
    ) -> Result<(), BluezError> {
        let dev = self.agent.fetch_device_info(device.as_str()).await;
        if dev.trusted {
            return Ok(());
        }
        let mut extra = serde_json::Map::new();
        extra.insert("uuid".to_string(), serde_json::json!(uuid));
        extra.insert("service".to_string(), serde_json::json!(uuid_label(&uuid)));
        self.agent
            .begin_and_await(RequestKind::AuthorizeService, "authorizeService", &dev, extra)
            .await?;
        Ok(())
    }
}

fn format_passkey(passkey: u32) -> String {
    format!("{passkey:06}")
}

fn uuid_label(uuid: &str) -> String {
    let lower = uuid.trim().to_ascii_lowercase();
    if lower.len() >= 8
        && lower.starts_with("0000")
        && lower.contains("-0000-1000-8000-")
        && let Some((_, label)) = UUID_NAMES.iter().find(|(short, _)| *short == &lower[4..8])
    {
        return (*label).to_string();
    }
    uuid.to_string()
}

fn validate_reply(
    kind: RequestKind,
    raw_val: Option<&serde_json::Value>,
) -> Result<ReplyValue, ()> {
    match kind {
        RequestKind::Pin => {
            let s = match raw_val {
                Some(serde_json::Value::String(s)) => s.trim(),
                _ => return Err(()),
            };
            if s.is_empty() || s.len() > 16 {
                return Err(());
            }
            Ok(ReplyValue::Pin(s.to_string()))
        }
        RequestKind::Passkey => {
            let num = match raw_val {
                Some(serde_json::Value::String(s)) => {
                    let t = s.trim();
                    if t.is_empty() || !t.bytes().all(|b| b.is_ascii_digit()) {
                        return Err(());
                    }
                    t.parse::<u32>().map_err(|_| ())?
                }
                Some(serde_json::Value::Number(n)) => {
                    let v = n.as_u64().ok_or(())?;
                    u32::try_from(v).map_err(|_| ())?
                }
                _ => return Err(()),
            };
            if num > 999_999 {
                return Err(());
            }
            Ok(ReplyValue::Passkey(num))
        }
        RequestKind::Confirm | RequestKind::Authorize | RequestKind::AuthorizeService => {
            Ok(ReplyValue::Unit)
        }
    }
}

async fn register_with_bluez(conn: &zbus::Connection, sink: &EventSink) {
    let agent_path = zbus::zvariant::ObjectPath::try_from(AGENT_PATH)
        .expect("static AGENT_PATH must be a valid D-Bus object path");

    let reg_res = tokio::time::timeout(
        Duration::from_millis(3000),
        conn.call_method(
            Some("org.bluez"),
            "/org/bluez",
            Some("org.bluez.AgentManager1"),
            "RegisterAgent",
            &(&agent_path, CAPABILITY),
        ),
    )
    .await;

    match reg_res {
        Ok(Ok(_)) => {}
        Ok(Err(err)) => {
            sink.emit(&serde_json::json!({ "kind": "status", "error": err.to_string() }));
            return;
        }
        Err(_) => {
            sink.emit(&serde_json::json!({ "kind": "status", "error": "RegisterAgent timed out" }));
            return;
        }
    }

    let def_res = tokio::time::timeout(
        Duration::from_millis(3000),
        conn.call_method(
            Some("org.bluez"),
            "/org/bluez",
            Some("org.bluez.AgentManager1"),
            "RequestDefaultAgent",
            &(&agent_path,),
        ),
    )
    .await;

    match def_res {
        Ok(Ok(_)) => {
            sink.emit(&serde_json::json!({ "kind": "ready" }));
        }
        Ok(Err(err)) => {
            sink.emit(&serde_json::json!({ "kind": "status", "error": err.to_string() }));
        }
        Err(_) => {
            sink.emit(
                &serde_json::json!({ "kind": "status", "error": "RequestDefaultAgent timed out" }),
            );
        }
    }
}

async fn unregister_from_bluez(conn: &zbus::Connection) {
    let Ok(agent_path) = zbus::zvariant::ObjectPath::try_from(AGENT_PATH) else {
        return;
    };
    let _ = tokio::time::timeout(
        Duration::from_millis(1000),
        conn.call_method(
            Some("org.bluez"),
            "/org/bluez",
            Some("org.bluez.AgentManager1"),
            "UnregisterAgent",
            &(&agent_path,),
        ),
    )
    .await;
}

fn self_test() -> Result<(), String> {
    if format_passkey(42) != "000042" {
        return Err("format_passkey(42) mismatch".to_string());
    }
    if format_passkey(0) != "000000" {
        return Err("format_passkey(0) mismatch".to_string());
    }
    if uuid_label("0000110b-0000-1000-8000-00805f9b34fb") != "Audio Output" {
        return Err("uuid_label mismatch".to_string());
    }
    if validate_reply(RequestKind::Passkey, Some(&serde_json::json!("007123")))
        != Ok(ReplyValue::Passkey(7123))
    {
        return Err("validate_reply passkey valid mismatch".to_string());
    }
    if validate_reply(RequestKind::Passkey, Some(&serde_json::json!("1000000"))).is_ok() {
        return Err("validate_reply passkey overflow mismatch".to_string());
    }
    if validate_reply(RequestKind::Pin, Some(&serde_json::json!("0000")))
        != Ok(ReplyValue::Pin("0000".to_string()))
    {
        return Err("validate_reply pin valid mismatch".to_string());
    }
    if validate_reply(RequestKind::Pin, Some(&serde_json::json!(""))).is_ok() {
        return Err("validate_reply pin empty mismatch".to_string());
    }

    let mut methods = AGENT_METHODS.to_vec();
    methods.sort_unstable();
    let out = SelfTestOutput {
        self_test: "ok",
        methods,
        passkey_sample: format_passkey(42),
    };
    let json = serde_json::to_string(&out).map_err(|e| e.to_string())?;
    println!("{json}");
    Ok(())
}

async fn run_daemon() -> Result<(), Box<dyn std::error::Error>> {
    let (sink, mut out_rx) = EventSink::new();
    let (stop_tx, mut stop_rx) = oneshot::channel::<()>();
    let writer_handle = tokio::spawn(async move {
        loop {
            tokio::select! {
                biased;
                maybe_line = out_rx.recv() => {
                    let Some(line) = maybe_line else {
                        break;
                    };
                    let stdout = std::io::stdout();
                    let mut handle = stdout.lock();
                    if writeln!(handle, "{line}").is_err() || handle.flush().is_err() {
                        break;
                    }
                }
                _ = &mut stop_rx => {
                    let stdout = std::io::stdout();
                    let mut handle = stdout.lock();
                    while let Ok(line) = out_rx.try_recv() {
                        if writeln!(handle, "{line}").is_err() {
                            break;
                        }
                    }
                    let _ = handle.flush();
                    break;
                }
            }
        }
    });

    let connection = zbus::Connection::system().await?;
    let agent = SharedAgent::new(sink.clone(), Some(connection.clone()));

    connection
        .object_server()
        .at(
            AGENT_PATH,
            BluezAgentInterface {
                agent: agent.clone(),
            },
        )
        .await?;

    let dbus_proxy = zbus::fdo::DBusProxy::new(&connection).await?;
    let mut name_changes = dbus_proxy.receive_name_owner_changed().await?;

    let bluez_name: zbus::names::BusName<'_> = "org.bluez".try_into()?;
    if dbus_proxy.name_has_owner(bluez_name).await.unwrap_or(false) {
        register_with_bluez(&connection, &sink).await;
    }

    let mut stdin_lines = BufReader::new(tokio::io::stdin()).lines();
    let mut sigterm = signal(SignalKind::terminate())?;
    let mut sigint = signal(SignalKind::interrupt())?;

    loop {
        tokio::select! {
            changed = name_changes.next() => {
                let Some(signal) = changed else {
                    break;
                };
                if let Ok(args) = signal.args()
                    && args.name().as_str() == "org.bluez"
                {
                    if args.new_owner().is_some() {
                        register_with_bluez(&connection, &sink).await;
                    } else {
                        agent.clear_pending("Bluetooth service stopped");
                    }
                }
            }
            line_res = stdin_lines.next_line() => {
                match line_res {
                    Ok(Some(line)) => agent.handle_reply_line(&line),
                    Ok(None) | Err(_) => break,
                }
            }
            _ = sigterm.recv() => break,
            _ = sigint.recv() => break,
        }
    }

    agent.clear_pending("Agent shutting down");
    unregister_from_bluez(&connection).await;
    let _ = connection
        .object_server()
        .remove::<BluezAgentInterface, _>(AGENT_PATH)
        .await;
    drop(name_changes);
    drop(dbus_proxy);
    drop(agent);
    drop(sink);
    drop(connection);
    let _ = stop_tx.send(());
    let _ = writer_handle.await;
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

    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        eprintln!("caelestia-bt-agent error: failed to start async runtime");
        return 1;
    };

    if let Err(err) = rt.block_on(run_daemon()) {
        eprintln!("caelestia-bt-agent error: {err}");
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_device() -> DeviceInfo {
        DeviceInfo {
            name: "Pixel 9 Pro".to_string(),
            address: "9C:76:0E:AA:BB:CC".to_string(),
            icon: "phone".to_string(),
            trusted: false,
        }
    }

    #[test]
    fn format_passkey_pads_with_zeros() {
        assert_eq!(format_passkey(0), "000000");
        assert_eq!(format_passkey(42), "000042");
        assert_eq!(format_passkey(999_999), "999999");
    }

    #[test]
    fn uuid_label_maps_known_and_preserves_unknown() {
        assert_eq!(
            uuid_label("0000110b-0000-1000-8000-00805f9b34fb"),
            "Audio Output"
        );
        assert_eq!(
            uuid_label(" 0000110D-0000-1000-8000-00805F9B34FB "),
            "Advanced Audio"
        );
        assert_eq!(
            uuid_label("12345678-0000-1000-8000-00805f9b34fb"),
            "12345678-0000-1000-8000-00805f9b34fb"
        );
    }

    #[test]
    fn validate_reply_checks_pin_and_passkey_bounds() {
        assert_eq!(
            validate_reply(RequestKind::Pin, Some(&serde_json::json!(" 0000 "))),
            Ok(ReplyValue::Pin("0000".to_string()))
        );
        assert_eq!(
            validate_reply(
                RequestKind::Pin,
                Some(&serde_json::json!("1234567890123456"))
            ),
            Ok(ReplyValue::Pin("1234567890123456".to_string()))
        );
        assert!(validate_reply(RequestKind::Pin, Some(&serde_json::json!(""))).is_err());
        assert!(validate_reply(RequestKind::Pin, Some(&serde_json::json!("   "))).is_err());
        assert!(
            validate_reply(
                RequestKind::Pin,
                Some(&serde_json::json!("12345678901234567"))
            )
            .is_err()
        );
        assert!(validate_reply(RequestKind::Pin, None).is_err());

        assert_eq!(
            validate_reply(RequestKind::Passkey, Some(&serde_json::json!("007123"))),
            Ok(ReplyValue::Passkey(7123))
        );
        assert_eq!(
            validate_reply(RequestKind::Passkey, Some(&serde_json::json!(0))),
            Ok(ReplyValue::Passkey(0))
        );
        assert_eq!(
            validate_reply(RequestKind::Passkey, Some(&serde_json::json!(999_999))),
            Ok(ReplyValue::Passkey(999_999))
        );
        assert!(validate_reply(RequestKind::Passkey, Some(&serde_json::json!("1000000"))).is_err());
        assert!(validate_reply(RequestKind::Passkey, Some(&serde_json::json!(-1))).is_err());
        assert!(validate_reply(RequestKind::Passkey, Some(&serde_json::json!("12ab"))).is_err());
        assert!(validate_reply(RequestKind::Passkey, Some(&serde_json::json!(""))).is_err());
    }

    #[tokio::test]
    async fn confirm_and_reject_flow() {
        let (sink, mut rx) = EventSink::new();
        let agent = SharedAgent::new(sink, None);
        let dev = test_device();

        let agent_clone = agent.clone();
        let dev_clone = dev.clone();
        let handle = tokio::spawn(async move {
            agent_clone
                .begin_and_await(
                    RequestKind::Confirm,
                    "confirm",
                    &dev_clone,
                    serde_json::Map::new(),
                )
                .await
        });

        let line = rx.recv().await.expect("should emit request");
        let parsed: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(parsed["id"], 1);
        assert_eq!(parsed["kind"], "confirm");
        assert_eq!(parsed["device"], "Pixel 9 Pro");

        agent.handle_reply_line(r#"{"id":1,"ok":true}"#);
        let res = handle.await.unwrap();
        assert_eq!(res.unwrap(), ReplyValue::Unit);

        let agent_clone = agent.clone();
        let handle2 = tokio::spawn(async move {
            agent_clone
                .begin_and_await(RequestKind::Pin, "pin", &dev, serde_json::Map::new())
                .await
        });
        let line2 = rx.recv().await.expect("should emit second request");
        let parsed2: serde_json::Value = serde_json::from_str(&line2).unwrap();
        assert_eq!(parsed2["id"], 2);

        agent.handle_reply_line(r#"{"id":2,"ok":false,"reason":"Denied"}"#);
        let err = handle2.await.unwrap().unwrap_err();
        assert!(matches!(err, BluezError::Rejected(ref r) if r == "Denied"));
    }

    #[tokio::test]
    async fn invalid_input_rejects_and_cancel_interrupts_and_supersede_cancels_old() {
        let (sink, mut rx) = EventSink::new();
        let agent = SharedAgent::new(sink, None);
        let dev = test_device();

        // Invalid input test
        let a1 = agent.clone();
        let d1 = dev.clone();
        let h1 = tokio::spawn(async move {
            a1.begin_and_await(RequestKind::Passkey, "passkey", &d1, serde_json::Map::new())
                .await
        });
        let _ = rx.recv().await.unwrap();
        agent.handle_reply_line(r#"{"id":1,"ok":true,"value":"not-digits"}"#);
        assert!(matches!(h1.await.unwrap(), Err(BluezError::Rejected(_))));

        // Concurrent cancel test
        let a2 = agent.clone();
        let d2 = dev.clone();
        let h2 = tokio::spawn(async move {
            a2.begin_and_await(RequestKind::Confirm, "confirm", &d2, serde_json::Map::new())
                .await
        });
        let _ = rx.recv().await.unwrap();
        agent.clear_pending("Pairing cancelled");
        let cancel_line = rx.recv().await.unwrap();
        let cancel_json: serde_json::Value = serde_json::from_str(&cancel_line).unwrap();
        assert_eq!(cancel_json["kind"], "cancel");
        assert_eq!(cancel_json["id"], 2);
        assert!(matches!(h2.await.unwrap(), Err(BluezError::Canceled(_))));

        // Supersede test
        let a3 = agent.clone();
        let d3 = dev.clone();
        let h3 = tokio::spawn(async move {
            a3.begin_and_await(RequestKind::Confirm, "confirm", &d3, serde_json::Map::new())
                .await
        });
        let _ = rx.recv().await.unwrap();

        let a4 = agent.clone();
        let h4 = tokio::spawn(async move {
            a4.begin_and_await(RequestKind::Pin, "pin", &dev, serde_json::Map::new())
                .await
        });
        let sup_line = rx.recv().await.unwrap();
        let sup_json: serde_json::Value = serde_json::from_str(&sup_line).unwrap();
        assert_eq!(sup_json["kind"], "cancel");
        assert_eq!(sup_json["id"], 3);
        let new_line = rx.recv().await.unwrap();
        let new_json: serde_json::Value = serde_json::from_str(&new_line).unwrap();
        assert_eq!(new_json["id"], 4);

        assert!(matches!(h3.await.unwrap(), Err(BluezError::Canceled(_))));
        agent.handle_reply_line(r#"{"id":4,"ok":true,"value":"1234"}"#);
        assert_eq!(
            h4.await.unwrap().unwrap(),
            ReplyValue::Pin("1234".to_string())
        );
    }

    #[test]
    fn self_test_succeeds() {
        assert!(self_test().is_ok());
    }
}
