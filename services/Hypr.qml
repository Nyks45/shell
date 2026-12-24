pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Caelestia.I18n
import Caelestia.Services
import qs.components.misc

Singleton {
    id: root

    readonly property var toplevels: Hyprland.toplevels
    readonly property var workspaces: Hyprland.workspaces
    readonly property var monitors: Hyprland.monitors
    readonly property bool usingLua: Hyprland.usingLua

    readonly property HyprlandToplevel activeToplevel: {
        const t = Hyprland.activeToplevel;
        return t?.workspace?.name.startsWith("special:") || Hyprland.focusedWorkspace?.toplevels.values.length > 0 ? t : null;
    }
    readonly property HyprlandWorkspace focusedWorkspace: Hyprland.focusedWorkspace
    readonly property HyprlandMonitor focusedMonitor: Hyprland.focusedMonitor
    readonly property int activeWsId: focusedWorkspace?.id ?? 1

    readonly property HyprKeyboard keyboard: extras.devices.keyboards.find(kb => kb.main) ?? null
    readonly property bool capsLock: keyboard?.capsLock ?? false
    readonly property bool numLock: keyboard?.numLock ?? false
    readonly property string defaultKbLayout: keyboard?.layout.split(",")[0] ?? "??"
    readonly property string kbLayoutFull: keyboard?.activeKeymap ?? Tr.trCtx("Unknown", "keyboard layout")
    readonly property bool severalLayouts: keyboard?.layout.includes(",") ?? false
    readonly property string kbLayout: kbMap.get(kbLayoutFull) ?? "??"
    property var kbMap: new Map()

    readonly property alias extras: extras
    readonly property alias options: extras.options
    readonly property alias devices: extras.devices

    property string lastSpecialWorkspace: ""

    // hyprflow plugin: desktop mode (Windows-like floating desktop), from its
    // state file, and whether a window is being dragged ("hyprflowdrag" events).
    readonly property bool desktopMode: desktopModeFile.loaded && desktopModeFile.text().trim() === "1"
    property bool windowDragging

    function toggleDesktopMode(): void {
        extras.message(`eval hl.plugin.hyprflow.desktop_mode("toggle")`);
    }

    signal configReloaded

    function dispatch(request: string): void {
        Hyprland.dispatch(request);
    }

    function focusWorkspace(ws: var): void {
        dispatch(usingLua ? `hl.dsp.focus({ workspace = "${ws}" })` : `workspace ${ws}`);
    }

    function toggleSpecial(name: string): void {
        dispatch(usingLua ? `hl.dsp.workspace.toggle_special("${name}")` : `togglespecialworkspace ${name}`);
    }

    function cycleSpecialWorkspace(direction: string): void {
        const openSpecials = workspaces.values.filter(w => w.name.startsWith("special:") && w.lastIpcObject.windows > 0);

        if (openSpecials.length === 0)
            return;

        const activeSpecial = focusedMonitor.lastIpcObject.specialWorkspace.name ?? "";

        if (!activeSpecial) {
            if (lastSpecialWorkspace) {
                const workspace = workspaces.values.find(w => w.name === lastSpecialWorkspace);
                if (workspace && workspace.lastIpcObject.windows > 0) {
                    focusWorkspace(lastSpecialWorkspace);
                    return;
                }
            }
            focusWorkspace(openSpecials[0].name);
            return;
        }

        const currentIndex = openSpecials.findIndex(w => w.name === activeSpecial);
        let nextIndex = 0;

        if (currentIndex !== -1) {
            if (direction === "next")
                nextIndex = (currentIndex + 1) % openSpecials.length;
            else
                nextIndex = (currentIndex - 1 + openSpecials.length) % openSpecials.length;
        }

        focusWorkspace(openSpecials[nextIndex].name);
    }

    function monitorNames(): list<string> {
        return monitors.values.map(e => e.name);
    }

    // Look up through Hyprland first so any initial registration in monitors.values
    // happens before reading monitors.values (avoids a binding loop on startup), while
    // still returning the fresh live entry after a monitor reconnect.
    function monitorFor(screen: ShellScreen): HyprlandMonitor {
        if (!screen)
            return null;
        const fallback = Hyprland.monitorFor(screen);
        return monitors.values.find(m => m.name === screen.name) ?? fallback;
    }

    function trimWsName(name: string): string {
        return name.startsWith("special:") ? name.slice("special:".length) : name;
    }

    function toplevelsForWs(ws: int, ignoredTags = []): list<HyprlandToplevel> {
        return toplevels.values.filter(t => t.workspace && t.workspace.id === ws && !isToplevelIgnored(t, ignoredTags));
    }

    function isToplevelIgnored(toplevel: HyprlandToplevel, ignoredTags = []): bool {
        const ipc = toplevel?.lastIpcObject;
        if (!ipc?.class || !ipc.mapped)
            return true;

        return ipc.tags?.some(tag => ignoredTags.includes(tag.replace(/\*$/, ""))) ?? false;
    }

    function reloadDynamicConfs(): void {
        if (usingLua) {
            extras.batchMessage(['eval hl.bind("Caps_Lock", hl.dsp.global("caelestia:refreshDevices"), { locked = true, non_consuming = true, ignore_mods = true, release = true })', 'eval hl.bind("Num_Lock", hl.dsp.global("caelestia:refreshDevices"), { locked = true, non_consuming = true, ignore_mods = true, release = true })', 'eval hl.bind("code:66", hl.dsp.global("caelestia:refreshDevices"), { locked = true, non_consuming = true, ignore_mods = true, release = true })']);
        } else {
            extras.batchMessage(["keyword bindlni ,Caps_Lock,global,caelestia:refreshDevices", "keyword bindlni ,Num_Lock,global,caelestia:refreshDevices", "keyword bindlni ,code:66,global,caelestia:refreshDevices"]);
        }
    }

    onUsingLuaChanged: reloadDynamicConfs()
    Component.onCompleted: reloadDynamicConfs()

    // Touch mode is announced when it changes: a shell started meanwhile asks (hyprflow)
    Timer {
        running: true
        interval: 1000
        onTriggered: root.extras.message("hyprflow-bars announce")
    }

    FileView {
        id: desktopModeFile

        path: `${Quickshell.env("XDG_STATE_HOME") || `${Quickshell.env("HOME")}/.local/state`}/hyprflow/desktop-mode`
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
    }

    property string _lastActiveAddress
    property bool _refreshToplevelsPending
    property bool _refreshWorkspacesPending
    property bool _refreshMonitorsPending
    property bool _refreshFlushQueued

    function flushRefreshes(): void {
        _refreshFlushQueued = false;
        if (_refreshToplevelsPending) {
            _refreshToplevelsPending = false;
            Hyprland.refreshToplevels();
        }
        if (_refreshWorkspacesPending) {
            _refreshWorkspacesPending = false;
            Hyprland.refreshWorkspaces();
        }
        if (_refreshMonitorsPending) {
            _refreshMonitorsPending = false;
            Hyprland.refreshMonitors();
        }
    }

    function scheduleRefresh(toplevels: bool, workspaces: bool, monitors: bool): void {
        if (toplevels)
            _refreshToplevelsPending = true;
        if (workspaces)
            _refreshWorkspacesPending = true;
        if (monitors)
            _refreshMonitorsPending = true;
        if (!_refreshFlushQueued) {
            _refreshFlushQueued = true;
            Qt.callLater(flushRefreshes);
        }
    }

    Timer {
        id: geometryRefreshTimer

        interval: 35
        onTriggered: root.scheduleRefresh(true, false, false)
    }

    Connections {
        function onRawEvent(event: HyprlandEvent): void {
            const n = event.name;
            // Focus moved to another window: refetch (the taskbar orders an app's windows by
            // focus history). Hyprland also sends activewindow(v2) when the focused window only
            // changes its title; that and windowtitle need nothing: Quickshell updates titles
            // itself (windowtitlev2). Apps retitle often (terminals, browsers, players), and
            // each refetch is a full client list from Hyprland.
            if (n === "activewindowv2") {
                if (event.data !== root._lastActiveAddress) {
                    root._lastActiveAddress = event.data;
                    root.scheduleRefresh(true, false, false);
                }
                return;
            }
            if (n.endsWith("v2") || n === "activewindow" || n === "windowtitle")
                return;

            if (n === "hyprflowdrag") {
                root.windowDragging = event.data === "1";
                return;
            }

            if (n === "hyprflowtouchmode") {
                ShellState.setAutoTouchMode(event.data === "1");
                return;
            }

            // A window was moved or resized (hyprflow; Hyprland doesn't announce it): e.g. the
            // desktop widgets it covered or uncovered. Coalesced over drag/resize bursts.
            if (n === "hyprflowgeometry") {
                geometryRefreshTimer.restart();
                return;
            }

            if (n === "configreloaded") {
                root.configReloaded();
                root.reloadDynamicConfs();
            } else if (n === "workspace") {
                root.scheduleRefresh(false, true, false);
            } else if (["moveworkspace", "activespecial", "focusedmon"].includes(n)) {
                root.scheduleRefresh(false, true, true);
            } else if (["openwindow", "closewindow", "movewindow"].includes(n)) {
                root.scheduleRefresh(true, true, false);
            } else if (n.includes("mon")) {
                root.scheduleRefresh(false, false, true);
            } else if (n.includes("workspace")) {
                root.scheduleRefresh(false, true, false);
            } else if (n.includes("window") || n.includes("group") || ["pin", "fullscreen", "changefloatingmode", "minimize", "minimized", "hyprflowmaximize"].includes(n)) {
                root.scheduleRefresh(true, false, false);
            }
        }

        target: Hyprland
    }

    Connections {
        function onLastIpcObjectChanged(): void {
            const specialName = root.focusedMonitor.lastIpcObject.specialWorkspace.name;

            if (specialName && specialName.startsWith("special:")) {
                root.lastSpecialWorkspace = specialName;
            }
        }

        target: root.focusedMonitor
    }

    FileView {
        id: kbLayoutFile

        // (needed only to tell several layouts apart)
        path: root.severalLayouts ? Quickshell.env("CAELESTIA_XKB_RULES_PATH") || "/usr/share/X11/xkb/rules/base.lst" : ""
        onLoaded: {
            const names = new Map();
            const layoutMatch = text().match(/! layout\n([\s\S]*?)\n\n/);
            if (layoutMatch) {
                const lines = layoutMatch[1].split("\n");
                for (const line of lines) {
                    if (!line.trim() || line.trim().startsWith("!"))
                        continue;

                    const match = line.match(/^\s*([a-z]{2,})\s+([a-zA-Z() ]+)$/);
                    if (match)
                        names.set(match[2], match[1]);
                }
            }

            const variantMatch = text().match(/! variant\n([\s\S]*?)\n\n/);
            if (variantMatch) {
                const lines = variantMatch[1].split("\n");
                for (const line of lines) {
                    if (!line.trim() || line.trim().startsWith("!"))
                        continue;

                    const match = line.match(/^\s*([a-zA-Z0-9_-]+)\s+([a-z]{2,}): (.+)$/);
                    if (match)
                        names.set(match[3], match[2]);
                }
            }
            root.kbMap = names;
        }
    }

    IpcHandler {
        function refreshDevices(): void {
            extras.refreshDevices();
        }

        function cycleSpecialWorkspace(direction: string): void {
            root.cycleSpecialWorkspace(direction);
        }

        function listSpecialWorkspaces(): string {
            return root.workspaces.values.filter(w => w.name.startsWith("special:") && w.lastIpcObject.windows > 0).map(w => w.name).join("\n");
        }

        target: "hypr"
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "refreshDevices"
        description: "Reload devices"
        // Caps/Num Lock: press and release become one refresh (two overlapping ones crashed the
        // shell in HyprExtras::refreshDevices)
        onPressed: devicesRefreshTimer.restart()
        onReleased: devicesRefreshTimer.restart()
    }

    Timer {
        id: devicesRefreshTimer

        interval: 120
        onTriggered: extras.refreshDevices()
    }

    HyprExtras {
        id: extras

        usingLua: Hyprland.usingLua
    }
}
