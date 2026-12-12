pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell.Widgets
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.containers
import qs.components.controls
import qs.components.filedialog
import qs.services
import qs.utils
import qs.modules.nexus.common
import qs.modules.nexus.pages.gaming
import qs.modules.gamehub

// Full per-game view: blurred/scrimmed Hero banner + cover art + quick maintenance
// actions + Gamescope quick controls + embedded Nexus GamePage (Proton, NVIDIA,
// MangoHud, MFG, runtimes, logs, args/env/wrappers).
VerticalFadeFlickable {
    id: root

    required property GameHubState hubState

    readonly property var game: Games.find(hubState.selectedGame)
    readonly property var shown: Games.withPending(game)
    readonly property string effLauncher: game ? (game.settingsLauncher || game.launcher) : ""
    readonly property bool isRepo: game?.key === "steam:3241660" || (game?.launcher === "steam" && game?.id === "3241660")
    readonly property bool hasRepoBackups: ((Games.repoSaves?.allBackups ?? []).length > 0) || (Games.repoSaves?.saves ?? []).some(s => (s.backups ?? []).length > 0)
    readonly property bool isFav: Games.isFavorite(game?.key ?? "")

    onIsRepoChanged: {
        if (isRepo)
            Games.loadRepoSaves();
    }

    Component.onCompleted: {
        if (isRepo)
            Games.loadRepoSaves();
    }
    readonly property bool isHidden: Games.isHidden(game?.key ?? "")
    readonly property bool hasCustomArt: !!game && (!!Games.customCovers[game.key] || !!Games.customHeroes[game.key])
    readonly property string heroSrc: Games.heroFor(game)
    readonly property string coverSrc: Games.coverFor(game)
    readonly property string logoSrc: Games.logoFor(game)
    readonly property int contentCap: Math.min(Tokens.sizes.nexus.maxContentWidth + 120, Math.max(400, width))

    function formatLastPlayed(ts: real): string {
        if (!ts || ts <= 0)
            return Tr.tr("Never played");
        const diffDays = Math.floor((Date.now() / 1000 - ts) / 86400);
        if (diffDays <= 0)
            return Tr.tr("Played today");
        if (diffDays === 1)
            return Tr.tr("Played yesterday");
        if (diffDays < 30)
            return Tr.tr("Played %1d ago").arg(diffDays);
        return new Date(ts * 1000).toLocaleDateString(Qt.locale(), Locale.ShortFormat);
    }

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

        // Top breadcrumb bar
        RowLayout {
            Layout.fillWidth: true
            spacing: Tokens.spacing.small

            IconButton {
                icon: "arrow_back"
                type: IconButton.Tonal
                isRound: true
                onClicked: root.hubState.back()
            }

            StyledText {
                Layout.fillWidth: true
                text: root.game?.title ?? Tr.tr("Game")
                font: Tokens.font.title.large
                elide: Text.ElideRight
            }

            IconButton {
                visible: !!root.game
                icon: "star"
                label.fill: root.isFav ? 1 : 0
                type: root.isFav ? IconButton.Filled : IconButton.Tonal
                onClicked: Games.toggleFavorite(root.game.key)
            }

            IconButton {
                visible: !!root.game
                icon: root.isHidden ? "visibility" : "visibility_off"
                type: root.isHidden ? IconButton.Filled : IconButton.Tonal
                onClicked: Games.toggleHidden(root.game.key)
            }
        }

        // Rich Hero Header Card
        ClippingRectangle {
            id: heroCard

            Layout.fillWidth: true
            visible: !!root.game
            implicitHeight: Math.max(232, heroInner.implicitHeight + Tokens.padding.extraLarge * 2)
            radius: Tokens.rounding.extraLarge
            color: Colours.palette.m3surfaceContainerHigh

            Image {
                anchors.fill: parent
                visible: !!root.heroSrc
                source: root.heroSrc ? `file://${root.heroSrc}` : ""
                sourceSize.width: 1200
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
            }

            Rectangle {
                anchors.fill: parent
                gradient: Gradient {
                    orientation: Gradient.Horizontal
                    GradientStop {
                        position: 0.0
                        color: Qt.rgba(0.05, 0.05, 0.08, 0.94)
                    }
                    GradientStop {
                        position: 0.65
                        color: Qt.rgba(0.05, 0.05, 0.08, 0.78)
                    }
                    GradientStop {
                        position: 1.0
                        color: Qt.rgba(0.05, 0.05, 0.08, 0.58)
                    }
                }
            }

            RowLayout {
                id: heroInner

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Tokens.padding.extraLarge
                spacing: Tokens.spacing.large

                ClippingRectangle {
                    Layout.alignment: Qt.AlignVCenter
                    implicitWidth: 112
                    implicitHeight: 164
                    radius: Tokens.rounding.medium
                    color: Colours.palette.m3surfaceContainerHighest

                    Image {
                        anchors.fill: parent
                        visible: !!root.coverSrc
                        source: root.coverSrc ? `file://${root.coverSrc}` : ""
                        sourceSize.width: 224
                        fillMode: Image.PreserveAspectCrop
                        asynchronous: true
                    }

                    MaterialIcon {
                        anchors.centerIn: parent
                        visible: !root.coverSrc
                        text: "sports_esports"
                        color: Colours.palette.m3onSurfaceVariant
                        fontStyle: Tokens.font.icon.large
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Tokens.spacing.small

                    Image {
                        id: detailLogo

                        visible: !!root.logoSrc && status === Image.Ready
                        source: root.logoSrc ? `file://${root.logoSrc}` : ""
                        Layout.maximumWidth: 300
                        Layout.maximumHeight: 62
                        Layout.preferredWidth: 300
                        Layout.preferredHeight: 60
                        fillMode: Image.PreserveAspectFit
                        horizontalAlignment: Image.AlignLeft
                        verticalAlignment: Image.AlignBottom
                        asynchronous: true
                    }

                    StyledText {
                        Layout.fillWidth: true
                        visible: !root.logoSrc || detailLogo.status !== Image.Ready
                        text: root.game?.title ?? ""
                        color: "#ffffff"
                        font: Tokens.font.headline.small
                        wrapMode: Text.WordWrap
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: [
                            root.game?.viaLauncher ? Tr.tr("%1 · settings in %2").arg(Games.launcherNames[root.game.launcher] ?? root.game.launcher).arg(Games.launcherNames[root.game.viaLauncher] ?? root.game.viaLauncher) : root.game?.shortcut ? Tr.tr("Steam (non-Steam)") : (Games.launcherNames[root.game?.launcher] ?? ""),
                            root.game?.size > 0 ? Units.formatBytes(root.game.size) : "",
                            root.formatLastPlayed(root.game?.lastPlayed ?? 0)
                        ].filter(Boolean).join(" · ")
                        color: Qt.rgba(1, 1, 1, 0.82)
                        font: Tokens.font.body.small
                        wrapMode: Text.WordWrap
                    }

                    StyledText {
                        Layout.fillWidth: true
                        visible: !!root.game?.path
                        text: Paths.shortenHome(root.game?.path ?? "")
                        color: Qt.rgba(1, 1, 1, 0.62)
                        font: Tokens.font.label.small
                        elide: Text.ElideMiddle
                    }

                    Flow {
                        Layout.fillWidth: true
                        Layout.topMargin: Tokens.spacing.extraSmall
                        spacing: Tokens.spacing.small

                        TextButton {
                            visible: root.game?.state !== "updating"
                            text: Tr.tr("Play")
                            type: TextButton.Filled
                            onClicked: Games.playGame(root.game)
                        }

                        TextButton {
                            visible: !!root.game?.path
                            text: Tr.tr("Open folder")
                            type: TextButton.Tonal
                            onClicked: Games.openFolder(root.game.path)
                        }

                        TextButton {
                            visible: !!root.game?.prefix
                            text: Tr.tr("Open prefix")
                            type: TextButton.Tonal
                            onClicked: Games.openPrefix(root.game)
                        }

                        TextButton {
                            visible: root.isRepo
                            text: Tr.tr("Backup saves")
                            type: TextButton.Tonal
                            disabled: Admin.jobs.some(j => j.what.includes("R.E.P.O."))
                            onClicked: Games.repoBackupAll()
                        }

                        TextButton {
                            visible: root.isRepo
                            text: Tr.tr("Restore saves")
                            type: TextButton.Tonal
                            disabled: !root.hasRepoBackups
                            onClicked: root.hubState.goToSection("repo-saves")
                        }

                        TextButton {
                            visible: (root.game?.shaderCacheSize ?? 0) > 0
                            text: Tr.tr("Clear shaders (%1)").arg(Units.formatBytes(root.game?.shaderCacheSize ?? 0))
                            type: TextButton.Tonal
                            onClicked: shaderConfirm.ask({
                                header: Tr.tr("Clear shader cache?"),
                                body: Tr.tr("Deletes %1 of cached shaders for %2. Steam/Proton will recompile them on the next launch.").arg(Units.formatBytes(root.game?.shaderCacheSize ?? 0)).arg(root.game?.title ?? ""),
                                confirmLabel: Tr.tr("Clear"),
                                onConfirm: () => Games.clearShaderCache(root.game.key, root.game.title)
                            })
                        }

                        TextButton {
                            text: Tr.tr("Set cover")
                            type: TextButton.Tonal
                            onClicked: coverPicker.open()
                        }

                        TextButton {
                            text: Tr.tr("Set hero")
                            type: TextButton.Tonal
                            onClicked: heroPicker.open()
                        }

                        TextButton {
                            visible: root.hasCustomArt
                            text: Tr.tr("Reset art")
                            type: TextButton.Text
                            onClicked: {
                                Games.setCustomCover(root.game.key, "");
                                Games.setCustomHero(root.game.key, "");
                            }
                        }
                    }
                }
            }
        }

        // R.E.P.O. save backup & restore (shown only for R.E.P.O.)
        Loader {
            Layout.alignment: Qt.AlignHCenter
            Layout.fillWidth: true
            Layout.maximumWidth: Tokens.sizes.nexus.maxContentWidth
            active: root.isRepo
            visible: root.isRepo
            sourceComponent: RepoSavesPanel {
                hostFlickable: root
                embedded: true
            }
        }

        // Gamescope quick controls
        GamescopeCard {
            Layout.alignment: Qt.AlignHCenter
            Layout.fillWidth: true
            Layout.maximumWidth: Tokens.sizes.nexus.maxContentWidth
            game: root.game
            shown: root.shown
            effLauncher: root.effLauncher
            canChange: !!root.game && !Admin.jobs.some(j => j.what === Tr.tr("Change %1's settings").arg(root.game?.title ?? ""))
        }

        // All per-game settings from Nexus (Proton, MangoHud, Performance, MFG, NVIDIA/Proton options, Runtimes, Logs, Args/Env/Wrappers, Remove)
        GamePage {
            Layout.alignment: Qt.AlignHCenter
            Layout.fillWidth: true
            Layout.maximumWidth: Tokens.sizes.nexus.maxContentWidth
            embedded: true
            hideHeader: true
            nState: root.hubState.nexusState
            hostFlickable: root
        }
    }

    ConfirmDialog {
        id: shaderConfirm

        hostFlickable: root
    }

    FileDialog {
        id: coverPicker

        title: Tr.tr("Choose cover artwork")
        filterLabel: Tr.tr("Images")
        filters: ["png", "jpg", "jpeg", "webp"]
        onAccepted: path => {
            if (root.game)
                Games.setCustomCover(root.game.key, path);
        }
    }

    FileDialog {
        id: heroPicker

        title: Tr.tr("Choose hero banner")
        filterLabel: Tr.tr("Images")
        filters: ["png", "jpg", "jpeg", "webp"]
        onAccepted: path => {
            if (root.game)
                Games.setCustomHero(root.game.key, path);
        }
    }
}
