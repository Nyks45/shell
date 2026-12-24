import QtQuick
import QtQuick.Effects

// A light/dark checkerboard: what shows through transparent pixels. One small tile, repeated by the
// graphics chip: the page zoomed in is many times the screen.
Item {
    id: root

    property real cell: 10
    property real radius
    property color light: "#ffffff"
    property color dark: "#d6d6d6"

    layer.enabled: radius > 0
    layer.effect: MultiEffect {
        maskEnabled: true
        maskSource: mask
        maskThresholdMin: 0.5
        maskSpreadAtMin: 1
    }

    Image {
        readonly property int c: Math.max(2, Math.round(root.cell))

        anchors.fill: parent
        fillMode: Image.Tile
        horizontalAlignment: Image.AlignLeft
        verticalAlignment: Image.AlignTop
        smooth: false
        sourceSize: Qt.size(c * 2, c * 2)
        source: `data:image/svg+xml;utf8,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" width="${c * 2}" height="${c * 2}" shape-rendering="crispEdges"><path fill="${root.light}" d="M0 0h${c * 2}v${c * 2}H0z"/><path fill="${root.dark}" d="M0 0h${c}v${c}H0zM${c} ${c}h${c}v${c}H${c}z"/></svg>`)}`
    }

    Rectangle {
        id: mask

        anchors.fill: parent
        radius: root.radius
        visible: false
        layer.enabled: root.radius > 0
    }
}
