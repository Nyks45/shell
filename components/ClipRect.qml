import QtQuick
import Caelestia.Components

Item {
    id: root

    property real radius
    property real topLeftRadius: radius
    property real topRightRadius: radius
    property real bottomRightRadius: radius
    property real bottomLeftRadius: radius
    property color color: "transparent"
    default property alias contentData: contentItem.data
    readonly property bool useMask: GraphicsInfo.api !== GraphicsInfo.Software
    readonly property bool activeMask: useMask && visible && width > 0 && height > 0 && (topLeftRadius > 0 || topRightRadius > 0 || bottomRightRadius > 0 || bottomLeftRadius > 0)

    clip: !activeMask

    Rectangle {
        anchors.fill: parent
        visible: !root.activeMask
        color: root.color
    }

    Item {
        id: contentItem

        anchors.fill: parent
    }

    ShaderEffectSource {
        id: source

        live: root.activeMask
        hideSource: root.activeMask
        sourceItem: root.activeMask ? contentItem : null
    }

    RoundedMask {
        anchors.fill: parent
        visible: root.activeMask
        source: source
        topLeftRadius: root.topLeftRadius
        topRightRadius: root.topRightRadius
        bottomRightRadius: root.bottomRightRadius
        bottomLeftRadius: root.bottomLeftRadius
        color: root.color
    }

    Behavior on color {
        CAnim {}
    }
}
