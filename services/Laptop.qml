pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.I18n
import qs.utils

// The laptop itself (written for the ASUS Zenbook S 14 UX5406SA, reading
// generic sysfs where it can): live readings for the Zenbook page and the
// battery/OLED automation, and the page's own settings (laptop.json).
//
// Readings run only while something uses them: `users` counts the pages
// showing them (use()/release()).
Singleton {
    id: root

    // --- settings (~/.config/caelestia/laptop.json) ---------------------------
    property var saved: ({})
    // Read (or found missing: the defaults apply)
    property bool loaded
    // 60 Hz on battery, the panel's own rate (120 Hz) on the charger
    readonly property bool dynamicRefresh: saved.dynamicRefresh ?? true

    function set(key: string, value: var): void {
        const next = Object.assign({}, saved);
        next[key] = value;
        saved = next;
        settingsFile.setText(JSON.stringify(saved, null, 4) + "\n");
    }

    // --- static ---------------------------------------------------------------
    property string model
    property string bios
    property string cpu

    // --- live -----------------------------------------------------------------
    property int users: 0
    readonly property bool active: users > 0

    function use(): void {
        users++;
    }

    function release(): void {
        users = Math.max(0, users - 1);
    }

    property int kbdLevel: -1
    property int kbdMax: 0
    // RPM per fan ({label, rpm}), the CPU package temperature (°C)
    property var fans: []
    property real cpuTemp: 0
    // Battery (Wh, W, %)
    property real energyFull: 0
    property real energyDesign: 0
    property real energyNow: 0
    property real powerNow: 0
    property string batteryStatus
    property int cycles: -1
    property int chargeLimit: 0
    readonly property real health: energyDesign > 0 ? Math.min(1, energyFull / energyDesign) : 0
    property bool acOnline
    // The USB-C source charging the laptop: watts it supplies now (0: none)
    property real chargerWatts: 0
    // The webcam (USB 3277:0059: camera, IR camera and presence sensor)
    property bool cameraPresent
    property bool cameraEnabled
    // Ambient light (the sensor hub's ALS: needs ASUS's ISH firmware)
    property bool hasAls
    property real lux: -1

    function setKbd(level: int): void {
        kbdLevel = Math.max(0, Math.min(kbdMax || 3, level));
        Quickshell.execDetached(["brightnessctl", "-q", "-d", "asus::kbd_backlight", "set", String(kbdLevel)]);
    }

    function refresh(): void {
        if (!liveProc.running)
            liveProc.running = true;
    }

    Timer {
        running: root.active
        interval: 2000
        repeat: true
        triggeredOnStart: true
        onTriggered: root.refresh()
    }

    // One process for every reading: key=value lines
    Process {
        id: liveProc

        command: ["sh", "-c", `
k=/sys/class/leds/asus::kbd_backlight
[ -r $k/brightness ] && echo kbd=$(cat $k/brightness) && echo kbdmax=$(cat $k/max_brightness)
for h in /sys/class/hwmon/hwmon*; do
  n=$(cat $h/name 2>/dev/null)
  if [ "$n" = asus ]; then
    for f in $h/fan*_input; do [ -r "$f" ] || continue; l=\${f%_input}_label; echo "fan=$(cat $l 2>/dev/null || basename \${f%_input}):$(cat $f)"; done
  elif [ "$n" = coretemp ]; then echo cputemp=$(cat $h/temp1_input)
  fi
done
for b in /sys/class/power_supply/BAT*; do
  [ -d "$b" ] || continue
  echo efull=$(cat $b/energy_full 2>/dev/null); echo edesign=$(cat $b/energy_full_design 2>/dev/null)
  echo enow=$(cat $b/energy_now 2>/dev/null); echo pnow=$(cat $b/power_now 2>/dev/null)
  echo bstatus=$(cat $b/status 2>/dev/null); echo cycles=$(cat $b/cycle_count 2>/dev/null)
  echo limit=$(cat $b/charge_control_end_threshold 2>/dev/null)
  break
done
for a in /sys/class/power_supply/AC*; do [ -r $a/online ] && echo ac=$(cat $a/online); done
w=0
for u in /sys/class/power_supply/ucsi-source-psy-*; do
  [ "$(cat $u/online 2>/dev/null)" = 1 ] || continue
  v=$(cat $u/voltage_now 2>/dev/null); c=$(cat $u/current_now 2>/dev/null); [ -n "$c" ] || c=$(cat $u/current_max 2>/dev/null)
  [ -n "$v" ] && [ -n "$c" ] && w=$(( v / 1000 * (c / 1000) / 1000 ))
done
echo charger=$w
for d in /sys/bus/usb/devices/*; do
  [ "$(cat $d/idVendor 2>/dev/null):$(cat $d/idProduct 2>/dev/null)" = 3277:0059 ] && echo camera=$(cat $d/authorized)
done
for i in /sys/bus/iio/devices/iio:device*; do
  [ "$(cat $i/name 2>/dev/null)" = als ] || continue
  r=$(cat $i/in_illuminance_raw 2>/dev/null || cat $i/in_intensity_both_raw 2>/dev/null); s=$(cat $i/in_illuminance_scale 2>/dev/null || echo 1)
  echo "als=$r $s"
done
`]
        stdout: StdioCollector {
            onStreamFinished: {
                const fans = [];
                let camera = null, als = null;
                for (const line of text.split("\n")) {
                    const eq = line.indexOf("=");
                    if (eq < 0)
                        continue;
                    const k = line.slice(0, eq), v = line.slice(eq + 1).trim();
                    const n = Number(v);
                    switch (k) {
                    case "kbd":
                        root.kbdLevel = n;
                        break;
                    case "kbdmax":
                        root.kbdMax = n;
                        break;
                    case "fan":
                        {
                            const c = v.lastIndexOf(":");
                            fans.push({
                                label: v.slice(0, c),
                                rpm: Number(v.slice(c + 1))
                            });
                            break;
                        }
                    case "cputemp":
                        root.cpuTemp = n / 1000;
                        break;
                    case "efull":
                        root.energyFull = n / 1e6;
                        break;
                    case "edesign":
                        root.energyDesign = n / 1e6;
                        break;
                    case "enow":
                        root.energyNow = n / 1e6;
                        break;
                    case "pnow":
                        root.powerNow = n / 1e6;
                        break;
                    case "bstatus":
                        root.batteryStatus = v;
                        break;
                    case "cycles":
                        root.cycles = v === "" ? -1 : n;
                        break;
                    case "limit":
                        root.chargeLimit = v === "" ? 0 : n;
                        break;
                    case "ac":
                        root.acOnline = v === "1";
                        break;
                    case "charger":
                        root.chargerWatts = n;
                        break;
                    case "camera":
                        camera = v === "1";
                        break;
                    case "als":
                        {
                            const [raw, scale] = v.split(" ").map(Number);
                            als = Number.isFinite(raw) ? raw * (Number.isFinite(scale) ? scale : 1) : -1;
                            break;
                        }
                    }
                }
                root.fans = fans;
                root.cameraPresent = camera !== null;
                root.cameraEnabled = camera === true;
                root.hasAls = als !== null;
                root.lux = als ?? -1;
            }
        }
    }

    Process {
        running: true
        command: ["sh", "-c", "cat /sys/class/dmi/id/product_name /sys/class/dmi/id/bios_version; grep -m1 'model name' /proc/cpuinfo | cut -d: -f2"]
        stdout: StdioCollector {
            onStreamFinished: {
                const l = text.split("\n").map(s => s.trim());
                // "ASUS Zenbook S 14 UX5406SA_UX5406SA" -> "ASUS Zenbook S 14 UX5406SA"
                root.model = (l[0] ?? "").replace(/_([A-Z0-9]+)$/, "");
                root.bios = l[1] ?? "";
                root.cpu = (l[2] ?? "").replace(/\(R\)|\(TM\)/g, "").replace(/\s+/g, " ").trim();
            }
        }
    }

    FileView {
        id: settingsFile

        path: `${Paths.config}/laptop.json`
        printErrors: false
        onLoaded: {
            try {
                root.saved = JSON.parse(text()) ?? {};
            } catch (e) {
                root.saved = {};
            }
            root.loaded = true;
        }
        onLoadFailed: root.loaded = true
    }
}
