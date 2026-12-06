//! OpenRGB SDK protocol 3 client (localhost:6742).

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

use serde::Serialize;

pub const MODE_HAS_SPEED: u32 = 1;
pub const MODE_HAS_BRIGHTNESS: u32 = 16;
pub const MODE_PER_LED: u32 = 32;
#[allow(dead_code)]
pub const MODE_SPECIFIC: u32 = 64;
#[allow(dead_code)]
pub const MODE_RANDOM: u32 = 128;
pub const MODE_MANUAL_SAVE: u32 = 256;

#[allow(dead_code)]
pub const COLOR_NONE: u32 = 0;
pub const COLOR_PER_LED: u32 = 1;
pub const COLOR_MODE_SPECIFIC: u32 = 2;
pub const COLOR_RANDOM: u32 = 3;

const PROTO_TARGET: u32 = 3;

#[derive(Debug, Clone)]
pub struct RawMode {
    pub index: i32,
    pub name: String,
    pub value: i32,
    pub flags: u32,
    pub speed_min: u32,
    pub speed_max: u32,
    pub brightness_min: u32,
    pub brightness_max: u32,
    pub colors_min: u32,
    pub colors_max: u32,
    pub speed: u32,
    pub brightness: u32,
    pub direction: u32,
    pub color_mode: u32,
    pub colors: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct RawZone {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: i32,
    #[serde(rename = "ledsMin")]
    pub leds_min: u32,
    #[serde(rename = "ledsMax")]
    pub leds_max: u32,
    pub leds: u32,
}

#[derive(Debug, Clone)]
pub struct RawController {
    pub index: u32,
    pub kind: i32,
    pub name: String,
    pub vendor: String,
    pub description: String,
    #[allow(dead_code)]
    pub version: String,
    pub serial: String,
    #[allow(dead_code)]
    pub location: String,
    pub active_mode: i32,
    pub modes: Vec<RawMode>,
    pub zones: Vec<RawZone>,
    pub leds: Vec<String>,
    pub colors: Vec<String>,
}

pub fn device_id(c: &RawController) -> String {
    if c.serial.is_empty() {
        c.name.clone()
    } else {
        format!("{}|{}", c.name, c.serial)
    }
}

pub fn device_type_name(t: i32) -> &'static str {
    match t {
        0 => "motherboard",
        1 => "memory",
        2 => "graphics card",
        3 => "cooler",
        4 => "led strip",
        5 => "keyboard",
        6 => "mouse",
        7 => "mouse mat",
        8 => "headset",
        9 => "headset stand",
        10 => "gamepad",
        11 => "light",
        12 => "speaker",
        13 => "virtual",
        14 => "storage",
        15 => "case",
        16 => "microphone",
        17 => "accessory",
        18 => "keypad",
        _ => "device",
    }
}

pub fn parse_hex_rgb(hexstr: &str) -> Result<[u8; 4], String> {
    let h = hexstr.trim().trim_start_matches('#');
    if h.len() != 6 || !h.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("not a colour".to_string());
    }
    let r = u8::from_str_radix(&h[0..2], 16).map_err(|e| e.to_string())?;
    let g = u8::from_str_radix(&h[2..4], 16).map_err(|e| e.to_string())?;
    let b = u8::from_str_radix(&h[4..6], 16).map_err(|e| e.to_string())?;
    Ok([r, g, b, 0])
}

pub fn serialize_mode(m: &RawMode, proto: u32) -> Result<Vec<u8>, String> {
    let mut d = Vec::with_capacity(64);
    let mut name_bytes = m.name.as_bytes().to_vec();
    name_bytes.push(0);
    let len_u16 = u16::try_from(name_bytes.len()).map_err(|_| "mode name too long".to_string())?;
    d.extend_from_slice(&len_u16.to_le_bytes());
    d.extend_from_slice(&name_bytes);
    d.extend_from_slice(&m.value.to_le_bytes());
    d.extend_from_slice(&m.flags.to_le_bytes());
    d.extend_from_slice(&m.speed_min.to_le_bytes());
    d.extend_from_slice(&m.speed_max.to_le_bytes());
    if proto >= 3 {
        d.extend_from_slice(&m.brightness_min.to_le_bytes());
        d.extend_from_slice(&m.brightness_max.to_le_bytes());
    }
    d.extend_from_slice(&m.colors_min.to_le_bytes());
    d.extend_from_slice(&m.colors_max.to_le_bytes());
    d.extend_from_slice(&m.speed.to_le_bytes());
    if proto >= 3 {
        d.extend_from_slice(&m.brightness.to_le_bytes());
    }
    d.extend_from_slice(&m.direction.to_le_bytes());
    d.extend_from_slice(&m.color_mode.to_le_bytes());
    let num_colors = u16::try_from(m.colors.len()).map_err(|_| "too many colors".to_string())?;
    d.extend_from_slice(&num_colors.to_le_bytes());
    for c in &m.colors {
        d.extend_from_slice(&parse_hex_rgb(c)?);
    }
    Ok(d)
}

