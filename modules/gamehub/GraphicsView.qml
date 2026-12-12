pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.containers
import qs.modules.nexus.pages.gaming
import qs.modules.gamehub

VerticalFadeFlickable {
    id: root

    required property GameHubState hubState

    readonly property int contentCap: Math.min(Tokens.sizes.nexus.maxContentWidth, Math.max(400, width))

    topMargin: Tokens.padding.large
    bottomMargin: Tokens.padding.extraLarge
    contentHeight: Math.ceil(col.implicitHeight)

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
            text: Tr.tr("Graphics & Options")
            font: Tokens.font.title.large
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Tokens.spacing.extraSmall / 2

            GpuPage {
                embedded: true
                Layout.fillWidth: true
                nState: root.hubState.nexusState
                hostFlickable: root
            }

            GameOptionsPage {
                embedded: true
                Layout.fillWidth: true
                Layout.topMargin: Tokens.spacing.largeIncreased
                nState: root.hubState.nexusState
                hostFlickable: root
            }
        }
    }
}
