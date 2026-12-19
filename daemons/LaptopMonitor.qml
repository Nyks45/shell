import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Services.UPower
import qs.services
import qs.utils
import qs.modules.lock

// The laptop's automation (settings on the Zenbook page, Laptop service):
// - dynamic refresh rate: the internal panel at 60 Hz on battery and at its
//   highest rate on the charger. Changed live (a Hyprland monitor rule through
//   a Lua function), never written to the monitor settings, so Settings ›
//   Display keeps the panel's own mode.
// - automatic brightness from the ambient light sensor, learning the user's
//   preference from their own changes.
// - presence sensing (the webcam's presence sensor): lock and turn the screen
//   off after the user has been away a while, wake the screen when they come
//   back, dim it while they look away.
Scope {
    id: root

    required property Lock lock

    readonly property bool onBattery: UPower.displayDevice.ready && UPower.displayDevice.isLaptopBattery && UPower.onBattery
    readonly property bool want60: Laptop.loaded && Laptop.dynamicRefresh && onBattery
    property bool applied60

    // The internal panel's backlight (Brightness service)
    readonly property var panel: Brightness.monitors.find(m => m.hasBacklight && m.available) ?? null
    readonly property bool locked: lock.lock.locked

    function apply(): void {
        if (!probe.running)
            probe.running = true;
    }

    function dpms(on: bool): void {
        Hypr.dispatch(Hypr.usingLua ? `hl.dsp.dpms({ action = "${on ? "enable" : "disable"}" })` : `dpms ${on ? "on" : "off"}`);
    }

    onWant60Changed: apply()

    // (Hyprland's config language is known a moment after start: Lua or not)
    Timer {
        running: true
        interval: 1500
        onTriggered: root.apply()
    }

    Connections {
        function onUsingLuaChanged(): void {
            root.apply();
            if (Hypr.usingLua)
                root.ensureOledLayerRule();
        }

        target: Hypr
    }

    function ensureOledLayerRule(): void {
        if (Hypr.usingLua)
            Hypr.dispatch(`function() hl.layer_rule({ match = { namespace = "caelestia-oled-care" }, no_anim = true }) end`);
    }

    readonly property bool oledWanted: Laptop.loaded && Laptop.oledStaticDim && !root.locked && !root.screenOff && !ShellState.dpmsOff
    property int oledRestarts: 0

    // --- Smart targeted OLED static-element dimming ---------------------------
    Process {
        id: oledCareProc

        running: root.oledWanted && !oledRestartWait.running
        stdinEnabled: true
        command: [`${Paths.libdir}/caelestia-oled-care`, "--strength", String(Laptop.oledStaticStrength), "--delay", String(Laptop.oledStaticDelay)]
        stdout: SplitParser {
            onRead: line => {
                let r;
                try {
                    r = JSON.parse(line);
                } catch (e) {
                    return;
                }
                if (typeof r.dimmedPct === "number")
                    Laptop.oledDimmedPct = r.dimmedPct;
            }
        }
        stderr: SplitParser {
            onRead: line => console.warn("oled-care:", line)
        }
        onRunningChanged: {
            Laptop.oledCareRunning = running;
            if (!running) {
                oledStableTimer.stop();
                Laptop.oledDimmedPct = 0;
                if (root.oledWanted && root.oledRestarts < 5) {
                    root.oledRestarts++;
                    oledRestartWait.restart();
                }
            } else {
                oledStableTimer.restart();
                root.ensureOledLayerRule();
            }
        }
    }

    onOledWantedChanged: if (!oledWanted) {
        oledRestartWait.stop();
        oledStableTimer.stop();
        oledRestarts = 0;
    }

    Timer {
        id: oledRestartWait

        interval: 3000
    }

    Timer {
        id: oledStableTimer

        interval: 30000
        onTriggered: root.oledRestarts = 0
    }

    Connections {
        function onOledStaticStrengthChanged(): void {
            if (oledCareProc.running)
                oledCareProc.write(JSON.stringify({ strength: Laptop.oledStaticStrength, delay: Laptop.oledStaticDelay }) + "\n");
        }

        function onOledStaticDelayChanged(): void {
            if (oledCareProc.running)
                oledCareProc.write(JSON.stringify({ strength: Laptop.oledStaticStrength, delay: Laptop.oledStaticDelay }) + "\n");
        }

        function onStudioBlurChanged(): void {
            root.sendStudioConfig();
        }

        function onStudioAutoFrameChanged(): void {
            root.sendStudioConfig();
        }

        function onStudioEyeContactChanged(): void {
            root.sendStudioConfig();
        }

        target: Laptop
    }

    function sendStudioConfig(): void {
        if (studioEffectsProc.running)
            studioEffectsProc.write(JSON.stringify({
                blur: Laptop.studioBlur,
                autoFrame: Laptop.studioAutoFrame,
                eyeContact: Laptop.studioEyeContact
            }) + "\n");
    }

    // --- Windows Studio Effects parity (Intel NPU virtual camera) -------------
    Process {
        id: studioEffectsProc

        running: Laptop.loaded && Laptop.studioEffects && (!Laptop.cameraPresent || Laptop.cameraEnabled) && !root.locked
        stdinEnabled: true
        command: [
            `${Paths.libdir}/caelestia-studio-effects`,
            "--blur", Laptop.studioBlur,
            "--auto-frame", Laptop.studioAutoFrame ? "1" : "0",
            "--eye-contact", Laptop.studioEyeContact ? "1" : "0"
        ]
        stdout: SplitParser {
            onRead: line => {
                let r;
                try {
                    r = JSON.parse(line);
                } catch (e) {
                    return;
                }
                if (typeof r.streaming === "boolean")
                    Laptop.studioEffectsStreaming = r.streaming;
                if (typeof r.device === "string")
                    Laptop.studioEffectsDevice = r.device;
                if (typeof r.fps === "number")
                    Laptop.studioEffectsFps = r.fps;
                if (typeof r.error === "string")
                    Laptop.studioEffectsError = r.error;
            }
        }
        onRunningChanged: {
            Laptop.studioEffectsRunning = running;
            if (!running) {
                Laptop.studioEffectsStreaming = false;
                Laptop.studioEffectsFps = 0;
            }
        }
    }

    // The internal panel now: its name, size, scale, position, and the rates it offers
    Process {
        id: probe

        command: ["hyprctl", "monitors", "all", "-j"]
        stdout: StdioCollector {
            onStreamFinished: {
                let mons;
                try {
                    mons = JSON.parse(text);
                } catch (e) {
                    return;
                }
                const m = mons.find(x => /^(eDP|LVDS|DSI)/.test(x.name) && !x.disabled);
                if (!m)
                    return;
                const rates = (m.availableModes ?? []).map(s => s.match(/^(\d+)x(\d+)@([\d.]+)Hz$/)).filter(r => r && Number(r[1]) === m.width && Number(r[2]) === m.height).map(r => Number(r[3]));
                if (rates.length < 2)
                    return;
                const top = Math.max(...rates);
                const low = rates.filter(r => r >= 59 && r <= 61)[0] ?? Math.min(...rates);
                const target = root.want60 ? low : top;
                if (Math.abs(m.refreshRate - target) < 0.5) {
                    root.applied60 = root.want60;
                    return;
                }
                const rule = `{ output = "${m.name}", mode = "${m.width}x${m.height}@${target}", position = "${m.x}x${m.y}", scale = ${m.scale}, transform = ${m.transform} }`;
                Hypr.dispatch(Hypr.usingLua ? `function() hl.monitor(${rule}) end` : `keyword monitor ${m.name},${m.width}x${m.height}@${target},${m.x}x${m.y},${m.scale}`);
                root.applied60 = root.want60;
            }
        }
    }

    // --- Brightness: one fade for automatic brightness and dimming -----------
    property real fadeTarget: NaN

    function fadeTo(value: real): void {
        if (!panel)
            return;
        fadeTarget = Math.max(0.01, Math.min(1, value));
        fade.restart();
    }

    Timer {
        id: fade

        interval: 60
        repeat: true
        onTriggered: {
            const p = root.panel;
            if (!p || !Number.isFinite(root.fadeTarget)) {
                stop();
                return;
            }
            const d = root.fadeTarget - p.brightness;
            if (Math.abs(d) < 0.006) {
                stop();
                return;
            }
            p.applyBrightness(p.brightness + Math.sign(d) * Math.min(Math.abs(d), 0.02));
        }
    }

    Connections {
        function onUserAdjusted(): void {
            root.fadeTarget = NaN;
            fade.stop();
            // A change while dimmed: the user's level wins, nothing to restore
            root.dimmed = false;
            root.dimRestore = NaN;
            if (Laptop.autoBrightness && root.smoothLog >= 0) {
                Laptop.set("autoBrightnessOffset", Math.max(-0.6, Math.min(0.6, root.panel.brightness - root.curve(root.smoothLog))));
                root.lastUserChange = Date.now();
            }
        }

        target: root.panel
    }

    // --- Automatic brightness -------------------------------------------------
    // Brightness by log10(lux + 1): dark room, dim room (~30 lx), office
    // (~300 lx), bright indoor, daylight
    readonly property var curvePoints: [[0, 0.05], [1, 0.18], [1.5, 0.31], [2, 0.44], [2.7, 0.64], [3.3, 0.85], [4, 1]]
    property real smoothLog: -1
    property real lastUserChange: 0
    readonly property bool autoActive: Laptop.autoBrightness && Laptop.alsPath !== "" && panel !== null && !dimmed

    function curve(l: real): real {
        const pts = curvePoints;
        if (l <= pts[0][0])
            return pts[0][1];
        for (let i = 1; i < pts.length; i++)
            if (l <= pts[i][0])
                return pts[i - 1][1] + (pts[i][1] - pts[i - 1][1]) * (l - pts[i - 1][0]) / (pts[i][0] - pts[i - 1][0]);
        return pts[pts.length - 1][1];
    }

    function autoStep(): void {
        if (!Laptop.autoBrightness || Laptop.lux < 0)
            return;
        const l = Math.log10(Laptop.lux + 1);
        // quick to brighten, slow to darken (a hand over the sensor, a shadow)
        smoothLog = smoothLog < 0 ? l : smoothLog + (l - smoothLog) * (l > smoothLog ? 0.5 : 0.2);
        if (!autoActive || locked || Date.now() - lastUserChange < 30000)
            return;
        const target = Math.max(0.02, Math.min(1, curve(smoothLog) + Laptop.autoBrightnessOffset));
        if (Math.abs(target - panel.brightness) >= 0.03)
            fadeTo(target);
    }

    Connections {
        function onLuxChanged(): void {
            root.autoStep();
        }

        target: Laptop
    }

    onAutoActiveChanged: if (autoActive)
        autoStep()

    // --- Presence: debounced (the sensor flickers while it starts) -----------
    property bool here
    property bool facing

    Connections {
        function onPresentChanged(): void {
            if (Laptop.present) {
                awayDebounce.stop();
                root.here = true;
            } else {
                awayDebounce.restart();
            }
        }

        function onAttentionChanged(): void {
            if (Laptop.attention) {
                lookAwayDebounce.stop();
                root.facing = true;
            } else {
                lookAwayDebounce.restart();
            }
        }

        target: Laptop
    }

    Timer {
        id: awayDebounce

        interval: Math.max(1, Laptop.presenceGoneDelay) * 1000
        onTriggered: root.here = false
    }

    Timer {
        id: lookAwayDebounce

        interval: Math.max(1, Laptop.presenceDimDelay) * 1000
        onTriggered: root.facing = false
    }

    // No input for this long (and no idle inhibitor, e.g. a video): needed
    // before locking, so a wrong reading can't lock someone who is typing
    IdleMonitor {
        id: leaveIdle

        enabled: Laptop.presenceLock || Laptop.presenceAwayOff
        timeout: Math.max(10, Laptop.presenceLockDelay)
        respectInhibitors: true
    }

    Timer {
        id: awayLong

        property bool expired

        interval: Math.max(10, Laptop.presenceLockDelay) * 1000
        onTriggered: expired = true
    }

    onHereChanged: {
        if (here) {
            awayLong.stop();
            awayLong.expired = false;
            // Wake the screen when the user comes back (to the lock screen),
            // always when it went off because they left
            if (screenOff && (Laptop.presenceWake || awayOff)) {
                dpms(true);
                screenOff = false;
            }
            awayOff = false;
        } else if (Laptop.presenceLock || Laptop.presenceAwayOff) {
            awayLong.restart();
        }
    }

    // Screen off without locking once away (any key or the mouse wakes it too)
    property bool awayOff
    readonly property bool shouldScreenOff: Laptop.presenceAwayOff && !Laptop.presenceLock && !here && awayLong.expired && leaveIdle.isIdle && !screenOff && !locked

    onShouldScreenOffChanged: if (shouldScreenOff) {
        dpms(false);
        screenOff = true;
        awayOff = true;
    }

    readonly property bool shouldLock: Laptop.presenceLock && !here && awayLong.expired && leaveIdle.isIdle && !locked

    onShouldLockChanged: if (shouldLock) {
        lock.lock.locked = true;
        dpms(false);
        screenOff = true;
    }

    // The screen off (our doing, or the idle timeouts'): input or a wake on
    // approach turns it on again
    property bool screenOff

    IdleMonitor {
        id: shortIdle

        enabled: Laptop.presenceWake || Laptop.presenceDim
        timeout: Math.max(2, Laptop.presenceDimDelay)
        respectInhibitors: false
        onIsIdleChanged: if (!isIdle) {
            root.screenOff = false;
            root.awayOff = false;
        }
    }

    // While away and idle, notice the idle timeouts turning the screen off: the panel's DPMS state
    // from sysfs (was `hyprctl monitors -j` every 5 s: a process each time)
    Timer {
        running: Laptop.presenceWake && shortIdle.isIdle && !root.here && !root.screenOff && root.dpmsPath !== ""
        interval: 5000
        repeat: true
        onTriggered: dpmsFile.reload()
    }

    property string dpmsPath

    // The internal panel's connector (card0-eDP-1 ...), once
    Process {
        running: Laptop.presenceWake && root.dpmsPath === ""
        command: ["sh", "-c", "for f in /sys/class/drm/card*-eDP-*/dpms /sys/class/drm/card*-LVDS-*/dpms /sys/class/drm/card*-DSI-*/dpms; do [ -r \"$f\" ] && [ \"$(cat \"${f%/dpms}/enabled\" 2>/dev/null)\" = enabled ] && echo \"$f\" && break; done"]
        stdout: StdioCollector {
            onStreamFinished: root.dpmsPath = text.trim()
        }
    }

    FileView {
        id: dpmsFile

        path: root.dpmsPath
        printErrors: false
        onLoaded: {
            const s = text().trim();
            if (s)
                root.screenOff = s !== "On";
        }
    }

    Binding {
        target: Laptop
        property: "alsWanted"
        value: !root.screenOff && !root.locked && !root.dimmed
    }

    Connections {
        function onDpmsOffChanged(): void {
            if (ShellState.dpmsOff)
                root.screenOff = true;
        }

        target: ShellState
    }

    // --- Dim while looking away -----------------------------------------------
    property bool dimmed
    property bool dimOff  // "dimmed" all the way: the screen off
    property real dimRestore: NaN
    readonly property bool playing: Players.list.some(p => p.isPlaying)
    readonly property bool shouldDim: Laptop.presenceDim && here && !facing && shortIdle.isIdle && !playing && !locked && !screenOff && panel !== null

    onShouldDimChanged: {
        if (shouldDim && !dimmed) {
            dimRestore = panel.brightness;
            dimmed = true;
            if (Laptop.presenceDimAmount >= 1) {
                // a key, the mouse or looking back turns it on again
                dimOff = true;
                dpms(false);
            } else {
                fadeTo(Math.max(0.01, dimRestore * (1 - Laptop.presenceDimAmount)));
            }
        } else if (!shouldDim && dimmed) {
            dimmed = false;
            if (dimOff) {
                dimOff = false;
                dpms(true);
            } else if (Number.isFinite(dimRestore)) {
                fadeTo(dimRestore);
            }
            dimRestore = NaN;
        }
    }
}
