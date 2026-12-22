pragma ComponentBehavior: Bound

import QtQuick
import Caelestia.Config
import qs.components
import qs.services
import qs.modules.launcher.services

// The launcher's answers (services/Answers.qml) between its search and the apps
Column {
    id: root

    required property ScreenState screenState
    // The one Enter takes; -1: an app
    property int current: -1
    // No app fits: the first answer is what's meant
    property bool noApps

    readonly property list<var> answers: Answers.list
    readonly property int rowHeight: 48 + 8 * ShellState.touch

    function run(index: int): void {
        const answer = answers[index];
        if (!answer)
            return;
        screenState.launcher = false;
        answer.run();
    }

    // Up from the first app, down past the last answer; false: nothing to move here
    function up(): bool {
        if (answers.length === 0 || current === 0)
            return current === 0;
        current = current < 0 ? answers.length - 1 : current - 1;
        return true;
    }

    function down(): bool {
        if (current < 0)
            return false;
        if (current < answers.length - 1)
            current++;
        else if (!noApps)
            current = -1;
        return true;
    }

    // (a sum is what was asked for; anything else only when no app fits)
    function pick(): void {
        current = answers.length > 0 && (noApps || answers[0].kind === "sum") ? 0 : -1;
    }

    onAnswersChanged: pick()
    onNoAppsChanged: pick()

    height: answers.length * rowHeight
    visible: answers.length > 0

    Repeater {
        model: root.answers.length

        Item {
            id: row

            required property int index
            readonly property var answer: root.answers[index] ?? null
            readonly property bool isSum: answer?.kind === "sum"

            width: root.width
            height: root.rowHeight

            StyledRect {
                anchors.fill: parent
                radius: Tokens.rounding.large
                color: Colours.palette.m3onSurface
                opacity: root.current === row.index ? 0.08 : 0
            }

            StateLayer {
                radius: Tokens.rounding.large
                onClicked: root.run(row.index)
            }

            MaterialIcon {
                id: icon

                anchors.verticalCenter: parent.verticalCenter
                anchors.left: parent.left
                anchors.leftMargin: Tokens.padding.medium
                width: 32
                horizontalAlignment: Text.AlignHCenter
                text: row.answer?.icon ?? ""
                color: row.isSum ? Colours.palette.m3primary : Colours.palette.m3onSurfaceVariant
                fontStyle: Tokens.font.icon.large
            }

            Column {
                anchors.verticalCenter: parent.verticalCenter
                anchors.left: icon.right
                anchors.right: parent.right
                anchors.leftMargin: Tokens.spacing.medium
                anchors.rightMargin: Tokens.padding.medium

                StyledText {
                    width: parent.width
                    text: row.answer?.title ?? ""
                    textFormat: Text.PlainText
                    elide: Text.ElideRight
                    font: row.isSum ? Tokens.font.title.medium : Tokens.font.body.medium
                }

                StyledText {
                    width: parent.width
                    text: row.answer?.sub ?? ""
                    textFormat: Text.PlainText
                    elide: Text.ElideMiddle
                    color: Colours.palette.m3outline
                    font: Tokens.font.body.small
                }
            }
        }
    }
}
