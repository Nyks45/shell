import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Caelestia.Services
import Caelestia.State
import qs.services

Scope {
    id: root

    Connections {
        function onInhibitIdleChanged(): void {
            if (RuntimeState.inhibitIdle)
                RuntimeState.inhibitingIdleSince = new Date().getTime();
        }

        target: RuntimeState
    }

    // Asked for by hand, by an app showing a video or a stream, or a call going on
    LazyLoader {
        active: RuntimeState.inhibitIdle || ScreenKeeper.active || CallMode.active

        Scope {
            id: keeper

            // Hyprland looks at a request once, as it comes, and drops it when its window isn't on the
            // screen yet (then only a window switch made it count): asked once the window is there, and
            // again after a screen came or went
            property bool ready

            Timer {
                id: settle

                interval: 400
                running: true
                onTriggered: keeper.ready = true
            }

            Connections {
                function onScreensChanged(): void {
                    keeper.ready = false;
                    settle.restart();
                }

                target: Quickshell
            }

            IdleInhibitor {
                enabled: keeper.ready
                window: PanelWindow {
                    implicitWidth: 0
                    implicitHeight: 0
                    color: "transparent"
                    mask: Region {}
                }
            }
        }
    }

    IpcHandler {
        function isEnabled(): bool {
            return RuntimeState.inhibitIdle;
        }

        function toggle(): void {
            RuntimeState.inhibitIdle = !RuntimeState.inhibitIdle;
        }

        function enable(): void {
            RuntimeState.inhibitIdle = true;
        }

        function disable(): void {
            RuntimeState.inhibitIdle = false;
        }

        target: "idleInhibitor"
    }
}
