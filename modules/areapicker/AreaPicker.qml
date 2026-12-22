pragma ComponentBehavior: Bound

import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.components.containers
import qs.components.misc
import qs.services

Scope {
    LazyLoader {
        id: root

        property bool freeze
        property bool closing
        property bool clipboardOnly
        // The area's text is read and copied instead of its picture
        property bool textOnly

        function start(frozen: bool, clipboard: bool, text: bool): void {
            freeze = frozen;
            closing = false;
            clipboardOnly = clipboard;
            textOnly = text;
            activeAsync = true;
        }

        Variants {
            model: Screens.screens

            StyledWindow {
                id: win

                required property ShellScreen modelData

                screen: modelData
                name: "area-picker"
                WlrLayershell.exclusionMode: ExclusionMode.Ignore
                WlrLayershell.layer: WlrLayer.Overlay
                WlrLayershell.keyboardFocus: root.closing ? WlrKeyboardFocus.None : WlrKeyboardFocus.Exclusive
                mask: root.closing ? empty : null

                anchors.top: true
                anchors.bottom: true
                anchors.left: true
                anchors.right: true

                Region {
                    id: empty
                }

                Picker {
                    loader: root
                    screen: win.modelData
                }
            }
        }
    }

    // The whole screen, through the same handling as the picker's (Print)
    IpcHandler {
        function screen(): void {
            Screenshots.captureScreen();
        }

        target: "screenshot"
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "screenshotScreen"
        description: "Screenshot of the whole screen"
        onPressed: Screenshots.captureScreen()
    }

    IpcHandler {
        function open(): void {
            root.start(false, false, false);
        }

        function openFreeze(): void {
            root.start(true, false, false);
        }

        function openClip(): void {
            root.start(false, true, false);
        }

        function openFreezeClip(): void {
            root.start(true, true, false);
        }

        // qs -c caelestia ipc call picker openText
        function openText(): void {
            root.start(true, true, true);
        }

        target: "picker"
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "screenshot"
        description: "Open screenshot tool"
        onPressed: root.start(false, false, false)
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "screenshotFreeze"
        description: "Open screenshot tool (freeze mode)"
        onPressed: root.start(true, false, false)
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "screenshotClip"
        description: "Open screenshot tool (clipboard)"
        onPressed: root.start(false, true, false)
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "screenshotFreezeClip"
        description: "Open screenshot tool (freeze mode, clipboard)"
        onPressed: root.start(true, true, false)
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "screenshotText"
        description: "Copy text from an area of the screen"
        onPressed: root.start(true, true, true)
    }
}
