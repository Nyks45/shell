//! Caelestia settings: drives, partitions and drive health via UDisks2.
//!
//! Commands:
//! - `caelestia-disks list`
//! - `caelestia-disks watch`
//! - `caelestia-disks ACTION ARGS...` (secrets come on stdin)
//! - `caelestia-disks --self-test`

use std::collections::{BTreeSet, HashMap};
use std::ffi::CString;
use std::fs::OpenOptions;
use std::io::Write;
use std::os::fd::AsFd;
use std::time::Duration;

use futures_util::StreamExt;
use serde::Serialize;
use tokio::signal::unix::{SignalKind, signal};
use zbus::zvariant::{Fd, OwnedObjectPath, OwnedValue, Structure, Value};

const UD: &str = "org.freedesktop.UDisks2";
const P: &str = "org.freedesktop.UDisks2.";
const MIB: u64 = 1024 * 1024;

const SYSTEM_MOUNTS: [&str; 14] = [
    "/",
    "/boot",
    "/boot/efi",
    "/efi",
    "/home",
    "/usr",
    "/var",
    "/var/log",
    "/var/cache",
    "/var/tmp",
    "/root",
    "/srv",
    "/opt",
    "/tmp",
];

const GPT_TYPES: [(&str, &str); 13] = [
    ("c12a7328-f81f-11d2-ba4b-00a0c93ec93b", "EFI system"),
    ("21686148-6449-6e6f-744e-656564454649", "BIOS boot"),
    ("e3c9e316-0b5c-4db8-817d-f92df00215ae", "Microsoft reserved"),
    (
        "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7",
        "Microsoft basic data",
    ),
    ("de94bba4-06d1-4d40-a16a-bfd50179d6ac", "Windows recovery"),
    ("0fc63daf-8483-4772-8e79-3d69d8477de4", "Linux filesystem"),
    (
        "4f68bce3-e8cd-4db1-96e7-fbcaf984b709",
        "Linux root (x86-64)",
    ),
    ("933ac7e1-2eb4-4f13-b844-0e14e2aef915", "Linux home"),
    ("0657fd6d-a4ab-43c4-84e5-0933c84b4f4f", "Linux swap"),
    ("e6d6d379-f507-44c2-a23c-238f2a3df928", "Linux LVM"),
    ("a19d880f-05fc-4d3b-a006-743f0f84911e", "Linux RAID"),
    ("ca7d7ccb-63ed-4c53-861c-1742536059cc", "Linux LUKS"),
    (
        "bc13c2ff-59e6-4262-a352-b275fd6f7172",
        "Linux extended boot",
    ),
];

const DOS_TYPES: [(&str, &str); 9] = [
    ("0x07", "NTFS/exFAT"),
    ("0x0b", "FAT32"),
    ("0x0c", "FAT32 (LBA)"),
    ("0x83", "Linux"),
    ("0x82", "Linux swap"),
    ("0xef", "EFI system"),
    ("0x8e", "Linux LVM"),
    ("0x05", "Extended"),
    ("0x0f", "Extended (LBA)"),
];

const ATA_NAMES: [(&str, &str); 9] = [
    ("reallocated-sector-count", "Reallocated sectors"),
    ("power-on-hours", "Power-on hours"),
    ("power-cycle-count", "Power cycles"),
    ("temperature-celsius-2", "Temperature"),
    (
        "current-pending-sector",
        "Sectors waiting to be reallocated",
    ),
    ("offline-uncorrectable", "Uncorrectable sectors"),
    ("udma-crc-error-count", "Cable/interface errors"),
    ("percent-lifetime-remain", "Lifetime left"),
    ("total-lbas-written", "Data written"),
];

const FS_TYPES: [&str; 9] = [
    "ext4", "btrfs", "xfs", "f2fs", "vfat", "exfat", "ntfs", "swap", "empty",
];
const OWNABLE: [&str; 4] = ["ext4", "btrfs", "xfs", "f2fs"];
const FLAG_BITS: [u32; 6] = [0, 2, 7, 60, 62, 63];

const OFFLINE_SHRINK: u64 = 2;
const OFFLINE_GROW: u64 = 4;
const ONLINE_SHRINK: u64 = 8;
const ONLINE_GROW: u64 = 16;

type ManagedObjects = HashMap<OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>>;

