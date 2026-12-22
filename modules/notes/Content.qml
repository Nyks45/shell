pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.containers
import qs.components.controls
import qs.services

FocusScope {
    id: root

    required property ScreenState screenState

    focus: true
    Keys.onEscapePressed: screenState.notes = false
    Component.onCompleted: entry.forceActiveFocus()
    onEnabledChanged: {
        if (enabled) {
            // (opened again while it was still closing)
            entry.forceActiveFocus();
        } else {
            // Something begun but not entered isn't lost
            Notes.add(entry.text);
            entry.clear();
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: Tokens.padding.large
        spacing: Tokens.spacing.small

        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: Tokens.padding.extraSmall
            spacing: Tokens.spacing.small

            StyledText {
                Layout.fillWidth: true
                text: Tr.tr("Notes")
                font: Tokens.font.title.small
            }

            TextButton {
                visible: Notes.removed !== null
                text: Tr.tr("Undo")
                type: TextButton.Text
                onClicked: Notes.undo()
            }

            IconButton {
                type: IconButton.Text
                icon: "close"
                onClicked: root.screenState.notes = false
            }
        }

        StyledRect {
            Layout.fillWidth: true
            implicitHeight: Math.min(150, entry.implicitHeight + Tokens.padding.medium * 2)
            radius: Tokens.rounding.large
            color: Colours.tPalette.m3surfaceContainerHigh

            StyledFlickable {
                id: entryView

                anchors.fill: parent
                anchors.margins: Tokens.padding.medium
                contentHeight: entry.implicitHeight
                clip: true

                NoteText {
                    id: entry

                    width: entryView.width
                    focus: true
                    // Enter keeps it; Shift + Enter for another line
                    Keys.onReturnPressed: event => keep(event)
                    Keys.onEnterPressed: event => keep(event)

                    function keep(event: var): void {
                        event.accepted = !(event.modifiers & Qt.ShiftModifier);
                        if (!event.accepted)
                            return;
                        Notes.add(text);
                        clear();
                        list.positionViewAtBeginning();
                    }

                    onCursorRectangleChanged: {
                        const bottom = cursorRectangle.y + cursorRectangle.height;
                        if (bottom > entryView.contentY + entryView.height)
                            entryView.contentY = bottom - entryView.height;
                        else if (cursorRectangle.y < entryView.contentY)
                            entryView.contentY = cursorRectangle.y;
                    }
                }

                StyledText {
                    visible: entry.text === ""
                    text: Tr.tr("Write a note, Enter keeps it")
                    color: Colours.palette.m3outline
                    font: Tokens.font.body.small
                }
            }
        }

        StyledListView {
            id: list

            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            spacing: Tokens.spacing.extraSmall
            model: Notes.list

            delegate: StyledRect {
                id: note

                required property string uid
                required property string body
                required property bool done

                width: list.width
                implicitHeight: Math.max(44, noteText.implicitHeight + Tokens.padding.medium * 2)
                radius: Tokens.rounding.medium
                color: noteText.activeFocus ? Colours.tPalette.m3surfaceContainerHigh : Colours.tPalette.m3surfaceContainer

                NoteText {
                    id: noteText

                    anchors.left: check.right
                    anchors.right: bin.left
                    anchors.verticalCenter: parent.verticalCenter
                    text: note.body
                    opacity: note.done ? 0.5 : 1
                    font.strikeout: note.done
                    onEditingFinished: {
                        if (text.trim())
                            Notes.edit(note.uid, text.trim());
                        else
                            Notes.remove(note.uid);
                    }
                }

                IconButton {
                    id: check

                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    type: IconButton.Text
                    icon: note.done ? "check_circle" : "radio_button_unchecked"
                    onClicked: Notes.toggle(note.uid)
                }

                IconButton {
                    id: bin

                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    type: IconButton.Text
                    icon: "delete"
                    onClicked: Notes.remove(note.uid)
                }
            }

            StyledText {
                anchors.centerIn: parent
                visible: list.count === 0
                text: Tr.tr("Nothing noted yet")
                color: Colours.palette.m3outline
                font: Tokens.font.body.small
            }
        }
    }

    component NoteText: TextEdit {
        color: Colours.palette.m3onSurface
        selectionColor: Colours.palette.m3primary
        selectedTextColor: Colours.palette.m3onPrimary
        font: Tokens.font.body.small
        wrapMode: TextEdit.Wrap
        textFormat: TextEdit.PlainText
        selectByMouse: true
        renderType: TextEdit.NativeRendering
    }
}
