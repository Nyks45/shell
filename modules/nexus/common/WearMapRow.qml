pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Caelestia.Config
import qs.components
import qs.services
import Caelestia.I18n

// How much light each spot of the built-in panel has given so far (hyprflow's Wear.cpp keeps the
// count): the more, the brighter on this little picture of the screen.
ConnectedRect {
    id: root

    property var wear: null
    readonly property bool known: wear !== null && wear.hours >= 0.5
    readonly property real peak: known ? Math.max(1e-9, ...wear.cells) : 1
    // The most used of nine parts of the screen, against the average
    readonly property var most: {
        if (!known)
            return null;
        const sums = new Array(9).fill(0);
        let all = 0;
        wear.cells.forEach((c, i) => {
            sums[Math.floor(Math.floor(i / wear.w) * 3 / wear.h) * 3 + Math.floor((i % wear.w) * 3 / wear.w)] += c;
            all += c;
        });
        if (all <= 0)
            return null;
        const n = sums.indexOf(Math.max(...sums));
        const names = [Tr.tr("top left"), Tr.tr("top middle"), Tr.tr("top right"), Tr.tr("middle left"), Tr.tr("centre"), Tr.tr("middle right"), Tr.tr("bottom left"), Tr.tr("bottom middle"), Tr.tr("bottom right")];
        return {
            name: names[n],
            times: sums[n] * 9 / all
        };
    }

    Layout.fillWidth: true
    implicitHeight: Math.ceil(row.implicitHeight) + Tokens.padding.medium * 2
    onWearChanged: canvas.requestPaint()

    FileView {
        path: `${Quickshell.env("XDG_STATE_HOME") || `${Quickshell.env("HOME")}/.local/state`}/hyprflow/wear.json`
        printErrors: false
        onLoaded: {
            try {
                const d = JSON.parse(text());
                if (Array.isArray(d?.cells) && d.w > 0 && d.h > 0 && d.cells.length === d.w * d.h)
                    root.wear = d;
            } catch (e) {}
        }
    }

    RowLayout {
        id: row

        anchors.fill: parent
        anchors.margins: Tokens.padding.medium
        anchors.leftMargin: Tokens.padding.largeIncreased
        anchors.rightMargin: Tokens.padding.largeIncreased
        spacing: Tokens.spacing.large

        ColumnLayout {
            Layout.fillWidth: true
            spacing: 0

            StyledText {
                Layout.fillWidth: true
                text: Tr.tr("Wear map")
                font: Tokens.font.body.small
            }

            StyledText {
                Layout.fillWidth: true
                text: root.most === null ? Tr.tr("Where the panel has been bright the longest. It starts to show after half an hour of use") : root.most.times < 1.15 ? Tr.tr("Where the panel has been bright the longest, over %1 h. So far it is used evenly. Spots used the most get rested a little more").arg(root.wear.hours.toFixed(root.wear.hours < 10 ? 1 : 0)) : Tr.tr("Where the panel has been bright the longest, over %1 h. Most used: %2, %3 times the average. Spots used the most get rested a little more").arg(root.wear.hours.toFixed(root.wear.hours < 10 ? 1 : 0)).arg(root.most.name).arg(root.most.times.toFixed(1))
                color: Colours.palette.m3outline
                font: Tokens.font.label.small
                wrapMode: Text.WordWrap
            }
        }

        StyledRect {
            implicitWidth: 160
            implicitHeight: 100
            radius: Tokens.rounding.small
            color: Colours.palette.m3surfaceContainerHighest
            clip: true

            Canvas {
                id: canvas

                readonly property color ink: Colours.palette.m3primary

                anchors.fill: parent
                onInkChanged: requestPaint()
                onPaint: {
                    const ctx = getContext("2d");
                    ctx.clearRect(0, 0, width, height);
                    if (!root.known)
                        return;
                    const m = root.wear;
                    const at = (n, of, size) => Math.floor(n * size / of);
                    for (let i = 0; i < m.cells.length; i++) {
                        const x = i % m.w;
                        const y = Math.floor(i / m.w);
                        const left = at(x, m.w, width);
                        const top = at(y, m.h, height);
                        ctx.fillStyle = Qt.rgba(ink.r, ink.g, ink.b, Math.min(1, m.cells[i] / root.peak));
                        // (whole pixels: neighbours neither overlap nor leave a seam)
                        ctx.fillRect(left, top, at(x + 1, m.w, width) - left, at(y + 1, m.h, height) - top);
                    }
                }
            }
        }
    }
}
