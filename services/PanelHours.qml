pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.services
import qs.utils

// How long the OLED panel has been lit, and since its last proper rest: it evens out its pixels by
// itself while it's off for a while. After a long stretch it is given that rest, but only while
// you're away. Looked at every five minutes (a file read), nothing in between.
Singleton {
    id: root

    readonly property bool autoRest: Laptop.saved.oledAutoRest ?? true
    // Hours lit since counting began, the same weighed by brightness, and since the last rest
    property real hours: saved.hours ?? 0
    property real weighed: saved.weighed ?? 0
    property real sinceRest: saved.sinceRest ?? 0
    readonly property double since: saved.since ?? 0
    readonly property double lastRest: saved.lastRest ?? 0
    readonly property bool due: sinceRest >= 4
    readonly property bool available: panelPath !== ""

    property var saved: ({})
    property bool loaded
    property string panelPath
    property bool lit: true
    // Off since (0: lit)
    property double offFrom: 0
    property double last: 0

    readonly property int step: 300000
    readonly property int restMs: 600000

    function look(): void {
        if (!loaded || !panelPath)
            return;
        const now = Date.now();
        const gap = last > 0 ? now - last : 0;
        const slept = gap > step * 1.5; // the timer stood still: asleep, or the shell wasn't running
        dpmsFile.reload();
        dpmsFile.waitForJob();
        const on = !ShellState.dpmsOff && dpmsFile.text().trim() !== "Off";

        if (slept && gap >= restMs)
            rested(now);
        else if (lit && gap > 0 && !slept) { // (lit since the last look, also when it has just gone off)
            const h = gap / 3600000;
            const m = Brightness.monitors.find(b => /^(eDP|LVDS|DSI)/i.test(b.modelData?.name ?? ""));
            hours += h;
            sinceRest += h;
            weighed += h * Math.max(0, Math.min(1, m?.brightness ?? 0.5));
        }

        if (on)
            offFrom = 0;
        else if (offFrom === 0)
            offFrom = now;
        else if (now - offFrom >= restMs)
            rested(now);
        lit = on;
        last = now;
        save();
    }

    function rested(now: double): void {
        sinceRest = 0;
        saved = Object.assign({}, saved, {
            lastRest: now
        });
    }

    function save(): void {
        const next = {
            since: saved.since ?? Date.now(),
            lastRest: saved.lastRest ?? 0,
            last,
            hours: Math.round(hours * 1000) / 1000,
            weighed: Math.round(weighed * 1000) / 1000,
            sinceRest: Math.round(sinceRest * 1000) / 1000
        };
        saved = next;
        file.setText(JSON.stringify(next) + "\n");
    }

    Timer {
        interval: root.step
        running: root.loaded && root.available
        repeat: true
        triggeredOnStart: true
        onTriggered: root.look()
    }

    Connections {
        function onDpmsOffChanged(): void {
            root.look();
        }

        target: ShellState
    }

    // Away (no input, and no video keeping the screen on) after a long stretch: the panel's rest.
    // Music doesn't hold it up, though it does hold up the usual screen-off.
    IdleMonitor {
        // (until you're back, also once it has rested enough: ending this would light it again)
        enabled: root.autoRest && root.available && (root.due || resting)
        timeout: 300
        respectInhibitors: true
        onIsIdleChanged: {
            if (isIdle && !ShellState.dpmsOff) {
                console.info(`panel-hours: ${root.sinceRest.toFixed(1)} h lit, resting while you're away`);
                resting = true;
                ShellState.dpmsOff = true;
                Hypr.dispatch(Hypr.usingLua ? `hl.dsp.dpms({ action = "disable" })` : "dpms off");
            } else if (!isIdle && resting) {
                resting = false;
                ShellState.dpmsOff = false;
                Hypr.dispatch(Hypr.usingLua ? `hl.dsp.dpms({ action = "enable" })` : "dpms on");
            }
        }

        property bool resting
    }

    Process {
        running: true
        command: ["sh", "-c", "for f in /sys/class/drm/card*-eDP-*/dpms; do [ -r \"$f\" ] && echo \"$f\" && break; done"]
        stdout: StdioCollector {
            onStreamFinished: root.panelPath = text.trim()
        }
    }

    FileView {
        id: dpmsFile

        path: root.panelPath
        printErrors: false
    }

    FileView {
        id: file

        path: `${Paths.state}/panel-hours.json`
        printErrors: false
        onLoaded: {
            try {
                const d = JSON.parse(text());
                if (!root.loaded && d && typeof d === "object") {
                    root.saved = d;
                    root.hours = d.hours ?? 0;
                    root.weighed = d.weighed ?? 0;
                    root.sinceRest = d.sinceRest ?? 0;
                    root.last = d.last ?? 0;
                }
            } catch (e) {}
            root.loaded = true;
        }
        onLoadFailed: root.loaded = true
    }
}
