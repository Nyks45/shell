//! Caelestia NetworkManager D-Bus daemon (`caelestia-netd`).
//!
//! Replaces `nmcli monitor` and repeated `nmcli`/sysfs polling subprocesses in
//! `services/Nmcli.qml` with a single-threaded async D-Bus monitor + command
//! handler speaking JSON lines over stdin/stdout.

use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::path::Path;
use std::time::Duration;

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::{mpsc, oneshot};
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Value};

const NM_SERVICE: &str = "org.freedesktop.NetworkManager";
const NM_PATH: &str = "/org/freedesktop/NetworkManager";
const NM_SETTINGS_PATH: &str = "/org/freedesktop/NetworkManager/Settings";

const NM_DEVICE_TYPE_ETHERNET: u32 = 1;
const NM_DEVICE_TYPE_WIFI: u32 = 2;

const AP_FLAG_PRIVACY: u32 = 0x1;
const AP_SEC_KEY_MGMT_PSK: u32 = 0x0100;
const AP_SEC_KEY_MGMT_802_1X: u32 = 0x0200;
const AP_SEC_KEY_MGMT_SAE: u32 = 0x0400;
const AP_SEC_KEY_MGMT_OWE: u32 = 0x0800;
const AP_SEC_KEY_MGMT_OWE_TM: u32 = 0x1000;
const AP_SEC_KEY_MGMT_EAP_SUITE_B_192: u32 = 0x2000;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct InterfaceStatus {
    device: String,
    #[serde(rename = "type")]
    iface_type: String,
    state: String,
    connection: String,
}