pub struct Parser<'a> {
    d: &'a [u8],
    p: usize,
    v: u32,
}

impl<'a> Parser<'a> {
    pub fn new(d: &'a [u8], proto: u32) -> Self {
        Self { d, p: 0, v: proto }
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        let end = self.p.checked_add(n).ok_or_else(|| "packet overflow".to_string())?;
        if end > self.d.len() {
            return Err("truncated OpenRGB packet".to_string());
        }
        let slice = &self.d[self.p..end];
        self.p = end;
        Ok(slice)
    }

    fn u32(&mut self) -> Result<u32, String> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn i32(&mut self) -> Result<i32, String> {
        let b = self.take(4)?;
        Ok(i32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn u16(&mut self) -> Result<u16, String> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn s(&mut self) -> Result<String, String> {
        let n = self.u16()? as usize;
        let b = self.take(n)?;
        let trimmed = match b.iter().rposition(|&x| x != 0) {
            Some(idx) => &b[..=idx],
            None => &[],
        };
        Ok(String::from_utf8_lossy(trimmed).into_owned())
    }

    fn color(&mut self) -> Result<String, String> {
        let b = self.take(4)?;
        Ok(format!("{:02x}{:02x}{:02x}", b[0], b[1], b[2]))
    }

    pub fn controller(&mut self, index: u32) -> Result<RawController, String> {
        let _total = self.u32()?;
        let kind = self.i32()?;
        let name = self.s()?;
        let vendor = if self.v >= 1 { self.s()? } else { String::new() };
        let description = self.s()?;
        let version = self.s()?;
        let serial = self.s()?;
        let location = self.s()?;
        let nm = self.u16()? as usize;
        let active_mode = self.i32()?;
        let mut modes = Vec::with_capacity(nm);
        for i in 0..nm {
            let mname = self.s()?;
            let value = self.i32()?;
            let flags = self.u32()?;
            let speed_min = self.u32()?;
            let speed_max = self.u32()?;
            let (brightness_min, brightness_max) = if self.v >= 3 {
                (self.u32()?, self.u32()?)
            } else {
                (0, 0)
            };
            let colors_min = self.u32()?;
            let colors_max = self.u32()?;
            let speed = self.u32()?;
            let brightness = if self.v >= 3 { self.u32()? } else { 0 };
            let direction = self.u32()?;
            let color_mode = self.u32()?;
            let nc = self.u16()? as usize;
            let mut colors = Vec::with_capacity(nc);
            for _ in 0..nc {
                colors.push(self.color()?);
            }
            modes.push(RawMode {
                index: i32::try_from(i).map_err(|_| "too many modes".to_string())?,
                name: mname,
                value,
                flags,
                speed_min,
                speed_max,
                brightness_min,
                brightness_max,
                colors_min,
                colors_max,
                speed,
                brightness,
                direction,
                color_mode,
                colors,
            });
        }
        let nz = self.u16()? as usize;
        let mut zones = Vec::with_capacity(nz);
        for _ in 0..nz {
            let zname = self.s()?;
            let ztype = self.i32()?;
            let leds_min = self.u32()?;
            let leds_max = self.u32()?;
            let leds = self.u32()?;
            if self.u16()? != 0 {
                let h = self.u32()? as usize;
                let w = self.u32()? as usize;
                let skip = h
                    .checked_mul(w)
                    .and_then(|x| x.checked_mul(4))
                    .ok_or_else(|| "matrix overflow".to_string())?;
                self.take(skip)?;
            }
            zones.push(RawZone {
                name: zname,
                kind: ztype,
                leds_min,
                leds_max,
                leds,
            });
        }
        let nl = self.u16()? as usize;
        let mut leds = Vec::with_capacity(nl);
        for _ in 0..nl {
            leds.push(self.s()?);
            let _val = self.u32()?;
        }
        let nc = self.u16()? as usize;
        let mut colors = Vec::with_capacity(nc);
        for _ in 0..nc {
            colors.push(self.color()?);
        }
        Ok(RawController {
            index,
            kind,
            name,
            vendor,
            description,
            version,
            serial,
            location,
            active_mode,
            modes,
            zones,
            leds,
            colors,
        })
    }
}

pub struct Sdk {
    stream: TcpStream,
    pub proto: u32,
}

impl Sdk {
    pub fn connect_once(timeout: Duration) -> Result<Self, String> {
        let addr: SocketAddr = "127.0.0.1:6742".parse().expect("static addr");
        let stream = TcpStream::connect_timeout(&addr, timeout).map_err(|e| e.to_string())?;
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(timeout));
        let mut sdk = Self {
            stream,
            proto: PROTO_TARGET,
        };
        sdk.send(0, 50, b"Caelestia Settings\0")?;
        sdk.send(0, 40, &PROTO_TARGET.to_le_bytes())?;
        let (_, _, data) = sdk.recv()?;
        if data.len() < 4 {
            return Err("invalid protocol reply".to_string());
        }
        let server_proto = u32::from_le_bytes([data[0], data[1], data[2], data[3]]);
        sdk.proto = PROTO_TARGET.min(server_proto);
        Ok(sdk)
    }

    pub fn send(&mut self, dev: u32, cmd: u32, data: &[u8]) -> Result<(), String> {
        let size = u32::try_from(data.len()).map_err(|_| "payload too large".to_string())?;
        let mut pkt = Vec::with_capacity(16 + data.len());
        pkt.extend_from_slice(b"ORGB");
        pkt.extend_from_slice(&dev.to_le_bytes());
        pkt.extend_from_slice(&cmd.to_le_bytes());
        pkt.extend_from_slice(&size.to_le_bytes());
        pkt.extend_from_slice(data);
        self.stream.write_all(&pkt).map_err(|e| e.to_string())
    }

    pub fn recv(&mut self) -> Result<(u32, u32, Vec<u8>), String> {
        loop {
            let mut hdr = [0u8; 16];
            self.stream.read_exact(&mut hdr).map_err(|e| e.to_string())?;
            if &hdr[..4] != b"ORGB" {
                return Err("not OpenRGB".to_string());
            }
            let dev = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
            let cmd = u32::from_le_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]);
            let size = u32::from_le_bytes([hdr[12], hdr[13], hdr[14], hdr[15]]) as usize;
            if size > 64 * 1024 * 1024 {
                return Err("OpenRGB packet too large".to_string());
            }
            let mut data = vec![0u8; size];
            if size > 0 {
                self.stream.read_exact(&mut data).map_err(|e| e.to_string())?;
            }
            if !(100..150).contains(&cmd) {
                return Ok((dev, cmd, data));
            }
        }
    }

    pub fn count(&mut self) -> Result<u32, String> {
        self.send(0, 0, &[])?;
        let (_, _, data) = self.recv()?;
        if data.len() < 4 {
            return Err("truncated controller count".to_string());
        }
        Ok(u32::from_le_bytes([data[0], data[1], data[2], data[3]]))
    }

    pub fn controller(&mut self, i: u32) -> Result<RawController, String> {
        self.send(i, 1, &self.proto.to_le_bytes())?;
        let (_, _, data) = self.recv()?;
        Parser::new(&data, self.proto).controller(i)
    }

    pub fn controllers(&mut self) -> Result<Vec<RawController>, String> {
        let n = self.count()?;
        let mut out = Vec::with_capacity(n as usize);
        for i in 0..n {
            out.push(self.controller(i)?);
        }
        Ok(out)
    }

    pub fn update_mode(&mut self, dev: u32, m: &RawMode, save: bool) -> Result<(), String> {
        let mb = serialize_mode(m, self.proto)?;
        let mut body = Vec::with_capacity(4 + mb.len());
        body.extend_from_slice(&m.index.to_le_bytes());
        body.extend_from_slice(&mb);
        let total = u32::try_from(body.len() + 4).map_err(|_| "payload too large".to_string())?;
        let mut pkt = Vec::with_capacity(4 + body.len());
        pkt.extend_from_slice(&total.to_le_bytes());
        pkt.extend_from_slice(&body);
        self.send(dev, if save { 1102 } else { 1101 }, &pkt)
    }

    pub fn update_leds(&mut self, dev: u32, colors: &[String]) -> Result<(), String> {
        let n = u16::try_from(colors.len()).map_err(|_| "too many LEDs".to_string())?;
        let mut body = Vec::with_capacity(2 + colors.len() * 4);
        body.extend_from_slice(&n.to_le_bytes());
        for c in colors {
            body.extend_from_slice(&parse_hex_rgb(c)?);
        }
        let total = u32::try_from(body.len() + 4).map_err(|_| "payload too large".to_string())?;
        let mut pkt = Vec::with_capacity(4 + body.len());
        pkt.extend_from_slice(&total.to_le_bytes());
        pkt.extend_from_slice(&body);
        self.send(dev, 1050, &pkt)
    }
}
