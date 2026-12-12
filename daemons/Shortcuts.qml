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
            return screenState[drawer] ? "1" : "0";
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
                colours: [3]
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
