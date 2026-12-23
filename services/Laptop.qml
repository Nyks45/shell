pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.I18n
import qs.utils

// The laptop itself (written for the ASUS Zenbook S 14 UX5406SA, reading
// generic sysfs where it can): live readings for the Zenbook page and the
// automation in LaptopMonitor (refresh rate, brightness, presence), and the
// page's own settings (laptop.json).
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
    // Smart targeted OLED static-element ("stale item") detection & dimming
    readonly property bool oledStaticDim: saved.oledStaticDim ?? true
    readonly property real oledStaticStrength: saved.oledStaticStrength ?? 0.40
    readonly property int oledStaticDelay: saved.oledStaticDelay ?? 30
    // Windows Studio Effects parity (Intel NPU virtual camera on /dev/video10)
    readonly property bool studioEffects: saved.studioEffects ?? true
    readonly property string studioBlur: saved.studioBlur ?? "standard"
    readonly property bool studioAutoFrame: saved.studioAutoFrame ?? true
    readonly property bool studioEyeContact: saved.studioEyeContact ?? true
    // Brightness follows the ambient light; the offset is learnt from the
    // user's own changes (brightness = curve(lux) + offset)
    readonly property bool autoBrightness: saved.autoBrightness ?? false
    readonly property real autoBrightnessOffset: saved.autoBrightnessOffset ?? 0
    // Presence sensing (the webcam's presence sensor): lock after being away
    // this long, wake the screen on approach, dim it when looking away
    readonly property bool presenceLock: saved.presenceLock ?? false
    readonly property int presenceLockDelay: saved.presenceLockDelay ?? 60
    readonly property bool presenceWake: saved.presenceWake ?? false
    readonly property bool presenceDim: saved.presenceDim ?? false
    // How much looking away lowers the brightness: a fraction, 1 = screen off
    readonly property real presenceDimAmount: saved.presenceDimAmount ?? 0.65
    // Seconds of looking away (and no input) before dimming
    readonly property int presenceDimDelay: saved.presenceDimDelay ?? 10
    // Seconds the sensor must miss you before you count as gone (a short
    // dropout, leaning back, shouldn't count)
    readonly property int presenceGoneDelay: saved.presenceGoneDelay ?? 3
    // Screen off (no lock) once away, on again when back
    readonly property bool presenceAwayOff: saved.presenceAwayOff ?? false
    // Battery saver (BatterySaver) by itself from this level (%) down
    readonly property bool batterySaverAuto: saved.batterySaverAuto ?? true
    readonly property int batterySaverLevel: saved.batterySaverLevel ?? 20

    function set(key: string, value: var): void {
        const next = Object.assign({}, saved);
        next[key] = value;
        saved = next;
        settingsFile.setText(JSON.stringify(saved, null, 4) + "\n");
    }

    // --- static ---------------------------------------------------------------
    property string model
    readonly property string bios: SysInfo.firmware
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
    // The GPU and NPU (lnl-pmt-temp: Lunar Lake telemetry as hwmon "lnl_pmt")
    property real gpuTemp: 0
    property real npuTemp: 0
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

    // Presence sensor: present, facing the screen (attention), distance (mm)
    property bool presenceAvailable
    property bool presenceAccess
    property string presenceError
    property bool present
    property bool attention
    property int distance: -1
    readonly property bool presenceRunning: presenceProc.running
    // Nothing to find out: someone is typing or touching, or a video keeps the screen on (LaptopMonitor). The sensor is
    // off then, and with it the webcam and the USB controller; whoever types counts as here and looking.
    property bool presenceRest

    onPresenceRestChanged: {
        if (!presenceProc.running)
            return;
        presenceProc.write(presenceRest ? "off\n" : "on\n");
        if (presenceRest) {
            present = true;
            attention = true;
        }
    }
    readonly property bool presenceWanted: presenceAccess && (active || (!BatterySaver.active && (presenceLock || presenceAwayOff || presenceWake || presenceDim)))
    // Live status from caelestia-studio-effects
    property bool studioEffectsRunning: false
    property bool studioEffectsStreaming: false
    property string studioEffectsDevice: ""
    property real studioEffectsFps: 0
    property string studioEffectsError: ""

    function probePresence(): void {
        if (!presenceProbe.running)
            presenceProbe.running = true;
    }

    // The light sensor on its own while automatic brightness needs it (the
    // page's readings cover it while the page is open)
    property string alsPath
    // The light sensor also tells the light's colour (ScreenTone's room white)
    property bool hasColourSensor
    property real alsScale: 1

    function setKbd(level: int): void {
        kbdLevel = Math.max(0, Math.min(kbdMax || 3, level));
        Quickshell.execDetached(["brightnessctl", "-q", "-d", "asus::kbd_backlight", "set", String(kbdLevel)]);
    }

    // The camera switch (F10, the page): no password (org.caelestia.shell.camera)
    property bool cameraBusy

    // F10: follow the keyboard controller's camera state (it flips it, and the
    // F10 light with it); the page's switch sets on or off itself
    function toggleCamera(): void {
        if (cameraBusy)
            return;
        cameraBusy = true;
        Admin.camera(["sync"], Tr.tr("Turn the camera on or off"), (ok, output) => {
            cameraBusy = false;
            if (ok) {
                const off = output.includes("camera: off");
                root.cameraEnabled = !off;
                Toaster.toast(off ? Tr.tr("Camera off") : Tr.tr("Camera on"), off ? Tr.tr("No app can use the webcam or the IR camera") : Tr.tr("Apps can use the webcam again"), off ? "videocam_off" : "videocam");
            }
            root.refresh();
        });
    }

    // The screen switch (F7, which sends Super+P), like Windows' Win+P: each
    // press moves to the next of extend, duplicate, second screen only and
    // built-in screen only. Live only (monitor rules through Lua); a reload or
    // the next login returns to the saved arrangement.
    function switchDisplay(): void {
        if (!displayProbe.running)
            displayProbe.running = true;
    }

    function nextDisplayMode(text: string): void {
        let mons;
        try {
            mons = JSON.parse(text);
        } catch (e) {
            return;
        }
        const internal = mons.find(m => /^(eDP|LVDS|DSI)/.test(m.name));
        const ext = mons.filter(m => m !== internal);
        if (!internal || ext.length === 0) {
            Toaster.toast(Tr.tr("Screen switch"), Tr.tr("Only the built-in screen is connected"), "desktop_windows");
            return;
        }
        const live = m => !m.disabled && m.width > 0;
        const mirrored = ext.some(m => live(m) && m.mirrorOf && m.mirrorOf !== "none");
        const cur = !live(internal) ? "second" : !ext.some(live) ? "pc" : mirrored ? "duplicate" : "extend";
        const order = ["extend", "duplicate", "second", "pc"];
        const next = order[(order.indexOf(cur) + 1) % order.length];
        // a monitor as it is now, or its saved (else preferred) mode if it's off
        const on = (m, mirror) => {
            const known = HyprSettings.saved.monitors?.[m.name];
            const changes = live(m) && !(m.mirrorOf && m.mirrorOf !== "none") ? {
                mode: `${m.width}x${m.height}@${m.refreshRate.toFixed(3)}`,
                position: `${m.x}x${m.y}`,
                scale: m.scale || 1
            } : known ? {} : {
                mode: "preferred",
                position: "auto"
            };
            return `hl.monitor(${HyprSettings.liveMonitorRule(m, Object.assign(changes, {
                    disabled: false,
                    mirror
                }))})`;
        };
        // (the same output as in "on": by name and by description are two rules)
        const off = m => `hl.monitor(${HyprSettings.liveMonitorRule(m, {
                disabled: true
            })})`;
        let rules;
        if (next === "extend")
            rules = [on(internal), ...ext.map(m => on(m, ""))];
        else if (next === "duplicate")
            rules = [on(internal), ...ext.map(m => on(m, internal.name))];
        else if (next === "second")
            rules = [...ext.map(m => on(m, "")), off(internal)];
        else
            rules = [on(internal), ...ext.map(off)];
        Hypr.dispatch(`function() ${rules.join("; ")} end`);
        const names = {
            extend: [Tr.tr("Extend"), Tr.tr("One desktop across both screens"), "desktop_windows"],
            duplicate: [Tr.tr("Duplicate"), Tr.tr("The same picture on both screens"), "screen_share"],
            second: [Tr.tr("Second screen only"), Tr.tr("The built-in screen is off"), "tv"],
            pc: [Tr.tr("Built-in screen only"), Tr.tr("The other screens are off"), "laptop"]
        };
        Toaster.toast(names[next][0], names[next][1] + " · " + Tr.tr("press again for the next"), names[next][2]);
    }

    Process {
        id: displayProbe

        command: ["hyprctl", "monitors", "all", "-j"]
        stdout: StdioCollector {
            onStreamFinished: root.nextDisplayMode(text)
        }
    }

    IpcHandler {
        // qs -c caelestia ipc call laptop toggleCamera
        function toggleCamera(): void {
            root.toggleCamera();
        }

        // qs -c caelestia ipc call laptop switchDisplay
        function switchDisplay(): void {
            root.switchDisplay();
        }

        target: "laptop"
    }

    function refresh(): void {
        if (!liveProc.running)
            liveProc.running = true;
    }

    Component.onCompleted: root.refresh()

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
  elif [ "$n" = lnl_pmt ]; then echo gputemp=$(cat $h/temp1_input); echo nputemp=$(cat $h/temp3_input)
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
  [ "$(cat $d/idVendor 2>/dev/null):$(cat $d/idProduct 2>/dev/null)" = 3277:0059 ] || continue
  a=0; [ "$(cat $d/authorized)" = 1 ] && for i in $d:1.*; do [ "$(cat $i/bInterfaceClass)" = 0e ] && [ "$(cat $i/authorized)" = 1 ] && a=1; done
  echo camera=$a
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
                    case "gputemp":
                        root.gpuTemp = n / 1000;
                        break;
                    case "nputemp":
                        root.npuTemp = n / 1000;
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
        id: presenceProbe

        running: true
        command: [`${Paths.libdir}/caelestia-presence`, "probe"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const r = JSON.parse(text);
                    root.presenceAvailable = r.available === true;
                    root.presenceAccess = r.access === true;
                } catch (e) {
                    root.presenceAvailable = false;
                    root.presenceAccess = false;
                }
            }
        }
    }

    // (re-check access when the page opens: the udev rule may be new)
    onActiveChanged: if (active && !presenceAccess)
        probePresence()

    // The sensor has said something since it started: what it says counts
    property bool presenceHeard

    // The helper ended by itself (the sensor leaves the USB bus for a moment after sleep): again
    // a little later, less often while it keeps failing
    Timer {
        id: presencePause

        interval: 2000
    }

    Process {
        id: presenceProc

        property real startedAt

        running: root.presenceWanted && !presencePause.running
        // stdin stays open: the helper stops the sensor when it closes
        stdinEnabled: true
        command: [`${Paths.libdir}/caelestia-presence`, "watch"]
        stdout: SplitParser {
            onRead: line => {
                let r;
                try {
                    r = JSON.parse(line);
                } catch (e) {
                    return;
                }
                if (r.error) {
                    root.presenceError = r.error;
                    return;
                }
                root.presenceError = "";
                if (root.presenceRest)
                    return; // sent before it went off
                root.present = r.present === true;
                root.attention = r.attention === true;
                root.distance = r.distance ?? -1;
                root.presenceHeard = true;
            }
        }
        onStarted: {
            startedAt = Date.now();
            if (root.presenceRest) {
                write("off\n");
                root.present = true;
                root.attention = true;
            }
        }
        onExited: {
            if (!root.presenceWanted)
                return;
            presencePause.interval = Date.now() - startedAt > 60000 ? 2000 : Math.min(presencePause.interval * 2, 300000);
            presencePause.restart();
        }
        onRunningChanged: if (!running) {
            root.presenceHeard = false;
            root.present = false;
            root.attention = false;
            root.distance = -1;
        }
    }

    property bool alsWanted: true

    Process {
        running: (root.autoBrightness || root.active || (root.saved.roomWhite ?? false)) && root.alsPath === ""
        command: ["sh", "-c", "for i in /sys/bus/iio/devices/iio:device*; do [ \"$(cat $i/name 2>/dev/null)\" = als ] && [ -r $i/in_illuminance_raw ] && echo $i $(cat $i/in_illuminance_scale 2>/dev/null || echo 1) $([ -r $i/in_colortemp_raw ] && echo colour) && break; done"]
        stdout: StdioCollector {
            onStreamFinished: {
                const [path, scale, colour] = text.trim().split(" ");
                root.hasColourSensor = colour === "colour";
                root.alsPath = path ?? "";
                root.alsScale = Number(scale) || 1;
            }
        }
    }

    FileView {
        id: alsFile

        path: root.alsPath && root.autoBrightness && root.alsWanted && !root.active ? `${root.alsPath}/in_illuminance_raw` : ""
        printErrors: false
        onLoaded: {
            const raw = Number(text().trim());
            if (Number.isFinite(raw))
                root.lux = raw * root.alsScale;
        }
    }

    Timer {
        running: alsFile.path !== ""
        interval: 1500
        repeat: true
        onTriggered: alsFile.reload()
    }

    FileView {
        path: root.active ? "/sys/class/dmi/id/product_name" : ""
        printErrors: false
        onLoaded: root.model = text().trim().replace(/_([A-Z0-9]+)$/, "")
    }

    FileView {
        path: root.active ? "/proc/cpuinfo" : ""
        printErrors: false
        onLoaded: {
            const m = text().match(/^model name\s*:\s*(.+)$/m);
            if (m)
                root.cpu = m[1].replace(/\(R\)|\(TM\)/g, "").replace(/\s+/g, " ").trim();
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
                console.warn(`laptop.json can't be read (${e.message}): kept as laptop.json.broken`);
                Quickshell.execDetached(["cp", settingsFile.path, `${settingsFile.path}.broken`]);
                root.saved = {};
            }
            root.loaded = true;
        }
        onLoadFailed: root.loaded = true
    }
}
