import QtQuick
import M3Shapes
import Caelestia.I18n
import qs.services

Item {
    id: root

    property real flash: 0
    // The lock screen rests: nothing turns
    property bool still

    function triggerErrorFlash(): void {
        flashAnim.restart();
    }

    SequentialAnimation {
        id: flashAnim

        NumberAnimation {
            target: root
            property: "flash"
            to: 1
            duration: 80
        }
        NumberAnimation {
            target: root
            property: "flash"
            to: 0
            duration: 600
            easing.type: Easing.OutCubic
        }
    }

    MaterialShape {
        anchors.fill: parent
        shape: MaterialShape.Cookie12Sided
        color: Qt.tint(Qt.alpha(LockTheme.colors.primaryContainer, LockTheme.lock.surfaceTint), Qt.alpha(LockTheme.colors.errorContainer, root.flash))

        RotationAnimation on rotation {
            from: 0
            to: 360
            duration: 50000
            loops: Animation.Infinite
            running: root.visible
            paused: running && root.still
        }
    }

    Column {
        anchors.centerIn: parent
        spacing: 2

        Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: 4

            Text {
                text: `${Time.hourStr}:${Time.minuteStr}`
                font.family: LockTheme.font.family
                font.pixelSize: root.width * 0.24
                font.weight: Font.Medium
                color: LockTheme.colors.textOnPrimaryContainer
            }

            Text {
                visible: Units.twelveHourClock && Time.amPmStr !== ""
                anchors.baseline: parent.children[0].baseline
                text: Time.amPmStr
                font.family: LockTheme.font.family
                font.pixelSize: root.width * 0.08
                font.weight: Font.Medium
                color: Qt.alpha(LockTheme.colors.textOnPrimaryContainer, 0.8)
            }
        }

        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: Time.formatMinute("ddd, MMM d")
            font.family: LockTheme.font.family
            font.pixelSize: root.width * 0.065
            color: Qt.alpha(LockTheme.colors.textOnPrimaryContainer, 0.78)
        }
    }
}
