pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.containers
import qs.components.controls
import qs.services

// The clipboard's history in the launcher (Super + V): search, pick to paste, pin what's needed
// often. Enter pastes, Shift+Enter only copies, Ctrl+P pins, Ctrl+Delete removes.
Item {
    id: root

    required property ScreenState screenState

    function pick(entry: var, paste = true): void {
        if (!entry)
            return;
        Clips.use(entry, paste);
        screenState.launcher = false;
    }

    function takeFocus(): void {
        search.forceActiveFocus();
    }

    Component.onCompleted: {
        Clips.refresh();
        takeFocus();
    }
    Component.onDestruction: Clips.release()

    SearchBar {
        id: search

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        topPadding: Tokens.padding.medium
        bottomPadding: Tokens.padding.medium
        bg.color: Qt.alpha(Colours.palette.m3surfaceContainerHighest, 0.5)
        placeholderText: Tr.tr("Search the clipboard")

        onAccepted: root.pick(list.currentItem?.modelData)
        Keys.onUpPressed: list.decrementCurrentIndex()
        Keys.onDownPressed: list.incrementCurrentIndex()
        Keys.onEscapePressed: root.screenState.launcher = false
        Keys.onPressed: event => {
            const entry = list.currentItem?.modelData;
            const ctrl = event.modifiers & Qt.ControlModifier;
            if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter) && (event.modifiers & Qt.ShiftModifier))
                root.pick(entry, false);
            else if (ctrl && event.key === Qt.Key_P && entry)
                entry.pinned ? Clips.unpin(entry) : Clips.pin(entry);
            else if (ctrl && event.key === Qt.Key_Delete && entry)
                Clips.remove(entry);
            else if (event.key === Qt.Key_Tab)
                list.incrementCurrentIndex();
            else if (event.key === Qt.Key_Backtab)
                list.decrementCurrentIndex();
            else
                return;
            event.accepted = true;
        }
    }

    StyledListView {
        id: list

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: search.bottom
        anchors.bottom: parent.bottom
        anchors.topMargin: Tokens.spacing.medium
        clip: true
        spacing: Tokens.spacing.extraSmall
        cacheBuffer: 200

        model: ScriptModel {
            objectProp: "id"
            values: {
                const words = search.text.toLowerCase().split(/\s+/).filter(w => w);
                return Clips.entries.filter(e => {
                    const t = `${e.text} ${e.info} ${e.kind === "image" ? Tr.tr("Picture") : ""}`.toLowerCase();
                    return words.every(w => t.includes(w));
                });
            }
            onValuesChanged: list.currentIndex = Math.min(Math.max(0, list.currentIndex), Math.max(0, values.length - 1))
        }

        Connections {
            function onTextChanged(): void {
                list.currentIndex = 0;
            }

            target: search
        }

        preferredHighlightBegin: 0
        preferredHighlightEnd: height
        highlightRangeMode: ListView.ApplyRange
        highlightFollowsCurrentItem: false
        highlight: StyledRect {
            radius: Tokens.rounding.large
            color: Colours.palette.m3onSurface
            opacity: 0.08
            y: list.currentItem?.y ?? 0
            implicitWidth: list.width
            implicitHeight: list.currentItem?.implicitHeight ?? 0

            Behavior on y {
                Anim {
                    type: Anim.DefaultEffects
                }
            }
        }

        delegate: Item {
            id: row

            required property var modelData
            required property int index
            readonly property bool image: modelData.kind === "image"
            readonly property string picture: !image ? "" : modelData.pinned ? `file://${Clips.pinDir}/${modelData.id}` : Clips.pictures[modelData.id] ?? ""

            width: list.width
            implicitHeight: (image ? 92 : Math.max(48, label.implicitHeight + Tokens.padding.medium * 2)) + 4 * ShellState.touch

            Component.onCompleted: if (image)
                Clips.wantPicture(modelData)

            StateLayer {
                radius: Tokens.rounding.large
                onClicked: root.pick(row.modelData)
            }

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Tokens.padding.medium
                anchors.rightMargin: Tokens.padding.small
                spacing: Tokens.spacing.medium

                MaterialIcon {
                    visible: !row.image && row.modelData.kind !== "colour"
                    text: row.modelData.kind === "link" ? "link" : row.modelData.kind === "file" ? "draft" : "notes"
                    color: Colours.palette.m3onSurfaceVariant
                }

                Rectangle {
                    visible: row.modelData.kind === "colour"
                    implicitWidth: 24
                    implicitHeight: 24
                    radius: 12
                    color: visible ? row.modelData.text : "transparent"
                    border.width: 1
                    border.color: Qt.alpha(Colours.palette.m3outline, 0.5)
                }

                ClipRect {
                    visible: row.image
                    implicitWidth: 124
                    implicitHeight: 76
                    radius: Tokens.rounding.medium
                    color: Qt.alpha(Colours.palette.m3surfaceContainerHighest, 0.6)

                    Image {
                        anchors.fill: parent
                        source: row.picture
                        asynchronous: true
                        cache: false
                        fillMode: Image.PreserveAspectCrop
                        sourceSize.width: 248
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0

                    StyledText {
                        id: label

                        Layout.fillWidth: true
                        text: row.image ? Tr.tr("Picture, %1").arg(row.modelData.text) : row.modelData.text
                        textFormat: Text.PlainText
                        wrapMode: Text.Wrap
                        maximumLineCount: 2
                        elide: Text.ElideRight
                        font: row.modelData.kind === "colour" ? Tokens.font.mono.medium : Tokens.font.body.medium
                    }

                    StyledText {
                        Layout.fillWidth: true
                        visible: text !== ""
                        text: row.modelData.info
                        color: Colours.palette.m3outline
                        font: Tokens.font.body.small
                    }
                }

                IconButton {
                    type: IconButton.Text
                    icon: row.modelData.pinned ? "keep_off" : "keep"
                    opacity: row.modelData.pinned || hover.hovered || row.ListView.isCurrentItem || ShellState.touch ? 1 : 0
                    onClicked: {
                        row.modelData.pinned ? Clips.unpin(row.modelData) : Clips.pin(row.modelData);
                        root.takeFocus();
                    }
                }

                IconButton {
                    visible: !row.modelData.pinned
                    type: IconButton.Text
                    icon: "close"
                    opacity: hover.hovered || row.ListView.isCurrentItem || ShellState.touch ? 1 : 0
                    onClicked: {
                        Clips.remove(row.modelData);
                        root.takeFocus();
                    }
                }
            }

            HoverHandler {
                id: hover
            }
        }
    }

    StyledText {
        anchors.centerIn: list
        visible: list.count === 0 && (Clips.loaded || !Clips.available)
        width: list.width - Tokens.padding.large * 2
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        text: !Clips.available ? Tr.tr("The clipboard history needs cliphist") : search.text ? Tr.tr("Nothing found") : Tr.tr("What you copy shows up here")
        color: Colours.palette.m3onSurfaceVariant
        font: Tokens.font.body.medium
    }
}
