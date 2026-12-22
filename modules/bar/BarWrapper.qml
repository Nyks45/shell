pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Caelestia.Config
import qs.components
import qs.services
import qs.utils
import qs.modules.bar.popouts as BarPopouts

Item {
    id: root

    required property ShellScreen screen
    required property ScreenState screenState
    required property BarPopouts.Wrapper popouts
    required property bool fullscreen

    readonly property bool disabled: Strings.testRegexList(Config.bar.excludedScreens, screen.name)

    readonly property int clampedWidth: Math.max(Config.border.minThickness, implicitWidth)
    readonly property int padding: Math.max(Tokens.padding.small, Config.border.thickness)
    readonly property int contentWidth: Tokens.sizes.bar.innerWidth + padding * 2
    // The pill: it floats this far from the edge, springs out like the top island, and its
    // shape (drawn by the drawers, ContentWindow) spans pillTop .. pillBottom
    readonly property int pillGap: Tokens.spacing.medium
    readonly property Item barItem: content.item
    readonly property real pillX: content.x
    readonly property real pillTop: (content.item as Bar)?.pillTop ?? height / 2
    readonly property real pillBottom: (content.item as Bar)?.pillBottom ?? height / 2
    readonly property real reveal: revealSpring.value
    // The pill sits in the middle of the edge
    readonly property real pillCenter: height / 2
    // Desktop mode (hyprflow) keeps the bar, with its taskbar, always shown.
    readonly property bool persistent: Config.bar.persistent
    // (the pill has a gap on both sides: the one after it is where its menus start)
    readonly property int exclusiveZone: !disabled && (persistent || (screenState.bar && !screenState.barOverlay)) ? contentWidth + pillGap * 2 : 0
    readonly property bool shouldBeVisible: !fullscreen && !disabled && (persistent || screenState.bar || isHovered || minimizePeek)
    property bool isHovered
    // A window minimizing into (or restoring out of) the pill while it's hidden (hyprflow's
    // genie): the pill comes out meanwhile, so the window pours into an icon that's there
    property bool minimizePeek

    Connections {
        function onRawEvent(event: HyprlandEvent): void {
            if (event.name !== "minimized")
                return;
            const address = event.data.split(",")[0];
            const t = Hyprland.toplevels.values.find(t => t.address === address);
            if (t && t.monitor?.name === root.screen?.name) {
                root.minimizePeek = true;
                peekTimer.restart();
            }
        }

        target: Hyprland
    }

    Timer {
        id: peekTimer

        // (the genie's ~0.5 s, and a moment to see where it went)
        interval: 1300
        onTriggered: root.minimizePeek = false
    }

    // A finger pulling the pill out from the left edge, or back in by the pill: it follows the
    // finger and settles at the nearer end (a flick decides), like the top island and the volume
    // rail. Further on the launcher opens under the finger, and the pill goes back in meanwhile.
    // Distance from the edge; -1 when not pulling.
    property real pull: -1
    property real pullBase
    readonly property bool pulling: pull >= 0
    readonly property real pullDistance: contentWidth + pillGap * 2
    required property var launcher
    readonly property bool canLaunch: Config.launcher.enabled
    readonly property real launchStart: pullDistance + 24
    readonly property real launchPull: launchStart + 260
    readonly property real launching: canLaunch ? Math.max(0, Math.min(1, (pull - launchStart) / (launchPull - launchStart))) : 0

    onLaunchingChanged: if (pulling)
        launcher.follow(launching)

    function beginPull(): void {
        content.warm = true;
        pullBase = persistent || screenState.bar ? pullDistance : 0;
        pull = pullBase;
        if (canLaunch)
            launcher.beginFollow();
    }

    function pullBy(distance: real): void {
        if (pulling)
            pull = Math.max(persistent ? pullDistance : 0, Math.min(canLaunch ? launchPull : pullDistance * 1.15, pullBase + distance));
    }

    function endPull(vel: real): void {
        if (!pulling)
            return;
        const projected = pull + Math.max(-1.5, Math.min(1.5, vel)) * 160;
        // Only once the finger itself went on past the pill: a quick short swipe is for the pill
        const launch = canLaunch && pull > launchStart && projected > (pullDistance + launchPull) / 2;
        const show = !launch && projected >= pullDistance / 2;
        pull = -1;
        if (canLaunch)
            launcher.endFollow(launch);
        if (persistent) {
            if (launch)
                screenState.touchOpened = true;
            return;
        }
        if (show && !screenState.bar)
            screenState.barOverlay = true;
        screenState.bar = show;
        if (show || launch)
            screenState.touchOpened = true;
        if (!show)
            closeTray();
    }

    function closeTray(): void {
        (content.item as Bar)?.closeTray();
    }

    function checkPopout(y: real): void {
        (content.item as Bar)?.checkPopout(y);
    }

    function handleWheel(y: real, angleDelta: point): void {
        (content.item as Bar)?.handleWheel(y, angleDelta);
    }

    SpringValue {
        id: revealSpring

        stiffness: root.pulling ? 1600 : 300
        damping: root.pulling ? 80 : 33
        target: root.pulling ? (root.persistent ? 1 : Math.min(1.15, root.pull / root.pullDistance) * (1 - root.launching)) : root.shouldBeVisible ? 1 : 0
    }

    visible: width > Config.border.thickness
    implicitWidth: fullscreen ? 0 : Config.border.thickness + (contentWidth + pillGap * 2 - Config.border.thickness) * Math.max(0, reveal)

    Loader {
        id: content

        property bool warm: false

        anchors.top: parent.top
        anchors.bottom: parent.bottom
        // It stays put a gap from the edge (it grows in place)
        x: root.pillGap

        active: !root.disabled && (root.shouldBeVisible || root.reveal > 0.01 || warm)
        enabled: root.shouldBeVisible
        // Its contents fade in as it comes out (and rest with OLED care: a little dimmer, moved)
        opacity: Math.min(1, Math.max(0, (root.reveal - 0.4) / 0.5)) * (1 - OledCare.level)
        transform: Translate {
            x: OledCare.shift.x
            y: OledCare.shift.y
        }
        scale: 0.6 + 0.4 * Math.min(1, Math.max(0, root.reveal))

        Timer {
            interval: 600
            running: !root.disabled
            onTriggered: content.warm = true
        }

        sourceComponent: Bar {
            width: root.contentWidth
            pillCenter: root.pillCenter
            screen: root.screen
            screenState: root.screenState
            popouts: root.popouts
            fullscreen: root.fullscreen
        }
    }

    // A finger sliding the pill toward the edge takes it back in, following the finger; taps and
    // vertical moves stay the bar's (its buttons, workspaces, scrolling)
    Item {
        anchors.fill: content
        z: 1

        DragHandler {
            id: pillDrag

            target: null
            acceptedDevices: PointerDevice.TouchScreen
            enabled: root.shouldBeVisible && !root.fullscreen
            yAxis.enabled: false
            dragThreshold: 10
            property real lastX
            property double lastT
            property real vel

            onActiveChanged: {
                if (active) {
                    lastX = centroid.scenePosition.x;
                    lastT = Date.now();
                    vel = 0;
                    root.popouts.hasCurrent = false;
                    root.beginPull();
                    root.pullBy(centroid.scenePosition.x - centroid.scenePressPosition.x);
                } else {
                    root.endPull(Date.now() - lastT > 80 ? 0 : vel);
                }
            }
            onCentroidChanged: {
                if (!active)
                    return;
                const now = Date.now();
                vel = 0.5 * vel + 0.5 * (centroid.scenePosition.x - lastX) / Math.max(1, now - lastT);
                lastX = centroid.scenePosition.x;
                lastT = now;
                root.pullBy(centroid.scenePosition.x - centroid.scenePressPosition.x);
            }
        }
    }
}
