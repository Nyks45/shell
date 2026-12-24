pragma ComponentBehavior: Bound

import QtQuick
import Caelestia.Config
import Caelestia.Services
import qs.components
import qs.services

// Something's playing: a few slim bars moving with the sound (the audio visualiser, like the
// lock screen's), resting low when it's paused
Item {
    id: root

    property bool playing
    property int count: 5
    property color colour: Colours.palette.m3primary

    // Looked at 30 times a second, not moved along with every frame: each change draws the whole
    // island again
    property var levels: []

    function look(): void {
        const v = Audio.cava.values;
        const out = [];
        for (let j = 0; j < count; j++) {
            const a = Math.floor(j * v.length / count);
            const b = Math.max(a + 1, Math.floor((j + 1) * v.length / count));
            let sum = 0, n = 0;
            for (let i = a; i < b && i < v.length; i++) {
                sum += v[i];
                n++;
            }
            out.push(n > 0 ? Math.max(0.15, Math.min(1, sum / n)) : 0.15);
        }
        levels = out;
    }

    Timer {
        running: root.visible && root.playing
        interval: 33
        repeat: true
        triggeredOnStart: true
        onTriggered: root.look()
    }

    implicitWidth: count * 3 + Math.max(0, count - 1) * 2
    implicitHeight: 14

    ServiceRef {
        service: root.visible && root.playing ? Audio.cava : null
    }

    Row {
        anchors.fill: parent
        spacing: 2

        Repeater {
            model: root.count

            Item {
                required property int index

                width: 3
                height: root.height

                StyledRect {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width
                    height: Math.max(3, parent.height * (root.playing ? (root.levels[parent.index] ?? 0.15) : 0.15))
                    radius: width / 2
                    color: root.colour
                }
            }
        }
    }
}
