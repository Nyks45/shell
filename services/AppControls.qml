pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.Pipewire
import qs.services
import qs.utils

// An app's own sound and brightness, from its taskbar previews: the streams it plays (all of them
// together), and how much darker its windows are drawn (hyprflow; remembered per app).
Singleton {
    id: root

    // class -> 0..0.8 darker
    property var dims: ({})

    // (var, not string: a missing name would arrive as the word "undefined" and match all the others)
    function norm(text: var): string {
        return String(text ?? "").toLowerCase().replace(/\.exe$/, "").replace(/-?(bin|browser|stable|wrapped)$/, "").replace(/[^a-z0-9]/g, "");
    }

    // The app's streams: by its windows' process, else by name (a browser plays from a child)
    function streamsFor(app: var): list<PwNode> {
        if (!app)
            return [];
        const pids = app.toplevels.map(t => String(t.lastIpcObject?.pid ?? "")).filter(p => p);
        const names = new Set([app.cls, app.cls?.split(".").pop(), app.entry?.id?.split(".").pop(), app.entry?.name, app.entry?.command?.[0]?.split("/").pop()].map(n => norm(n)).filter(n => n.length > 1));
        return Audio.streams.filter(s => {
            const p = s.properties ?? {};
            return pids.includes(String(p["application.process.id"] ?? "")) || [p["application.process.binary"], p["application.name"], p["application.id"]?.split(".").pop(), s.name].some(n => names.has(norm(n)));
        });
    }

    function setVolume(streams: var, volume: real): void {
        for (const s of streams)
            Audio.setStreamVolume(s, volume);
    }

    function toggleMute(streams: var): void {
        const mute = !streams.every(s => Audio.getStreamMuted(s));
        for (const s of streams)
            Audio.setStreamMuted(s, mute);
    }

    function dimOf(app: var): real {
        return dims[app?.toplevels[0]?.lastIpcObject?.class ?? app?.cls ?? ""] ?? 0;
    }

    function setDim(app: var, dim: real): void {
        const next = Object.assign({}, dims);
        const value = dim < 0.02 ? 0 : Math.round(Math.min(0.8, dim) * 100) / 100;
        for (const cls of new Set(app.toplevels.map(t => t.lastIpcObject?.class).filter(c => c))) {
            if (value > 0)
                next[cls] = value;
            else
                delete next[cls];
            Hypr.extras.message(`hyprflow-windim ${value} ${cls}`);
        }
        dims = next;
        saveSoon.restart();
    }

    function sendAll(): void {
        for (const [cls, dim] of Object.entries(dims))
            Hypr.extras.message(`hyprflow-windim ${dim} ${cls}`);
    }

    // (hyprflow forgets them when it's loaded again)
    Connections {
        function onRawEvent(event: HyprlandEvent): void {
            if (event.name === "hyprflowloaded")
                root.sendAll();
        }

        target: Hyprland
    }

    Timer {
        id: saveSoon

        interval: 600
        onTriggered: file.setText(JSON.stringify(root.dims) + "\n")
    }

    FileView {
        id: file

        path: `${Paths.state}/app-dims.json`
        printErrors: false
        onLoaded: {
            try {
                const d = JSON.parse(text());
                if (d && typeof d === "object") {
                    root.dims = d;
                    root.sendAll();
                }
            } catch (e) {}
        }
    }
}
