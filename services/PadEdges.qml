pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import qs.services
import qs.utils

// One finger along the touchpad's left or right edge: volume or brightness, like a dial. The
// helper (extras/padedge) tells how far; the volume and brightness island shows it.
Singleton {
    id: root

    // "volume" | "brightness" | "off"
    readonly property string left: Laptop.saved.padEdgeLeft ?? "volume"
    readonly property string right: Laptop.saved.padEdgeRight ?? "brightness"

    // Where a slide is now: kept here, so rounding along the way loses nothing. NaN between slides.
    property real level: NaN
    property string moving

    function slide(action: string, mm: real): void {
        // (most of the touchpad's height for the whole range)
        const step = mm / 65;
        if (action === "volume") {
            if (moving !== action || !Number.isFinite(level))
                level = Audio.volume;
            level = Math.max(0, Math.min(1, level + step));
            Audio.setVolume(level);
        } else if (action === "brightness") {
            const m = Brightness.getMonitor("active");
            if (!m?.available)
                return;
            if (moving !== action || !Number.isFinite(level))
                level = m.brightness;
            // Finer where it's dark: there a small step is a big change
            level = Math.max(0.01, Math.min(1, level + step * Math.max(0.25, Math.min(1, 0.2 + level))));
            m.setBrightness(level);
        }
        moving = action;
    }

    Process {
        running: root.left !== "off" || root.right !== "off"
        command: [`${Paths.libdir}/caelestia-padedge`]
        // (it ends when this closes)
        stdinEnabled: true
        stdout: SplitParser {
            onRead: line => {
                const [side, mm] = line.split(" ");
                if (side === "end") {
                    root.level = NaN;
                    root.moving = "";
                } else if (Number.isFinite(Number(mm))) {
                    root.slide(side === "left" ? root.left : root.right, Number(mm));
                }
            }
        }
    }
}
