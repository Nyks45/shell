import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import qs.components
import qs.components.controls
import qs.services

StyledSwitch {
    id: root

    property string subtext
    property alias first: bg.first
    property alias last: bg.last
    property bool groupStart
    readonly property int _rowsId: Rows.nextId()
    readonly property bool isGroupRow: true
    readonly property alias bg: bg

    Layout.fillWidth: true
    Layout.topMargin: root.groupStart && !Rows.isAtTop(root) ? Math.max(0, Tokens.spacing.largeIncreased - Rows.gapAbove(root)) : 0

    horizontalPadding: Tokens.padding.largeIncreased
    verticalPadding: Tokens.padding.medium + (ShellState.touchMode ? Tokens.padding.small : 0)
    font: Tokens.font.body.small

    implicitWidth: Math.ceil(implicitContentWidth + implicitIndicatorWidth) + horizontalPadding * 2
    implicitHeight: Math.ceil(Math.max(implicitContentHeight, implicitIndicatorHeight)) + verticalPadding * 2
    cLayer: 2

    indicator.anchors.verticalCenter: verticalCenter
    indicator.anchors.right: right
    indicator.anchors.rightMargin: root.horizontalPadding

    onPressed: stateLayer.press(stateLayer.mouseX, stateLayer.mouseY)
    Component.onCompleted: Rows.bump(root)
    Component.onDestruction: Rows.onRowDestroyed(root)

    background: ConnectedRect {
        id: bg

        // Its place among the rows around the toggle row (not inside it)
        first: Rows.isFirst(root)
        last: Rows.isLast(root)

        StateLayer {
            id: stateLayer

            disabled: root.disabled
            manualPressOverride: root.pressed
        }
    }

    contentItem: Item {
        anchors.left: parent.left
        anchors.right: root.indicator.left
        anchors.leftMargin: root.horizontalPadding
        anchors.rightMargin: Tokens.spacing.medium

        implicitWidth: column.implicitWidth
        implicitHeight: column.implicitHeight

        Column {
            id: column

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: 0
            opacity: root.enabled && !root.disabled ? 1 : 0.38

            StyledText {
                id: label

                anchors.left: parent.left
                anchors.right: parent.right

                text: root.text
                font: root.font
                elide: Text.ElideRight
            }

            StyledText {
                anchors.left: parent.left
                anchors.right: parent.right

                visible: root.subtext
                text: root.subtext
                color: Colours.palette.m3outline
                font: Tokens.font.label.small
                wrapMode: Text.WordWrap
            }
        }
    }
}
