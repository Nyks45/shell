pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia.Services
import qs.components.misc
import qs.services
import qs.utils

// The picture's own light and tint: night light (coming on slowly), white that follows the room's
// light, reading mode, and dimming the picture rather than the panel at low brightness, where an
// OLED panel flickers. The display hardware does it (caelestia-tone, extras/tone), so it costs no
// GPU time and isn't in screenshots. The helper runs only while one of these is on.
Singleton {
    id: root

    // --- what is on ------------------------------------------------------------
    readonly property var night: HyprSettings.saved.nightLight ?? {}
    readonly property bool nightOn: night.enabled ?? false
    // Minutes it takes to come on (from its start) and to go (until its end)
    readonly property int nightFade: night.fade ?? 30
    readonly property bool roomWhite: Laptop.saved.roomWhite ?? false
    readonly property bool reading: Laptop.saved.readingMode ?? false
    // Under this share of the panel's brightness the picture gets darker, not the panel. Fine
    // enough steps need 10 bits a colour, so by default it goes with those.
    readonly property var internalName: Quickshell.screens.find(s => /^(eDP|LVDS|DSI)(-|$)/i.test(s.name))?.name ?? ""
    readonly property var internalRule: HyprSettings.saved.monitors?.[internalName] ?? {}
    // (as it is, not as set: the switch takes a moment)
    readonly property bool internalHdr: HyprSettings.inHdr(internalName)
    readonly property bool flickerFree: internalName !== "" && !internalHdr && (Laptop.saved.flickerFree ?? (internalRule.tenBit ?? false))
    readonly property real flickerFloor: Math.max(0.1, Math.min(1, Laptop.saved.flickerFloor ?? 0.25))

    readonly property bool wanted: nightOn || roomWhite || reading || flickerFree
    // The helper is up: what the panel no longer does is done here
    property bool ready
    readonly property bool dimming: ready && flickerFree

    function setReading(on: bool): void {
        Laptop.set("readingMode", on);
    }

    function setNight(changes: var): void {
        HyprSettings.setNightLight(changes);
    }

    // --- night light -----------------------------------------------------------
    // How far it's on (0..1) at a time. Bumped by the timer; real changes come through the bindings.
    property double at: Date.now()

    function minutes(text: string): real {
        const [h, m] = text.split(":").map(Number);
        return h * 60 + (m || 0);
    }

    readonly property string nightSchedule: night.schedule ?? (night.always ? "always" : "custom")
    readonly property string nightFrom: nightSchedule === "sun" ? HyprSettings.sunTime(Weather.cc?.sunset, "20:00", Weather.cc?.sunsetUtcMs) : (night.from ?? "20:00")
    readonly property string nightTo: nightSchedule === "sun" ? HyprSettings.sunTime(Weather.cc?.sunrise, "07:00", Weather.cc?.sunriseUtcMs) : (night.to ?? "07:00")

    function nightAmount(when: double): real {
        if (!nightOn)
            return 0;
        if (nightSchedule === "always")
            return 1;
        const d = new Date(when);
        const now = d.getHours() * 60 + d.getMinutes() + d.getSeconds() / 60;
        const wrap = v => ((v % 1440) + 1440) % 1440;
        const length = wrap(minutes(nightTo) - minutes(nightFrom)) || 1440;
        const since = wrap(now - minutes(nightFrom));
        if (since >= length)
            return 0;
        const fade = Math.min(nightFade, length / 2);
        if (fade <= 0)
            return 1;
        const p = Math.min(1, since / fade, (length - since) / fade);
        return p * p * (3 - 2 * p);
    }

    readonly property bool nightActive: nightAmount(at) > 0

    // --- white -----------------------------------------------------------------
    // The room light's colour temperature (the light sensor's), smoothed; -1 unknown
    property real roomTemp: -1

    readonly property real neutralMired: 1e6 / 6500

    // Encoded RGB factors of a white, 1 at most and 1,1,1 at 6500 K
    function white(mired: real): var {
        const linear = k => {
            // (Kim et al.'s fit of the black body's place in xy)
            const t = 1000 / Math.max(1700, Math.min(15000, k));
            const x = k < 4000 ? -0.2661239 * t ** 3 - 0.2343589 * t * t + 0.8776956 * t + 0.17991 : -3.0258469 * t ** 3 + 2.1070379 * t * t + 0.2226347 * t + 0.24039;
            const y = k < 2222 ? -1.1063814 * x ** 3 - 1.3481102 * x * x + 2.18555832 * x - 0.20219683 : k < 4000 ? -0.9549476 * x ** 3 - 1.37418593 * x * x + 2.09137015 * x - 0.16748867 : 3.081758 * x ** 3 - 5.8733867 * x * x + 3.75112997 * x - 0.37001483;
            const [X, Y, Z] = [x / y, 1, (1 - x - y) / y];
            return [3.2406 * X - 1.5372 * Y - 0.4986 * Z, -0.9689 * X + 1.8758 * Y + 0.0415 * Z, 0.0557 * X - 0.204 * Y + 1.057 * Z];
        };
        const at = linear(1e6 / mired);
        const base = linear(6500);
        const rel = at.map((v, i) => Math.max(0, v / base[i]));
        const top = Math.max(...rel);
        return rel.map(v => (v / top) ** (1 / 2.2));
    }

    function matrixAt(when: double, output: string): var {
        let mired = neutralMired;
        const n = nightAmount(when);
        if (n > 0)
            mired += n * (1e6 / Math.max(1700, night.temperature ?? 4000) - neutralMired);
        // Part of the way to the room's white, like paper would look; the night light wins if warmer
        if (roomWhite && roomTemp > 0) {
            const room = neutralMired + 0.4 * (1e6 / Math.max(2500, Math.min(9000, roomTemp)) - neutralMired);
            mired = n > 0 ? Math.max(mired, room) : room;
        }
        if (reading)
            mired = Math.max(mired, 1e6 / 4900);
        const w = Math.abs(mired - neutralMired) < 0.5 ? [1, 1, 1] : white(mired);
        // Reading: less glare from white and calmer colours
        const s = reading ? 0.55 : 1;
        let k = reading ? 0.9 : 1;
        if (dimming && output === internalName)
            k *= dimFactor(Brightness.getMonitor(output)?.brightness ?? 1);
        // In HDR the hardware's matrix gets HDR's encoding: the same light as factors of that
        const tint = HyprSettings.inHdr(output) ? w.map(v => pqFactor((v * k) ** 2.2, output)) : w.map(v => v * k);
        const luma = [0.2126, 0.7152, 0.0722];
        const out = [];
        for (let r = 0; r < 3; r++)
            for (let c = 0; c < 3; c++)
                out.push(tint[r] * (luma[c] * (1 - s) + (r === c ? s : 0)));
        return out;
    }

    // What a share of the light is in HDR's encoding (exact for normal content's white)
    function pqFactor(light: real, output: string): real {
        const pq = nits => {
            const y = (nits / 10000) ** 0.1593017578125;
            return ((0.8359375 + 18.8515625 * y) / (1 + 18.6875 * y)) ** 78.84375;
        };
        const white = (HyprSettings.sdrWhites[output] ?? 203) * HyprSettings.sdrScale(output);
        return pq(light * white) / pq(white);
    }

    // The picture's encoded factor for a brightness under the floor (light goes with about its 2.2nd power)
    function dimFactor(brightness: real): real {
        return brightness >= flickerFloor ? 1 : (Math.max(0.004, brightness) / flickerFloor) ** (1 / 2.2);
    }

    // --- the helper ------------------------------------------------------------
    function send(ms: real, when = Date.now()): void {
        if (!helper.running)
            return;
        for (const s of Quickshell.screens)
            helper.write(`fade ${Math.round(ms)} ${s.name} ${matrixAt(when, s.name).map(v => Math.max(0, v).toFixed(5)).join(" ")}\n`);
    }

    // The brightness to leave the panel at if this ends (Brightness.qml)
    property var left: ({})

    function leave(device: string, raw: int): void {
        left = {
            device,
            raw
        };
        if (helper.running)
            helper.write(device ? `light ${device} ${raw}\n` : "light -\n");
    }

    // Called on every brightness change
    function brightnessChanged(): void {
        if (dimming)
            send(90);
    }

    // One change for several at once
    function change(ms: real): void {
        soon.ms = Math.max(soon.running ? soon.ms : 0, ms);
        soon.restart();
    }

    Timer {
        id: soon

        property real ms

        interval: 1
        onTriggered: {
            root.at = Date.now();
            root.send(ms);
            root.schedule();
        }
    }

    onNightChanged: change(500)
    onNightFromChanged: change(500)
    onNightToChanged: change(500)
    onReadingChanged: change(400)
    onRoomWhiteChanged: change(800)
    onRoomTempChanged: change(3000)
    // (going, the panel gets dark first)
    onDimmingChanged: change(dimming ? 0 : 150)
    onFlickerFloorChanged: change(0)
    onInternalHdrChanged: change(0)

    Connections {
        function onScreensChanged(): void {
            root.change(0);
        }

        target: Quickshell
    }

    // While it comes on or goes, the next stretch at a time (the helper takes the small steps);
    // else at its next turn, and now and then in between (the clock may have been set)
    function schedule(): void {
        if (!nightOn || nightSchedule === "always") {
            nightTimer.stop();
            return;
        }
        const now = Date.now();
        let next = 600000;
        if (Math.abs(nightAmount(now + 30000) - nightAmount(now)) > 0)
            next = 30000;
        else
            for (let t = 30000; t < 600000; t += 30000)
                if (nightAmount(now + t) !== nightAmount(now)) {
                    next = t - 29000;
                    break;
                }
        nightTimer.interval = next;
        nightTimer.restart();
    }

    Timer {
        id: nightTimer

        onTriggered: {
            const now = Date.now();
            root.at = now;
            root.send(30000, now + 30000);
            root.schedule();
        }
    }

    Connections {
        function onResumed(): void {
            root.change(800);
        }

        target: SessionManager
    }

    onWantedChanged: {
        if (wanted) {
            linger.stop();
            start();
        } else {
            linger.restart();
        }
    }

    // (time for the way back to the plain picture)
    Timer {
        id: linger

        interval: 1200
        onTriggered: helper.running = false
    }

    function start(): void {
        if (wanted && !helper.running && !retry.running)
            helper.running = true;
    }

    Component.onCompleted: start()

    Timer {
        id: retry

        interval: 5000
        onTriggered: root.start()
    }

    Process {
        id: helper

        property double startedAt

        // (hyprsunset held the screen's tint before this did)
        command: ["sh", "-c", `pkill -x hyprsunset; exec "${Paths.libdir}/caelestia-tone"`]
        stdinEnabled: true
        onStarted: {
            startedAt = Date.now();
            root.ready = true;
            root.change(0);
        }
        onExited: {
            root.ready = false;
            if (root.wanted) {
                retry.interval = Date.now() - startedAt > 60000 ? 1000 : Math.min(300000, retry.interval * 2);
                retry.restart();
            }
        }
    }

    // --- the room's light ------------------------------------------------------
    FileView {
        id: tempFile

        path: root.roomWhite && Laptop.alsPath && !Hypr.monitors?.values?.every?.(m => m.lastIpcObject?.dpmsStatus === false) ? `${Laptop.alsPath}/in_colortemp_raw` : ""
        printErrors: false
        onLoaded: {
            const k = Number(text().trim()) / 1000;
            // (in the dark the sensor's guess means nothing)
            if (!(k > 1500 && k < 20000) || (Laptop.lux >= 0 && Laptop.lux < 5))
                return;
            const was = root.roomTemp > 0 ? 1e6 / root.roomTemp : -1;
            const now = 1e6 / k;
            // Only real changes, and part of the way each time: it must never be seen moving
            if (was < 0 || Math.abs(now - was) > 12)
                root.roomTemp = 1e6 / (was < 0 ? now : was + 0.35 * (now - was));
        }
    }

    Timer {
        running: tempFile.path !== ""
        interval: 4000
        repeat: true
        onTriggered: tempFile.reload()
    }

    IpcHandler {
        function reading(): string {
            root.setReading(!root.reading);
            return root.reading ? "on" : "off";
        }

        function night(): string {
            root.setNight({
                enabled: !root.nightOn
            });
            return root.nightOn ? "on" : "off";
        }

        function state(): string {
            return JSON.stringify({
                ready: root.ready,
                night: root.nightAmount(Date.now()),
                room: Math.round(root.roomTemp),
                reading: root.reading,
                flickerFree: root.flickerFree,
                matrix: root.matrixAt(Date.now(), root.internalName || (Quickshell.screens[0]?.name ?? "")).map(v => Number(v.toFixed(3)))
            });
        }

        target: "screenTone"
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "readingMode"
        description: "Reading mode: calmer colours and softer white"
        onPressed: root.setReading(!root.reading)
    }
}
