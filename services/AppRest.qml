pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.UPower
import qs.services
import qs.utils

// On battery, apps nobody sees rest: all their windows minimized or on other workspaces for a
// while, no sound, no microphone, no call. caelestia-devices app-rest pauses those of them that
// keep the processor busy anyway (not while they write a lot: a download), and lets them breathe
// every two seconds, so messages still arrive. Seen again, they run at once.
Singleton {
    id: root

    readonly property bool enabled: Laptop.saved.restApps ?? true
    readonly property list<string> except: Laptop.saved.restExcept ?? []
    readonly property int minutes: Laptop.saved.restMinutes ?? 10
    readonly property bool active: enabled && Laptop.loaded && UPower.onBattery
    // Process ids resting now, and what they are
    property var resting: []
    readonly property list<string> names: [...new Set(resting.map(pid => Hyprland.toplevels.values.find(t => t.lastIpcObject?.pid === pid)?.lastIpcObject?.class ?? "").filter(c => c))]

    // pid -> since when no window of it can be seen
    property var hiddenSince: ({})
    property string sent
    // Terminals (work goes on in them), remote desktops, machines, games, recorders, downloads
    readonly property var never: /foot|kitty|alacritty|wezterm|ghostty|konsole|terminal|ptyxis|remmina|rdp|vnc|rustdesk|anydesk|moonlight|virt|qemu|vmware|steam|gamescope|lutris|heroic|obs|torrent|transmission|deluge|fragments|hyprland|aquamarine|quickshell|caelestia/i
    readonly property int afterMs: Quickshell.env("CAELESTIA_TEST_REST") ? 3000 : minutes * 60000

    function visible(t: HyprlandToplevel): bool {
        const ipc = t.lastIpcObject;
        if (!ipc || TaskbarApps.isMinimized(t))
            return !ipc;
        if (ipc.pinned)
            return true;
        const name = t.workspace?.name ?? ipc.workspace?.name;
        return Hyprland.monitors.values.some(m => m.activeWorkspace?.name === name || m.lastIpcObject?.specialWorkspace?.name === name);
    }

    // app: { pids, names } of its windows
    function uses(streams: var, app: var): bool {
        return streams.some(s => {
            const p = s.properties ?? {};
            return app.pids.includes(String(p["application.process.id"] ?? "")) || [p["application.process.binary"], p["application.name"], p["application.id"]?.split(".").pop(), s.name].some(n => app.names.includes(AppControls.norm(n)));
        });
    }

    // seen: windows (addresses) just brought back, whatever the last list of windows says
    function update(seen: var): void {
        if (!active)
            return;
        const now = Date.now();
        const apps = {};
        for (const t of Hyprland.toplevels.values) {
            const pid = t.lastIpcObject?.pid ?? 0;
            if (pid > 1)
                apps[pid] = [...(apps[pid] ?? []), t];
        }
        const since = {};
        const rest = [];
        let next = 0;
        for (const pid in apps) {
            const windows = apps[pid];
            if (windows.some(t => visible(t) || seen?.includes(t.address)))
                continue;
            since[pid] = hiddenSince[pid] ?? now;
            const cls = windows.map(t => `${t.lastIpcObject?.class} ${t.lastIpcObject?.initialClass}`).join(" ");
            if (never.test(cls) || except.some(e => cls.toLowerCase().includes(e.replace(/\.desktop$/, "").toLowerCase())))
                continue;
            const app = {
                pids: [String(pid)],
                names: windows.reduce((all, t) => all.concat([t.lastIpcObject?.class, t.lastIpcObject?.class?.split(".").pop(), t.lastIpcObject?.initialClass]), []).map(n => AppControls.norm(n)).filter(n => n.length > 1)
            };
            if (CallMode.active || uses(Audio.streams, app) || uses(Audio.recordingStreams, app))
                continue;
            const left = since[pid] + afterMs - now;
            if (left <= 0)
                rest.push(pid);
            else
                next = next ? Math.min(next, left) : left;
        }
        hiddenSince = since;
        // (and all the other windows' processes: an app that started one of those can't rest)
        const line = rest.length ? `${rest.sort().join(" ")} - ${Object.keys(apps).filter(pid => !rest.includes(pid)).sort().join(" ")}` : "";
        if (line !== sent) {
            sent = line;
            helper.write(line + "\n");
        }
        if (next) {
            due.interval = next + 50;
            due.restart();
        }
    }

    onExceptChanged: update([])
    onActiveChanged: if (!active) {
        hiddenSince = ({});
        sent = "";
        resting = [];
    }

    // The next one's time
    Timer {
        id: due

        onTriggered: root.update([])
    }

    // After the windows' details are fetched again (minimized, moved)
    Timer {
        id: soon

        interval: 250
        onTriggered: root.update([])
    }

    Connections {
        function onRawEvent(event: HyprlandEvent): void {
            const n = event.name;
            if (n === "minimized") {
                const [address, on] = event.parse(2);
                root.update(on === "0" ? [address] : []);
                soon.restart();
            } else if (n === "openwindow" || n === "activewindowv2") {
                root.update([event.parse(1)[0].split(",")[0]]);
                soon.restart();
            } else if (n === "workspace" || n === "activespecial") {
                // (the monitors' own word on what they show comes a moment later)
                const name = n === "workspace" ? event.data : event.parse(2)[0];
                root.update(Hyprland.toplevels.values.filter(t => (t.workspace?.name ?? t.lastIpcObject?.workspace?.name) === name).map(t => t.address));
                soon.restart();
            } else if (n === "movewindow") {
                // (perhaps into sight: at once, not when the new list has come)
                root.update([event.parse(2)[0]]);
                soon.restart();
            } else if (["focusedmon", "closewindow", "pin", "monitoradded", "monitorremoved"].includes(n)) {
                root.update([]);
                soon.restart();
            }
        }

        enabled: root.active
        target: Hyprland
    }

    // A sound or the microphone started: those go on
    Connections {
        function onStreamsChanged(): void {
            root.update([]);
        }

        function onRecordingStreamsChanged(): void {
            root.update([]);
        }

        enabled: root.active
        target: Audio
    }

    // Ends with the charger in: whatever rests runs again
    Process {
        id: helper

        running: root.active
        command: [`${Paths.libdir}/caelestia-devices`, "app-rest"]
        stdinEnabled: true
        stdout: SplitParser {
            onRead: line => {
                if (line.startsWith("resting"))
                    root.resting = line.split(" ").slice(1).map(Number).filter(p => p > 0);
            }
        }
        onStarted: {
            root.sent = "";
            root.update([]);
        }
        onExited: {
            root.resting = [];
            if (root.active)
                startAgain.start();
        }
    }

    Timer {
        id: startAgain

        interval: 10000
        onTriggered: helper.running = Qt.binding(() => root.active)
    }
}
