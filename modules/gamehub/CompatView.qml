pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.containers
import qs.services
import qs.modules.nexus.common
import qs.modules.nexus.pages.gaming
import qs.modules.gamehub

VerticalFadeFlickable {
    id: root

    required property GameHubState hubState

    readonly property int contentCap: Math.min(Tokens.sizes.nexus.maxContentWidth, Math.max(400, width))
    readonly property var runtimeRows: Object.values(Games.runtimes).sort((a, b) => a.title.localeCompare(b.title))
    readonly property var missingRows: runtimeRows.filter(r => r.missing.length > 0 && r.canInstall)

    topMargin: Tokens.padding.large
    bottomMargin: Tokens.padding.extraLarge
    contentHeight: Math.ceil(col.implicitHeight)

    Component.onCompleted: Games.loadRuntimes()

    TapHandler {
        gesturePolicy: TapHandler.DragThreshold
        grabPermissions: PointerHandler.ApprovesTakeOverByAnything
        onTapped: root.focus = true
    }

    ColumnLayout {
        id: col

        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.contentCap
        spacing: Tokens.spacing.large

        StyledText {
            Layout.fillWidth: true
            text: Tr.tr("Compatibility & Runtimes")
            font: Tokens.font.title.large
        }

        ProtonPage {
            embedded: true
            Layout.fillWidth: true
            nState: root.hubState.nexusState
            hostFlickable: root
        }

        ColumnLayout {
            Layout.fillWidth: true
            visible: root.runtimeRows.length > 0
            spacing: Tokens.spacing.extraSmall / 2

            SectionHeader {
                icon: "deployed_code"
                text: Tr.tr("Game runtimes")
                subtext: Tr.tr("Visual C++ (2005 to 2022) and DirectX (June 2010) for hand-added Windows games")
            }

            Repeater {
                model: root.runtimeRows

                RequirementRow {
                    id: rtRow

                    required property var modelData
                    readonly property string what: Games.runtimesWhat(modelData.title)
                    readonly property bool busy: Admin.jobs.some(j => j.what === what)
                    readonly property string progress: (Admin.outputOf(what).trim().split("\n").pop() ?? "").slice(0, 120)

                    Layout.fillWidth: true
                    neutral: true
                    icon: modelData.missing.length === 0 ? "check_circle" : "deployed_code"
                    text: modelData.title
                    subtext: busy ? (progress || Tr.tr("Installing…")) : modelData.missing.length === 0 ? Tr.tr("All installed") : !modelData.canInstall ? Tr.tr("Its Proton/Wine version isn't installed: pick one in the game's settings") : (modelData.prefixExists ? Tr.tr("Missing: %1") : Tr.tr("Not started yet · missing: %1")).arg(modelData.missing.join(", "))
                    actionText: !busy && modelData.missing.length > 0 && modelData.canInstall ? Tr.tr("Install") : ""
                    onAction: Games.installRuntimes(modelData.key, modelData.title)
                }
            }

            RowButton {
                Layout.fillWidth: true
                visible: root.missingRows.length > 1
                icon: "download"
                text: Tr.tr("Install for all (%1 games)").arg(root.missingRows.length)
                subtext: Tr.tr("One after another; the first downloads the installers (about 250 MB), the rest reuse them")
                onClicked: {
                    for (const r of root.missingRows)
                        Games.installRuntimes(r.key, r.title);
                }
            }
        }
    }
}