#[derive(Debug, Clone, Default, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct DeviceDetails {
    ip_address: String,
    gateway: String,
    dns: Vec<String>,
    subnet: String,
    mac_address: String,
    speed: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct EthernetDeviceSnapshot {
    #[serde(rename = "interface")]
    iface: String,
    #[serde(rename = "type")]
    iface_type: String,
    state: String,
    connection: String,
    connected: bool,
    ip_address: String,
    gateway: String,
    dns: Vec<String>,
    subnet: String,
    mac_address: String,
    speed: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct AccessPointSnapshot {
    active: bool,
    strength: u8,
    frequency: u32,
    ssid: String,
    bssid: String,
    security: String,
}

/// A saved Wi-Fi profile: its name (id) may differ from the network's.
#[derive(Debug, Clone, Serialize)]
struct SavedProfile {
    ssid: String,
    uuid: String,
    id: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct NetworkSnapshot {
    wifi_enabled: bool,
    is_connected: bool,
    active_interface: String,
    active_connection: String,
    wireless_interfaces: Vec<InterfaceStatus>,
    ethernet_interfaces: Vec<InterfaceStatus>,
    ethernet_devices: Vec<EthernetDeviceSnapshot>,
    networks: Vec<AccessPointSnapshot>,
    saved_connections: Vec<String>,
    saved_connection_ssids: Vec<String>,
    saved_connection_security: HashMap<String, String>,
    saved_profiles: Vec<SavedProfile>,
    wireless_device_details: Option<DeviceDetails>,
    ethernet_device_details: Option<DeviceDetails>,
    ethernet_speed_mbps: Option<i64>,
    ethernet_bytes: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct IncomingCommand {
    id: Option<u64>,
    cmd: String,
    enabled: Option<bool>,
    iface: Option<String>,
}

fn device_state_name(state: u32) -> &'static str {
    match state {
        10 => "unmanaged",
        20 => "unavailable",
        30 => "disconnected",
        40 => "connecting (prepare)",
        50 => "connecting (configuring)",
        60 => "connecting (need-auth)",
        70 => "connecting (getting IP configuration)",
        80 => "connecting (checking IP connectivity)",
        90 => "connecting (starting secondary connections)",
        100 => "connected",
        110 => "deactivating",
        120 => "failed",
        _ => "unknown",
    }
}

fn cidr_to_subnet_mask(prefix: u32) -> String {
    if prefix > 32 {
        return String::new();
    }
    let mask: u32 = if prefix == 0 {
        0
    } else {
        !0u32 << (32 - prefix)
    };
    format!(
        "{}.{}.{}.{}",
        (mask >> 24) & 0xff,
        (mask >> 16) & 0xff,
        (mask >> 8) & 0xff,
        mask & 0xff
    )
}

fn ap_security_string(flags: u32, wpa_flags: u32, rsn_flags: u32) -> String {
    let mut parts: Vec<&'static str> = Vec::new();
    if (flags & AP_FLAG_PRIVACY) != 0 && wpa_flags == 0 && rsn_flags == 0 {
        parts.push("WEP");
    }
    if wpa_flags != 0 {
        parts.push("WPA1");
    }
    if rsn_flags != 0 {
        let has_psk = (rsn_flags & AP_SEC_KEY_MGMT_PSK) != 0;
        let has_sae = (rsn_flags & AP_SEC_KEY_MGMT_SAE) != 0;
        let has_eap = (rsn_flags & (AP_SEC_KEY_MGMT_802_1X | AP_SEC_KEY_MGMT_EAP_SUITE_B_192)) != 0;
        let has_owe = (rsn_flags & (AP_SEC_KEY_MGMT_OWE | AP_SEC_KEY_MGMT_OWE_TM)) != 0;

        if has_psk || has_eap {
            parts.push("WPA2");
        }
        if has_sae {
            parts.push("WPA3");
        }
        if has_owe && !has_psk && !has_sae && !has_eap {
            parts.push("OWE");
        }
        if !has_psk && !has_eap && !has_sae && !has_owe {
            parts.push("WPA2");
        }
    }
    if ((wpa_flags | rsn_flags) & AP_SEC_KEY_MGMT_802_1X) != 0 {
        parts.push("802.1X");
    }
    parts.join(" ")
}

fn deduplicate_networks(networks: Vec<AccessPointSnapshot>) -> Vec<AccessPointSnapshot> {
    let mut by_ssid: HashMap<String, AccessPointSnapshot> = HashMap::new();
    let mut order: Vec<String> = Vec::new();

    for net in networks {
        if net.ssid.is_empty() {
            continue;
        }
        match by_ssid.get_mut(&net.ssid) {
            None => {
                order.push(net.ssid.clone());
                by_ssid.insert(net.ssid.clone(), net);
            }
            Some(existing) => {
                if (net.active && !existing.active)
                    || (!net.active && !existing.active && net.strength > existing.strength)
                {
                    *existing = net;
                }
            }
        }
    }

    order
        .into_iter()
        .filter_map(|ssid| by_ssid.remove(&ssid))
        .collect()
}

fn is_physical_net_iface(iface: &str) -> bool {
    if iface.is_empty() {
        return false;
    }
    Path::new("/sys/class/net")
        .join(iface)
        .join("device")
        .exists()
}

fn read_ethernet_speed_mbps(iface: &str) -> Option<i64> {
    if iface.is_empty() {
        return None;
    }
    let path = Path::new("/sys/class/net").join(iface).join("speed");
    let raw = std::fs::read_to_string(path).ok()?;
    let mbit = raw.trim().parse::<i64>().ok()?;
    if mbit > 0 { Some(mbit) } else { None }
}

fn read_ethernet_bytes(iface: &str) -> Option<u64> {
    if iface.is_empty() {
        return None;
    }
    let base = Path::new("/sys/class/net").join(iface).join("statistics");
    let rx = std::fs::read_to_string(base.join("rx_bytes"))
        .ok()?
        .trim()
        .parse::<u64>()
        .ok()?;
    let tx = std::fs::read_to_string(base.join("tx_bytes"))
        .ok()?
        .trim()
        .parse::<u64>()
        .ok()?;
    Some(rx.saturating_add(tx))
}

async fn get_all_props(
    conn: &zbus::Connection,
    path: &str,
    iface: &str,
) -> Option<HashMap<String, OwnedValue>> {
    let call = tokio::time::timeout(
        Duration::from_millis(1500),
        conn.call_method(
            Some(NM_SERVICE),
            path,
            Some("org.freedesktop.DBus.Properties"),
            "GetAll",
            &(iface,),
        ),
    )
    .await;
    let Ok(Ok(reply)) = call else {
        return None;
    };
    reply.body().deserialize::<HashMap<String, OwnedValue>>().ok()
}

fn prop_str(props: &HashMap<String, OwnedValue>, key: &str) -> Option<String> {
    props
        .get(key)
        .and_then(|v| v.downcast_ref::<&str>().ok().map(|s| s.to_string()))
}

fn prop_u32(props: &HashMap<String, OwnedValue>, key: &str) -> Option<u32> {
    props
        .get(key)
        .and_then(|v| <&Value<'_>>::from(v).downcast_ref::<u32>().ok())
}

fn prop_u8(props: &HashMap<String, OwnedValue>, key: &str) -> Option<u8> {
    props
        .get(key)
        .and_then(|v| <&Value<'_>>::from(v).downcast_ref::<u8>().ok())
}

fn prop_bool(props: &HashMap<String, OwnedValue>, key: &str) -> Option<bool> {
    props
        .get(key)
        .and_then(|v| <&Value<'_>>::from(v).downcast_ref::<bool>().ok())
}

fn prop_obj_path(props: &HashMap<String, OwnedValue>, key: &str) -> Option<String> {
    props
        .get(key)
        .and_then(|v| v.downcast_ref::<zbus::zvariant::ObjectPath<'_>>().ok())
        .map(|p| p.as_str().to_string())
}

fn prop_bytes(props: &HashMap<String, OwnedValue>, key: &str) -> Option<Vec<u8>> {
    let v = props.get(key)?;
    let val = <&Value<'_>>::from(v);
    let arr = val.downcast_ref::<zbus::zvariant::Array<'_>>().ok()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr.iter() {
        if let Ok(b) = item.downcast_ref::<u8>() {
            out.push(b);
        }
    }
    Some(out)
}

fn prop_obj_paths(props: &HashMap<String, OwnedValue>, key: &str) -> Vec<String> {
    let Some(v) = props.get(key) else {
        return Vec::new();
    };
    let val = <&Value<'_>>::from(v);
    let Ok(arr) = val.downcast_ref::<zbus::zvariant::Array<'_>>() else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            item.downcast_ref::<zbus::zvariant::ObjectPath<'_>>()
                .ok()
                .map(|p| p.as_str().to_string())
        })
        .collect()
}

fn prop_dict_list(props: &HashMap<String, OwnedValue>, key: &str) -> Vec<HashMap<String, String>> {
    let Some(v) = props.get(key) else {
        return Vec::new();
    };
    let val = <&Value<'_>>::from(v);
    let Ok(arr) = val.downcast_ref::<zbus::zvariant::Array<'_>>() else {
        return Vec::new();
    };
    let mut result = Vec::new();
    for item in arr.iter() {
        let Ok(dict) = item.downcast_ref::<zbus::zvariant::Dict<'_, '_>>() else {
            continue;
        };
        let mut entry = HashMap::new();
        for (k, dv) in dict.iter() {
            let Ok(k_str) = k.downcast_ref::<&str>() else {
                continue;
            };
            if let Ok(s) = dv.downcast_ref::<&str>() {
                entry.insert(k_str.to_string(), s.to_string());
            } else if let Ok(n) = dv.downcast_ref::<u32>() {
                entry.insert(k_str.to_string(), n.to_string());
            }
        }
        result.push(entry);
    }
    result
}

async fn read_active_connection_id(conn: &zbus::Connection, path: &str) -> String {
    if path.is_empty() || path == "/" {
        return String::new();
    }
    let Some(props) = get_all_props(conn, path, "org.freedesktop.NetworkManager.Connection.Active").await else {
        return String::new();
    };
    prop_str(&props, "Id").unwrap_or_default()
}

async fn read_ip4_details(
    conn: &zbus::Connection,
    ip4_path: &str,
    mac_address: String,
) -> DeviceDetails {
    let mut details = DeviceDetails {
        mac_address,
        ..Default::default()
    };
    if ip4_path.is_empty() || ip4_path == "/" {
        return details;
    }
    let Some(props) = get_all_props(conn, ip4_path, "org.freedesktop.NetworkManager.IP4Config").await else {
        return details;
    };

    let addr_data = prop_dict_list(&props, "AddressData");
    if let Some(first) = addr_data.first() {
        if let Some(addr) = first.get("address") {
            details.ip_address = addr.clone();
        }
        if let Some(prefix_str) = first.get("prefix")
            && let Ok(prefix) = prefix_str.parse::<u32>()
        {
            details.subnet = cidr_to_subnet_mask(prefix);
        }
    }

    if let Some(gw) = prop_str(&props, "Gateway")
        && gw != "--"
    {
        details.gateway = gw;
    }

    for ns in prop_dict_list(&props, "NameserverData") {
        if let Some(addr) = ns.get("address")
            && !addr.is_empty()
        {
            details.dns.push(addr.clone());
        }
    }

    details
}

async fn collect_saved_connections(
    conn: &zbus::Connection,
) -> (
    Vec<String>,
    Vec<String>,
    HashMap<String, String>,
    Vec<SavedProfile>,
) {
    let mut saved_connections = Vec::new();
    let mut saved_ssids = Vec::new();
    let mut seen_ssids_lower: HashSet<String> = HashSet::new();
    let mut saved_security: HashMap<String, String> = HashMap::new();
    let mut profiles = Vec::new();

    let call = tokio::time::timeout(
        Duration::from_millis(2000),
        conn.call_method(
            Some(NM_SERVICE),
            NM_SETTINGS_PATH,
            Some("org.freedesktop.NetworkManager.Settings"),
            "ListConnections",
            &(),
        ),
    )
    .await;

    let Ok(Ok(reply)) = call else {
        return (saved_connections, saved_ssids, saved_security, profiles);
    };
    let Ok(paths) = reply.body().deserialize::<Vec<OwnedObjectPath>>() else {
        return (saved_connections, saved_ssids, saved_security, profiles);
    };

    for path in paths {
        let call = tokio::time::timeout(
            Duration::from_millis(1500),
            conn.call_method(
                Some(NM_SERVICE),
                path.as_str(),
                Some("org.freedesktop.NetworkManager.Settings.Connection"),
                "GetSettings",
                &(),
            ),
        )
        .await;
        let Ok(Ok(reply)) = call else {
            continue;
        };
        let Ok(settings) = reply
            .body()
            .deserialize::<HashMap<String, HashMap<String, OwnedValue>>>()
        else {
            continue;
        };

        let Some(conn_sec) = settings.get("connection") else {
            continue;
        };
        let id = prop_str(conn_sec, "id").unwrap_or_default();
        let conn_type = prop_str(conn_sec, "type").unwrap_or_default();
        if !id.is_empty() {
            saved_connections.push(id.clone());
        }

        if conn_type == "802-11-wireless"
            && let Some(wifi_sec) = settings.get("802-11-wireless")
            && let Some(ssid_bytes) = prop_bytes(wifi_sec, "ssid")
        {
            let ssid = String::from_utf8_lossy(&ssid_bytes).trim().to_string();
            if !ssid.is_empty() {
                profiles.push(SavedProfile {
                    ssid: ssid.clone(),
                    uuid: prop_str(conn_sec, "uuid").unwrap_or_default(),
                    id,
                });
                let lower = ssid.to_ascii_lowercase();
                if seen_ssids_lower.insert(lower.clone()) {
                    saved_ssids.push(ssid);
                }
                let key_mgmt = settings
                    .get("802-11-wireless-security")
                    .and_then(|s| prop_str(s, "key-mgmt"))
                    .unwrap_or_default();
                saved_security.insert(lower, key_mgmt);
            }
        }
    }

    (saved_connections, saved_ssids, saved_security, profiles)
}

async fn collect_snapshot(conn: &zbus::Connection) -> Result<NetworkSnapshot, zbus::Error> {
    let nm_props = get_all_props(conn, NM_PATH, NM_SERVICE)
        .await
        .ok_or_else(|| zbus::Error::Failure("Failed to query NetworkManager properties".into()))?;

    let wifi_enabled = prop_bool(&nm_props, "WirelessEnabled").unwrap_or(true);
    let device_paths = prop_obj_paths(&nm_props, "Devices");

    let mut wireless_interfaces = Vec::new();
    let mut ethernet_interfaces = Vec::new();
    let mut ethernet_devices = Vec::new();
    let mut all_aps = Vec::new();

    let mut is_connected = false;
    let mut active_interface = String::new();
    let mut active_connection = String::new();
    let mut wireless_device_details = None;
    let mut ethernet_device_details = None;
    let mut ethernet_speed_mbps = None;
    let mut ethernet_bytes = None;

    for dev_path in device_paths {
        let Some(dev_props) =
            get_all_props(conn, &dev_path, "org.freedesktop.NetworkManager.Device").await
        else {
            continue;
        };

        let dev_type = prop_u32(&dev_props, "DeviceType").unwrap_or(0);
        if dev_type != NM_DEVICE_TYPE_ETHERNET && dev_type != NM_DEVICE_TYPE_WIFI {
            continue;
        }

        let iface = prop_str(&dev_props, "Interface").unwrap_or_default();
        let state_code = prop_u32(&dev_props, "State").unwrap_or(0);
        let state = device_state_name(state_code).to_string();
        let connected = state_code == 100;

        let active_conn_path = prop_obj_path(&dev_props, "ActiveConnection").unwrap_or_default();
        let connection_name = read_active_connection_id(conn, &active_conn_path).await;
        let ip4_path = prop_obj_path(&dev_props, "Ip4Config").unwrap_or_default();

        if connected && !is_connected {
            is_connected = true;
            active_interface = iface.clone();
            active_connection = connection_name.clone();
        }

        if dev_type == NM_DEVICE_TYPE_WIFI {
            wireless_interfaces.push(InterfaceStatus {
                device: iface.clone(),
                iface_type: "wifi".to_string(),
                state: state.clone(),
                connection: connection_name.clone(),
            });

            if let Some(wifi_props) = get_all_props(
                conn,
                &dev_path,
                "org.freedesktop.NetworkManager.Device.Wireless",
            )
            .await
            {
                let mac = prop_str(&wifi_props, "HwAddress").unwrap_or_default();
                if connected && wireless_device_details.is_none() {
                    wireless_device_details = Some(read_ip4_details(conn, &ip4_path, mac).await);
                }

                let active_ap = prop_obj_path(&wifi_props, "ActiveAccessPoint").unwrap_or_default();
                for ap_path in prop_obj_paths(&wifi_props, "AccessPoints") {
                    let Some(ap_props) = get_all_props(
                        conn,
                        &ap_path,
                        "org.freedesktop.NetworkManager.AccessPoint",
                    )
                    .await
                    else {
                        continue;
                    };
                    let ssid = prop_bytes(&ap_props, "Ssid")
                        .map(|b| String::from_utf8_lossy(&b).trim().to_string())
                        .unwrap_or_default();
                    if ssid.is_empty() {
                        continue;
                    }
                    all_aps.push(AccessPointSnapshot {
                        active: ap_path == active_ap,
                        strength: prop_u8(&ap_props, "Strength").unwrap_or(0),
                        frequency: prop_u32(&ap_props, "Frequency").unwrap_or(0),
                        ssid,
                        bssid: prop_str(&ap_props, "HwAddress").unwrap_or_default(),
                        security: ap_security_string(
                            prop_u32(&ap_props, "Flags").unwrap_or(0),
                            prop_u32(&ap_props, "WpaFlags").unwrap_or(0),
                            prop_u32(&ap_props, "RsnFlags").unwrap_or(0),
                        ),
                    });
                }
            }
        } else if dev_type == NM_DEVICE_TYPE_ETHERNET && is_physical_net_iface(&iface) {
            let wired_props = get_all_props(
                conn,
                &dev_path,
                "org.freedesktop.NetworkManager.Device.Wired",
            )
            .await;
            let mac = wired_props
                .as_ref()
                .and_then(|p| prop_str(p, "HwAddress"))
                .unwrap_or_default();

            ethernet_interfaces.push(InterfaceStatus {
                device: iface.clone(),
                iface_type: "ethernet".to_string(),
                state: state.clone(),
                connection: connection_name.clone(),
            });

            let details = if connected {
                read_ip4_details(conn, &ip4_path, mac.clone()).await
            } else {
                DeviceDetails {
                    mac_address: mac,
                    ..Default::default()
                }
            };

            if connected && ethernet_device_details.is_none() {
                ethernet_device_details = Some(details.clone());
                ethernet_speed_mbps = read_ethernet_speed_mbps(&iface);
                ethernet_bytes = read_ethernet_bytes(&iface);
            }

            ethernet_devices.push(EthernetDeviceSnapshot {
                iface,
                iface_type: "ethernet".to_string(),
                state,
                connection: connection_name,
                connected,
                ip_address: details.ip_address,
                gateway: details.gateway,
                dns: details.dns,
                subnet: details.subnet,
                mac_address: details.mac_address,
                speed: String::new(),
            });
        }
    }

    let networks = deduplicate_networks(all_aps);
    let (saved_connections, saved_connection_ssids, saved_connection_security, saved_profiles) =
        collect_saved_connections(conn).await;

    Ok(NetworkSnapshot {
        wifi_enabled,
        is_connected,
        active_interface,
        active_connection,
        wireless_interfaces,
        ethernet_interfaces,
        ethernet_devices,
        networks,
        saved_connections,
        saved_connection_ssids,
        saved_connection_security,
        saved_profiles,
        wireless_device_details,
        ethernet_device_details,
        ethernet_speed_mbps,
        ethernet_bytes,
    })
}

async fn set_wifi_enabled(conn: &zbus::Connection, enabled: bool) -> Result<(), String> {
    let val = Value::Bool(enabled);
    let res = tokio::time::timeout(
        Duration::from_millis(3000),
        conn.call_method(
            Some(NM_SERVICE),
            NM_PATH,
            Some("org.freedesktop.DBus.Properties"),
            "Set",
            &(NM_SERVICE, "WirelessEnabled", val),
        ),
    )
    .await;
    match res {
        Ok(Ok(_)) => Ok(()),
        Ok(Err(e)) => Err(e.to_string()),
        Err(_) => Err("Timed out setting WirelessEnabled".to_string()),
    }
}

async fn request_wifi_scan(conn: &zbus::Connection) -> Result<(), String> {
    let nm_props = get_all_props(conn, NM_PATH, NM_SERVICE)
        .await
        .ok_or_else(|| "Failed to query NetworkManager".to_string())?;
    let opts: HashMap<&str, Value<'_>> = HashMap::new();
    for dev_path in prop_obj_paths(&nm_props, "Devices") {
        let Some(dev_props) =
            get_all_props(conn, &dev_path, "org.freedesktop.NetworkManager.Device").await
        else {
            continue;
        };
        if prop_u32(&dev_props, "DeviceType") != Some(NM_DEVICE_TYPE_WIFI) {
            continue;
        }
        let _ = tokio::time::timeout(
            Duration::from_millis(3000),
            conn.call_method(
                Some(NM_SERVICE),
                dev_path.as_str(),
                Some("org.freedesktop.NetworkManager.Device.Wireless"),
                "RequestScan",
                &(&opts,),
            ),
        )
        .await;
    }
    Ok(())
}

fn emit_json(tx: &mpsc::UnboundedSender<String>, val: &serde_json::Value) {
    if let Ok(line) = serde_json::to_string(val) {
        let _ = tx.send(line);
    }
}

fn emit_snapshot(tx: &mpsc::UnboundedSender<String>, snap: &NetworkSnapshot) {
    emit_json(
        tx,
        &serde_json::json!({
            "kind": "snapshot",
            "data": snap,
        }),
    );
}

fn is_relevant_nm_signal(msg: &zbus::Message) -> bool {
    if msg.message_type() != zbus::message::Type::Signal {
        return false;
    }
    let header = msg.header();
    let Some(member) = header.member() else {
        return false;
    };
    if member.as_str() == "PropertiesChanged" {
        // Ignore noisy RSSI/rate updates from nearby Wi-Fi AP objects.
        if header
            .path()
            .is_some_and(|p| p.as_str().starts_with("/org/freedesktop/NetworkManager/AccessPoint/"))
        {
            return false;
        }
        return true;
    }
    matches!(
        member.as_str(),
        "StateChanged"
            | "DeviceAdded"
            | "DeviceRemoved"
            | "AccessPointAdded"
            | "AccessPointRemoved"
            | "NewConnection"
            | "ConnectionRemoved"
    )
}

async fn run_daemon() -> Result<(), Box<dyn std::error::Error>> {
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<String>();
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

    let conn = zbus::Connection::system().await?;
    let dbus_proxy = zbus::fdo::DBusProxy::new(&conn).await?;
    let rule = zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .sender(NM_SERVICE)?
        .build();
    dbus_proxy.add_match_rule(rule).await?;
    let mut msg_stream = zbus::MessageStream::from(&conn);

    if let Ok(snap) = collect_snapshot(&conn).await {
        emit_snapshot(&out_tx, &snap);
    }
    emit_json(&out_tx, &serde_json::json!({ "kind": "ready" }));

    let mut stdin_lines = BufReader::new(tokio::io::stdin()).lines();
    let mut sigterm = signal(SignalKind::terminate())?;
    let mut sigint = signal(SignalKind::interrupt())?;

    let mut pending_refresh = false;
    let debounce_sleep = tokio::time::sleep(Duration::from_secs(3600));
    tokio::pin!(debounce_sleep);

    let mut active_scan_finish: Option<tokio::time::Instant> = None;
    let scan_sleep = tokio::time::sleep(Duration::from_secs(3600));
    tokio::pin!(scan_sleep);

    loop {
        tokio::select! {
            maybe_msg = msg_stream.next() => {
                let Some(msg_res) = maybe_msg else {
                    break;
                };
                if let Ok(msg) = msg_res
                    && is_relevant_nm_signal(&msg)
                {
                    pending_refresh = true;
                    debounce_sleep.as_mut().reset(tokio::time::Instant::now() + Duration::from_millis(150));
                }
            }
            () = &mut debounce_sleep, if pending_refresh => {
                pending_refresh = false;
                if let Ok(snap) = collect_snapshot(&conn).await {
                    emit_snapshot(&out_tx, &snap);
                }
            }
            () = &mut scan_sleep, if active_scan_finish.is_some() => {
                active_scan_finish = None;
                if let Ok(snap) = collect_snapshot(&conn).await {
                    emit_snapshot(&out_tx, &snap);
                }
                emit_json(&out_tx, &serde_json::json!({ "kind": "scanning", "active": false }));
            }
            line_res = stdin_lines.next_line() => {
                match line_res {
                    Ok(Some(line)) => {
                        let trimmed = line.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        let Ok(cmd) = serde_json::from_str::<IncomingCommand>(trimmed) else {
                            continue;
                        };
                        match cmd.cmd.as_str() {
                            "refresh" => {
                                let res = collect_snapshot(&conn).await;
                                match res {
                                    Ok(snap) => {
                                        emit_snapshot(&out_tx, &snap);
                                        if let Some(id) = cmd.id {
                                            emit_json(&out_tx, &serde_json::json!({ "kind": "reply", "id": id, "ok": true }));
                                        }
                                    }
                                    Err(e) => {
                                        if let Some(id) = cmd.id {
                                            emit_json(&out_tx, &serde_json::json!({ "kind": "reply", "id": id, "ok": false, "error": e.to_string() }));
                                        }
                                    }
                                }
                            }
                            "enableWifi" => {
                                let enabled = cmd.enabled.unwrap_or(true);
                                match set_wifi_enabled(&conn, enabled).await {
                                    Ok(()) => {
                                        let snap = collect_snapshot(&conn).await.ok();
                                        let wifi_state = snap.as_ref().map(|s| s.wifi_enabled).unwrap_or(enabled);
                                        if let Some(ref s) = snap {
                                            emit_snapshot(&out_tx, s);
                                        }
                                        if let Some(id) = cmd.id {
                                            emit_json(&out_tx, &serde_json::json!({ "kind": "reply", "id": id, "ok": true, "wifiEnabled": wifi_state }));
                                        }
                                    }
                                    Err(e) => {
                                        if let Some(id) = cmd.id {
                                            emit_json(&out_tx, &serde_json::json!({ "kind": "reply", "id": id, "ok": false, "error": e }));
                                        }
                                    }
                                }
                            }
                            "rescan" => {
                                emit_json(&out_tx, &serde_json::json!({ "kind": "scanning", "active": true }));
                                let scan_res = request_wifi_scan(&conn).await;
                                let deadline = tokio::time::Instant::now() + Duration::from_millis(2200);
                                active_scan_finish = Some(deadline);
                                scan_sleep.as_mut().reset(deadline);
                                if let Some(id) = cmd.id {
                                    match scan_res {
                                        Ok(()) => emit_json(&out_tx, &serde_json::json!({ "kind": "reply", "id": id, "ok": true })),
                                        Err(e) => emit_json(&out_tx, &serde_json::json!({ "kind": "reply", "id": id, "ok": false, "error": e })),
                                    }
                                }
                            }
                            "ethernetStats" => {
                                let iface = cmd.iface.unwrap_or_default();
                                let speed = read_ethernet_speed_mbps(&iface);
                                let bytes = read_ethernet_bytes(&iface);
                                if let Some(id) = cmd.id {
                                    emit_json(&out_tx, &serde_json::json!({
                                        "kind": "reply",
                                        "id": id,
                                        "ok": true,
                                        "iface": iface,
                                        "speedMbps": speed,
                                        "bytes": bytes,
                                    }));
                                }
                            }
                            _ => {}
                        }
                    }
                    Ok(None) | Err(_) => break,
                }
            }
            _ = sigterm.recv() => break,
            _ = sigint.recv() => break,
        }
    }

    drop(msg_stream);
    drop(dbus_proxy);
    drop(conn);
    drop(out_tx);
    let _ = stop_tx.send(());
    let _ = writer_handle.await;
    Ok(())
}

fn self_test() -> Result<(), String> {
    if cidr_to_subnet_mask(24) != "255.255.255.0" {
        return Err("cidr_to_subnet_mask(24) mismatch".to_string());
    }
    if cidr_to_subnet_mask(0) != "0.0.0.0" {
        return Err("cidr_to_subnet_mask(0) mismatch".to_string());
    }
    if device_state_name(100) != "connected" || device_state_name(40) != "connecting (prepare)" {
        return Err("device_state_name mismatch".to_string());
    }
    if ap_security_string(1, 0, AP_SEC_KEY_MGMT_PSK) != "WPA2" {
        return Err("ap_security_string WPA2 mismatch".to_string());
    }
    if ap_security_string(1, 0, AP_SEC_KEY_MGMT_SAE) != "WPA3" {
        return Err("ap_security_string WPA3 mismatch".to_string());
    }
    println!(
        "{}",
        serde_json::json!({ "selfTest": "ok", "subnet24": cidr_to_subnet_mask(24) })
    );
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
        eprintln!("caelestia-netd error: failed to start async runtime");
        return 1;
    };

    if args.first().map(String::as_str) == Some("--once") {
        return rt.block_on(async {
            let conn = match zbus::Connection::system().await {
                Ok(c) => c,
                Err(err) => {
                    eprintln!("D-Bus error: {err}");
                    return 1;
                }
            };
            match collect_snapshot(&conn).await {
                Ok(snap) => {
                    println!("{}", serde_json::to_string_pretty(&snap).unwrap());
                    0
                }
                Err(err) => {
                    eprintln!("snapshot error: {err}");
                    1
                }
            }
        });
    }

    if let Err(err) = rt.block_on(run_daemon()) {
        eprintln!("caelestia-netd error: {err}");
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cidr_subnet_masks() {
        assert_eq!(cidr_to_subnet_mask(0), "0.0.0.0");
        assert_eq!(cidr_to_subnet_mask(8), "255.0.0.0");
        assert_eq!(cidr_to_subnet_mask(16), "255.255.0.0");
        assert_eq!(cidr_to_subnet_mask(24), "255.255.255.0");
        assert_eq!(cidr_to_subnet_mask(32), "255.255.255.255");
        assert_eq!(cidr_to_subnet_mask(33), "");
    }

    #[test]
    fn device_states_match_nmcli() {
        assert_eq!(device_state_name(20), "unavailable");
        assert_eq!(device_state_name(30), "disconnected");
        assert_eq!(device_state_name(40), "connecting (prepare)");
        assert_eq!(device_state_name(60), "connecting (need-auth)");
        assert_eq!(device_state_name(100), "connected");
    }

    #[test]
    fn ap_security_formats_correctly() {
        assert_eq!(ap_security_string(0, 0, 0), "");
        assert_eq!(ap_security_string(AP_FLAG_PRIVACY, 0, 0), "WEP");
        assert_eq!(
            ap_security_string(AP_FLAG_PRIVACY, 0, AP_SEC_KEY_MGMT_PSK),
            "WPA2"
        );
        assert_eq!(
            ap_security_string(AP_FLAG_PRIVACY, 0, AP_SEC_KEY_MGMT_SAE),
            "WPA3"
        );
        assert_eq!(
            ap_security_string(AP_FLAG_PRIVACY, 0, AP_SEC_KEY_MGMT_PSK | AP_SEC_KEY_MGMT_SAE),
            "WPA2 WPA3"
        );
        assert_eq!(
            ap_security_string(AP_FLAG_PRIVACY, 0, AP_SEC_KEY_MGMT_OWE),
            "OWE"
        );
    }

    #[test]
    fn deduplicate_prefers_active_then_strongest() {
        let aps = vec![
            AccessPointSnapshot {
                active: false,
                strength: 90,
                frequency: 2432,
                ssid: "Home".into(),
                bssid: "AA:AA".into(),
                security: "WPA2".into(),
            },
            AccessPointSnapshot {
                active: true,
                strength: 70,
                frequency: 5580,
                ssid: "Home".into(),
                bssid: "BB:BB".into(),
                security: "WPA2".into(),
            },
            AccessPointSnapshot {
                active: false,
                strength: 40,
                frequency: 2412,
                ssid: "Guest".into(),
                bssid: "CC:CC".into(),
                security: "".into(),
            },
            AccessPointSnapshot {
                active: false,
                strength: 85,
                frequency: 5180,
                ssid: "Guest".into(),
                bssid: "DD:DD".into(),
                security: "".into(),
            },
        ];
        let deduped = deduplicate_networks(aps);
        assert_eq!(deduped.len(), 2);
        assert_eq!(deduped[0].bssid, "BB:BB");
        assert!(deduped[0].active);
        assert_eq!(deduped[1].bssid, "DD:DD");
        assert_eq!(deduped[1].strength, 85);
    }

    #[test]
    fn self_test_ok() {
        assert!(self_test().is_ok());
    }
}
