pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia.Config
import Caelestia.Services
import qs.components.misc
import qs.services

Singleton {
    id: root

    property list<var> ddcMonitors: []
    readonly property var ddcMonitorMap: {
        const map = {};
        for (const m of ddcMonitors)
            map[m.connector] = m;
        return map;
    }
    readonly property list<Monitor> monitors: variants.instances
    property bool appleDisplayPresent: false

    function getMonitorForScreen(screen: ShellScreen): var {
        return monitors.find(m => m.modelData === screen);
    }

    function getMonitor(query: string): var {
        if (query === "active") {
            // Hyprland's per-monitor focus flag can go stale (e.g. after a config
            // reload with a single screen, no new focus event arrives): fall back
            // to the focused monitor's name, then to the only screen
            return monitors.find(m => Hypr.monitorFor(m.modelData)?.focused)
                ?? monitors.find(m => m.modelData.name === Hypr.focusedMonitor?.name)
                ?? (monitors.length === 1 ? monitors[0] : monitors.find(m => m.hasBacklight));
        }

        if (query.startsWith("model:")) {
            const model = query.slice(6);
            return monitors.find(m => m.modelData.model === model);
        }

        if (query.startsWith("serial:")) {
            const serial = query.slice(7);
            return monitors.find(m => m.modelData.serialNumber === serial);
        }

        if (query.startsWith("id:")) {
            const id = parseInt(query.slice(3), 10);
            return monitors.find(m => Hypr.monitorFor(m.modelData)?.id === id);
        }

        return monitors.find(m => m.modelData.name === query);
    }

    function increaseBrightness(): void {
        const monitor = getMonitor("active");
        if (monitor?.available)
            monitor.setBrightness(monitor.brightness + GlobalConfig.services.brightnessIncrement);
    }

    function decreaseBrightness(): void {
        const monitor = getMonitor("active");
        if (monitor?.available)
            monitor.setBrightness(monitor.brightness - GlobalConfig.services.brightnessIncrement);
    }

    onMonitorsChanged: {
        ddcMonitors = [];
        if (monitors.some(m => !m.hasBacklight))
            ddcProc.running = true;
    }

    Variants {
        id: variants

        model: Quickshell.screens // Don't respect excluded screens cause ipc

        Monitor {}
    }

    Process {
        running: true
        command: ["sh", "-c", "asdbctl get"] // To avoid warnings if asdbctl is not installed
        stdout: StdioCollector {
            onStreamFinished: root.appleDisplayPresent = text.trim().length > 0
        }
    }

    Process {
        id: ddcProc

        command: ["ddcutil", "detect", "--brief"]
        stdout: StdioCollector {
            onStreamFinished: root.ddcMonitors = text.trim().split("\n\n").filter(d => d.startsWith("Display ")).map(d => ({
                        busNum: d.match(/I2C bus:[ ]*\/dev\/i2c-([0-9]+)/)?.[1] ?? "",
                        connector: (d.match(/DRM connector:\s+(.*)/)?.[1] ?? "").replace(/^card\d+-/, "") // strip "card1-"
                    })).filter(m => m.busNum && m.connector)
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "brightnessUp"
        description: "Increase brightness"
        onPressed: root.increaseBrightness()
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "brightnessDown"
        description: "Decrease brightness"
        onPressed: root.decreaseBrightness()
    }

    IpcHandler {
        function get(): real {
            return getFor("active");
        }

        // Allows searching by active/model/serial/id/name
        function getFor(query: string): real {
            const monitor = root.getMonitor(query);
            return monitor?.available ? monitor.brightness : -1;
        }

        function set(value: string): string {
            return setFor("active", value);
        }

        // Handles brightness value like brightnessctl: 0.1, +0.1, 0.1-, 10%, +10%, 10%-
        function setFor(query: string, value: string): string {
            const monitor = root.getMonitor(query);
            if (!monitor?.available)
                return "Brightness is unavailable for monitor: " + query;

            let targetBrightness;
            if (value.endsWith("%-")) {
                const percent = parseFloat(value.slice(0, -2));
                targetBrightness = monitor.brightness - (percent / 100);
            } else if (value.startsWith("+") && value.endsWith("%")) {
                const percent = parseFloat(value.slice(1, -1));
                targetBrightness = monitor.brightness + (percent / 100);
            } else if (value.endsWith("%")) {
                const percent = parseFloat(value.slice(0, -1));
                targetBrightness = percent / 100;
            } else if (value.startsWith("+")) {
                const increment = parseFloat(value.slice(1));
                targetBrightness = monitor.brightness + increment;
            } else if (value.endsWith("-")) {
                const decrement = parseFloat(value.slice(0, -1));
                targetBrightness = monitor.brightness - decrement;
            } else if (value.includes("%") || value.includes("-") || value.includes("+")) {
                return `Invalid brightness format: ${value}\nExpected: 0.1, +0.1, 0.1-, 10%, +10%, 10%-`;
            } else {
                targetBrightness = parseFloat(value);
            }

            if (isNaN(targetBrightness))
                return `Failed to parse value: ${value}\nExpected: 0.1, +0.1, 0.1-, 10%, +10%, 10%-`;

            monitor.setBrightness(targetBrightness);

            return `Set monitor ${monitor.modelData.name} brightness to ${+monitor.brightness.toFixed(2)}`;
        }

        target: "brightness"
    }

    component Monitor: QtObject {
        id: monitor

        required property ShellScreen modelData
        // (unplugged, the screen is gone a moment before this is)
        readonly property string name: modelData?.name ?? ""
        readonly property var ddcInfo: root.ddcMonitorMap[name] ?? null
        readonly property bool isDdc: ddcInfo !== null
        readonly property string busNum: ddcInfo?.busNum ?? ""
        readonly property bool isAppleDisplay: root.appleDisplayPresent && String(modelData?.model).startsWith("StudioDisplay")
        readonly property bool hasBacklight: /^(eDP|LVDS|DSI)(-|$)/i.test(name)
        property string backlightDevice
        property int backlightMax: 0
        property bool available
        property real brightness
        property real queuedBrightness: NaN

        readonly property Process initProc: Process {
            stdout: StdioCollector {
                onStreamFinished: {
                    const parts = text.trim().split(/\s+/);
                    let value = NaN;
                    if (monitor.isAppleDisplay) {
                        value = parseInt(text.trim()) / 101;
                    } else if (monitor.isDdc) {
                        value = parseInt(parts[3]) / parseInt(parts[4]);
                    } else if (parts.length >= 3) {
                        monitor.backlightDevice = parts[0];
                        const cur = parseInt(parts[1]);
                        const max = parseInt(parts[2]);
                        monitor.backlightMax = Number.isFinite(max) && max > 0 ? max : 0;
                        value = monitor.backlightMax > 0 ? cur / monitor.backlightMax : NaN;
                        // (its light held at the floor while the picture is darker: the real level)
                        if (ScreenTone.dimming && ScreenTone.left.device === parts[0] && ScreenTone.left.raw > 0 && ScreenTone.left.raw < cur && cur === Math.round(ScreenTone.flickerFloor * max))
                            value = ScreenTone.left.raw / max;
                        // (the shell started again while in HDR)
                        const film = String(HyprSettings.values["render:hdr_light"] ?? "").split(";").map(p => p.trim().split(" ")).find(p => p[0] === monitor.name);
                        if (monitor.filmHdr)
                            value = film ? parseFloat(film[1]) : value;
                        else if (monitor.hdr)
                            value = Math.min(1, (Hypr.monitorFor(monitor.modelData)?.lastIpcObject?.sdrMaxLuminance ?? 80) / HyprSettings.sdrScale(monitor.name) / monitor.panelNits);
                    }
                    monitor.available = Number.isFinite(value) && value >= 0 && value <= 1;
                    if (monitor.available) {
                        monitor.brightness = value;
                        if (monitor.softDim)
                            softStart.restart();
                        else
                            monitor.setWhite();
                    }
                }
            }
        }

        readonly property Timer timer: Timer {
            interval: 500
            onTriggered: {
                if (!isNaN(monitor.queuedBrightness)) {
                    monitor.setBrightness(monitor.queuedBrightness);
                    monitor.queuedBrightness = NaN;
                }
            }
        }

        // A change the user asked for (keys, sliders, IPC): automatic brightness
        // learns from these. Automation itself uses applyBrightness().
        signal userAdjusted

        function setBrightness(value: real): void {
            if (applyBrightness(value))
                userAdjusted();
        }

        function applyBrightness(value: real): bool {
            if (!available || !Number.isFinite(value))
                return false;
            value = Math.max(0, Math.min(1, value));
            const rounded = Math.round(value * 100);
            // (dimming the picture has finer steps than the panel's own)
            const steps = hdr || (softDim && value < ScreenTone.flickerFloor) ? 1000 : 100;
            if (Math.round(brightness * steps) === Math.round(value * steps))
                return false;

            if (isDdc && timer.running) {
                queuedBrightness = value;
                return true;
            }

            brightness = value;

            if (isAppleDisplay)
                Quickshell.execDetached(["asdbctl", "set", rounded]);
            else if (isDdc)
                Quickshell.execDetached(["ddcutil", "-b", busNum, "setvcp", "10", rounded]);
            else
                applyLight();

            if (isDdc)
                timer.restart();
            return true;
        }

        // The panel's own light. With flicker-free dimming (ScreenTone) it stays at that floor and the
        // picture gets darker instead; what the panel should be left at then goes to its helper.
        readonly property bool softDim: ScreenTone.dimming && hasBacklight && name === ScreenTone.internalName && backlightDevice !== "" && backlightMax > 0

        // In HDR the picture says how many nits it means and the panel stays fully up: the brightness is
        // how bright normal content's white is, the same nits as without HDR. Not from the moment it's
        // turned off (the panel must be down before the picture is a normal one again).
        readonly property bool hdr: hasBacklight && HyprSettings.hdrSupported && HyprSettings.inHdr(name) && (filmHdr || (HyprSettings.saved.monitors?.[name]?.hdr ?? false))
        // By a fullscreen film or game: the brightness is the whole picture's then
        readonly property bool filmHdr: hasBacklight && HyprSettings.inHdrFilm(name)
        // The backlight's steps are nits on such a panel
        readonly property real panelNits: backlightMax >= 200 && backlightMax <= 2000 ? backlightMax : 400

        function setWhite(): void {
            if (filmHdr && available)
                HyprSettings.setFilmLight(name, brightness, panelNits);
            if (hasBacklight && available && HyprSettings.hdrSupported && HyprSettings.saved.monitors?.[name]?.hdr)
                HyprSettings.setSdrWhite(name, Math.max(2, Math.round(brightness * panelNits)));
        }

        // (the panel goes down before the picture gets its full light back)
        onFilmHdrChanged: filmHdr ? filmEnd.stop() : filmEnd.restart()

        readonly property Timer filmEnd: Timer {
            interval: 300
            onTriggered: HyprSettings.setFilmLight(monitor.name, 0, 0)
        }

        readonly property Connections filmReload: Connections {
            function onConfigReloaded(): void {
                if (monitor.filmHdr)
                    monitor.setWhite();
            }

            target: Hypr
        }

        onHdrChanged: {
            panelRaw = -1;
            if (available)
                applyLight();
        }

        // (before the switch, so it starts with the right one)
        readonly property bool hdrWanted: HyprSettings.saved.monitors?.[name]?.hdr ?? false
        onHdrWantedChanged: setWhite()

        function applyLight(): void {
            setWhite();
            const soft = !hdr && softDim && brightness < ScreenTone.flickerFloor;
            if (softDim)
                ScreenTone.leave(backlightDevice, Math.round(brightness * backlightMax));
            ScreenTone.brightnessChanged();
            const light = hdr ? 1 : soft ? ScreenTone.flickerFloor : brightness;
            if (!backlightDevice || backlightMax <= 0)
                Quickshell.execDetached(["brightnessctl", "--class=backlight", "s", `${Math.round(light * 100)}%`]);
            else if (Math.round(light * backlightMax) !== panelRaw || !(soft || hdr)) {
                panelRaw = soft || hdr ? Math.round(light * backlightMax) : -1;
                // (a test shell must not touch the real panel)
                if (Quickshell.env("CAELESTIA_TEST_SHELL") || !SessionManager.setBrightness("backlight", backlightDevice, Math.round(light * backlightMax)))
                    Quickshell.execDetached(["brightnessctl", "--class=backlight", "s", `${Math.round(light * 100)}%`]);
            }
        }

        property int panelRaw: -1

        // Coming on, the picture is dark before the panel gets brighter; going, the panel first
        onSoftDimChanged: {
            panelRaw = -1;
            if (!available)
                return;
            if (softDim)
                softStart.restart();
            else
                applyLight();
        }

        readonly property Timer softStart: Timer {
            interval: 60
            onTriggered: monitor.applyLight()
        }

        readonly property Connections toneFloor: Connections {
            function onFlickerFloorChanged(): void {
                if (monitor.softDim)
                    monitor.applyLight();
            }

            target: ScreenTone
        }

        function initBrightness(): void {
            available = false;
            queuedBrightness = NaN;
            timer.stop();
            initProc.running = false;
            if (isAppleDisplay)
                initProc.command = ["asdbctl", "get"];
            else if (isDdc)
                initProc.command = ["ddcutil", "-b", busNum, "getvcp", "10", "--brief"];
            else if (hasBacklight)
                initProc.command = ["sh", "-c", "for d in /sys/class/backlight/*; do [ -r \"$d/brightness\" ] && [ -r \"$d/max_brightness\" ] && printf '%s %s %s\\n' \"${d##*/}\" \"$(cat \"$d/brightness\")\" \"$(cat \"$d/max_brightness\")\" && break; done"];
            else
                return;

            initProc.running = true;
        }

        onBusNumChanged: Qt.callLater(initBrightness)
        onIsAppleDisplayChanged: Qt.callLater(initBrightness)
        Component.onCompleted: Qt.callLater(initBrightness)
    }
}
