import QtQuick

Rectangle {
    id: root

    property string icon: ""
    property real iconOffset: 0
    property bool enabled: true

    // For what can't be taken back: the first tap only asks, a second within 4 s does it
    property bool asks
    property bool armed

    signal clicked()

    Timer {
        running: root.armed
        interval: 4000
        onTriggered: root.armed = false
    }

    implicitWidth: LockTheme.button.size
    implicitHeight: LockTheme.button.size
    radius: LockTheme.radius.full
    opacity: enabled ? 1 : 0.4
    color: armed ? LockTheme.colors.errorColor : mouse.pressed ? LockTheme.colors.surfaceContainerHighest
        : mouse.containsMouse ? LockTheme.colors.surfaceContainerHigh
        : LockTheme.colors.surfaceContainer

    Text {
        anchors.centerIn: parent
        anchors.horizontalCenterOffset: root.iconOffset
        text: root.icon
        font.family: LockTheme.font.icons
        font.pixelSize: LockTheme.button.iconSize
        color: root.armed ? LockTheme.colors.surfaceContainer : LockTheme.colors.textOnSurface
    }

    MouseArea {
        id: mouse

        anchors.fill: parent
        hoverEnabled: true
        enabled: root.enabled
        cursorShape: root.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
        onClicked: {
            if (root.asks && !root.armed) {
                root.armed = true;
                return;
            }
            root.armed = false;
            root.clicked();
        }
    }
}
