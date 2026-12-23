import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Services.UPower
import Caelestia.Config
import Caelestia.Services
import qs.components.misc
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
    // Wait for both settings and battery data before overriding a manual display mode.
    readonly property bool manageRefresh: Laptop.loaded && Laptop.dynamicRefresh && UPower.displayDevice.ready && UPower.displayDevice.isLaptopBattery
    readonly property bool want60: manageRefresh && onBattery
    property bool applied60

    // The internal panel's backlight (Brightness service)
    readonly property var panel: Brightness.monitors.find(m => m.hasBacklight && m.available) ?? null
    readonly property bool locked: lock.lock.locked

    function apply(): void {
        if (manageRefresh && !probe.running)
            probe.running = true;
    }

    function dpms(on: bool): void {
        // (dimmed all the way isn't "off": looking back ends it)
        if (!dimOff)
            ShellState.dpmsOff = !on;
        Hypr.dispatch(Hypr.usingLua ? `hl.dsp.dpms({ action = "${on ? "enable" : "disable"}" })` : `dpms ${on ? "on" : "off"}`);
    }

    onManageRefreshChanged: {
        if (manageRefresh)
            apply();
        else if (applied60) {
            // Switched off while at 60 Hz: the saved mode again
            applied60 = false;
            HyprSettings.reloadSoon();
        }
    }
    onOnBatteryChanged: apply()

    Timer {
        id: reapply

        interval: 300
        onTriggered: root.apply()
    }

    // (Hyprland's config language is known a moment after start: Lua or not)
    Timer {
        running: true
        interval: 1500
        onTriggered: root.apply()
    }

    Connections {
        function onUsingLuaChanged(): void {
            root.apply();
        }

        // A reload brings the saved mode back
        function onConfigReloaded(): void {
            reapply.restart();
        }

        target: Hypr
    }

    Connections {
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
    // It ended by itself (the virtual camera went away): try again a little later
    Timer {
        id: studioPause

        interval: 15000
    }

    Process {
        id: studioEffectsProc

        running: !studioPause.running && Laptop.loaded && Laptop.studioEffects && (!Laptop.cameraPresent || Laptop.cameraEnabled) && !root.locked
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
                if (r.available === true)
                    studioPause.interval = 15000;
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
        onExited: code => {
            if (code === 0 || code === 15)
                return;
            studioPause.interval = Math.min(studioPause.interval * 2, 300000);
            studioPause.restart();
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
                if (!root.manageRefresh)
                    return;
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
                const rule = HyprSettings.liveMonitorRule(m, {
                    mode: `${m.width}x${m.height}@${target}`,
                    position: `${m.x}x${m.y}`,
                    scale: m.scale,
                    transform: m.transform
                });
                Hypr.dispatch(Hypr.usingLua ? `function() hl.monitor(${rule}) end` : `keyword monitor ${m.name},${m.width}x${m.height}@${target},${m.x}x${m.y},${m.scale}`);
                root.applied60 = root.want60;
            }
        }
    }

    // --- Brightness: one fade for automatic brightness and dimming -----------
    property real fadeTarget: NaN
    property bool automaticFade

    function fadeTo(value: real, automatic = false): void {
        if (!panel)
            return;
        automaticFade = automatic;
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
            // The backlight service rounds to whole percentages. Stop when
            // it cannot apply a smaller step, even across a rounding boundary.
            if (!p.applyBrightness(p.brightness + Math.sign(d) * Math.min(Math.abs(d), 0.02)) || Math.abs(d) <= 0.02)
                stop();
        }
    }

    Connections {
        function onUserAdjusted(): void {
            root.fadeTarget = NaN;
            fade.stop();
            if (Laptop.autoBrightness) {
                manualHold.restart();
                if (root.smoothLog >= 0)
                    Laptop.set("autoBrightnessOffset", Math.max(-0.6, Math.min(0.6, root.panel.brightness / BatterySaver.brightness - root.curve(root.smoothLog))));
            }
            // A change while dimmed: the user's level wins, nothing to restore.
            if (root.dimOff) {
                root.dimOff = false;
                if (!root.screenOff && !root.locked)
                    root.dpms(true);
            }
            root.dimmed = false;
            root.dimRestore = NaN;
            // (nothing to put back after the battery saver either)
            if (root.saverApplied)
                BatterySaver.keep("brightness", -1);
        }

        target: root.panel
    }

    // Battery saver: a little dimmer, and back to exactly where it was, unless the light in the room
    // or the user changed it meanwhile
    readonly property bool saverApplied: BatterySaver.kept.brightness !== undefined
    property real saverLog: -9

    // Called whenever it may be due: it waits while the screen is locked or off
    function applySaver(): void {
        const on = BatterySaver.active;
        if (!panel || locked || screenOff || on === saverApplied || (!on && !BatterySaver.settled))
            return;
        const level = dimmed && Number.isFinite(dimRestore) ? dimRestore : panel.brightness;
        if (on) {
            BatterySaver.keep("brightness", level);
            saverLog = smoothLog;
            if (dimmed)
                dimRestore = level * BatterySaver.brightness;
            else
                fadeTo(Math.max(0.01, level * BatterySaver.brightness), autoActive);
            return;
        }
        const before = BatterySaver.kept.brightness;
        BatterySaver.keep("brightness", undefined);
        if (dimmed) {
            if (before > 0)
                dimRestore = before;
        } else if (before > 0 && (!autoActive || Math.abs(smoothLog - saverLog) < 0.2)) {
            fadeTo(before, autoActive);
        } else {
            autoStep(true);
        }
    }

    onPanelChanged: applySaver()
    onLockedChanged: applySaver()

    Connections {
        function onActiveChanged(): void {
            root.applySaver();
        }

        function onSettledChanged(): void {
            root.applySaver();
        }

        target: BatterySaver
    }

    // --- Automatic brightness -------------------------------------------------
    // Brightness by log10(lux + 1): dark room, dim room (~30 lx), office
    // (~300 lx), bright indoor, daylight
    readonly property var curvePoints: [[0, 0.05], [1, 0.18], [1.5, 0.31], [2, 0.44], [2.7, 0.64], [3.3, 0.85], [4, 1]]
    property real smoothLog: -1
    readonly property bool autoActive: Laptop.autoBrightness && Laptop.alsPath !== "" && panel !== null && !dimmed && !locked && !screenOff

    // A steady ambient reading emits no further lux changes after a manual adjustment.
    Timer {
        id: manualHold

        interval: 30000
        onTriggered: root.autoStep()
    }

    function curve(l: real): real {
        const pts = curvePoints;
        if (l <= pts[0][0])
            return pts[0][1];
        for (let i = 1; i < pts.length; i++)
            if (l <= pts[i][0])
                return pts[i - 1][1] + (pts[i][1] - pts[i - 1][1]) * (l - pts[i - 1][0]) / (pts[i][0] - pts[i - 1][0]);
        return pts[pts.length - 1][1];
    }

    // now: also for a change too small to follow by itself
    function autoStep(now = false): void {
        if (!Laptop.autoBrightness || Laptop.lux < 0)
            return;
        const l = Math.log10(Laptop.lux + 1);
        // quick to brighten, slow to darken (a hand over the sensor, a shadow)
        smoothLog = smoothLog < 0 ? l : smoothLog + (l - smoothLog) * (l > smoothLog ? 0.5 : 0.2);
        if (!autoActive || manualHold.running)
            return;
        const target = Math.max(0.02, Math.min(1, curve(smoothLog) + Laptop.autoBrightnessOffset) * BatterySaver.brightness);
        if (now || Math.abs(target - panel.brightness) >= 0.03)
            fadeTo(target, true);
    }

    Connections {
        function onLuxChanged(): void {
            root.autoStep();
        }

        target: Laptop
    }

    onAutoActiveChanged: {
        if (autoActive)
            autoStep();
        else if (automaticFade)
            fade.stop();
    }

    // --- Presence: debounced (the sensor flickers while it starts) -----------
    property bool here
    property bool facing

    // The sensor works only from a few seconds without input on, and not while something keeps the screen on and plays
    // (nothing dims or turns off then). It starts early enough to have its answer when the dimming is due.
    readonly property int restDelay: Math.max(1, Math.min(5, Math.floor(Laptop.presenceDimDelay / 2)))
    property real sensorSince

    IdleAfter {
        id: restIdle

        on: Laptop.presenceWanted
        after: root.restDelay
        respectInhibitors: false
    }

    IdleAfter {
        id: restFree

        on: Laptop.presenceWanted
        after: root.restDelay
        respectInhibitors: true
    }

    Binding {
        target: Laptop
        property: "presenceRest"
        value: !Laptop.active && !root.screenOff && !root.dimmed && (!restIdle.isIdle || (root.playing && !restFree.isIdle))
    }

    Connections {
        function onPresenceRestChanged(): void {
            if (!Laptop.presenceRest)
                root.sensorSince = Date.now();
        }

        target: Laptop
    }

    Connections {
        function onPresentChanged(): void {
            if (Laptop.present) {
                awayDebounce.stop();
                root.here = true;
            } else if (Laptop.presenceHeard) {
                // (a sensor that stopped says nothing about you)
                awayDebounce.restart();
            }
        }

        function onAttentionChanged(): void {
            if (Laptop.attention) {
                lookAwayDebounce.stop();
                root.facing = true;
            } else if (Laptop.presenceHeard) {
                root.lookedAway();
            }
        }

        // The sensor's first word since it started is no change if it's "nobody"
        function onPresenceHeardChanged(): void {
            if (!Laptop.presenceHeard) {
                awayDebounce.stop();
                lookAwayDebounce.stop();
                return;
            }
            if (!Laptop.present)
                awayDebounce.restart();
            if (!Laptop.attention)
                root.lookedAway();
        }

        target: Laptop
    }

    function lookedAway(): void {
        // Just started: the seconds without input before it count too
        const early = Date.now() - sensorSince < 2000 ? restDelay : 0;
        lookAwayDebounce.interval = Math.max(1, Laptop.presenceDimDelay - early) * 1000;
        lookAwayDebounce.restart();
    }

    // The sensor switched off (battery saver, its settings): nobody can say you're away then, so what
    // it said last doesn't count. A screen that went off because you left stays off until you're back.
    function assumeHere(): void {
        if (Laptop.presenceWanted || screenOff)
            return;
        awayDebounce.stop();
        lookAwayDebounce.stop();
        here = true;
        facing = true;
    }

    onScreenOffChanged: {
        assumeHere();
        applySaver();
    }

    Connections {
        function onPresenceWantedChanged(): void {
            root.assumeHere();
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

        onTriggered: root.facing = false
    }

    // No input for this long (and no idle inhibitor, e.g. a video): needed
    // before locking, so a wrong reading can't lock someone who is typing
    IdleAfter {
        id: leaveIdle

        on: Laptop.presenceLock || Laptop.presenceAwayOff || Laptop.presenceWake
        after: Math.max(10, Laptop.presenceLockDelay)
        respectInhibitors: true
        onIsIdleChanged: if (!isIdle && root.awayOff) {
            root.screenOff = false;
            root.awayOff = false;
            ShellState.dpmsOff = false;
        }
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
                wokenUntouched = true;
            }
            awayOff = false;
            ShellState.cameBack();
        } else if (Laptop.presenceLock || Laptop.presenceAwayOff) {
            awayLong.restart();
        }
    }

    // Screen off without locking once away (any key or the mouse wakes it too)
    property bool awayOff
    readonly property bool shouldScreenOff: Laptop.presenceAwayOff && !Laptop.presenceLock && !here && awayLong.expired && leaveIdle.isIdle && !screenOff

    // (not from inside its own binding)
    onShouldScreenOffChanged: if (shouldScreenOff)
        Qt.callLater(turnOffAway)

    function turnOffAway(): void {
        if (!shouldScreenOff)
            return;
        dpms(false);
        screenOff = true;
        awayOff = true;
    }

    // The sensor turned the screen on, but nobody has touched anything since. The idle timeouts have fired already
    // and only start over with input: without this it would stay on for good (someone walking by, a wrong reading)
    property bool wokenUntouched
    readonly property int offTimeout: {
        const power = UPower.onBattery ? "battery" : "ac";
        const t = GlobalConfig.general.idle.timeouts.values.filter(t => (t.enabled ?? true) && t.idleAction === "dpms off" && (!t.power || t.power === power)).map(t => t.timeout);
        return t.length > 0 ? Math.min(...t) : 0;
    }

    Timer {
        running: root.wokenUntouched && !root.screenOff && root.offTimeout > 0 && leaveIdle.isIdle && !root.playing
        interval: root.offTimeout * 1000
        onTriggered: {
            root.dpms(false);
            root.screenOff = true;
        }
    }

    IdleMonitor {
        enabled: root.wokenUntouched
        timeout: 1
        respectInhibitors: false
        onIsIdleChanged: if (!isIdle)
            root.wokenUntouched = false
    }

    // Off because an app asked (Arcadia's sleep timer): any input turns it on again, a touch too
    property bool askedOff

    IdleMonitor {
        enabled: root.askedOff
        timeout: 1
        respectInhibitors: false
        onIsIdleChanged: if (isIdle) {
            root.dpms(false);
        } else if (root.askedOff) {
            root.askedOff = false;
            root.dpms(true);
        }
    }

    IpcHandler {
        // Off as soon as nothing has been touched for a second
        function off(): string {
            root.askedOff = true;
            return "ok";
        }

        target: "screen"
    }

    readonly property bool shouldLock: Laptop.presenceLock && !here && awayLong.expired && leaveIdle.isIdle

    onShouldLockChanged: if (shouldLock && !locked) {
        lock.lock.locked = true;
        dpms(false);
        screenOff = true;
    }

    // The screen off (our doing, or the idle timeouts'): input or a wake on
    // approach turns it on again
    property bool screenOff

    IdleAfter {
        id: shortIdle

        on: Laptop.presenceWake || Laptop.presenceDim
        after: Math.max(2, Laptop.presenceDimDelay)
        respectInhibitors: false
        onIsIdleChanged: if (!isIdle) {
            root.screenOff = false;
            root.awayOff = false;
            ShellState.dpmsOff = false;
        }
    }

    // Whatever turned it off (the lock when you leave, the panel's rest): input turns it on again,
    // which Hyprland does by itself, so all that waited for it goes on
    IdleMonitor {
        enabled: root.screenOff
        timeout: 1
        respectInhibitors: false
        onIsIdleChanged: if (!isIdle && root.screenOff) {
            root.screenOff = false;
            root.awayOff = false;
            ShellState.dpmsOff = false;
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
            root.screenOff = ShellState.dpmsOff;
            if (!root.screenOff)
                root.awayOff = false;
        }

        target: ShellState
    }

    // --- Dim while looking away -----------------------------------------------
    property bool dimmed
    property bool dimOff  // "dimmed" all the way: the screen off
    property real dimRestore: NaN
    // (an app that asks to keep the screen on plays too: a stream or a call isn't a media player)
    readonly property bool playing: ScreenKeeper.active || Players.list.some(p => p.isPlaying)
    // (dimmed, it stays so when you then leave: nobody is there to see it get bright)
    readonly property bool shouldDim: Laptop.presenceDim && (here || dimmed) && !facing && shortIdle.isIdle && !playing && !locked && !screenOff && panel !== null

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
                // (off by now for another reason: it stays off)
                if (screenOff)
                    ShellState.dpmsOff = true;
                else
                    dpms(true);
            } else if (Number.isFinite(dimRestore)) {
                fadeTo(dimRestore);
            }
            dimRestore = NaN;
        }
    }
}
