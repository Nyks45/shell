import QtQuick
import Quickshell
import M3Shapes
import qs.widgets.theme

MaterialShape {
    id: root

    property color fill: Colors.surfaceContainerHigh
    property real tint: Theme.glass.tint
    readonly property bool hasLight: root.visible && Theme.glass.topLight > 0.001

    color: Qt.alpha(fill, tint)

    MaterialShape {
        id: mask
        anchors.fill: parent
        shape: root.shape
        animationDuration: root.animationDuration
        animationEasing: root.animationEasing
        color: "black"
        visible: false
        layer.enabled: root.hasLight
    }

    ShaderEffect {
        anchors.fill: parent
        visible: root.hasLight
        readonly property var maskSource: mask
        readonly property real sinRot: Math.sin(root.rotation * Math.PI / 180)
        readonly property real cosRot: Math.cos(root.rotation * Math.PI / 180)
        readonly property real topLight: Theme.glass.topLight

        fragmentShader: "file://" + Quickshell.shellPath("widgets/shaders/glasslight.frag.qsb")
    }
}
