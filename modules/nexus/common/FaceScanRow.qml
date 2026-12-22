pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.modules.nexus.common

// What to do now in a face scan (caelestia-admin face scan), big enough to read with your head turned
ConnectedRect {
    id: root

    property string pose
    property int have
    property int want: 1

    readonly property var order: ["straight", "side", "otherside", "up", "down", "back"]
    readonly property int step: pose === "done" ? order.length : Math.max(0, order.indexOf(pose))
    readonly property real progress: Math.min(1, (step + (pose === "done" ? 0 : have / Math.max(1, want))) / order.length)
    readonly property var said: ({
            straight: ["face", Tr.tr("Look straight at the screen")],
            side: ["turn_slight_left", Tr.tr("Turn your head a little to one side")],
            otherside: ["turn_slight_right", Tr.tr("Now a little to the other side")],
            up: ["arrow_upward", Tr.tr("Lift your chin a little")],
            down: ["arrow_downward", Tr.tr("Look down a little")],
            back: ["zoom_out", Tr.tr("Look straight again and lean back")],
            done: ["check_circle", Tr.tr("Done")]
        })[pose] ?? ["face", ""]

    Layout.fillWidth: true
    implicitHeight: col.implicitHeight + Tokens.padding.large * 2

    ColumnLayout {
        id: col

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.margins: Tokens.padding.largeIncreased
        spacing: Tokens.spacing.medium

        MaterialIcon {
            Layout.alignment: Qt.AlignHCenter
            text: root.said[0]
            color: Colours.palette.m3primary
            fontStyle: Tokens.font.icon.extraLarge
        }

        StyledText {
            Layout.fillWidth: true
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
            text: root.said[1]
            font: Tokens.font.title.large
        }

        StyledProgressBar {
            Layout.fillWidth: true
            value: root.progress
        }
    }
}
