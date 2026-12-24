pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia.I18n
import qs.services

// Your own actions for touchpad and touchscreen gestures. Only what was changed is touched: the
// touchpad's are swapped in Hyprland while it runs (no config reload), the touchscreen's go to
// hyprflow (touch_own_actions). Kept in laptop.json: gestures { "4up": "overview", ... }.
Singleton {
    id: root

    readonly property var own: Laptop.saved.gestures ?? ({})

    // What a gesture can do; lua runs in Hyprland. "app:ID" opens an app.
    readonly property var actions: [
        {
            id: "overview",
            name: Tr.tr("Overview of all windows"),
            icon: "grid_view",
            lua: 'hl.dispatch(hl.dsp.layout("overview"))'
        },
        {
            id: "desktop",
            name: Tr.tr("Show the desktop"),
            icon: "desktop_windows",
            lua: 'local hf = hl.plugin and hl.plugin.hyprflow; if hf and hf.show_desktop then hf.show_desktop() end'
        },
        {
            id: "launcher",
            name: Tr.tr("App launcher"),
            icon: "apps",
            global: "touchBottom"
        },
        {
            id: "dashboard",
            name: Tr.tr("Island"),
            icon: "dashboard",
            global: "dashboard"
        },
        {
            id: "sidebar",
            name: Tr.tr("Notifications"),
            icon: "notifications",
            global: "sidebar"
        },
        {
            id: "utilities",
            name: Tr.tr("Quick settings"),
            icon: "tune",
            global: "utilities"
        },
        {
            id: "notes",
            name: Tr.tr("Quick notes"),
            icon: "edit_note",
            global: "notes"
        },
        {
            id: "clipboard",
            name: Tr.tr("Clipboard history"),
            icon: "content_paste",
            global: "clipboard"
        },
        {
            id: "special",
            name: Tr.tr("Special workspace"),
            icon: "layers",
            lua: 'hl.dispatch(hl.dsp.workspace.toggle_special("special"))'
        },
        {
            id: "back",
            name: Tr.tr("Back"),
            icon: "arrow_back",
            lua: 'hl.dispatch(hl.dsp.send_shortcut({ mods = "ALT", key = "Left", window = "activewindow" }))'
        },
        {
            id: "forward",
            name: Tr.tr("Forward"),
            icon: "arrow_forward",
            lua: 'hl.dispatch(hl.dsp.send_shortcut({ mods = "ALT", key = "Right", window = "activewindow" }))'
        },
        {
            id: "minimize",
            name: Tr.tr("Minimize the window"),
            icon: "minimize",
            lua: 'local hf = hl.plugin and hl.plugin.hyprflow; if hf and hf.minimize then hf.minimize() end'
        },
        {
            id: "maximize",
            name: Tr.tr("Maximize the window"),
            icon: "crop_square",
            lua: 'hl.dispatch(hl.dsp.window.fullscreen({ mode = "maximized" }))'
        },
        {
            id: "fullscreen",
            name: Tr.tr("Fullscreen"),
            icon: "fullscreen",
            lua: 'hl.dispatch(hl.dsp.window.fullscreen({ mode = "fullscreen" }))'
        },
        {
            id: "close",
            name: Tr.tr("Close the window"),
            icon: "close",
            lua: 'hl.dispatch(hl.dsp.window.close())'
        },
        {
            id: "play",
            name: Tr.tr("Play or pause"),
            icon: "play_pause",
            global: "mediaToggle"
        },
        {
            id: "next",
            name: Tr.tr("Next track"),
            icon: "skip_next",
            global: "mediaNext"
        },
        {
            id: "previous",
            name: Tr.tr("Previous track"),
            icon: "skip_previous",
            global: "mediaPrev"
        },
        {
            id: "mute",
            name: Tr.tr("Mute the sound"),
            icon: "volume_off",
            lua: 'hl.exec_cmd("wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle")'
        },
        {
            id: "screenshot",
            name: Tr.tr("Screenshot of an area"),
            icon: "screenshot_region",
            global: "screenshotFreeze"
        },
        {
            id: "settings",
            name: Tr.tr("Settings"),
            icon: "settings",
            global: "nexus"
        },
        {
            id: "lock",
            name: Tr.tr("Lock the screen"),
            icon: "lock",
            global: "lock"
        }
    ]

    // fingers, direction (Hyprland's), what it does unless changed, and that as Lua
    readonly property var pad: [
        {
            key: "3up",
            name: Tr.tr("Three fingers up"),
            usual: Tr.tr("Special workspace (follows your fingers)"),
            native: 'hl.gesture({ fingers = 3, direction = "up", action = "special", workspace_name = "special" })'
        },
        {
            key: "3down",
            name: Tr.tr("Three fingers down"),
            usual: Tr.tr("Special workspace"),
            native: 'hl.gesture({ fingers = 3, direction = "down", action = require("utils.functions").toggle("specialws") })'
        },
        {
            key: "3left",
            name: Tr.tr("Three fingers left"),
            usual: Tr.tr("Tiled windows scroll along"),
            native: 'hl.gesture({ fingers = 3, direction = "left", action = require("utils.gestures").strip })'
        },
        {
            key: "3right",
            name: Tr.tr("Three fingers right"),
            usual: Tr.tr("Tiled windows scroll along"),
            native: 'hl.gesture({ fingers = 3, direction = "right", action = require("utils.gestures").strip })'
        },
        {
            key: "3pinch",
            name: Tr.tr("Three-finger pinch"),
            usual: Tr.tr("Nothing")
        },
        {
            key: "3spread",
            name: Tr.tr("Three-finger spread"),
            usual: Tr.tr("Nothing")
        },
        {
            key: "4up",
            name: Tr.tr("Four fingers up"),
            usual: Tr.tr("Overview of all windows (follows your fingers)"),
            native: 'hl.gesture({ fingers = 4, direction = "up", action = require("utils.gestures").overview })'
        },
        {
            key: "4down",
            name: Tr.tr("Four fingers down"),
            usual: Tr.tr("Show the desktop"),
            does: "desktop"
        },
        {
            key: "4pinch",
            name: Tr.tr("Four-finger pinch"),
            usual: Tr.tr("App launcher"),
            does: "launcher"
        },
        {
            key: "4spread",
            name: Tr.tr("Four-finger spread"),
            usual: Tr.tr("Show the desktop"),
            does: "desktop"
        }
    ]

    // The touchscreen's that don't follow the fingers (hyprflow's names)
    readonly property var touch: [
        {
            key: "tap",
            name: Tr.tr("Three-finger tap"),
            usual: Tr.tr("Edit menu")
        },
        {
            key: "down",
            name: Tr.tr("Four fingers down"),
            usual: Tr.tr("Minimize the window")
        },
        {
            key: "pinchin",
            name: Tr.tr("Four-finger pinch"),
            usual: Tr.tr("App launcher")
        },
        {
            key: "pinchout",
            name: Tr.tr("Four-finger spread"),
            usual: Tr.tr("Show the desktop")
        }
    ]

    function choice(key: string): string {
        return own[key] ?? "";
    }

    // choice: "" the usual, "none", an action's id or "app:ID"
    function setPad(key: string, choice: string): void {
        save(key, choice);
        applyPad([key]);
    }

    function setTouch(key: string, choice: string): void {
        save(`touch-${key}`, choice);
        const parts = [];
        for (const g of touch) {
            const c = own[`touch-${g.key}`] ?? "";
            if (c)
                parts.push(`${g.key}=${c === "none" ? "none" : (l => `lua ${l}`)(luaOf(c))}`);
        }
        HyprSettings.setHyprflow("touch_own_actions", parts.join("|"));
    }

    function save(key: string, choice: string): void {
        const next = Object.assign({}, own);
        if (choice)
            next[key] = choice;
        else
            delete next[key];
        Laptop.set("gestures", next);
    }

    function luaOf(choice: string): string {
        if (choice.startsWith("app:")) {
            // (a desktop file's id: no quotes or the like in there)
            const id = choice.slice(4);
            return /^[\w.@+-]+$/.test(id) ? `hl.exec_cmd("gtk-launch ${id}")` : "";
        }
        const a = actions.find(x => x.id === choice);
        return a ? a.lua ?? `hl.dispatch(hl.dsp.global("caelestia:${a.global}"))` : "";
    }

    // Hyprland remembers which are there (gone with a config reload, as the gestures are): taking
    // away one that isn't (other finger counts in the config) would be an error and stop the rest
    function applyPad(keys: list<string>): void {
        if (!Hypr.usingLua)
            return;
        const code = ["caelestia_gestures = caelestia_gestures or { " + pad.filter(g => g.native || g.does).map(g => `["${g.key}"] = true`).join(", ") + " }"];
        for (const key of keys) {
            const g = pad.find(x => x.key === key);
            if (!g)
                continue;
            const c = own[key] ?? "";
            // (Hyprland calls fingers coming together "pinchout": what's under them gets smaller)
            const direction = ({ pinch: "pinchout", spread: "pinchin" })[key.slice(1)] ?? key.slice(1);
            const what = `fingers = ${key[0]}, direction = "${direction}"`;
            code.push(`if caelestia_gestures["${key}"] then pcall(hl.gesture, { ${what}, action = "unset" }) end`);
            const lua = c === "none" ? "" : c ? luaOf(c) : g.does ? luaOf(g.does) : "";
            const add = c === "" && g.native ? g.native : lua ? `hl.gesture({ ${what}, action = function() ${lua} end })` : "";
            code.push(add, `caelestia_gestures["${key}"] = ${add !== ""}`);
        }
        Hypr.dispatch(`function() ${code.filter(l => l).join("; ")} end`);
    }

    function applyAll(): void {
        const keys = pad.map(g => g.key).filter(k => own[k]);
        if (keys.length > 0)
            applyPad(keys);
    }

    IpcHandler {
        // gestures set 3left back (an action's id, "app:ID", "none", or "" for the usual)
        function set(key: string, choice: string): string {
            const t = key.startsWith("touch-");
            if (!(t ? root.touch : root.pad).some(g => g.key === (t ? key.slice(6) : key)))
                return "no such gesture";
            if (choice && choice !== "none" && !root.luaOf(choice))
                return "no such action";
            if (t)
                root.setTouch(key.slice(6), choice);
            else
                root.setPad(key, choice);
            return "ok";
        }

        function list(): string {
            return [...root.pad.map(g => g.key), ...root.touch.map(g => `touch-${g.key}`)].map(k => `${k}: ${root.own[k] ?? "(usual)"}`).join("\n") + "\n\nactions: none " + root.actions.map(a => a.id).join(" ") + " app:ID";
        }

        target: "gestures"
    }

    Connections {
        function onConfigReloaded(): void {
            root.applyAll();
        }

        target: Hypr
    }

    // (settings and Hyprland's config language are known a moment after start)
    Timer {
        running: Laptop.loaded
        interval: 2000
        onTriggered: root.applyAll()
    }
}
