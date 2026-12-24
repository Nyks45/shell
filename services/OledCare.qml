pragma Singleton

import QtQuick
import Quickshell
import qs.components.misc

// OLED care for what the shell keeps on screen (the bar, desktop widgets and icons) and for
// hyprflow's title bars: after a while without input they rest, their bright parts (icons, text)
// fading a little, and each time they wake they sit a pixel or two elsewhere, so no pixel lights
// the same spot for hours. The compositor tells when input stops and starts (ext-idle-notify):
// nothing is captured, polled or drawn over the screen, and any key, pointer or touch brings
// everything back at once.
Singleton {
    id: root

    readonly property bool enabled: Laptop.loaded && Laptop.oledStaticDim
    // Resting: no input for Laptop.oledStaticDelay seconds (videos included: what's static over a
    // video is exactly what needs it)
    readonly property bool resting: enabled && idle.isIdle
    // How far the bright parts have faded: 0 .. Laptop.oledStaticStrength, slow going, quick back
    readonly property real targetLevel: resting ? Laptop.oledStaticStrength : 0
    property real level: 0
    // An open panel (dashboard, launcher, notes, a notification that stays) may be being read: its
    // content fades later, and less, like the windows beside a video
    property bool panelsRest: false
    property real panelLevel: 0

    // Where they sit now (logical px)
    readonly property point shift: enabled ? spots[spot] : Qt.point(0, 0)

    // Desktop widgets and icons also wander further, over days: a loose loop around where they were
    // put, so slow (and only taken up as you come back) that they never seem to move
    readonly property bool drifts: enabled && (Laptop.saved.oledDrift ?? true)
    property double driftAt: Date.now()
    readonly property point drift: driftFor(16, 12)
    readonly property point iconDrift: driftFor(8, 6)

    function driftFor(reachX: real, reachY: real): point {
        if (!drifts)
            return shift;
        const days = driftAt / 86400000;
        return Qt.point(Math.round(reachX * Math.sin(days * 2 * Math.PI / 6.3)) + shift.x, Math.round(reachY * Math.sin(days * 2 * Math.PI / 8.9)) + shift.y);
    }

    // A slow loop through the spots around the centre, two px at most
    readonly property list<point> spots: [Qt.point(0, 0), Qt.point(1, 0), Qt.point(1, 1), Qt.point(0, 1), Qt.point(-1, 1), Qt.point(-1, 0), Qt.point(-1, -1), Qt.point(0, -1), Qt.point(1, -1), Qt.point(2, 0), Qt.point(0, 2), Qt.point(-2, 0), Qt.point(0, -2)]
    property int spot: 0

    NumberAnimation {
        id: panelFade
        target: root
        property: "panelLevel"
        easing.type: Easing.InOutSine
    }

    onPanelsRestChanged: {
        panelFade.stop();
        panelFade.duration = panelsRest ? 6000 : 180;
        panelFade.to = panelsRest ? Laptop.oledStaticStrength * 0.7 : 0;
        panelFade.start();
    }

    Timer {
        running: root.resting && !root.panelsRest
        interval: 45000
        onTriggered: root.panelsRest = true
    }

    NumberAnimation {
        id: fade
        target: root
        property: "level"
    }

    // Set timing before starting. A Behavior can start with the previous rest duration on wake.
    onTargetLevelChanged: {
        fade.stop();
        fade.duration = targetLevel > 0 ? 3000 : 180;
        fade.easing.type = targetLevel > 0 ? Easing.InOutSine : Easing.OutCubic;
        fade.to = targetLevel;
        fade.start();
        Qt.callLater(tellBars);
    }

    onRestingChanged: {
        console.info(`oled-care: ${resting ? "rest" : "wake"} (dim ${Laptop.oledStaticStrength}, after ${Laptop.oledStaticDelay} s)`);
        if (!resting)
            panelsRest = false;
        if (!resting && enabled) {
            spot = (spot + 1) % spots.length;
            driftAt = Date.now();
        }
    }
    onEnabledChanged: if (!enabled) {
        spot = 0;
        Qt.callLater(tellBars);
    }

    readonly property bool wallpaper: Laptop.saved.oledWallpaper ?? true
    onWallpaperChanged: Qt.callLater(tellBars)

    // Reconcile a previous shell's rest state on startup, even when care is disabled.
    Component.onCompleted: Qt.callLater(tellBars)

    function tellBars(): void {
        Hypr.extras.message(`hyprflow-bars rest ${targetLevel.toFixed(2)} ${shift.x} ${shift.y} ${wallpaper ? 1 : 0}`);
    }

    IdleAfter {
        id: idle

        on: root.enabled
        after: Math.max(5, Laptop.oledStaticDelay)
        respectInhibitors: false
    }
}
