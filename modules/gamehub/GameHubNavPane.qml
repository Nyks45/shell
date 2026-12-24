pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Caelestia.Components
import Caelestia.Config
import Caelestia.I18n
import Caelestia.Services
import Caelestia.State
import qs.components
import qs.components.controls
import qs.services
import qs.modules.gamehub

ColumnLayout {
    id: root

    required property GameHubState hubState

    function clearSearch(): void {
        if (searchField.text.length > 0)
            searchField.text = "";
    }

    readonly property var navItems: {
        const items = [
            {
                key: "library",
                label: Tr.tr("Library"),
                icon: "sports_esports"
            }
        ];
        if (Games.repoInstalled) {
            items.push({
                key: "repo-saves",
                label: Tr.tr("R.E.P.O. Saves"),
                icon: "save"
            });
        }
        items.push(
            {
                key: "system",
                label: Tr.tr("Game Mode & System"),
                icon: "tune"
            },
            {
                key: "graphics",
                label: Tr.tr("Graphics & Options"),
                icon: "memory"
            },
            {
                key: "compat",
                label: Tr.tr("Compatibility"),
                icon: "extension"
            },
            {
                key: "overlay",
                label: Tr.tr("Overlay"),
                icon: "monitoring"
            }
        );
        return items;
    }

    readonly property var activeLaunchers: ["steam", "lutris", "faugus", "heroic"].filter(l => !!Games.launchers[l]?.installed)

    spacing: Tokens.spacing.medium

    ServiceRef {
        service: root.visible && root.Exposure.exposed && ShellState.desktopSeen ? Gpu : null
    }

    // Header: Game Hub title + history controls
    RowLayout {
        Layout.fillWidth: true
        Layout.leftMargin: Tokens.padding.small
        spacing: Tokens.spacing.small

        MaterialIcon {
            text: "sports_esports"
            color: Colours.palette.m3primary
            fontStyle: Tokens.font.icon.medium
        }

        StyledText {
            Layout.fillWidth: true
            text: Tr.tr("Game Hub")
            font: Tokens.font.title.medium
            elide: Text.ElideRight
        }

        IconButton {
            Layout.alignment: Qt.AlignVCenter
            icon: "arrow_back"
            type: IconButton.Text
            stateLayer.disabled: !root.hubState.canGoBack
            opacity: root.hubState.canGoBack ? 1 : 0.35
            onClicked: root.hubState.back()
        }

        IconButton {
            Layout.alignment: Qt.AlignVCenter
            icon: "arrow_forward"
            type: IconButton.Text
            stateLayer.disabled: !root.hubState.canGoForward
            opacity: root.hubState.canGoForward ? 1 : 0.35
            onClicked: root.hubState.forward()
        }
    }

    // Live Game Mode & GPU telemetry card
    StyledRect {
        Layout.fillWidth: true
        implicitHeight: statusCol.implicitHeight + Tokens.padding.medium * 2
        radius: Tokens.rounding.extraLarge
        color: RuntimeState.gameMode ? Colours.palette.m3primaryContainer : Colours.tPalette.m3surfaceContainer

        Behavior on color {
            CAnim {}
        }

        StateLayer {
            color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurface
            onClicked: RuntimeState.gameMode = !RuntimeState.gameMode
        }

        ColumnLayout {
            id: statusCol

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Tokens.padding.medium
            spacing: Tokens.spacing.extraSmall

            RowLayout {
                Layout.fillWidth: true
                spacing: Tokens.spacing.small

                StyledRect {
                    implicitWidth: 36
                    implicitHeight: 36
                    radius: Tokens.rounding.full
                    color: RuntimeState.gameMode ? Colours.palette.m3primary : Colours.palette.m3secondaryContainer

                    MaterialIcon {
                        anchors.centerIn: parent
                        text: RuntimeState.gameMode ? "bolt" : "videogame_asset"
                        color: RuntimeState.gameMode ? Colours.palette.m3onPrimary : Colours.palette.m3onSecondaryContainer
                        fontStyle: Tokens.font.icon.medium
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0

                    StyledText {
                        Layout.fillWidth: true
                        text: RuntimeState.gameMode ? Tr.tr("Game Mode On") : Tr.tr("Game Mode Off")
                        color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurface
                        font: Tokens.font.body.medium
                        elide: Text.ElideRight
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: RuntimeState.gameMode ? Tr.tr("Restore desktop effects") : Tr.tr("Boost latency, disable blur")
                        color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurfaceVariant
                        opacity: RuntimeState.gameMode ? 0.85 : 1
                        font: Tokens.font.label.small
                        elide: Text.ElideRight
                    }
                }
            }

            StyledText {
                Layout.fillWidth: true
                Layout.topMargin: 2
                text: Gpu.type === GpuType.None ? Tr.tr("%1 games in library").arg(Games.games.length) : Tr.tr("GPU %1°C · %2% · %3 games").arg(Math.round(Gpu.temperature)).arg(Math.round(Gpu.percentage * 100)).arg(Games.games.length)
                color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3outline
                font: Tokens.font.label.small
                elide: Text.ElideRight
            }
        }
    }

    // Search field: filters library live
    SearchBar {
        id: searchField

        Layout.fillWidth: true
        placeholderText: Tr.tr("Search games")
        font: Tokens.font.body.medium

        bg.color: Colours.tPalette.m3surfaceContainerLowest
        bg.border.color: Colours.palette.m3outlineVariant
        searchIcon.fontStyle: Tokens.font.icon.medium
        searchIcon.anchors.leftMargin: Tokens.padding.largeIncreased
        clearIcon.font: Tokens.font.icon.medium
        clearIcon.padding: Tokens.padding.extraSmall

        Behavior on bg.border.color {
            CAnim {}
        }

        Keys.onEscapePressed: text = ""
        onTextChanged: {
            root.hubState.searchText = text;
            if (text.trim().length > 0 && (root.hubState.section !== "library" || root.hubState.selectedGame))
                root.hubState.goToSection("library");
        }

        Connections {
            function onSearchTextChanged(): void {
                if (searchField.text !== root.hubState.searchText)
                    searchField.text = root.hubState.searchText;
            }

            target: root.hubState
        }
    }

    // Navigation items
    ColumnLayout {
        Layout.fillWidth: true
        spacing: Tokens.spacing.extraSmall

        Repeater {
            model: root.navItems

            StyledRect {
                id: navRow

                required property var modelData
                readonly property bool active: root.hubState.section === modelData.key && !root.hubState.selectedGame

                Layout.fillWidth: true
                implicitHeight: Math.ceil(navInner.implicitHeight) + Tokens.padding.medium * 2
                radius: Tokens.rounding.full
                color: active ? Colours.palette.m3secondaryContainer : "transparent"

                Behavior on color {
                    CAnim {}
                }

                StateLayer {
                    color: navRow.active ? Colours.palette.m3onSecondaryContainer : Colours.palette.m3onSurface
                    onClicked: root.hubState.goToSection(navRow.modelData.key)
                }

                RowLayout {
                    id: navInner

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.leftMargin: Tokens.padding.large
                    anchors.rightMargin: Tokens.padding.large
                    spacing: Tokens.spacing.medium

                    MaterialIcon {
                        text: navRow.modelData.icon
                        fill: navRow.active ? 1 : 0
                        color: navRow.active ? Colours.palette.m3onSecondaryContainer : Colours.palette.m3onSurfaceVariant
                        fontStyle: Tokens.font.icon.medium
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: navRow.modelData.label
                        color: navRow.active ? Colours.palette.m3onSecondaryContainer : Colours.palette.m3onSurface
                        font: Tokens.font.body.medium
                        elide: Text.ElideRight
                    }

                    StyledText {
                        visible: (navRow.modelData.key === "library" && Games.loaded) || (navRow.modelData.key === "repo-saves" && Games.repoSavesLoaded)
                        text: navRow.modelData.key === "repo-saves" ? String((Games.repoSaves?.saves ?? []).length) : String(Games.games.length)
                        color: navRow.active ? Colours.palette.m3onSecondaryContainer : Colours.palette.m3outline
                        font: Tokens.font.label.small
                    }
                }
            }
        }
    }

    Item {
        Layout.fillHeight: true
    }

    // Pending Steam save banner in sidebar
    StyledRect {
        Layout.fillWidth: true
        visible: Games.waitingFor("steam") && Games.blocked("steam")
        implicitHeight: saveRow.implicitHeight + Tokens.padding.medium * 2
        radius: Tokens.rounding.large
        color: Colours.palette.m3tertiaryContainer

        RowLayout {
            id: saveRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Tokens.padding.medium
            spacing: Tokens.spacing.small

            MaterialIcon {
                text: "schedule"
                color: Colours.palette.m3onTertiaryContainer
                fontStyle: Tokens.font.icon.medium
            }

            StyledText {
                Layout.fillWidth: true
                text: Tr.tr("Pending Steam")
                color: Colours.palette.m3onTertiaryContainer
                font: Tokens.font.label.medium
                elide: Text.ElideRight
            }

            TextButton {
                text: Tr.tr("Save")
                type: TextButton.Filled
                onClicked: Games.saveNow("steam")
            }
        }
    }

    // Detected launchers strip at bottom of sidebar
    Flow {
        Layout.fillWidth: true
        visible: root.activeLaunchers.length > 0
        spacing: Tokens.spacing.extraSmall

        Repeater {
            model: root.activeLaunchers

            StyledRect {
                id: lPill

                required property string modelData
                readonly property bool running: !!Games.launchers[modelData]?.running

                implicitWidth: Math.ceil(lRow.implicitWidth) + Tokens.padding.medium * 2
                implicitHeight: Math.ceil(lRow.implicitHeight) + Tokens.padding.extraSmall * 2
                radius: Tokens.rounding.full
                color: Colours.tPalette.m3surfaceContainer

                RowLayout {
                    id: lRow

                    anchors.centerIn: parent
                    spacing: Tokens.spacing.extraSmall

                    Rectangle {
                        implicitWidth: 7
                        implicitHeight: 7
                        radius: 4
                        color: lPill.running ? Colours.palette.m3primary : Colours.palette.m3outlineVariant
                    }

                    StyledText {
                        text: Games.launcherNames[lPill.modelData] ?? lPill.modelData
                        color: lPill.running ? Colours.palette.m3onSurface : Colours.palette.m3onSurfaceVariant
                        font: Tokens.font.label.small
                    }
                }
            }
        }
    }
}
