pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Caelestia
import Caelestia.I18n
import qs.services
import qs.utils

// Window layouts by name: which apps are open where (workspace, order and width in the scrolling
// layout, place and size when floating, desktop mode or not), put back in one go: open windows
// move, what's missing starts. Windows a layout doesn't know stay as they are.
Singleton {
    id: root

    // [{ name, desktop, windows: [{ cls, ws, floating, max, x, y, w, h }] }], places as shares of the screen
    property var list: []
    property var restoring: null

    // What the next look at the windows is for
    property var then: null

    function look(callback: var): void {
        then = callback;
        clients.running = false;
        clients.running = true;
    }

    // The windows a layout is about: on numbered workspaces, not the shell's own
    function own(all: var): var {
        return all.filter(c => c.mapped && c.class && c.workspace.id > 0 && !c.class.startsWith("org.quickshell"));
    }

    function screenOf(id: int): var {
        const m = Hyprland.monitors.values.find(m => m.id === id) ?? Hyprland.focusedMonitor;
        return {
            x: m.x,
            y: m.y,
            w: m.width / m.scale,
            h: m.height / m.scale
        };
    }

    function save(name: string): void {
        const called = name.trim().slice(0, 40);
        if (!called)
            return;
        look(all => {
            const windows = own(all).sort((a, b) => a.workspace.id - b.workspace.id || a.at[0] - b.at[0] || a.at[1] - b.at[1]).map(c => {
                const s = screenOf(c.monitor);
                return {
                    cls: c.class,
                    ws: c.workspace.id,
                    floating: c.floating,
                    max: c.fullscreen === 1,
                    x: (c.at[0] - s.x) / s.w,
                    y: (c.at[1] - s.y) / s.h,
                    w: c.size[0] / s.w,
                    h: c.size[1] / s.h
                };
            });
            if (!windows.length) {
                Toaster.toast(Tr.tr("No windows to save"), Tr.tr("Open the apps you want in the layout first"), "dashboard_customize");
                return;
            }
            list = [...list.filter(l => l.name.toLowerCase() !== called.toLowerCase()),
                {
                    name: called,
                    desktop: Hypr.desktopMode,
                    windows
                }
            ].sort((a, b) => a.name.localeCompare(b.name));
            write();
            Toaster.toast(Tr.tr("Layout “%1” saved").arg(called), summary(list.find(l => l.name === called)), "dashboard_customize");
        });
    }

    function remove(name: string): void {
        list = list.filter(l => l.name !== name);
        write();
    }

    function write(): void {
        file.setText(JSON.stringify(list, null, 1) + "\n");
    }

    function appName(cls: string): string {
        return TaskbarApps.lookupEntry(cls)?.name ?? cls;
    }

    function summary(layout: var): string {
        const names = [...new Set(layout.windows.map(w => appName(w.cls)))];
        const spaces = new Set(layout.windows.map(w => w.ws)).size;
        return names.slice(0, 4).join(", ") + (names.length > 4 ? "…" : "") + (spaces > 1 ? " · " + Tr.tr("%1 workspaces").arg(spaces) : "");
    }

    // The open window for each of the layout's, or null: on its workspace before elsewhere
    function matched(layout: var, all: var): var {
        const free = own(all);
        const out = layout.windows.map(() => null);
        for (const here of [true, false]) {
            layout.windows.forEach((w, i) => {
                const n = out[i] ? -1 : free.findIndex(c => c.class === w.cls && (!here || c.workspace.id === w.ws));
                if (n >= 0)
                    out[i] = free.splice(n, 1)[0];
            });
        }
        return out;
    }

    function restore(name: string): void {
        const layout = list.find(l => l.name.toLowerCase() === name.trim().toLowerCase());
        if (!layout)
            return;
        restoring = layout;
        const wait = layout.desktop !== Hypr.desktopMode;
        if (wait)
            Hypr.toggleDesktopMode();
        begin.interval = wait ? 500 : 1;
        begin.restart();
    }

    Timer {
        id: begin

        onTriggered: root.look(all => {
            const layout = root.restoring;
            const found = root.matched(layout, all);
            root.place(layout, found, all);
            let started = 0;
            const unknown = new Set();
            layout.windows.forEach((w, i) => {
                if (found[i])
                    return;
                const entry = TaskbarApps.lookupEntry(w.cls);
                if (entry) {
                    TaskbarApps.launch({
                        entry
                    });
                    started++;
                } else {
                    unknown.add(w.cls);
                }
            });
            if (unknown.size)
                Toaster.toast(Tr.tr("Some apps can't be started from here"), [...unknown].join(", "), "dashboard_customize");
            if (started) {
                late.left = started;
                late.restart();
            } else {
                root.restoring = null;
            }
        })
    }

    // The started apps' windows: everything into place once they're all there (or after a while)
    Timer {
        id: late

        property int left

        interval: 20000
        onTriggered: {
            settle.stop();
            root.finish();
        }
    }

    Timer {
        id: settle

        interval: 350
        onTriggered: root.finish()
    }

    function finish(): void {
        const layout = restoring;
        if (!layout)
            return;
        look(all => {
            root.place(layout, root.matched(layout, all), all);
            // (some may still be on their way)
            if (late.left <= 0 || !late.running) {
                late.stop();
                root.restoring = null;
            }
        });
    }

    Connections {
        function onRawEvent(event: HyprlandEvent): void {
            if (event.name !== "openwindow" || !root.restoring || !late.running)
                return;
            const cls = event.parse(4)[2];
            if (root.restoring.windows.some(w => w.cls === cls)) {
                late.left--;
                settle.restart();
            }
        }

        target: Hyprland
    }

    function place(layout: var, found: var, all: var): void {
        const lua = [];
        const sel = c => `window = "address:${c.address}"`;
        const go = text => lua.push(`hl.dispatch(hl.dsp.window.${text})`);
        const focus = c => lua.push(`hl.dispatch(hl.dsp.focus({ ${sel(c)} }))`);
        const here = Hyprland.focusedMonitor?.activeWorkspace?.id ?? 0;
        const focused = all.find(c => c.focusHistoryID === 0);
        const spaces = [...new Set(layout.windows.map(w => w.ws))].map(ws => {
            const pairs = layout.windows.map((w, i) => [w, found[i]]).filter(p => p[0].ws === ws && p[1]);
            const row = pairs.filter(p => !p[0].floating).map(p => p[1]);
            const now = all.filter(c => c.mapped && c.workspace.id === ws && !c.floating).sort((a, b) => a.at[0] - b.at[0] || a.at[1] - b.at[1]);
            const known = now.filter(c => row.includes(c));
            return {
                ws,
                pairs,
                row,
                others: now.filter(c => !found.includes(c)),
                right: known.length === row.length && known.every((c, i) => c === row[i])
            };
        });
        // Out first, on every workspace: a window comes in after the focused one, or last where
        // nothing has the focus, so what's out of order would get in the way
        for (const {
            pairs,
            row,
            right
        } of spaces) {
            for (const [w, c] of pairs) {
                if (c.fullscreen > 0)
                    go(`fullscreen({ action = "unset", ${sel(c)} })`);
                if (w.floating !== c.floating)
                    go(`float({ action = "${w.floating ? "enable" : "disable"}", ${sel(c)} })`);
            }
            if (!right)
                for (const c of row)
                    go(`move({ workspace = "special:layout-wait", follow = false, ${sel(c)} })`);
        }
        for (const {
            ws,
            pairs,
            row,
            others,
            right
        } of spaces) {
            if (!right) {
                let before = others[others.length - 1];
                for (const c of row) {
                    if (ws === here && before)
                        focus(before);
                    go(`move({ workspace = "${ws}", follow = false, ${sel(c)} })`);
                    before = c;
                }
            }
            for (const [w, c] of pairs) {
                const s = screenOf(c.monitor);
                if (w.floating) {
                    if (c.workspace.id !== ws)
                        go(`move({ workspace = "${ws}", follow = false, ${sel(c)} })`);
                    go(`resize({ x = ${Math.round(w.w * s.w)}, y = ${Math.round(w.h * s.h)}, ${sel(c)} })`);
                    go(`move({ x = ${Math.round(s.x + w.x * s.w)}, y = ${Math.round(s.y + w.y * s.h)}, ${sel(c)} })`);
                } else if (row.length > 1 || Math.abs(c.size[0] / s.w - w.w) > 0.02) {
                    go(`resize({ x = ${Math.round(w.w * s.w)}, y = ${Math.round(w.h * s.h)}, ${sel(c)} })`);
                }
                if (w.max)
                    go(`fullscreen({ mode = "maximized", action = "set", ${sel(c)} })`);
            }
        }
        const shown = spaces.find(s => s.ws === here);
        if (shown && !shown.right)
            focus(shown.row.includes(focused) ? focused : shown.row[0]);
        if (lua.length)
            Hypr.extras.message("eval " + lua.join("; "));
    }

    Process {
        id: clients

        command: ["hyprctl", "clients", "-j"]
        stdout: StdioCollector {
            onStreamFinished: {
                const callback = root.then;
                root.then = null;
                try {
                    callback?.(JSON.parse(text));
                } catch (e) {
                    console.warn("window layouts:", e);
                }
            }
        }
    }

    FileView {
        id: file

        path: `${Paths.state}/window-layouts.json`
        printErrors: false
        onLoaded: {
            try {
                root.list = JSON.parse(text());
            } catch (e) {}
        }
    }

    // qs -c caelestia ipc call layouts restore NAME
    IpcHandler {
        function save(name: string): void {
            root.save(name);
        }

        function restore(name: string): void {
            root.restore(name);
        }

        function list(): string {
            return root.list.map(l => `${l.name}: ${root.summary(l)}`).join("\n");
        }

        target: "layouts"
    }
}
