pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import qs.components
import qs.components.containers
import qs.services
import qs.modules.gamehub

VerticalFadeFlickable {
    id: root

    required property GameHubState hubState

    readonly property int contentCap: Math.min(Tokens.sizes.nexus.maxContentWidth, Math.max(400, width))

    topMargin: Tokens.padding.large
    bottomMargin: Tokens.padding.extraLarge
    contentHeight: Math.ceil(panelWrap.implicitHeight)

    Component.onCompleted: {
        if (Games.repoInstalled)
            Games.loadRepoSaves();
    }

    TapHandler {
        gesturePolicy: TapHandler.DragThreshold
        grabPermissions: PointerHandler.ApprovesTakeOverByAnything
        onTapped: root.focus = true
    }

    ColumnLayout {
        id: panelWrap

        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.contentCap
        spacing: Tokens.spacing.large

        RepoSavesPanel {
            hostFlickable: root
            embedded: false
        }
    }
}
