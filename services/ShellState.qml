pragma Singleton

import QtQuick
import Quickshell
import Caelestia
import qs.components
import qs.services

Singleton {
    property ShellRoot shellRoot
    property bool dpmsOff: false
    // Set by the lock screen
    property bool locked: false
    // Someone can see the desktop: nothing in a window needs to be kept fresh otherwise
    readonly property bool desktopSeen: !dpmsOff && !locked
    // The presence sensor sees someone again after nobody was there (LaptopMonitor)
    signal cameBack
    property bool _autoTouchMode: false
    readonly property string touchModePref: String(HyprSettings.value("plugin:hyprflow:touch_mode", HyprSettings.saved?.hyprflow?.touch_mode ?? "auto"))
    readonly property bool touchMode: touchModePref === "on" ? true : touchModePref === "off" ? false : _autoTouchMode

    // Controls sized for a finger, eased in and out (0 .. 1), so nothing jumps between finger and
    // mouse: everything sized by touch mode follows this
    property real touch: touchMode ? 1 : 0

    Behavior on touch {
        NumberAnimation {
            duration: 260
            easing.type: Easing.OutCubic
        }
    }

    // On at once (a finger needs the bigger controls now); off only once the mouse or touchpad has
    // been in use for a moment, so a brush of the touchpad mid-tap changes nothing
    function setAutoTouchMode(on: bool): void {
        if (on) {
            touchOffDelay.stop();
            _autoTouchMode = true;
        } else if (_autoTouchMode && !touchOffDelay.running) {
            touchOffDelay.start();
        }
    }

    Timer {
        id: touchOffDelay

        interval: 1500
        onTriggered: _autoTouchMode = false
    }

    function anySidebarOpen(): bool {
        return states.instances.some(s => s.sidebar);
    }

    function forScreen(screen: ShellScreen): ScreenState {
        for (const s of states.instances)
            if (s.modelData === screen)
                return s;
        return null;
    }

    // Matched by name: after sleep (or a monitor reconnect) Hyprland re-creates
    // its monitor objects, so comparing objects found nothing and the launcher,
    // shortcuts and everything else "for the active screen" stopped working.
    function forActive(): ScreenState {
        const name = Hypr.focusedMonitor?.name;
        for (const s of states.instances)
            if (s.modelData?.name === name)
                return s;
        return states.instances.length > 0 ? states.instances[0] : null;
    }

    function componentsFor(screen: ShellScreen): Components {
        for (const c of components.instances)
            if (c.modelData === screen)
                return c;
        return null;
    }

    function componentsForActive(): Components {
        const name = Hypr.focusedMonitor?.name;
        for (const c of components.instances)
            if (c.modelData?.name === name)
                return c;
        return components.instances.length > 0 ? components.instances[0] : null;
    }

    Variants {
        id: states

        model: Screens.screens

        ScreenState {}
    }

    Variants {
        id: components

        model: Screens.screens

        Components {}
    }

    component Components: QtObject {
        required property ShellScreen modelData

        property var background
        property var rootWindow
        property var interactionWrapper
        property var bar
        property var panels

        function find(name: string, rootItem: Item): var {
            return CUtils.findChild(rootItem ?? rootWindow?.contentItem, name);
        }

        function findAll(name: string, rootItem: Item): var {
            return CUtils.findChildren(rootItem ?? rootWindow?.contentItem, name);
        }

        function findMatching(pattern: string, rootItem: Item): var {
            return CUtils.findChildrenMatching(rootItem ?? rootWindow?.contentItem, pattern);
        }
    }

    component ComponentRef: QtObject {
        required property ShellScreen screen
        required property string slot
        required property var component

        readonly property QtObject target: ShellState.componentsFor(screen)

        onTargetChanged: {
            if (target)
                target[slot] = component;
        }
        Component.onDestruction: {
            if (target && target[slot] === component)
                target[slot] = null;
        }
    }
}
