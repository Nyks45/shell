import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import Caelestia.State
import qs.services
import qs.utils

Scope {
    id: root

    property bool gameRunning: false
    property bool enabledAutomatically: false

    readonly property string gameWindows: {
        const pids = new Set();
        for (const toplevel of Hypr.toplevels.values) {
            const window = toplevel.lastIpcObject;
            if (!window?.mapped)
                continue;
            const appClass = window.class ?? "";
            if (window.tags?.some(tag => tag === "game" || tag === "game*")
                || /^(?:steam_app_(?:[0-9]+|default)|gamescope)$/i.test(appClass))
                return "game";
            // Faugus can start the Steam client with its own launch environment.
            if (window.pid > 0 && !/^steam(?:webhelper)?$/i.test(appClass))
                pids.add(window.pid);
        }
        return Array.from(pids).sort((a, b) => a - b).join(",");
    }

    function updateGameSession(running: bool): void {
        if (gameRunning === running)
            return;
        gameRunning = running;
        if (running && !RuntimeState.gameMode) {
            enabledAutomatically = true;
            RuntimeState.gameMode = true;
        } else if (!running && enabledAutomatically) {
            enabledAutomatically = false;
            RuntimeState.gameMode = false;
        }
    }

    function applyGameMode(): void {
        Hypr.extras.applyOptions({
            "animations:enabled": 0,
            "decoration:shadow:enabled": 0,
            "decoration:blur:enabled": 0,
            "general:gaps_in": 0,
            "general:gaps_out": 0,
            "general:border_size": 1,
            "decoration:rounding": 0,
            "general:allow_tearing": 1
        });
    }

    function syncState(enableDisable: bool): void {
        if (RuntimeState.gameMode) {
            root.applyGameMode();
            if (GlobalConfig.utilities.toasts.gameModeChanged)
                Toaster.toast(Tr.tr("Game mode enabled"), Tr.tr("Disabled Hyprland animations, blur, gaps and shadows"), "gamepad");
        } else if (enableDisable) {
            Hypr.extras.message("reload");
            if (GlobalConfig.utilities.toasts.gameModeChanged)
                Toaster.toast(Tr.tr("Game mode disabled"), Tr.tr("Hyprland settings restored"), "gamepad");
        }
    }

    onGameWindowsChanged: gameWindowTimer.restart()

    Component.onCompleted: {
        syncState(false);
        gameWindowTimer.restart();
    }

    Timer {
        id: gameWindowTimer

        interval: 150
        onTriggered: {
            if (root.gameWindows === "game" || !root.gameWindows) {
                root.updateGameSession(root.gameWindows === "game");
            } else if (gameWindowProbe.running) {
                restart();
            } else {
                gameWindowProbe.windows = root.gameWindows;
                gameWindowProbe.running = true;
            }
        }
    }

    Process {
        id: gameWindowProbe

        property string windows

        command: [`${Paths.libdir}/caelestia-gaming`, "game-windows", ...windows.split(",")]
        stdout: StdioCollector {
            onStreamFinished: {
                if (gameWindowProbe.windows === root.gameWindows)
                    root.updateGameSession(text.trim() === "true");
            }
        }
    }

    Connections {
        function onGameModeChanged(): void {
            if (!RuntimeState.gameMode)
                root.enabledAutomatically = false;
            root.syncState(true);
        }

        target: RuntimeState
    }

    Connections {
        function onConfigReloaded(): void {
            if (RuntimeState.gameMode)
                root.applyGameMode();
        }

        target: Hypr
    }

    IpcHandler {
        function isEnabled(): bool {
            return RuntimeState.gameMode;
        }

        function toggle(): void {
            RuntimeState.gameMode = !RuntimeState.gameMode;
        }

        function enable(): void {
            RuntimeState.gameMode = true;
        }

        function disable(): void {
            RuntimeState.gameMode = false;
        }

        target: "gameMode"
    }
}
