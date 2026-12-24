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

    // Its menu is wanted (by finger there is no hovering that opens it)
    signal menuWanted(finger: bool)

    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
    // (smaller than the apps' icons, and single-coloured)
    implicitWidth: Tokens.font.body.small.pointSize * 1.7
    implicitHeight: Tokens.font.body.small.pointSize * 1.7

    // A finger held still is a right-click, and one just beside the small icon still hits it
    pressAndHoldInterval: 450
    onPressAndHold: event => {
        if (event.source !== Qt.MouseEventNotSynthesized)
            menuWanted(true);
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
        const finger = event.source !== Qt.MouseEventNotSynthesized;
        if (event.button === Qt.MiddleButton)
            modelData.secondaryActivate();
        else if (event.button === Qt.RightButton || (modelData.onlyMenu && modelData.hasMenu))
            menuWanted(finger);
        else
            modelData.activate();
    }

    ColouredIcon {
        id: icon

        anchors.fill: parent
        source: Icons.getTrayIcon(root.modelData.id, root.modelData.icon)
        colour: Colours.palette.m3onSurfaceVariant
        layer.enabled: true
    }
}
