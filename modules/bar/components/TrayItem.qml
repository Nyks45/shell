pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Services.SystemTray
import Caelestia.Config
import qs.components.effects
import qs.services
import qs.utils

MouseArea {
    id: root

    required property SystemTrayItem modelData

    acceptedButtons: Qt.LeftButton | Qt.RightButton
    // (smaller than the apps' icons, and single-coloured)
    implicitWidth: Tokens.font.body.small.pointSize * 1.7
    implicitHeight: Tokens.font.body.small.pointSize * 1.7

    // A finger held still is a right-click, and one just beside the small icon still hits it
    pressAndHoldInterval: 450
    onPressAndHold: event => {
        if (event.source !== Qt.MouseEventNotSynthesized)
            modelData.secondaryActivate();
        else
            event.accepted = false;
    }
    containmentMask: ShellState.touchMode ? reach : null

    QtObject {
        id: reach

        function contains(p: point): bool {
            return p.x >= -10 && p.x <= root.width + 10 && p.y >= -5 && p.y <= root.height + 5;
        }
    }

    onClicked: event => {
        if (event.button === Qt.LeftButton)
            modelData.activate();
        else
            modelData.secondaryActivate();
    }

    ColouredIcon {
        id: icon

        anchors.fill: parent
        source: Icons.getTrayIcon(root.modelData.id, root.modelData.icon)
        colour: Colours.palette.m3onSurfaceVariant
        layer.enabled: true
    }
}
