pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.modules.nexus.common

// A colour that follows the theme until one is picked: a swatch, Choose… and, for one of the
// person's own, Follow the theme.
ConnectedRect {
    id: root

    property alias label: label.text
    property string subtext
    // What's in use now: Hyprland's "aarrggbb 0deg" (a gradient's first colour) or its number
    property var raw
    // One of the person's own (saved), not the theme's
    property bool custom
    required property ColourPickerDialog picker

    readonly property string hex: {
        const s = typeof raw === "number" ? (raw >>> 0).toString(16).padStart(8, "0") : String(raw ?? "").split(" ")[0].padStart(8, "0");
        return /^[0-9a-f]{8}$/i.test(s) ? s.slice(2).toLowerCase() : "000000";
    }

    // hex: "rrggbb"
    signal picked(hex: string)
    signal reset

    function choose(): void {
        picker.openPicker(root.hex, h => root.picked(h), root.label);
    }

    Layout.fillWidth: true
    implicitHeight: Math.ceil(row.implicitHeight) + Tokens.padding.medium * 2 + Tokens.padding.small * 2 * ShellState.touch

    StateLayer {
        onClicked: root.choose()
    }

    RowLayout {
        id: row

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.leftMargin: Tokens.padding.largeIncreased
        anchors.rightMargin: Tokens.padding.largeIncreased
        spacing: Tokens.spacing.medium

        Rectangle {
            implicitWidth: 24
            implicitHeight: 24
            radius: 12
            color: `#${root.hex}`
            border.width: 1
            border.color: Colours.palette.m3outlineVariant
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: 0

            StyledText {
                id: label

                Layout.fillWidth: true
                font: Tokens.font.body.small
                elide: Text.ElideRight
            }

            StyledText {
                Layout.fillWidth: true
                text: (root.subtext ? `${root.subtext} · ` : "") + (root.custom ? `#${root.hex}` : root.subtext ? Tr.tr("follows the theme") : Tr.tr("Follows the theme"))
                color: Colours.palette.m3outline
                font: Tokens.font.label.small
                wrapMode: Text.WordWrap
            }
        }

        TextButton {
            visible: root.custom
            text: Tr.tr("Follow the theme")
            type: TextButton.Text
            isRound: true
            onClicked: root.reset()
        }

        TextButton {
            text: Tr.tr("Choose…")
            type: TextButton.Tonal
            isRound: true
            onClicked: root.choose()
        }
    }
}
