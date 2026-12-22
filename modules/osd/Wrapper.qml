pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Caelestia.Config
import qs.components
import qs.services

Item {
    id: root

    required property ShellScreen screen
    required property ScreenState screenState

    property bool hovered
    property bool touchPinned
    readonly property Brightness.Monitor monitor: Brightness.getMonitorForScreen(root.screen)
    readonly property bool shouldBeActive: screenState.osd && Config.osd.enabled
    readonly property real open: Math.min(1, Math.max(0, openSpring.value))
    readonly property real offsetScale: 1 - open

    // Distance from the right edge. A short pull reveals just the sliders.
    // Only distance opens the mixer, so a quick flick still gives volume.
    property real pull: -1
    readonly property bool pulling: pull >= 0
    readonly property real railDistance: 76
    readonly property real mixerDistance: 300
    // Further still, the quick notes come in its place
    readonly property real notesDistance: 440
    readonly property bool toNotes: pull > notesDistance
    readonly property real expansion: pulling ? Math.max(0, Math.min(1, (pull - railDistance) / (mixerDistance - railDistance))) : -1

    function beginPull(): void {
        timer.stop();
        hovered = false;
        content.warm = true;
        pull = screenState.osdExpanded ? mixerDistance : 0;
    }

    function pullBy(distance: real): void {
        pull = Math.max(0, distance);
    }

    function endPull(): void {
        if (!pulling)
            return;
        const showRail = pull >= 20 && !toNotes;
        if (toNotes)
            screenState.touchOpened = true;
        screenState.osdExpanded = !toNotes && expansion >= 0.5;
        screenState.osd = showRail;
        touchPinned = showRail;
        if (showRail)
            screenState.touchOpened = true;
        hovered = false;
        pull = -1;
    }

    onToNotesChanged: if (pull >= 0)
        screenState.notes = toNotes

    function cancelPull(): void {
        if (toNotes)
            screenState.notes = false;
        pull = -1;
        if (shouldBeActive && !screenState.touchOpened && !screenState.osdExpanded)
            timer.restart();
    }

    property real volume
    property bool muted
    property real sourceVolume
    property bool sourceMuted
    property real brightness

    function show(): void {
        screenState.osd = true;
        timer.restart();
    }

    Component.onCompleted: {
        volume = Audio.volume;
        muted = Audio.muted;
        sourceVolume = Audio.sourceVolume;
        sourceMuted = Audio.sourceMuted;
        brightness = root.monitor?.brightness ?? 0;
    }

    // An island floating a gap from the right edge, grown out of a small capsule there (like the
    // top island out of its pill)
    readonly property real floatGap: Tokens.spacing.medium
    // (over the last bit the capsule itself shrinks away: nothing left on the edge)
    readonly property real tail: Math.min(1, open / 0.2)
    readonly property real fullWidth: content.implicitWidth
    readonly property real fullHeight: content.implicitHeight
    // Its height for the hover zone on the edge while it's closed (unloaded then: no size of
    // its own), the last one it had, at first one slider's
    property real zoneHeight: Tokens.sizes.osd.sliderHeight + 44 + Tokens.padding.large * 2

    onFullHeightChanged: {
        if (fullHeight > 0 && !screenState.osdExpanded)
            zoneHeight = fullHeight;
    }

    onOffsetScaleChanged: {
        if (offsetScale >= 0.998 && !shouldBeActive && screenState.osdExpanded)
            screenState.osdExpanded = false;
    }

    visible: open > 0.002 || shouldBeActive || pulling
    anchors.rightMargin: floatGap
    implicitWidth: Math.round(fullWidth * (0.6 + 0.4 * open) * tail)
    implicitHeight: Math.round(fullHeight * (0.35 + 0.65 * open) * tail)
    clip: true
    // (its contents fade in once it has grown enough to hold them)
    opacity: Math.min(1, Math.max(0, (open - 0.6) / 0.35))

    SpringValue {
        id: openSpring

        stiffness: root.pulling ? 1600 : 260
        damping: root.pulling ? 80 : 33
        target: root.toNotes ? 0 : root.pulling ? Math.min(1, root.pull / root.railDistance) : root.shouldBeActive ? 1 : 0
    }

    // Only the user's own changes open it (keys, the shell's controls; hovering
    // opens it elsewhere): not automatic brightness, dimming, apps or devices
    Connections {
        function onMutedChanged(): void {
            if (Audio.userChanged())
                root.show();
            root.muted = Audio.muted;
        }

        function onVolumeChanged(): void {
            if (Audio.userChanged())
                root.show();
            root.volume = Audio.volume;
        }

        function onSourceMutedChanged(): void {
            if (Audio.userChanged())
                root.show();
            root.sourceMuted = Audio.sourceMuted;
        }

        function onSourceVolumeChanged(): void {
            if (Audio.userChanged())
                root.show();
            root.sourceVolume = Audio.sourceVolume;
        }

        target: Audio
    }

    Connections {
        function onBrightnessChanged(): void {
            root.brightness = root.monitor?.brightness ?? 0;
        }

        function onUserAdjusted(): void {
            root.show();
        }

        target: root.monitor
    }

    Connections {
        function onOsdChanged(): void {
            if (!root.screenState.osd)
                root.touchPinned = false;
        }

        function onOsdExpandedChanged(): void {
            if (root.screenState.osdExpanded) {
                root.show();
                timer.stop();
            } else if (root.screenState.osd) {
                timer.restart();
            }
        }

        target: root.screenState
    }

    Timer {
        id: timer

        interval: root.Config.osd.hideDelay
        onTriggered: {
            if (!root.hovered && !root.screenState.osdExpanded && !root.touchPinned && !root.pulling)
                root.screenState.osd = false;
        }
    }

    // Slide the rail to the right to dismiss it, or left for the mixer.
    // Vertical movement belongs to the sliders.
    Item {
        anchors.right: parent.right
        height: parent.height
        width: Math.min(root.width, content.item?.railWidth ?? 0)
        z: 1

        DragHandler {
            target: null
            acceptedDevices: PointerDevice.TouchScreen
            enabled: root.shouldBeActive && !root.pulling
            yAxis.enabled: false
            dragThreshold: 8
            property real distance
            onActiveTranslationChanged: {
                if (active)
                    distance = centroid.scenePosition.x - centroid.scenePressPosition.x;
            }
            onActiveChanged: {
                if (active) {
                    distance = centroid.scenePosition.x - centroid.scenePressPosition.x;
                } else if (distance > 20) {
                    if (root.screenState.osdExpanded)
                        root.screenState.osdExpanded = false;
                    else {
                        root.hovered = false;
                        root.screenState.osd = false;
                    }
                } else if (distance < -48) {
                    root.touchPinned = true;
                    root.screenState.touchOpened = true;
                    root.screenState.osdExpanded = true;
                }
            }
        }
    }

    Loader {
        id: content

        property bool warm: false

        anchors.centerIn: parent

        asynchronous: false
        active: Config.osd.enabled && (root.shouldBeActive || root.visible || warm)
        visible: root.visible
        enabled: root.shouldBeActive

        Timer {
            interval: 900
            running: root.Config.osd.enabled
            onTriggered: content.warm = true
        }

        sourceComponent: Content {
            pullExpansion: root.expansion
            monitor: root.monitor
            screenState: root.screenState
            volume: root.volume
            muted: root.muted
            sourceVolume: root.sourceVolume
            sourceMuted: root.sourceMuted
            brightness: root.brightness
        }
    }
}
