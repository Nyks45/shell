import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.Config
import qs.components.misc
import qs.services
import qs.modules.nexus
import qs.modules.gamehub

Scope {
    id: root

    property bool launcherInterrupted
    readonly property bool hasFullscreen: Hypr.focusedWorkspace?.toplevels.values.some(t => t.lastIpcObject.fullscreen > 1) ?? false

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "nexus"
        description: "Open nexus"
        onPressed: WindowFactory.create()
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "gamehub"
        description: "Toggle Game Hub"
        onPressed: GameHubWindowFactory.toggle()
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "showall"
        description: "Toggle launcher, dashboard and osd"
        onPressed: {
            if (root.hasFullscreen)
                return;
            const v = ShellState.forActive();
            v.launcher = v.dashboard = v.osd = v.utilities = !(v.launcher || v.dashboard || v.osd || v.utilities);
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "dashboard"
        description: "Toggle dashboard"
        onPressed: {
            if (root.hasFullscreen)
                return;
            const screenState = ShellState.forActive();
            screenState.dashboard = !screenState.dashboard;
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "session"
        description: "Toggle session menu"
        onPressed: {
            if (root.hasFullscreen)
                return;
            const screenState = ShellState.forActive();
            screenState.session = !screenState.session;
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "launcher"
        description: "Toggle launcher"
        onPressed: root.launcherInterrupted = false
        onReleased: {
            if (!root.launcherInterrupted && !root.hasFullscreen) {
                const screenState = ShellState.forActive();
                screenState.launcher = !screenState.launcher;
            }
            root.launcherInterrupted = false;
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "clipboard"
        description: "Clipboard history"
        onPressed: {
            // (no panels over a fullscreen app: the plain list there)
            if (root.hasFullscreen) {
                Quickshell.execDetached(["sh", "-c", "pkill fuzzel || (caelestia clipboard && sleep 0.15 && wtype -M ctrl -k v -m ctrl)"]);
                return;
            }
            const s = ShellState.forActive();
            const open = !(s.launcher && s.launcherClips);
            s.launcherClips = open;
            s.launcher = open;
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "notes"
        description: "Quick notes"
        onPressed: {
            if (root.hasFullscreen)
                return;
            const s = ShellState.forActive();
            s.notes = !s.notes;
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "launcherInterrupt"
        description: "Interrupt launcher keybind"
        onPressed: root.launcherInterrupted = true
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "sidebar"
        description: "Toggle sidebar"
        onPressed: {
            if (root.hasFullscreen || !Config.sidebar.enabled)
                return;
            const screenState = ShellState.forActive();
            screenState.sidebar = !screenState.sidebar;
        }
    }

    // A swipe in from a screen edge (hyprflow's touch_edges sends these): what hides at that edge
    // comes out (the pill, the island, the launcher, the volume island), and stays until a tap
    // outside it, as a finger can't hover. The same swipe again puts it away.
    function touchEdge(edge: string): void {
        if (root.hasFullscreen)
            return;
        const s = ShellState.forActive();
        if (!s)
            return;
        let open = false;
        if (edge === "left") {
            if (Config.bar.persistent)
                return;
            if (!s.bar)
                s.barOverlay = true;
            s.bar = open = !s.bar;
        } else if (edge === "top") {
            s.dashboard = open = !s.dashboard;
        } else if (edge === "bottom") {
            s.launcher = open = !s.launcher;
        } else if (edge === "right") {
            // Older plugins send a shortcut without the distance. Start compact.
            if (!Config.osd.enabled)
                return;
            open = !(s.osd && s.touchOpened);
            s.osdExpanded = false;
            s.osd = open;
        }
        if (open)
            s.touchOpened = true;
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "touchLeft"
        description: "Touch: swipe in from the left edge"
        onPressed: root.touchEdge("left")
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "touchTop"
        description: "Touch: swipe in from the top edge"
        onPressed: root.touchEdge("top")
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "touchRight"
        description: "Touch: swipe in from the right edge"
        onPressed: root.touchEdge("right")
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "touchBottom"
        description: "Touch: swipe in from the bottom edge"
        onPressed: root.touchEdge("bottom")
    }

    // The bar (the pill) when it hides: out and back in
    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "bar"
        description: "Show or hide the bar"
        onPressed: {
            if (root.hasFullscreen)
                return;
            const screenState = ShellState.forActive();
            screenState.bar = !screenState.bar;
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "utilities"
        description: "Toggle utilities"
        onPressed: {
            if (root.hasFullscreen)
                return;
            const screenState = ShellState.forActive();
            screenState.utilities = !screenState.utilities;
        }
    }

    IpcHandler {
        function toggle(drawer: string): void {
            if (list().split("\n").includes(drawer)) {
                if (root.hasFullscreen && ["launcher", "session", "dashboard"].includes(drawer))
                    return;
                const screenState = ShellState.forActive();
                screenState[drawer] = !screenState[drawer];
            } else {
                console.warn(lc, `Drawer "${drawer}" does not exist`);
            }
        }

        function list(): string {
            const screenState = ShellState.forActive();
            return Object.keys(screenState).filter(k => typeof screenState[k] === "boolean").join("\n");
        }

        function isOpen(drawer: string): string {
            const screenState = ShellState.forActive();
            if (typeof screenState[drawer] !== "boolean")
                return "unknown";
            // (these are pages of the island now)
            const page = ({
                    sidebar: "notifications",
                    utilities: "quick",
                    session: "power"
                })[drawer];
            return screenState[drawer] || (page && screenState.islandPage === page) ? "1" : "0";
        }

        target: "drawers"
    }

    // Paint: `caelestia shell paint open` (a blank page) or `paint file <path>`
    IpcHandler {
        function open(): void {
            Paint.open("");
        }

        function file(path: string): void {
            Paint.open(path);
        }

        target: "paint"
    }

    IpcHandler {
        function open(): void {
            WindowFactory.create();
        }

        // At a page: `caelestia shell nexus openPage wallpaper live`
        function openPage(page: string, sub: string): void {
            if (page === "wallpaper" && sub === "colours") {
                WindowFactory.createAt("colours", []);
                return;
            }
            const subs = {
                live: [4],
                playlists: [4, 6],
                workshop: [4, 7],
                wallpapers: [1],
                colours: [3],
                batteryUse: [1]
            };
            WindowFactory.createAt(page, subs[sub] ?? []);
        }

        // Where the Settings window is (for scripts and tests): page, sub-page
        // path, history position and the back/forward state
        function state(): string {
            return WindowFactory.windowState;
        }

        // The window's navigation, as its buttons and pages do it
        function back(): void {
            WindowFactory.navigate("back", 0);
        }

        function forward(): void {
            WindowFactory.navigate("forward", 0);
        }

        function up(): void {
            WindowFactory.navigate("up", 0);
        }

        function openSub(idx: int): void {
            WindowFactory.navigate("openSub", idx);
        }

        function closeSub(): void {
            WindowFactory.navigate("closeSub", 0);
        }

        target: "nexus"
    }

    IpcHandler {
        function open(): void {
            GameHubWindowFactory.create("", "");
        }

        function close(): void {
            GameHubWindowFactory.close();
        }

        function toggle(): void {
            GameHubWindowFactory.toggle();
        }

        function openPage(page: string): void {
            GameHubWindowFactory.create(page, "");
        }

        function openGame(key: string): void {
            GameHubWindowFactory.openGame(key);
        }

        function navigate(action: string, arg: string): void {
            GameHubWindowFactory.navigate(action, arg);
        }

        function back(): void {
            GameHubWindowFactory.navigate("back", "");
        }

        function state(): string {
            return GameHubWindowFactory.windowState;
        }

        target: "gamehub"
    }

    IpcHandler {
        function info(title: string, message: string, icon: string): void {
            Toaster.toast(title, message, icon, Toast.Info);
        }

        function success(title: string, message: string, icon: string): void {
            Toaster.toast(title, message, icon, Toast.Success);
        }

        function warn(title: string, message: string, icon: string): void {
            Toaster.toast(title, message, icon, Toast.Warning);
        }

        function error(title: string, message: string, icon: string): void {
            Toaster.toast(title, message, icon, Toast.Error);
        }

        target: "toaster"
    }

    LoggingCategory {
        id: lc

        name: "caelestia.qml.shortcuts"
        defaultLogLevel: LoggingCategory.Info
    }
}
