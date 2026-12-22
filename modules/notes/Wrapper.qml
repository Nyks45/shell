pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Caelestia.Config
import qs.components
import qs.services

// Quick notes: an island a gap from the right edge, where the volume island is; pulling that one
// further in from the edge brings this (osd/Wrapper.qml), or Super + Shift + N.
Item {
    id: root

    required property ShellScreen screen
    required property ScreenState screenState

    readonly property bool shouldBeActive: screenState.notes
    readonly property real open: Math.min(1, Math.max(0, openSpring.value))
    readonly property real tail: Math.min(1, open / 0.2)
    readonly property real floatGap: Tokens.spacing.medium
    readonly property real fullWidth: 360
    readonly property real fullHeight: Math.min(620, screen.height - 160)

    visible: open > 0.002 || shouldBeActive
    // (beside the volume island while that shows)
    property real beside: 0
    anchors.rightMargin: floatGap + beside
    implicitWidth: visible ? Math.round(fullWidth * (0.5 + 0.5 * open) * tail) : 0
    implicitHeight: visible ? Math.round(fullHeight * (0.5 + 0.5 * open) * tail) : 0
    clip: true
    opacity: Math.min(1, Math.max(0, (open - 0.6) / 0.35))

    SpringValue {
        id: openSpring

        stiffness: 260
        damping: 33
        target: root.shouldBeActive ? 1 : 0
    }

    Loader {
        id: content

        anchors.centerIn: parent
        width: root.fullWidth
        height: root.fullHeight
        active: root.visible
        enabled: root.shouldBeActive

        sourceComponent: Content {
            screenState: root.screenState
        }
    }
}
