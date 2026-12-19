pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Wayland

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
    property real level: resting ? Laptop.oledStaticStrength : 0
    // Where they sit now (logical px)
    property point shift: Qt.point(0, 0)

    // A slow loop through the spots around the centre, two px at most
    readonly property list<point> spots: [Qt.point(0, 0), Qt.point(1, 0), Qt.point(1, 1), Qt.point(0, 1), Qt.point(-1, 1), Qt.point(-1, 0), Qt.point(-1, -1), Qt.point(0, -1), Qt.point(1, -1), Qt.point(2, 0), Qt.point(0, 2), Qt.point(-2, 0), Qt.point(0, -2)]
    property int spot: 0

    Behavior on level {
        NumberAnimation {
            duration: root.resting ? 3000 : 180
            easing.type: root.resting ? Easing.InOutSine : Easing.OutCubic
        }
    }

    onRestingChanged: {
        console.info(`oled-care: ${resting ? "rest" : "wake"} (dim ${Laptop.oledStaticStrength}, after ${Laptop.oledStaticDelay} s)`);
        // Moved as they wake, while the eye follows the hand: never a visible jump on a still screen
        if (!resting) {
            spot = (spot + 1) % spots.length;
            shift = spots[spot];
        }
        tellBars();
    }
    onEnabledChanged: if (!enabled) {
        shift = Qt.point(0, 0);
        tellBars();
    }

    // hyprflow fades and moves its title bars' icons and titles the same way
    function tellBars(): void {
        const dim = resting ? Laptop.oledStaticStrength : 0;
        Hypr.extras.message(`hyprflow-bars rest ${dim.toFixed(2)} ${shift.x} ${shift.y}`);
    }

    IdleMonitor {
        id: idle

        enabled: root.enabled
        timeout: Math.max(5, Laptop.oledStaticDelay)
        respectInhibitors: false
    }
}