#[derive(Debug)]
enum DiskErr {
    Refused(String),
    Usage(String),
    Dbus(zbus::Error),
    Other(String),
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct FstabItem {
    dir: String,
    opts: String,
    #[serde(rename = "type")]
    fs_type: String,
    fsname: String,
    freq: i32,
    passno: i32,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct FsInfo {
    #[serde(rename = "type")]
    fs_type: String,
    usage: String,
    label: String,
    uuid: String,
    version: String,
    mounts: Vec<String>,
    is_filesystem: bool,
    swap_active: bool,
    fstab: Vec<FstabItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    size: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    used: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    members: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    shared_mounts: Option<Vec<String>>,
}

#[derive(Debug, Clone, Serialize)]
struct CryptoInfo {
    unlocked: bool,
    cleartext: String,
    inner: Option<FsInfo>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct BlockEntry {
    id: String,
    device: String,
    size: u64,
    read_only: bool,
    fs: FsInfo,
    crypto: Option<CryptoInfo>,
    system: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    number: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    offset: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<String>,
    #[serde(rename = "type", skip_serializing_if = "Option::is_none")]
    part_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    type_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    flag_bits: Option<Vec<u32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    part_uuid: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    is_container: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    is_contained: Option<bool>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
struct FreeGap {
    offset: u64,
    size: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct DriveEntry {
    id: String,
    block: String,
    device: String,
    model: String,
    vendor: String,
    serial: String,
    revision: String,
    size: u64,
    bus: String,
    removable: bool,
    media: String,
    ejectable: bool,
    can_power_off: bool,
    rotation: i64,
    table: String,
    nvme: bool,
    partitions: Vec<BlockEntry>,
    free: Vec<FreeGap>,
    health: Option<serde_json::Value>,
    whole: Option<BlockEntry>,
    system: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    backing_file: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    setup_by_uid: Option<i64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct JobEntry {
    id: String,
    operation: String,
    progress: f64,
    progress_valid: bool,
    objects: Vec<String>,
    cancelable: bool,
    rate: u64,
    expected_end: u64,
}

#[derive(Debug, Clone, Serialize)]
struct Snapshot {
    drives: Vec<DriveEntry>,
    jobs: Vec<JobEntry>,
}

fn bstr(raw: &[u8]) -> String {
    let trimmed = match raw.iter().position(|&b| b == 0) {
        Some(idx) => &raw[..idx],
        None => raw,
    };
    String::from_utf8_lossy(trimmed).into_owned()
}

fn kelvin(k: i64) -> Option<i64> {
    if k > 0 {
        let c = ((k as f64) - 273.15).round();
        #[allow(clippy::cast_possible_truncation)]
        {
            Some(c as i64)
        }
    } else {
        None
    }
}

fn statvfs_usage(mounts: &[String]) -> Option<(u64, u64)> {
    for m in mounts {
        let Ok(cpath) = CString::new(m.as_str()) else {
            continue;
        };
        // SAFETY: `libc::statvfs` is a plain C struct; zero-initialization is valid.
        let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
        // SAFETY: `cpath` is NUL-terminated and `st` is valid stack storage.
        if unsafe { libc::statvfs(cpath.as_ptr(), &mut st) } == 0 {
            let total = st.f_blocks.saturating_mul(st.f_frsize);
            let used = st
                .f_blocks
                .saturating_sub(st.f_bfree)
                .saturating_mul(st.f_frsize);
            return Some((total, used));
        }
    }
    None
}

fn val_str(v: &Value<'_>) -> Option<String> {
    if let Ok(s) = v.downcast_ref::<&str>() {
        return Some(s.to_string());
    }
    if let Ok(p) = v.downcast_ref::<zbus::zvariant::ObjectPath<'_>>() {
        return Some(p.as_str().to_string());
    }
    None
}

fn val_bool(v: &Value<'_>) -> Option<bool> {
    v.downcast_ref::<bool>().ok()
}

fn val_u64(v: &Value<'_>) -> Option<u64> {
    if let Ok(n) = v.downcast_ref::<u64>() {
        return Some(n);
    }
    if let Ok(n) = v.downcast_ref::<u32>() {
        return Some(u64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<u16>() {
        return Some(u64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<u8>() {
        return Some(u64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<i64>()
        && n >= 0
    {
        return Some(n.cast_unsigned());
    }
    if let Ok(n) = v.downcast_ref::<i32>()
        && n >= 0
    {
        return Some(u64::from(n.cast_unsigned()));
    }
    None
}

fn val_i64(v: &Value<'_>) -> Option<i64> {
    if let Ok(n) = v.downcast_ref::<i64>() {
        return Some(n);
    }
    if let Ok(n) = v.downcast_ref::<i32>() {
        return Some(i64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<i16>() {
        return Some(i64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<u32>() {
        return Some(i64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<u16>() {
        return Some(i64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<u8>() {
        return Some(i64::from(n));
    }
    if let Ok(n) = v.downcast_ref::<u64>() {
        return i64::try_from(n).ok();
    }
    None
}

fn val_f64(v: &Value<'_>) -> Option<f64> {
    if let Ok(n) = v.downcast_ref::<f64>() {
        return Some(n);
    }
    val_i64(v).map(|n| n as f64)
}

fn val_bytes(v: &Value<'_>) -> Option<Vec<u8>> {
    let arr = v.downcast_ref::<zbus::zvariant::Array<'_>>().ok()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr.iter() {
        if let Ok(b) = item.downcast_ref::<u8>() {
            out.push(b);
        }
    }
    Some(out)
}

fn prop_str(props: &HashMap<String, OwnedValue>, key: &str) -> String {
    props
        .get(key)
        .and_then(|v| val_str(<&Value<'_>>::from(v)))
        .unwrap_or_default()
}

fn prop_bstr(props: &HashMap<String, OwnedValue>, key: &str) -> String {
    props
        .get(key)
        .and_then(|v| val_bytes(<&Value<'_>>::from(v)))
        .map(|b| bstr(&b))
        .unwrap_or_default()
}

fn prop_bool(props: &HashMap<String, OwnedValue>, key: &str) -> bool {
    props
        .get(key)
        .and_then(|v| val_bool(<&Value<'_>>::from(v)))
        .unwrap_or(false)
}

fn prop_u64(props: &HashMap<String, OwnedValue>, key: &str) -> u64 {
    props
        .get(key)
        .and_then(|v| val_u64(<&Value<'_>>::from(v)))
        .unwrap_or(0)
}

fn prop_i64(props: &HashMap<String, OwnedValue>, key: &str, default: i64) -> i64 {
    props
        .get(key)
        .and_then(|v| val_i64(<&Value<'_>>::from(v)))
        .unwrap_or(default)
}

fn prop_f64(props: &HashMap<String, OwnedValue>, key: &str) -> f64 {
    props
        .get(key)
        .and_then(|v| val_f64(<&Value<'_>>::from(v)))
        .unwrap_or(0.0)
}

fn prop_obj_paths(props: &HashMap<String, OwnedValue>, key: &str) -> Vec<String> {
    let Some(v) = props.get(key) else {
        return Vec::new();
    };
    let Ok(arr) = <&Value<'_>>::from(v).downcast_ref::<zbus::zvariant::Array<'_>>() else {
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

fn prop_mount_points(props: &HashMap<String, OwnedValue>, key: &str) -> Vec<String> {
    let Some(v) = props.get(key) else {
        return Vec::new();
    };
    let Ok(arr) = <&Value<'_>>::from(v).downcast_ref::<zbus::zvariant::Array<'_>>() else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| val_bytes(item).map(|b| bstr(&b)))
        .collect()
}

fn prop_string_list(props: &HashMap<String, OwnedValue>, key: &str) -> Vec<serde_json::Value> {
    let Some(v) = props.get(key) else {
        return Vec::new();
    };
    let Ok(arr) = <&Value<'_>>::from(v).downcast_ref::<zbus::zvariant::Array<'_>>() else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            if let Ok(s) = item.downcast_ref::<&str>() {
                Some(serde_json::json!(s))
            } else if let Ok(b) = item.downcast_ref::<u8>() {
                Some(serde_json::json!(b))
            } else {
                None
            }
        })
        .collect()
}

fn fstab_items(blk: &HashMap<String, OwnedValue>) -> Vec<FstabItem> {
    let mut out = Vec::new();
    let Some(v) = blk.get("Configuration") else {
        return out;
    };
    let Ok(arr) = <&Value<'_>>::from(v).downcast_ref::<zbus::zvariant::Array<'_>>() else {
        return out;
    };
    for item in arr.iter() {
        let Ok(st) = item.downcast_ref::<Structure<'_>>() else {
            continue;
        };
        let fields = st.fields();
        if fields.len() < 2 {
            continue;
        }
        if val_str(&fields[0]).as_deref() != Some("fstab") {
            continue;
        }
        let Ok(dict) = fields[1].downcast_ref::<zbus::zvariant::Dict<'_, '_>>() else {
            continue;
        };
        let mut dir = String::new();
        let mut opts = String::new();
        let mut fs_type = String::new();
        let mut fsname = String::new();
        let mut freq = 0i32;
        let mut passno = 0i32;

        for (k, dv) in dict.iter() {
            let Ok(k_str) = k.downcast_ref::<&str>() else {
                continue;
            };
            match k_str {
                "dir" => {
                    if let Some(b) = val_bytes(dv) {
                        dir = bstr(&b);
                    }
                }
                "opts" => {
                    if let Some(b) = val_bytes(dv) {
                        opts = bstr(&b);
                    }
                }
                "type" => {
                    if let Some(b) = val_bytes(dv) {
                        fs_type = bstr(&b);
                    }
                }
                "fsname" => {
                    if let Some(b) = val_bytes(dv) {
                        fsname = bstr(&b);
                    }
                }
                "freq" => {
                    if let Some(n) = val_i64(dv).and_then(|v| i32::try_from(v).ok()) {
                        freq = n;
                    }
                }
                "passno" => {
                    if let Some(n) = val_i64(dv).and_then(|v| i32::try_from(v).ok()) {
                        passno = n;
                    }
                }
                _ => {}
            }
        }
        out.push(FstabItem {
            dir,
            opts,
            fs_type,
            fsname,
            freq,
            passno,
        });
    }
    out
}

fn free_space(size: u64, parts: &[BlockEntry], table: &str) -> Vec<FreeGap> {
    let mut out = Vec::new();
    let end_limit = size.saturating_sub(if table == "gpt" { MIB } else { 0 });
    let mut cursor = MIB;
    for p in parts {
        if p.is_contained.unwrap_or(false) {
            continue;
        }
        let off = p.offset.unwrap_or(0);
        if off > cursor && off - cursor >= MIB {
            out.push(FreeGap {
                offset: cursor,
                size: off - cursor,
            });
        }
        cursor = cursor.max(off.saturating_add(p.size));
        cursor = cursor.div_ceil(MIB).saturating_mul(MIB);
    }
    if end_limit > cursor && end_limit - cursor >= MIB {
        out.push(FreeGap {
            offset: cursor,
            size: ((end_limit - cursor) / MIB) * MIB,
        });
    }
    out
}

fn part_type_name(guid: &str) -> String {
    let lower = guid.to_ascii_lowercase();
    GPT_TYPES
        .iter()
        .find(|(k, _)| *k == lower)
        .or_else(|| DOS_TYPES.iter().find(|(k, _)| *k == lower))
        .map(|(_, name)| (*name).to_string())
        .unwrap_or_default()
}

fn system_role(mounts: &[String]) -> String {
    for m in mounts {
        if SYSTEM_MOUNTS.contains(&m.as_str()) {
            return m.clone();
        }
    }
    String::new()
}

fn health_info(ifaces: &HashMap<String, HashMap<String, OwnedValue>>) -> Option<serde_json::Value> {
    if let Some(nv) = ifaces.get(&format!("{P}NVMe.Controller")) {
        let warnings = prop_string_list(nv, "SmartCriticalWarning");
        let status = if warnings.is_empty() {
            "good"
        } else {
            "failing"
        };
        return Some(serde_json::json!({
            "kind": "nvme",
            "supported": true,
            "temperature": kelvin(prop_i64(nv, "SmartTemperature", 0)),
            "powerOnHours": prop_u64(nv, "SmartPowerOnHours"),
            "warnings": warnings,
            "selftest": prop_str(nv, "SmartSelftestStatus"),
            "selftestRemaining": prop_i64(nv, "SmartSelftestPercentRemaining", -1),
            "updated": prop_u64(nv, "SmartUpdated"),
            "status": status,
        }));
    }
    if let Some(ata) = ifaces.get(&format!("{P}Drive.Ata"))
        && prop_bool(ata, "SmartSupported")
    {
        let bad_sectors = prop_u64(ata, "SmartNumBadSectors");
        let failing = prop_bool(ata, "SmartFailing");
        let attrs_failing = prop_u64(ata, "SmartNumAttributesFailing");
        let attrs_past = prop_u64(ata, "SmartNumAttributesFailedInThePast");
        let status = if failing || attrs_failing > 0 {
            "failing"
        } else if bad_sectors > 0 || attrs_past > 0 {
            "warning"
        } else {
            "good"
        };
        return Some(serde_json::json!({
            "kind": "ata",
            "supported": true,
            "enabled": prop_bool(ata, "SmartEnabled"),
            "temperature": kelvin(prop_i64(ata, "SmartTemperature", 0)),
            "powerOnHours": prop_u64(ata, "SmartPowerOnSeconds") / 3600,
            "badSectors": bad_sectors,
            "failing": failing,
            "attributesFailing": attrs_failing,
            "attributesFailedInPast": attrs_past,
            "selftest": prop_str(ata, "SmartSelftestStatus"),
            "selftestRemaining": prop_i64(ata, "SmartSelftestPercentRemaining", -1),
            "updated": prop_u64(ata, "SmartUpdated"),
            "status": status,
        }));
    }
    None
}

fn share_filesystems(drives: &mut [DriveEntry]) {
    #[derive(Clone)]
    struct Target {
        drive_idx: usize,
        part_idx: Option<usize>,
        inner: bool,
        device: String,
    }

    let mut by_uuid: HashMap<String, Vec<Target>> = HashMap::new();
    for (di, d) in drives.iter().enumerate() {
        for (pi, p) in d.partitions.iter().enumerate() {
            if !p.fs.uuid.is_empty() && p.fs.usage == "filesystem" {
                by_uuid.entry(p.fs.uuid.clone()).or_default().push(Target {
                    drive_idx: di,
                    part_idx: Some(pi),
                    inner: false,
                    device: p.device.clone(),
                });
            }
            if let Some(c) = &p.crypto
                && let Some(inner) = &c.inner
                && !inner.uuid.is_empty()
                && inner.usage == "filesystem"
            {
                by_uuid.entry(inner.uuid.clone()).or_default().push(Target {
                    drive_idx: di,
                    part_idx: Some(pi),
                    inner: true,
                    device: p.device.clone(),
                });
            }
        }
        if let Some(w) = &d.whole {
            if !w.fs.uuid.is_empty() && w.fs.usage == "filesystem" {
                by_uuid.entry(w.fs.uuid.clone()).or_default().push(Target {
                    drive_idx: di,
                    part_idx: None,
                    inner: false,
                    device: w.device.clone(),
                });
            }
            if let Some(c) = &w.crypto
                && let Some(inner) = &c.inner
                && !inner.uuid.is_empty()
                && inner.usage == "filesystem"
            {
                by_uuid.entry(inner.uuid.clone()).or_default().push(Target {
                    drive_idx: di,
                    part_idx: None,
                    inner: true,
                    device: w.device.clone(),
                });
            }
        }
    }

    for group in by_uuid.into_values() {
        if group.len() < 2 {
            continue;
        }
        let mut mounts_set = BTreeSet::new();
        let mut role = String::new();
        for t in &group {
            let entry = match t.part_idx {
                Some(pi) => &drives[t.drive_idx].partitions[pi],
                None => drives[t.drive_idx].whole.as_ref().expect("whole exists"),
            };
            let fs = if t.inner {
                entry
                    .crypto
                    .as_ref()
                    .and_then(|c| c.inner.as_ref())
                    .expect("inner exists")
            } else {
                &entry.fs
            };
            for m in &fs.mounts {
                mounts_set.insert(m.clone());
            }
            if role.is_empty() && !entry.system.is_empty() {
                role = entry.system.clone();
            }
        }
        let all_mounts: Vec<String> = mounts_set.into_iter().collect();

        for (idx, t) in group.iter().enumerate() {
            let members: Vec<String> = group
                .iter()
                .enumerate()
                .filter(|(j, _)| *j != idx)
                .map(|(_, other)| other.device.clone())
                .collect();

            let entry = match t.part_idx {
                Some(pi) => &mut drives[t.drive_idx].partitions[pi],
                None => drives[t.drive_idx].whole.as_mut().expect("whole exists"),
            };
            let fs = if t.inner {
                entry
                    .crypto
                    .as_mut()
                    .and_then(|c| c.inner.as_mut())
                    .expect("inner exists")
            } else {
                &mut entry.fs
            };
            let shared: Vec<String> = all_mounts
                .iter()
                .filter(|m| !fs.mounts.contains(m))
                .cloned()
                .collect();
            fs.members = Some(members);
            fs.shared_mounts = Some(shared);
            if !role.is_empty() && entry.system.is_empty() {
                entry.system = role.clone();
                if drives[t.drive_idx].system.is_empty() {
                    drives[t.drive_idx].system = role.clone();
                }
            }
        }
    }
}

/// Whether a block device is on this drive. UDisks can leave an NVMe disk's
/// `Drive` empty ("/"): its links in /dev/disk/by-id carry the serial then.
fn on_drive(
    block: &HashMap<String, OwnedValue>,
    drive_path: &str,
    drive: &HashMap<String, OwnedValue>,
) -> bool {
    let of = prop_str(block, "Drive");
    if !of.is_empty() && of != "/" {
        return of == drive_path;
    }
    let serial = prop_str(drive, "Serial");
    let serial = serial.trim();
    serial.len() >= 6
        && prop_mount_points(block, "Symlinks")
            .iter()
            .filter_map(|l| l.strip_prefix("/dev/disk/by-id/"))
            .any(|l| l.split(['_', '-']).any(|part| part == serial))
}

fn build_snapshot(objs: &ManagedObjects) -> Snapshot {
    let block_iface = format!("{P}Block");
    let fs_iface = format!("{P}Filesystem");
    let swap_iface = format!("{P}Swapspace");
    let enc_iface = format!("{P}Encrypted");
    let drive_iface = format!("{P}Drive");
    let part_iface = format!("{P}Partition");
    let ptable_iface = format!("{P}PartitionTable");
    let loop_iface = format!("{P}Loop");
    let job_iface = format!("{P}Job");
    let nvme_iface = format!("{P}NVMe.Controller");

    type BlockEntryPair<'a> = (
        &'a HashMap<String, HashMap<String, OwnedValue>>,
        &'a HashMap<String, OwnedValue>,
    );
    let mut blocks: HashMap<&str, BlockEntryPair<'_>> = HashMap::new();
    for (path, ifaces) in objs {
        if let Some(blk) = ifaces.get(&block_iface) {
            blocks.insert(path.as_str(), (ifaces, blk));
        }
    }

    let mut cleartext_of: HashMap<String, String> = HashMap::new();
    for (&path, &(_, blk)) in &blocks {
        let backing = prop_str(blk, "CryptoBackingDevice");
        if !backing.is_empty() && backing != "/" {
            cleartext_of.insert(backing, path.to_string());
        }
    }

    let fs_info_for = |path: &str| -> FsInfo {
        let (ifaces, blk) = blocks[path];
        let f = ifaces.get(&fs_iface);
        let sw = ifaces.get(&swap_iface);
        let mounts = f
            .map(|fp| prop_mount_points(fp, "MountPoints"))
            .unwrap_or_default();
        let mut size = f.map(|fp| prop_u64(fp, "Size"));
        let mut used = None;
        if let Some((total, u)) = statvfs_usage(&mounts)
            && total > 0
        {
            size = Some(total);
            used = Some(u);
        }
        FsInfo {
            fs_type: prop_str(blk, "IdType"),
            usage: prop_str(blk, "IdUsage"),
            label: prop_str(blk, "IdLabel"),
            uuid: prop_str(blk, "IdUUID"),
            version: prop_str(blk, "IdVersion"),
            mounts,
            is_filesystem: f.is_some(),
            swap_active: sw.is_some_and(|s| prop_bool(s, "Active")),
            fstab: fstab_items(blk),
            size,
            used,
            members: None,
            shared_mounts: None,
        }
    };

    let block_entry_for = |path: &str| -> BlockEntry {
        let (ifaces, blk) = blocks[path];
        let pref = prop_bstr(blk, "PreferredDevice");
        let dev = if pref.is_empty() {
            prop_bstr(blk, "Device")
        } else {
            pref
        };
        let fs = fs_info_for(path);
        let crypto = if ifaces.contains_key(&enc_iface) {
            let ct = cleartext_of.get(path).cloned();
            let inner = ct.as_deref().map(&fs_info_for);
            Some(CryptoInfo {
                unlocked: ct.is_some(),
                cleartext: ct.unwrap_or_default(),
                inner,
            })
        } else {
            None
        };
        let mut all_mounts = fs.mounts.clone();
        if let Some(inner) = crypto.as_ref().and_then(|c| c.inner.as_ref()) {
            all_mounts.extend(inner.mounts.iter().cloned());
        }
        let mut sys = system_role(&all_mounts);
        if sys.is_empty()
            && (fs.swap_active
                || crypto
                    .as_ref()
                    .and_then(|c| c.inner.as_ref())
                    .is_some_and(|i| i.swap_active))
        {
            sys = "swap".to_string();
        }
        BlockEntry {
            id: path.to_string(),
            device: dev,
            size: prop_u64(blk, "Size"),
            read_only: prop_bool(blk, "ReadOnly"),
            fs,
            crypto,
            system: sys,
            number: None,
            offset: None,
            name: None,
            part_type: None,
            type_name: None,
            flag_bits: None,
            part_uuid: None,
            is_container: None,
            is_contained: None,
        }
    };

    let populate_parts = |part_paths: Vec<String>| -> Vec<BlockEntry> {
        let mut parts = Vec::new();
        for pp in part_paths {
            let Some(&(po_ifaces, _)) = blocks.get(pp.as_str()) else {
                continue;
            };
            let Some(pt) = po_ifaces.get(&part_iface) else {
                continue;
            };
            let mut pe = block_entry_for(&pp);
            let tguid = prop_str(pt, "Type");
            let flags = prop_u64(pt, "Flags");
            let flag_bits: Vec<u32> = (0..64).filter(|b| (flags >> b) & 1 == 1).collect();
            pe.number = u32::try_from(prop_u64(pt, "Number")).ok();
            pe.offset = Some(prop_u64(pt, "Offset"));
            pe.size = prop_u64(pt, "Size");
            pe.name = Some(prop_str(pt, "Name"));
            pe.type_name = Some(part_type_name(&tguid));
            pe.part_type = Some(tguid);
            pe.flag_bits = Some(flag_bits);
            pe.part_uuid = Some(prop_str(pt, "UUID"));
            pe.is_container = Some(prop_bool(pt, "IsContainer"));
            pe.is_contained = Some(prop_bool(pt, "IsContained"));
            parts.push(pe);
        }
        parts.sort_by_key(|p| p.offset.unwrap_or(0));
        parts
    };

    let mut drives = Vec::new();
    let mut seen: BTreeSet<String> = BTreeSet::new();

    for (path, ifaces) in objs {
        let Some(d) = ifaces.get(&drive_iface) else {
            continue;
        };
        let disk = blocks.iter().find_map(|(&bp, &(bo_ifaces, b))| {
            let backing = prop_str(b, "CryptoBackingDevice");
            let is_cleartext = !backing.is_empty() && backing != "/";
            if on_drive(b, path.as_str(), d)
                && !bo_ifaces.contains_key(&part_iface)
                && !is_cleartext
            {
                Some(bp)
            } else {
                None
            }
        });
        let Some(disk_path) = disk else {
            continue;
        };
        let (do_ifaces, db) = blocks[disk_path];
        let table = do_ifaces.get(&ptable_iface);
        let table_type = table.map(|t| prop_str(t, "Type")).unwrap_or_default();
        let pref = prop_bstr(db, "PreferredDevice");
        let dev = if pref.is_empty() {
            prop_bstr(db, "Device")
        } else {
            pref
        };
        let drive_size = {
            let ds = prop_u64(d, "Size");
            if ds > 0 { ds } else { prop_u64(db, "Size") }
        };

        let mut partitions = Vec::new();
        let mut free = Vec::new();
        let mut whole = None;
        if let Some(tp) = table {
            let ppaths = prop_obj_paths(tp, "Partitions");
            for pp in &ppaths {
                seen.insert(pp.clone());
            }
            partitions = populate_parts(ppaths);
            free = free_space(drive_size, &partitions, &table_type);
        } else {
            whole = Some(block_entry_for(disk_path));
        }
        seen.insert(disk_path.to_string());

        let system = partitions
            .iter()
            .find(|p| !p.system.is_empty())
            .map(|p| p.system.clone())
            .or_else(|| whole.as_ref().map(|w| w.system.clone()))
            .unwrap_or_default();

        drives.push(DriveEntry {
            id: path.as_str().to_string(),
            block: disk_path.to_string(),
            device: dev,
            model: prop_str(d, "Model").trim().to_string(),
            vendor: prop_str(d, "Vendor").trim().to_string(),
            serial: prop_str(d, "Serial"),
            revision: prop_str(d, "Revision"),
            size: drive_size,
            bus: prop_str(d, "ConnectionBus"),
            removable: prop_bool(d, "Removable"),
            media: prop_str(d, "Media"),
            ejectable: prop_bool(d, "Ejectable"),
            can_power_off: prop_bool(d, "CanPowerOff"),
            rotation: prop_i64(d, "RotationRate", -1),
            table: table_type,
            nvme: ifaces.contains_key(&nvme_iface),
            partitions,
            free,
            health: health_info(ifaces),
            whole,
            system,
            backing_file: None,
            setup_by_uid: None,
        });
    }

    let mut loops = Vec::new();
    for (&path, &(ifaces, blk)) in &blocks {
        if seen.contains(path) || ifaces.contains_key(&part_iface) {
            continue;
        }
        let Some(lp) = ifaces.get(&loop_iface) else {
            continue;
        };
        let blk_size = prop_u64(blk, "Size");
        if blk_size == 0 {
            continue;
        }
        let table = ifaces.get(&ptable_iface);
        let table_type = table.map(|t| prop_str(t, "Type")).unwrap_or_default();

        let mut partitions = Vec::new();
        let mut free = Vec::new();
        let mut whole = None;
        if let Some(tp) = table {
            partitions = populate_parts(prop_obj_paths(tp, "Partitions"));
            free = free_space(blk_size, &partitions, &table_type);
        } else {
            whole = Some(block_entry_for(path));
        }

        let system = partitions
            .iter()
            .find(|p| !p.system.is_empty())
            .map(|p| p.system.clone())
            .or_else(|| whole.as_ref().map(|w| w.system.clone()))
            .unwrap_or_default();

        loops.push(DriveEntry {
            id: path.to_string(),
            block: path.to_string(),
            device: prop_bstr(blk, "Device"),
            model: "Disk image".to_string(),
            vendor: String::new(),
            serial: String::new(),
            revision: String::new(),
            size: blk_size,
            bus: "loop".to_string(),
            removable: true,
            media: String::new(),
            ejectable: false,
            can_power_off: false,
            rotation: -1,
            table: table_type,
            nvme: false,
            partitions,
            free,
            health: None,
            whole,
            system,
            backing_file: Some(prop_bstr(lp, "BackingFile")),
            setup_by_uid: Some(prop_i64(lp, "SetupByUID", -1)),
        });
    }

    let mut jobs = Vec::new();
    for (path, ifaces) in objs {
        if let Some(j) = ifaces.get(&job_iface) {
            jobs.push(JobEntry {
                id: path.as_str().to_string(),
                operation: prop_str(j, "Operation"),
                progress: prop_f64(j, "Progress"),
                progress_valid: prop_bool(j, "ProgressValid"),
                objects: prop_obj_paths(j, "Objects"),
                cancelable: prop_bool(j, "Cancelable"),
                rate: prop_u64(j, "Rate"),
                expected_end: prop_u64(j, "ExpectedEndTime"),
            });
        }
    }

    drives.sort_by(|a, b| {
        (a.removable, a.system.is_empty(), &a.device).cmp(&(
            b.removable,
            b.system.is_empty(),
            &b.device,
        ))
    });
    drives.extend(loops);
    share_filesystems(&mut drives);

    Snapshot { drives, jobs }
}

async fn fetch_snapshot(conn: &zbus::Connection) -> Result<Snapshot, DiskErr> {
    let reply = conn
        .call_method(
            Some(UD),
            "/org/freedesktop/UDisks2",
            Some("org.freedesktop.DBus.ObjectManager"),
            "GetManagedObjects",
            &(),
        )
        .await
        .map_err(DiskErr::Dbus)?;
    let objs = reply
        .body()
        .deserialize::<ManagedObjects>()
        .map_err(DiskErr::Dbus)?;
    Ok(build_snapshot(&objs))
}

async fn call_udisks<B, R>(
    conn: &zbus::Connection,
    path: &str,
    iface: &str,
    method: &str,
    body: &B,
) -> Result<R, DiskErr>
where
    B: serde::ser::Serialize + zbus::zvariant::DynamicType,
    R: for<'a> serde::de::Deserialize<'a> + zbus::zvariant::DynamicType + zbus::zvariant::Type,
{
    let full_iface = format!("{P}{iface}");
    let proxy = zbus::proxy::Builder::<zbus::Proxy<'_>>::new(conn)
        .destination(UD)
        .map_err(DiskErr::Dbus)?
        .path(path)
        .map_err(DiskErr::Dbus)?
        .interface(full_iface)
        .map_err(DiskErr::Dbus)?
        .cache_properties(zbus::proxy::CacheProperties::No)
        .build()
        .await
        .map_err(DiskErr::Dbus)?;

    let res: Option<R> = proxy
        .call_with_flags(
            method,
            zbus::proxy::MethodFlags::AllowInteractiveAuth.into(),
            body,
        )
        .await
        .map_err(DiskErr::Dbus)?;
    res.ok_or_else(|| DiskErr::Other("missing D-Bus reply".into()))
}

fn empty_opts() -> HashMap<&'static str, Value<'static>> {
    HashMap::new()
}

fn read_secret() -> String {
    let mut line = String::new();
    let _ = std::io::stdin().read_line(&mut line);
    line.trim_end_matches('\n').to_string()
}

fn find_target<'a>(
    snap: &'a Snapshot,
    path: &str,
) -> Result<(&'a DriveEntry, Option<&'a BlockEntry>), DiskErr> {
    for d in &snap.drives {
        if path == d.id || path == d.block {
            return Ok((d, None));
        }
        for p in &d.partitions {
            if p.id == path || p.crypto.as_ref().is_some_and(|c| c.cleartext == path) {
                return Ok((d, Some(p)));
            }
        }
        if let Some(w) = &d.whole
            && w.id == path
        {
            return Ok((d, Some(w)));
        }
    }
    Err(DiskErr::Refused(format!("no such device: {path}")))
}

fn guard<'a>(
    snap: &'a Snapshot,
    path: &str,
    what: &str,
    need_unmounted: bool,
    whole_drive: bool,
) -> Result<(&'a DriveEntry, Option<&'a BlockEntry>), DiskErr> {
    let (d, p) = find_target(snap, path)?;
    let (target_device, target_system, target_part) = match (whole_drive, p) {
        (false, Some(pe)) => (&pe.device, &pe.system, Some(pe)),
        _ => (&d.device, &d.system, None),
    };

    if !target_system.is_empty() {
        return Err(DiskErr::Refused(format!(
            "{what}: {target_device} holds the system ({target_system})"
        )));
    }

    if need_unmounted {
        let items: Vec<&BlockEntry> = if let Some(pe) = target_part {
            vec![pe]
        } else if let Some(w) = &d.whole {
            vec![w]
        } else {
            d.partitions.iter().collect()
        };
        for it in items {
            let inner = it.crypto.as_ref().and_then(|c| c.inner.as_ref());
            let mut mounts = it.fs.mounts.clone();
            if let Some(sm) = &it.fs.shared_mounts {
                mounts.extend(sm.iter().cloned());
            }
            if let Some(inn) = inner {
                mounts.extend(inn.mounts.iter().cloned());
                if let Some(sm) = &inn.shared_mounts {
                    mounts.extend(sm.iter().cloned());
                }
            }
            let swap_active = it.fs.swap_active || inner.is_some_and(|i| i.swap_active);
            if !mounts.is_empty() || swap_active {
                let why = if mounts.is_empty() {
                    "swap".to_string()
                } else {
                    mounts.join(", ")
                };
                return Err(DiskErr::Refused(format!(
                    "{what}: {} is in use ({why}); unmount it first",
                    it.device
                )));
            }
        }
    }

    Ok((d, p))
}

/// What the caller saw when it planned a change, as `--drive=ID --at=OFFSET --size=SIZE`:
/// block names move on (logical partitions renumber, another stick becomes sda), so a name
/// alone could mean another partition by the time the change runs.
#[derive(Default)]
struct Seen {
    drive: Option<String>,
    at: Option<u64>,
    size: Option<u64>,
}

impl Seen {
    fn from_args(args: &[String]) -> Result<Self, DiskErr> {
        let num = |v: &str| {
            v.parse::<u64>()
                .map_err(|_| DiskErr::Usage("--at=OFFSET --size=SIZE: bytes".into()))
        };
        let mut seen = Self::default();
        for a in args {
            if let Some(v) = a.strip_prefix("--drive=") {
                seen.drive = Some(v.to_string());
            } else if let Some(v) = a.strip_prefix("--at=") {
                seen.at = Some(num(v)?);
            } else if let Some(v) = a.strip_prefix("--size=") {
                seen.size = Some(num(v)?);
            }
        }
        Ok(seen)
    }

    fn matches(&self, d: &DriveEntry, p: Option<&BlockEntry>) -> bool {
        // A resize may end a little below the size asked for (alignment)
        let near = |a: u64, b: u64| a.abs_diff(b) <= 4 * MIB;
        self.drive.as_ref().is_none_or(|id| *id == d.id)
            && self
                .at
                .is_none_or(|at| p.and_then(|p| p.offset) == Some(at))
            && self
                .size
                .is_none_or(|s| near(p.map_or(d.size, |p| p.size), s))
    }
}

/// A fresh snapshot in which PATH is still what the caller saw. udisks can be a moment behind
/// right after another step (a partition just moved), so it gets a few seconds to agree.
async fn seen_snapshot(
    conn: &zbus::Connection,
    path: &str,
    args: &[String],
) -> Result<Snapshot, DiskErr> {
    let seen = Seen::from_args(args)?;
    for round in 0.. {
        let snap = fetch_snapshot(conn).await?;
        let there = find_target(&snap, path).is_ok_and(|(d, p)| seen.matches(d, p));
        if there {
            return Ok(snap);
        }
        if round >= 12 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
    }
    Err(DiskErr::Refused(format!(
        "{} isn't the partition this was planned for any more; look again and plan it anew",
        path.rsplit('/').next().unwrap_or(path)
    )))
}

/// Refused before anything is touched: mkfs would only complain after the partition was made.
fn check_label(fstype: &str, label: &str) -> Result<(), DiskErr> {
    let (len, max) = match fstype {
        "ext2" | "ext3" | "ext4" => (label.len(), 16),
        "swap" => (label.len(), 15),
        "xfs" => (label.len(), 12),
        "vfat" => (label.len(), 11),
        "exfat" => (label.encode_utf16().count(), 11),
        "ntfs" => (label.encode_utf16().count(), 128),
        _ => (label.len(), 255),
    };
    if len > max {
        return Err(DiskErr::Refused(format!(
            "the name is too long for {fstype} (at most {max} letters; ç, ş, ü and the like count twice)"
        )));
    }
    Ok(())
}

/// Mounting over a folder the system lives in would hide it at the next start.
fn system_folder(dir: &str) -> bool {
    let dir = dir.trim_end_matches('/');
    let exact = [
        "", "/home", "/root", "/mnt", "/media", "/opt", "/srv", "/var",
    ];
    let below = [
        "/usr",
        "/etc",
        "/boot",
        "/efi",
        "/bin",
        "/sbin",
        "/lib",
        "/lib64",
        "/proc",
        "/sys",
        "/dev",
        "/run",
        "/tmp",
        "/var/lib",
        "/var/log",
        "/var/cache",
        "/var/tmp",
        "/.snapshots",
    ];
    dir.split('/').any(|c| c == "..")
        || exact.contains(&dir)
        || below.iter().any(|b| {
            dir.strip_prefix(b)
                .is_some_and(|r| r.is_empty() || r.starts_with('/'))
        })
}

fn build_format_opts(
    label: &str,
    encrypt: bool,
    erase: bool,
    fstype: &str,
) -> HashMap<String, Value<'static>> {
    let mut o: HashMap<String, Value<'static>> = HashMap::new();
    o.insert("update-partition-type".to_string(), Value::Bool(true));
    o.insert("tear-down".to_string(), Value::Bool(true));
    if OWNABLE.contains(&fstype) {
        o.insert("take-ownership".to_string(), Value::Bool(true));
    }
    if !label.is_empty() {
        o.insert("label".to_string(), Value::from(label.to_string()));
    }
    if erase {
        o.insert("erase".to_string(), Value::from("zero"));
    }
    if encrypt {
        o.insert("encrypt.passphrase".to_string(), Value::from(read_secret()));
        o.insert("encrypt.type".to_string(), Value::from("luks2"));
    }
    o
}

fn make_fstab_tuple(
    fsname: &str,
    dirp: &str,
    typ: &str,
    mo: &str,
    freq: i32,
    passno: i32,
) -> (String, HashMap<String, Value<'static>>) {
    let ay_nul = |s: &str| -> Value<'static> {
        let mut bytes = s.as_bytes().to_vec();
        bytes.push(0);
        Value::from(bytes)
    };
    let mut dict = HashMap::new();
    dict.insert("fsname".to_string(), ay_nul(fsname));
    dict.insert("dir".to_string(), ay_nul(dirp));
    dict.insert("type".to_string(), ay_nul(typ));
    dict.insert("opts".to_string(), ay_nul(mo));
    dict.insert("freq".to_string(), Value::I32(freq));
    dict.insert("passno".to_string(), Value::I32(passno));
    ("fstab".to_string(), dict)
}

fn arg(args: &[String], idx: usize, usage: &str) -> Result<String, DiskErr> {
    args.get(idx)
        .cloned()
        .ok_or_else(|| DiskErr::Usage(usage.to_string()))
}

async fn run_action(conn: &zbus::Connection, cmd: &str, args: &[String]) -> Result<i32, DiskErr> {
    match cmd {
        "mount" => {
            let path = arg(args, 0, "mount BLOCK")?;
            let (mount_path,): (String,) =
                call_udisks(conn, &path, "Filesystem", "Mount", &(empty_opts(),)).await?;
            println!("{mount_path}");
            Ok(0)
        }
        "unmount" => {
            let path = arg(args, 0, "unmount BLOCK")?;
            let (): () =
                call_udisks(conn, &path, "Filesystem", "Unmount", &(empty_opts(),)).await?;
            Ok(0)
        }
        "unlock" => {
            let path = arg(args, 0, "unlock BLOCK (passphrase on stdin)")?;
            let pass = read_secret();
            let (ct,): (OwnedObjectPath,) =
                call_udisks(conn, &path, "Encrypted", "Unlock", &(pass, empty_opts())).await?;
            println!("{}", ct.as_str());
            Ok(0)
        }
        "lock" => {
            let path = arg(args, 0, "lock BLOCK")?;
            let (): () = call_udisks(conn, &path, "Encrypted", "Lock", &(empty_opts(),)).await?;
            Ok(0)
        }
        "change-passphrase" => {
            let path = arg(
                args,
                0,
                "change-passphrase BLOCK (old, then new passphrase on stdin)",
            )?;
            let old_p = read_secret();
            let new_p = read_secret();
            let (): () = call_udisks(
                conn,
                &path,
                "Encrypted",
                "ChangePassphrase",
                &(old_p, new_p, empty_opts()),
            )
            .await?;
            Ok(0)
        }
        "format" => {
            let u = "format BLOCK TYPE [LABEL] [--encrypt] [--erase] [--drive=ID --at=OFFSET --size=SIZE]  (passphrase on stdin with --encrypt)";
            let path = arg(args, 0, u)?;
            let fstype = arg(args, 1, u)?;
            let label = args[2..]
                .iter()
                .find(|x| !x.starts_with("--"))
                .map(String::as_str)
                .unwrap_or("");
            if !FS_TYPES.contains(&fstype.as_str()) {
                return Err(DiskErr::Refused(format!("unknown filesystem {fstype}")));
            }
            check_label(&fstype, label)?;
            let snap = seen_snapshot(conn, &path, args).await?;
            guard(&snap, &path, "Format", true, false)?;
            let opts = build_format_opts(
                label,
                args.iter().any(|x| x == "--encrypt"),
                args.iter().any(|x| x == "--erase"),
                &fstype,
            );
            let (): () = call_udisks(conn, &path, "Block", "Format", &(fstype, opts)).await?;
            Ok(0)
        }
        "table" => {
            let u =
                "table DISKBLOCK gpt|dos: a new, empty partition table (erases the whole drive)";
            let path = arg(args, 0, u)?;
            let kind = arg(args, 1, u)?;
            if kind != "gpt" && kind != "dos" {
                return Err(DiskErr::Refused("gpt or dos".into()));
            }
            let snap = fetch_snapshot(conn).await?;
            let (d, _) = guard(&snap, &path, "New partition table", true, true)?;
            let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
            opts.insert("tear-down", Value::Bool(true));
            let (): () = call_udisks(conn, &d.block, "Block", "Format", &(kind, opts)).await?;
            Ok(0)
        }
        "create" => {
            let u = "create DISKBLOCK OFFSET SIZE FSTYPE [LABEL] [NAME] [--encrypt]";
            let path = arg(args, 0, u)?;
            let offset: u64 = arg(args, 1, u)?
                .parse()
                .map_err(|_| DiskErr::Usage(u.into()))?;
            let size: u64 = arg(args, 2, u)?
                .parse()
                .map_err(|_| DiskErr::Usage(u.into()))?;
            let fstype = arg(args, 3, u)?;
            let rest: Vec<&str> = args[4..]
                .iter()
                .filter(|x| !x.starts_with("--"))
                .map(String::as_str)
                .collect();
            let label = rest.first().copied().unwrap_or("");
            let name = rest.get(1).copied().unwrap_or("");
            if !FS_TYPES.contains(&fstype.as_str()) {
                return Err(DiskErr::Refused(format!("unknown filesystem {fstype}")));
            }
            check_label(&fstype, label)?;
            let snap = seen_snapshot(conn, &path, args).await?;
            let (d, _) = find_target(&snap, &path)?;
            if d.table.is_empty() {
                return Err(DiskErr::Refused("the drive has no partition table".into()));
            }
            if !d
                .free
                .iter()
                .any(|f| f.offset <= offset && offset + size <= f.offset + f.size)
            {
                return Err(DiskErr::Refused("that space isn't free".into()));
            }
            let ptype = if fstype == "swap" && d.table == "gpt" {
                "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f"
            } else {
                ""
            };
            let part_name = if d.table == "gpt" { name } else { "" };
            let fopts =
                build_format_opts(label, args.iter().any(|x| x == "--encrypt"), false, &fstype);
            let (created,): (OwnedObjectPath,) = call_udisks(
                conn,
                &d.block,
                "PartitionTable",
                "CreatePartitionAndFormat",
                &(offset, size, ptype, part_name, empty_opts(), fstype, fopts),
            )
            .await?;
            println!("{}", created.as_str());
            Ok(0)
        }
        "delete" => {
            let path = arg(
                args,
                0,
                "delete PARTITION [--drive=ID --at=OFFSET --size=SIZE]",
            )?;
            let snap = seen_snapshot(conn, &path, args).await?;
            guard(&snap, &path, "Delete", true, false)?;
            let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
            opts.insert("tear-down", Value::Bool(true));
            let (): () = call_udisks(conn, &path, "Partition", "Delete", &(opts,)).await?;
            Ok(0)
        }
        "resize" => {
            let u = "resize PARTITION NEWSIZE: the filesystem and the partition, in the safe order";
            let path = arg(args, 0, u)?;
            let new_size: u64 = arg(args, 1, u)?
                .parse()
                .map_err(|_| DiskErr::Usage(u.into()))?;
            let snap = seen_snapshot(conn, &path, args).await?;
            let (d, p_opt) = find_target(&snap, &path)?;
            let p = p_opt
                .filter(|p| p.number.is_some())
                .ok_or_else(|| DiskErr::Refused("not a partition".into()))?;
            if p.crypto.is_some() {
                return Err(DiskErr::Refused(
                    "encrypted partitions can't be resized here yet".into(),
                ));
            }
            let grow = new_size > p.size;
            if grow {
                let end = p.offset.unwrap_or(0) + p.size;
                let gap = d
                    .free
                    .iter()
                    .find(|f| end <= f.offset && f.offset < end + MIB);
                if gap.is_none_or(|g| p.offset.unwrap_or(0) + new_size > g.offset + g.size) {
                    return Err(DiskErr::Refused(
                        "there isn't that much free space right after it".into(),
                    ));
                }
            }
            if !p.fs.is_filesystem {
                if !p.fs.fs_type.is_empty() {
                    return Err(DiskErr::Refused(format!(
                        "{} can't be resized; format it instead",
                        p.fs.fs_type
                    )));
                }
                guard(&snap, &path, "Resize", true, false)?;
                let (): () = call_udisks(
                    conn,
                    &path,
                    "Partition",
                    "Resize",
                    &(new_size, empty_opts()),
                )
                .await?;
                return Ok(0);
            }

            let ((ok, modes, util),): ((bool, u64, String),) = call_udisks(
                conn,
                "/org/freedesktop/UDisks2/Manager",
                "Manager",
                "CanResize",
                &(p.fs.fs_type.clone(),),
            )
            .await?;
            if !ok {
                let extra = if util.is_empty() {
                    String::new()
                } else {
                    format!(" (needs {util})")
                };
                return Err(DiskErr::Refused(format!(
                    "{} can't be resized{extra}",
                    p.fs.fs_type
                )));
            }

            let mounted = !p.fs.mounts.is_empty();
            let (offline, online) = if grow {
                (OFFLINE_GROW, ONLINE_GROW)
            } else {
                (OFFLINE_SHRINK, ONLINE_SHRINK)
            };
            let verb = if grow { "grown" } else { "shrunk" };
            if mounted && (modes & online) == 0 {
                return Err(DiskErr::Refused(format!(
                    "{} can't be {verb} while mounted; unmount it first",
                    p.fs.fs_type
                )));
            }
            if (modes & (offline | online)) == 0 {
                return Err(DiskErr::Refused(format!(
                    "{} can't be {verb}",
                    p.fs.fs_type
                )));
            }
            guard(&snap, &path, "Resize", (modes & online) == 0, false)?;
            let temp_mount = !mounted && (modes & offline) == 0;
            if matches!(p.fs.fs_type.as_str(), "ext2" | "ext3" | "ext4") && !mounted {
                let (repaired,): (bool,) =
                    call_udisks(conn, &path, "Filesystem", "Repair", &(empty_opts(),)).await?;
                if !repaired {
                    return Err(DiskErr::Refused(
                        "the filesystem has errors that couldn't be fixed; not resizing it".into(),
                    ));
                }
            }
            if temp_mount {
                let (_,): (String,) =
                    call_udisks(conn, &path, "Filesystem", "Mount", &(empty_opts(),)).await?;
            }
            let op_res: Result<(), DiskErr> = async {
                if grow {
                    let (): () = call_udisks(
                        conn,
                        &path,
                        "Partition",
                        "Resize",
                        &(new_size, empty_opts()),
                    )
                    .await?;
                    let (): () =
                        call_udisks(conn, &path, "Filesystem", "Resize", &(0u64, empty_opts()))
                            .await?;
                } else {
                    let (): () = call_udisks(
                        conn,
                        &path,
                        "Filesystem",
                        "Resize",
                        &(new_size, empty_opts()),
                    )
                    .await?;
                    let (): () = call_udisks(
                        conn,
                        &path,
                        "Partition",
                        "Resize",
                        &(new_size, empty_opts()),
                    )
                    .await?;
                }
                Ok(())
            }
            .await;
            if temp_mount {
                let _: Result<(), _> =
                    call_udisks(conn, &path, "Filesystem", "Unmount", &(empty_opts(),)).await;
            }
            op_res?;
            Ok(0)
        }
        "label" => {
            let u = "label BLOCK LABEL";
            let path = arg(args, 0, u)?;
            let lbl = arg(args, 1, u)?;
            let snap = fetch_snapshot(conn).await?;
            let (d, p) = find_target(&snap, &path)?;
            let e = p.or(d.whole.as_ref());
            let iface = if e.is_some_and(|x| x.fs.fs_type == "swap") {
                "Swapspace"
            } else {
                "Filesystem"
            };
            let (): () = call_udisks(conn, &path, iface, "SetLabel", &(lbl, empty_opts())).await?;
            Ok(0)
        }
        "name" => {
            let u = "name PARTITION NAME";
            let path = arg(args, 0, u)?;
            let nm = arg(args, 1, u)?;
            let (): () =
                call_udisks(conn, &path, "Partition", "SetName", &(nm, empty_opts())).await?;
            Ok(0)
        }
        "type" => {
            let u = "type PARTITION TYPE";
            let path = arg(args, 0, u)?;
            let ptype = arg(args, 1, u)?;
            let snap = fetch_snapshot(conn).await?;
            guard(&snap, &path, "Change the type", false, false)?;
            let (): () =
                call_udisks(conn, &path, "Partition", "SetType", &(ptype, empty_opts())).await?;
            Ok(0)
        }
        "flags" => {
            let u = "flags PARTITION BIT on|off";
            let path = arg(args, 0, u)?;
            let bit: u32 = arg(args, 1, u)?
                .parse()
                .map_err(|_| DiskErr::Usage(u.into()))?;
            let state = arg(args, 2, u)?;
            if !FLAG_BITS.contains(&bit) || (state != "on" && state != "off") {
                return Err(DiskErr::Refused("unknown flag".into()));
            }
            let snap = fetch_snapshot(conn).await?;
            guard(&snap, &path, "Change the flags", false, false)?;
            let cur_reply = conn
                .call_method(
                    Some(UD),
                    path.as_str(),
                    Some("org.freedesktop.DBus.Properties"),
                    "Get",
                    &(format!("{P}Partition"), "Flags"),
                )
                .await
                .map_err(DiskErr::Dbus)?;
            let cur_val = cur_reply
                .body()
                .deserialize::<OwnedValue>()
                .map_err(DiskErr::Dbus)?;
            let cur = val_u64(<&Value<'_>>::from(&cur_val)).unwrap_or(0);
            let new_flags = if state == "on" {
                cur | (1u64 << bit)
            } else {
                cur & !(1u64 << bit)
            };
            let (): () = call_udisks(
                conn,
                &path,
                "Partition",
                "SetFlags",
                &(new_flags, empty_opts()),
            )
            .await?;
            Ok(0)
        }
        "fstab" => {
            let u = "fstab BLOCK DIR OPTIONS: mount at startup there (replaces an existing entry)";
            let path = arg(args, 0, u)?;
            let dirpath = arg(args, 1, u)?;
            let mopts = arg(args, 2, u)?;
            if !dirpath.starts_with('/')
                || dirpath
                    .chars()
                    .chain(mopts.chars())
                    .any(|c| matches!(c, ' ' | '\t' | '\n' | '#'))
            {
                return Err(DiskErr::Refused("bad mount point or options".into()));
            }
            if system_folder(&dirpath) {
                return Err(DiskErr::Refused(format!(
                    "{dirpath} is the system's own folder; pick another one (such as /mnt/NAME)"
                )));
            }
            let snap = fetch_snapshot(conn).await?;
            let (d, p) = find_target(&snap, &path)?;
            let e = p
                .or(d.whole.as_ref())
                .ok_or_else(|| DiskErr::Refused("no filesystem".into()))?;
            if !e.system.is_empty() {
                return Err(DiskErr::Refused(
                    "the system's own mount entries stay as they are".into(),
                ));
            }
            let inner = e.crypto.as_ref().and_then(|c| c.inner.as_ref());
            let fs = inner.unwrap_or(&e.fs);
            if fs.uuid.is_empty() {
                return Err(DiskErr::Refused("no filesystem UUID".into()));
            }
            let target = if inner.is_some() {
                e.crypto.as_ref().expect("inner").cleartext.as_str()
            } else {
                e.id.as_str()
            };
            let passno = if matches!(
                fs.fs_type.as_str(),
                "btrfs" | "xfs" | "ntfs" | "exfat" | "vfat" | "f2fs"
            ) {
                0
            } else {
                2
            };
            let new_item = make_fstab_tuple(
                &format!("UUID={}", fs.uuid),
                &dirpath,
                "auto",
                &mopts,
                0,
                passno,
            );
            if let Some(old) = fs.fstab.first() {
                let old_item = make_fstab_tuple(
                    &old.fsname,
                    &old.dir,
                    &old.fs_type,
                    &old.opts,
                    old.freq,
                    old.passno,
                );
                let (): () = call_udisks(
                    conn,
                    target,
                    "Block",
                    "UpdateConfigurationItem",
                    &(old_item, new_item, empty_opts()),
                )
                .await?;
            } else {
                let (): () = call_udisks(
                    conn,
                    target,
                    "Block",
                    "AddConfigurationItem",
                    &(new_item, empty_opts()),
                )
                .await?;
            }
            Ok(0)
        }
        "fstab-remove" => {
            let path = arg(args, 0, "fstab-remove BLOCK: no longer mounted at startup")?;
            let snap = fetch_snapshot(conn).await?;
            let (d, p) = find_target(&snap, &path)?;
            let e = p
                .or(d.whole.as_ref())
                .ok_or_else(|| DiskErr::Refused("no filesystem".into()))?;
            if !e.system.is_empty() {
                return Err(DiskErr::Refused(
                    "the system's own mount entries stay as they are".into(),
                ));
            }
            let inner = e.crypto.as_ref().and_then(|c| c.inner.as_ref());
            let fs = inner.unwrap_or(&e.fs);
            let target = if inner.is_some() {
                e.crypto.as_ref().expect("inner").cleartext.as_str()
            } else {
                e.id.as_str()
            };
            for old in &fs.fstab {
                let old_item = make_fstab_tuple(
                    &old.fsname,
                    &old.dir,
                    &old.fs_type,
                    &old.opts,
                    old.freq,
                    old.passno,
                );
                let (): () = call_udisks(
                    conn,
                    target,
                    "Block",
                    "RemoveConfigurationItem",
                    &(old_item, empty_opts()),
                )
                .await?;
            }
            Ok(0)
        }
        "check" => {
            let path = arg(args, 0, "check BLOCK: looks for errors (unmounted)")?;
            let snap = fetch_snapshot(conn).await?;
            guard(&snap, &path, "Check", true, false)?;
            let (ok,): (bool,) =
                call_udisks(conn, &path, "Filesystem", "Check", &(empty_opts(),)).await?;
            println!("{}", if ok { "clean" } else { "errors" });
            Ok(if ok { 0 } else { 3 })
        }
        "repair" => {
            let path = arg(args, 0, "repair BLOCK (unmounted)")?;
            let snap = fetch_snapshot(conn).await?;
            guard(&snap, &path, "Repair", true, false)?;
            let (ok,): (bool,) =
                call_udisks(conn, &path, "Filesystem", "Repair", &(empty_opts(),)).await?;
            println!("{}", if ok { "repaired" } else { "not repaired" });
            Ok(if ok { 0 } else { 3 })
        }
        "take-ownership" => {
            let path = arg(
                args,
                0,
                "take-ownership BLOCK: the filesystem's root folder becomes this user's",
            )?;
            let snap = fetch_snapshot(conn).await?;
            let (d, p) = find_target(&snap, &path)?;
            if p.or(d.whole.as_ref()).is_some_and(|e| !e.system.is_empty()) {
                return Err(DiskErr::Refused("not on the system's filesystems".into()));
            }
            let (): () =
                call_udisks(conn, &path, "Filesystem", "TakeOwnership", &(empty_opts(),)).await?;
            Ok(0)
        }
        "power-off" => {
            let path = arg(
                args,
                0,
                "power-off DRIVE (removable drives: safe to unplug)",
            )?;
            let snap = fetch_snapshot(conn).await?;
            let (d, _) = find_target(&snap, &path)?;
            if !d.system.is_empty() {
                return Err(DiskErr::Refused("this drive holds the system".into()));
            }
            let (): () = call_udisks(conn, &d.id, "Drive", "PowerOff", &(empty_opts(),)).await?;
            Ok(0)
        }
        "eject" => {
            let path = arg(args, 0, "eject DRIVE")?;
            let snap = fetch_snapshot(conn).await?;
            let (d, _) = find_target(&snap, &path)?;
            let (): () = call_udisks(conn, &d.id, "Drive", "Eject", &(empty_opts(),)).await?;
            Ok(0)
        }
        "selftest" => {
            let u = "selftest DRIVE short|extended|abort";
            let path = arg(args, 0, u)?;
            let kind = arg(args, 1, u)?;
            let snap = fetch_snapshot(conn).await?;
            let (d, _) = find_target(&snap, &path)?;
            let iface = if d.nvme {
                "NVMe.Controller"
            } else {
                "Drive.Ata"
            };
            match kind.as_str() {
                "abort" => {
                    let (): () =
                        call_udisks(conn, &d.id, iface, "SmartSelftestAbort", &(empty_opts(),))
                            .await?;
                }
                "short" | "extended" => {
                    let (): () = call_udisks(
                        conn,
                        &d.id,
                        iface,
                        "SmartSelftestStart",
                        &(kind, empty_opts()),
                    )
                    .await?;
                }
                _ => return Err(DiskErr::Refused("short, extended or abort".into())),
            }
            Ok(0)
        }
        "smart-update" => {
            let path = arg(args, 0, "smart-update DRIVE: reads the health data again")?;
            let snap = fetch_snapshot(conn).await?;
            let (d, _) = find_target(&snap, &path)?;
            let iface = if d.nvme {
                "NVMe.Controller"
            } else {
                "Drive.Ata"
            };
            let (): () = call_udisks(conn, &d.id, iface, "SmartUpdate", &(empty_opts(),)).await?;
            Ok(0)
        }
        "attributes" => {
            let path = arg(args, 0, "attributes DRIVE: health details as JSON")?;
            let snap = fetch_snapshot(conn).await?;
            let (d, _) = find_target(&snap, &path)?;
            if d.nvme {
                let (r,): (HashMap<String, OwnedValue>,) = call_udisks(
                    conn,
                    &d.id,
                    "NVMe.Controller",
                    "SmartGetAttributes",
                    &(empty_opts(),),
                )
                .await?;
                let get_opt_u64 = |k: &str| r.get(k).and_then(|v| val_u64(<&Value<'_>>::from(v)));
                let wct = get_opt_u64("wctemp").unwrap_or(0) as i64;
                let cct = get_opt_u64("cctemp").unwrap_or(0) as i64;
                let out = serde_json::json!({
                    "kind": "nvme",
                    "wear": get_opt_u64("percent_used"),
                    "spare": get_opt_u64("avail_spare"),
                    "spareThreshold": get_opt_u64("spare_thresh"),
                    "dataWritten": get_opt_u64("total_data_written"),
                    "dataRead": get_opt_u64("total_data_read"),
                    "powerCycles": get_opt_u64("power_cycles"),
                    "unsafeShutdowns": get_opt_u64("unsafe_shutdowns"),
                    "mediaErrors": get_opt_u64("media_errors"),
                    "errorLogEntries": get_opt_u64("num_err_log_entries"),
                    "warningTemperature": kelvin(wct),
                    "criticalTemperature": kelvin(cct),
                });
                println!("{out}");
            } else {
                type AtaRow = (
                    u8,
                    String,
                    u16,
                    i32,
                    i32,
                    i32,
                    i64,
                    i32,
                    HashMap<String, OwnedValue>,
                );
                let (rows,): (Vec<AtaRow>,) = call_udisks(
                    conn,
                    &d.id,
                    "Drive.Ata",
                    "SmartGetAttributes",
                    &(empty_opts(),),
                )
                .await?;
                let attrs: Vec<serde_json::Value> = rows
                    .into_iter()
                    .map(
                        |(id, name, _flags, value, worst, threshold, pretty, unit, _)| {
                            let label = ATA_NAMES
                                .iter()
                                .find(|(k, _)| *k == name)
                                .map(|(_, lbl)| (*lbl).to_string())
                                .unwrap_or_else(|| {
                                    let replaced = name.replace('-', " ");
                                    let mut chars = replaced.chars();
                                    match chars.next() {
                                        Some(first) => {
                                            first.to_uppercase().collect::<String>()
                                                + chars.as_str()
                                        }
                                        None => String::new(),
                                    }
                                });
                            let failing = threshold > 0 && value > 0 && value <= threshold;
                            serde_json::json!({
                                "id": id,
                                "name": name,
                                "label": label,
                                "value": value,
                                "worst": worst,
                                "threshold": threshold,
                                "pretty": pretty,
                                "unit": unit,
                                "failing": failing,
                            })
                        },
                    )
                    .collect();
                println!(
                    "{}",
                    serde_json::json!({ "kind": "ata", "attributes": attrs })
                );
            }
            Ok(0)
        }
        "loop-setup" => {
            let file_path = arg(args, 0, "loop-setup FILE: a disk image as a drive")?;
            let f = OpenOptions::new()
                .read(true)
                .write(true)
                .open(&file_path)
                .map_err(|e| DiskErr::Other(e.to_string()))?;
            let fd = Fd::from(f.as_fd());
            let (obj,): (OwnedObjectPath,) = call_udisks(
                conn,
                "/org/freedesktop/UDisks2/Manager",
                "Manager",
                "LoopSetup",
                &(fd, empty_opts()),
            )
            .await?;
            println!("{}", obj.as_str());
            Ok(0)
        }
        "loop-delete" => {
            let path = arg(args, 0, "loop-delete BLOCK: detaches a disk image")?;
            let snap = fetch_snapshot(conn).await?;
            let (d, _) = find_target(&snap, &path)?;
            if d.bus != "loop" {
                return Err(DiskErr::Refused("not a disk image".into()));
            }
            let (): () = call_udisks(conn, &d.block, "Loop", "Delete", &(empty_opts(),)).await?;
            Ok(0)
        }
        _ => Err(DiskErr::Usage(
            "usage: caelestia-disks list|watch|ACTION ...".into(),
        )),
    }
}

/// Prints the state when it differs from the last one; false when nobody reads any more.
async fn print_if_new(conn: &zbus::Connection, last: &mut String) -> bool {
    let Ok(snap) = fetch_snapshot(conn).await else {
        return true;
    };
    let line = serde_json::to_string(&snap).unwrap();
    if line == *last {
        return true;
    }
    let mut out = std::io::stdout().lock();
    let ok = writeln!(out, "{line}").is_ok() && out.flush().is_ok();
    drop(out);
    *last = line;
    ok
}

async fn cmd_watch(conn: &zbus::Connection) -> Result<(), DiskErr> {
    let dbus_proxy = zbus::fdo::DBusProxy::new(conn)
        .await
        .map_err(DiskErr::Dbus)?;
    let rule = zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .sender(UD)
        .map_err(DiskErr::Dbus)?
        .build();
    dbus_proxy
        .add_match_rule(rule)
        .await
        .map_err(|e| DiskErr::Dbus(e.into()))?;
    let mut msg_stream = zbus::MessageStream::from(conn);

    let mut last = String::new();
    if !print_if_new(conn, &mut last).await {
        return Ok(());
    }

    let mut sigterm = signal(SignalKind::terminate()).map_err(|e| DiskErr::Other(e.to_string()))?;
    let mut sigint = signal(SignalKind::interrupt()).map_err(|e| DiskErr::Other(e.to_string()))?;
    let mut tick = tokio::time::interval(Duration::from_secs(30));
    tick.tick().await;

    let mut pending = false;
    let debounce = tokio::time::sleep(Duration::from_secs(3600));
    tokio::pin!(debounce);

    loop {
        tokio::select! {
            maybe_msg = msg_stream.next() => {
                let Some(msg) = maybe_msg else { break };
                // The stream also carries the replies to our own questions: only news counts
                if !msg.is_ok_and(|m| m.message_type() == zbus::message::Type::Signal) {
                    continue;
                }
                pending = true;
                debounce.as_mut().reset(tokio::time::Instant::now() + Duration::from_millis(250));
            }
            () = &mut debounce, if pending => {
                pending = false;
                if !print_if_new(conn, &mut last).await {
                    break;
                }
            }
            _ = tick.tick() => {
                if !print_if_new(conn, &mut last).await {
                    break;
                }
            }
            _ = sigterm.recv() => break,
            _ = sigint.recv() => break,
        }
    }

    Ok(())
}

fn format_dbus_err(err: &zbus::Error) -> (String, i32) {
    let raw = err.to_string();
    let code = if raw.contains("NotAuthorized") {
        126
    } else {
        1
    };
    (raw, code)
}

fn self_test() -> Result<(), String> {
    if bstr(b"/dev/nvme0n1\0\0") != "/dev/nvme0n1" {
        return Err("bstr mismatch".into());
    }
    if kelvin(310) != Some(37) || kelvin(0).is_some() {
        return Err("kelvin mismatch".into());
    }
    let gaps = free_space(100 * MIB, &[], "gpt");
    if gaps
        != vec![FreeGap {
            offset: MIB,
            size: 98 * MIB,
        }]
    {
        return Err("free_space mismatch".into());
    }
    let snap = Snapshot {
        drives: vec![DriveEntry {
            id: "/org/freedesktop/UDisks2/drives/sys".into(),
            block: "/org/freedesktop/UDisks2/block_devices/nvme0n1".into(),
            device: "/dev/nvme0n1".into(),
            model: "NVMe".into(),
            vendor: String::new(),
            serial: String::new(),
            revision: String::new(),
            size: 100 * MIB,
            bus: "pci".into(),
            removable: false,
            media: String::new(),
            ejectable: false,
            can_power_off: false,
            rotation: -1,
            table: "gpt".into(),
            nvme: true,
            partitions: vec![],
            free: vec![],
            health: None,
            whole: None,
            system: "/".into(),
            backing_file: None,
            setup_by_uid: None,
        }],
        jobs: vec![],
    };
    if !matches!(
        guard(
            &snap,
            "/org/freedesktop/UDisks2/block_devices/nvme0n1",
            "Format",
            true,
            false
        ),
        Err(DiskErr::Refused(_))
    ) {
        return Err("guard did not refuse system drive".into());
    }
    println!("{}", serde_json::json!({ "selfTest": "ok" }));
    Ok(())
}

/// Entry point used by both the standalone binary and multicall `caelestia-helper`.
/// What must never be cut off halfway, and what to say when somebody shuts down meanwhile.
fn no_shutdown(action: &str) -> Option<&'static str> {
    match action {
        "resize" => Some("Resizing a partition"),
        "format" => Some("Formatting a drive"),
        "repair" => Some("Repairing a filesystem"),
        "take-ownership" => Some("Changing a drive's files"),
        "change-passphrase" => Some("Changing a drive's password"),
        _ => None,
    }
}

/// Shutting down and restarting ask first for as long as the returned lock lives.
async fn hold_shutdown(
    conn: &zbus::Connection,
    why: &str,
) -> zbus::Result<zbus::zvariant::OwnedFd> {
    conn.call_method(
        Some("org.freedesktop.login1"),
        "/org/freedesktop/login1",
        Some("org.freedesktop.login1.Manager"),
        "Inhibit",
        &("shutdown", "Settings", why, "block"),
    )
    .await?
    .body()
    .deserialize()
}

pub fn run(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        if let Err(err) = self_test() {
            eprintln!("self-test failed: {err}");
            return 1;
        }
        return 0;
    }

    let Some(cmd) = args.first().map(String::as_str) else {
        eprintln!("usage: caelestia-disks list|watch|ACTION ...");
        return 2;
    };

    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        eprintln!("caelestia-disks: failed to start async runtime");
        return 1;
    };

    rt.block_on(async {
        let conn = match zbus::Connection::system().await {
            Ok(c) => c,
            Err(err) => {
                eprintln!("{err}");
                return 1;
            }
        };

        let res: Result<i32, DiskErr> = match cmd {
            "list" => match fetch_snapshot(&conn).await {
                Ok(snap) => {
                    println!("{}", serde_json::to_string(&snap).unwrap());
                    Ok(0)
                }
                Err(e) => Err(e),
            },
            "watch" => cmd_watch(&conn).await.map(|()| 0),
            action => {
                // (held until the action is done; without the lock rather than not at all)
                let _lock = match no_shutdown(action) {
                    Some(why) => hold_shutdown(&conn, why).await.ok(),
                    None => None,
                };
                run_action(&conn, action, &args[1..]).await
            }
        };

        match res {
            Ok(code) => code,
            Err(DiskErr::Refused(msg)) => {
                eprintln!("Refused: {msg}");
                2
            }
            Err(DiskErr::Usage(msg)) => {
                eprintln!("usage: {msg}");
                2
            }
            Err(DiskErr::Dbus(err)) => {
                let (msg, code) = format_dbus_err(&err);
                eprintln!("{msg}");
                code
            }
            Err(DiskErr::Other(msg)) => {
                eprintln!("{msg}");
                1
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_fs(uuid: &str, mounts: Vec<&str>) -> FsInfo {
        FsInfo {
            fs_type: "btrfs".into(),
            usage: "filesystem".into(),
            label: String::new(),
            uuid: uuid.into(),
            version: String::new(),
            mounts: mounts.into_iter().map(str::to_string).collect(),
            is_filesystem: true,
            swap_active: false,
            fstab: vec![],
            size: None,
            used: None,
            members: None,
            shared_mounts: None,
        }
    }

    #[test]
    fn a_shutdown_waits_for_what_must_finish() {
        for action in ["resize", "format", "repair"] {
            assert!(no_shutdown(action).is_some());
        }
        assert!(no_shutdown("mount").is_none());
    }

    /// The real lock: cargo test -- --ignored (needs a running session)
    #[tokio::test]
    #[ignore = "takes the real shutdown lock for a moment"]
    async fn lock_is_held_and_given_back() {
        async fn can(conn: &zbus::Connection) -> String {
            conn.call_method(
                Some("org.freedesktop.login1"),
                "/org/freedesktop/login1",
                Some("org.freedesktop.login1.Manager"),
                "CanPowerOff",
                &(),
            )
            .await
            .unwrap()
            .body()
            .deserialize()
            .unwrap()
        }
        let conn = zbus::Connection::system().await.unwrap();
        let before = can(&conn).await;
        let lock = hold_shutdown(&conn, "test").await.unwrap();
        assert_ne!(can(&conn).await, before);
        drop(lock);
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert_eq!(can(&conn).await, before);
    }

    #[test]
    fn bstr_and_kelvin_helpers() {
        assert_eq!(bstr(b"/mnt/data\0\0\0"), "/mnt/data");
        assert_eq!(bstr(b"plain"), "plain");
        assert_eq!(kelvin(300), Some(27));
        assert_eq!(kelvin(0), None);
    }

    #[test]
    fn free_space_aligns_and_accounts_for_gpt_backup() {
        let p = BlockEntry {
            id: "p1".into(),
            device: "/dev/sda1".into(),
            size: 10 * MIB,
            read_only: false,
            fs: mk_fs("", vec![]),
            crypto: None,
            system: String::new(),
            number: Some(1),
            offset: Some(5 * MIB),
            name: None,
            part_type: None,
            type_name: None,
            flag_bits: None,
            part_uuid: None,
            is_container: None,
            is_contained: None,
        };
        let gaps = free_space(30 * MIB, &[p], "gpt");
        assert_eq!(
            gaps,
            vec![
                FreeGap {
                    offset: MIB,
                    size: 4 * MIB
                },
                FreeGap {
                    offset: 15 * MIB,
                    size: 14 * MIB
                }
            ]
        );
    }

    #[test]
    fn share_filesystems_propagates_system_role_and_members() {
        let mut drives = vec![
            DriveEntry {
                id: "d1".into(),
                block: "b1".into(),
                device: "/dev/sda".into(),
                model: String::new(),
                vendor: String::new(),
                serial: String::new(),
                revision: String::new(),
                size: 100 * MIB,
                bus: "sata".into(),
                removable: false,
                media: String::new(),
                ejectable: false,
                can_power_off: false,
                rotation: 0,
                table: "gpt".into(),
                nvme: false,
                partitions: vec![],
                free: vec![],
                health: None,
                whole: Some(BlockEntry {
                    id: "b1".into(),
                    device: "/dev/sda".into(),
                    size: 100 * MIB,
                    read_only: false,
                    fs: mk_fs("same-uuid", vec!["/home"]),
                    crypto: None,
                    system: "/home".into(),
                    number: None,
                    offset: None,
                    name: None,
                    part_type: None,
                    type_name: None,
                    flag_bits: None,
                    part_uuid: None,
                    is_container: None,
                    is_contained: None,
                }),
                system: "/home".into(),
                backing_file: None,
                setup_by_uid: None,
            },
            DriveEntry {
                id: "d2".into(),
                block: "b2".into(),
                device: "/dev/sdb".into(),
                model: String::new(),
                vendor: String::new(),
                serial: String::new(),
                revision: String::new(),
                size: 100 * MIB,
                bus: "sata".into(),
                removable: false,
                media: String::new(),
                ejectable: false,
                can_power_off: false,
                rotation: 0,
                table: "gpt".into(),
                nvme: false,
                partitions: vec![],
                free: vec![],
                health: None,
                whole: Some(BlockEntry {
                    id: "b2".into(),
                    device: "/dev/sdb".into(),
                    size: 100 * MIB,
                    read_only: false,
                    fs: mk_fs("same-uuid", vec![]),
                    crypto: None,
                    system: String::new(),
                    number: None,
                    offset: None,
                    name: None,
                    part_type: None,
                    type_name: None,
                    flag_bits: None,
                    part_uuid: None,
                    is_container: None,
                    is_contained: None,
                }),
                system: String::new(),
                backing_file: None,
                setup_by_uid: None,
            },
        ];

        share_filesystems(&mut drives);
        assert_eq!(drives[1].system, "/home");
        let w2 = drives[1].whole.as_ref().unwrap();
        assert_eq!(
            w2.fs.members.as_deref(),
            Some(&["/dev/sda".to_string()][..])
        );
        assert_eq!(
            w2.fs.shared_mounts.as_deref(),
            Some(&["/home".to_string()][..])
        );
    }

    #[test]
    fn self_test_ok() {
        assert!(self_test().is_ok());
    }
}

#[cfg(test)]
mod seen_tests {
    use super::{Seen, check_label, system_folder};

    #[test]
    fn labels_fit_their_filesystem() {
        assert!(check_label("ext4", "External backup disk").is_err());
        assert!(check_label("ext4", "sixteen-letters-").is_ok());
        assert!(check_label("ext4", "şşşşşşşşş").is_err());
        assert!(check_label("exfat", "şşşşşşşşş").is_ok());
        assert!(check_label("xfs", "thirteen-char").is_err());
        assert!(check_label("btrfs", "External backup disk").is_ok());
    }

    #[test]
    fn system_folders_are_no_mount_points() {
        for d in [
            "/",
            "//",
            "/home",
            "/home/",
            "/usr/share",
            "/etc",
            "/boot/efi",
            "/var/lib/x",
            "/mnt/../etc",
            "/mnt",
        ] {
            assert!(system_folder(d), "{d}");
        }
        for d in [
            "/mnt/Backup",
            "/home/me/Games",
            "/media/x",
            "/usrdata",
            "/data",
            "/var/games",
        ] {
            assert!(!system_folder(d), "{d}");
        }
    }

    #[test]
    fn seen_is_read_from_the_flags() {
        let a = [
            "x".to_string(),
            "--at=1048576".into(),
            "--size=5".into(),
            "--drive=/d".into(),
        ];
        let s = Seen::from_args(&a).ok().unwrap();
        assert_eq!(
            (s.at, s.size, s.drive.as_deref()),
            (Some(1_048_576), Some(5), Some("/d"))
        );
        assert!(Seen::from_args(&["--at=x".to_string()]).is_err());
    }
}
