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
import qs.modules.nexus.common
import qs.modules.gamehub

VerticalFadeFlickable {
    id: root

    required property GameHubState hubState

    readonly property int contentCap: Math.min(1120, Math.max(400, width))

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

    function protonLabel(g: var): string {
        if (!g || g.proton === null || g.proton === undefined)
            return "";
        const l = Games.launchers[g.settingsLauncher || g.launcher];
        const c = (l?.choices ?? []).find(x => x[0] === g.proton);
        if (g.proton)
            return c ? c[1] : g.proton.split("/").pop();
        return l?.default ? Tr.tr("Default (%1)").arg(l.default) : Tr.tr("Default Proton");
    }

    function ownCount(g: var): int {
        if (!g)
            return 0;
        const hasGs = (g.wrappers ?? []).some(w => /(^|\s)gamescope(\s|$)/.test(w));
        return Object.keys(g.env ?? {}).length + (g.mangohud ? 1 : 0) + (g.perf ? 1 : 0) + (hasGs ? 1 : 0);
    }

    readonly property var hiddenCount: Games.games.filter(g => Games.isHidden(g.key)).length
    readonly property var favCount: Games.games.filter(g => !Games.isHidden(g.key) && Games.isFavorite(g.key)).length

    readonly property var shownGames: {
        const q = root.hubState.searchText.trim().toLowerCase();
        const f = root.hubState.filter;
        const filtered = Games.games.filter(g => {
            const hidden = Games.isHidden(g.key);
            if (f === "hidden")
                return hidden && (!q || (g.title ?? "").toLowerCase().includes(q));
            if (hidden && !q)
                return false;
            if (f === "favorites" && !Games.isFavorite(g.key))
                return false;
            if (f !== "all" && f !== "favorites" && g.launcher !== f)
                return false;
            return !q || (g.title ?? "").toLowerCase().includes(q);
        });
        return [...filtered].sort((a, b) => {
            if (root.hubState.sortBy === "name")
                return (a.title ?? "").localeCompare(b.title ?? "");
            if (root.hubState.sortBy === "size")
                return (b.size ?? 0) - (a.size ?? 0) || (a.title ?? "").localeCompare(b.title ?? "");
            if (root.hubState.sortBy === "custom")
                return ownCount(b) - ownCount(a) || (a.title ?? "").localeCompare(b.title ?? "");
            // "recent": favorites first if no filter, or strictly by lastPlayed
            return (b.lastPlayed ?? 0) - (a.lastPlayed ?? 0) || (a.title ?? "").localeCompare(b.title ?? "");
        });
    }

    readonly property var featuredGame: {
        const visible = Games.games.filter(g => !Games.isHidden(g.key));
        if (visible.length === 0)
            return null;
        if (root.hubState.spotlightKey) {
            const hit = visible.find(g => g.key === root.hubState.spotlightKey);
            if (hit)
                return hit;
        }
        const sorted = [...visible].sort((a, b) => {
            const af = Games.isFavorite(a.key) ? 1 : 0;
            const bf = Games.isFavorite(b.key) ? 1 : 0;
            return bf - af || (b.lastPlayed ?? 0) - (a.lastPlayed ?? 0);
        });
        return sorted[0] ?? null;
    }

    // Add-a-game fields
    property string addTitle: ""
    property string addExe: ""
    property string addLauncher: "faugus"
    property string addProton: ""
    property bool addRuntimes: true
    readonly property var addChoices: (Games.launchers[addLauncher]?.choices ?? []).filter(c => c[0] !== "Linux-Native")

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

        // ------------------------------------------------------------------
        // Hero Spotlight Banner (hidden while searching or adding a game)
        // ------------------------------------------------------------------
        ClippingRectangle {
            id: heroBanner

            readonly property var g: root.featuredGame
            readonly property var shown: Games.withPending(g)
            readonly property string heroSrc: Games.heroFor(g)
            readonly property string coverSrc: Games.coverFor(g)
            readonly property string logoSrc: Games.logoFor(g)
            readonly property bool isFav: Games.isFavorite(g?.key ?? "")
            readonly property bool hasGs: (shown?.wrappers ?? []).some(w => /(^|\s)gamescope(\s|$)/.test(w))

            Layout.fillWidth: true
            visible: !!g && !root.hubState.searchText.trim() && !root.hubState.addingGame && root.hubState.filter !== "hidden"
            implicitHeight: 264
            radius: Tokens.rounding.extraLarge
            color: Colours.palette.m3surfaceContainerHigh

            Image {
                anchors.fill: parent
                visible: !!heroBanner.heroSrc
                source: heroBanner.heroSrc ? `file://${heroBanner.heroSrc}` : ""
                sourceSize.width: 1280
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
            }

            // Fallback backdrop when game has no hero art
            Rectangle {
                anchors.fill: parent
                visible: !heroBanner.heroSrc
                gradient: Gradient {
                    GradientStop {
                        position: 0.0
                        color: Colours.palette.m3surfaceContainerHighest
                    }
                    GradientStop {
                        position: 1.0
                        color: Colours.palette.m3surfaceContainerLow
                    }
                }
            }

            // Multi-stop dark scrim on left/bottom for guaranteed legibility
            Rectangle {
                anchors.fill: parent
                gradient: Gradient {
                    orientation: Gradient.Horizontal
                    GradientStop {
                        position: 0.0
                        color: Qt.rgba(0.05, 0.05, 0.08, 0.94)
                    }
                    GradientStop {
                        position: 0.52
                        color: Qt.rgba(0.05, 0.05, 0.08, 0.72)
                    }
                    GradientStop {
                        position: 1.0
                        color: Qt.rgba(0.05, 0.05, 0.08, 0.28)
                    }
                }
            }

            Rectangle {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                height: 120
                gradient: Gradient {
                    GradientStop {
                        position: 0.0
                        color: "transparent"
                    }
                    GradientStop {
                        position: 1.0
                        color: Qt.rgba(0.04, 0.04, 0.06, 0.86)
                    }
                }
            }

            RowLayout {
                anchors.fill: parent
                anchors.margins: Tokens.padding.extraLarge
                spacing: Tokens.spacing.large

                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    spacing: Tokens.spacing.small

                    // Eyebrow pills
                    Flow {
                        Layout.fillWidth: true
                        spacing: Tokens.spacing.extraSmall

                        Rectangle {
                            implicitWidth: Math.ceil(eyebrowTxt.implicitWidth) + 16
                            implicitHeight: Math.ceil(eyebrowTxt.implicitHeight) + 8
                            radius: Tokens.rounding.full
                            color: Colours.palette.m3primary

                            StyledText {
                                id: eyebrowTxt

                                anchors.centerIn: parent
                                text: heroBanner.isFav ? Tr.tr("FAVORITE") : Tr.tr("CONTINUE PLAYING")
                                color: Colours.palette.m3onPrimary
                                font: Tokens.font.label.small
                            }
                        }

                        Rectangle {
                            implicitWidth: Math.ceil(heroLText.implicitWidth) + 14
                            implicitHeight: Math.ceil(heroLText.implicitHeight) + 8
                            radius: Tokens.rounding.full
                            color: Qt.rgba(1, 1, 1, 0.14)

                            StyledText {
                                id: heroLText

                                anchors.centerIn: parent
                                text: heroBanner.g?.viaLauncher ? `${Games.launcherNames[heroBanner.g.launcher]} (${Games.launcherNames[heroBanner.g.viaLauncher]})` : (Games.launcherNames[heroBanner.g?.launcher] ?? "")
                                color: "#f2f4f8"
                                font: Tokens.font.label.small
                            }
                        }

                        Repeater {
                            model: {
                                const badges = [];
                                if (heroBanner.hasGs)
                                    badges.push("Gamescope");
                                if (heroBanner.shown?.mangohud)
                                    badges.push("MangoHud");
                                if (heroBanner.shown?.perf)
                                    badges.push("Performance");
                                return badges;
                            }

                            Rectangle {
                                required property string modelData

                                implicitWidth: Math.ceil(bTxt.implicitWidth) + 12
                                implicitHeight: Math.ceil(bTxt.implicitHeight) + 8
                                radius: Tokens.rounding.full
                                color: Qt.rgba(1, 1, 1, 0.12)

                                StyledText {
                                    id: bTxt

                                    anchors.centerIn: parent
                                    text: modelData
                                    color: "#e2e6ee"
                                    font: Tokens.font.label.small
                                }
                            }
                        }
                    }

                    Item {
                        Layout.fillHeight: true
                    }

                    // Game logo or bold headline
                    Image {
                        id: heroLogo

                        visible: !!heroBanner.logoSrc && status === Image.Ready
                        source: heroBanner.logoSrc ? `file://${heroBanner.logoSrc}` : ""
                        Layout.maximumWidth: 320
                        Layout.maximumHeight: 72
                        Layout.preferredWidth: 320
                        Layout.preferredHeight: 68
                        fillMode: Image.PreserveAspectFit
                        horizontalAlignment: Image.AlignLeft
                        verticalAlignment: Image.AlignBottom
                        asynchronous: true
                    }

                    StyledText {
                        Layout.fillWidth: true
                        visible: !heroBanner.logoSrc || heroLogo.status !== Image.Ready
                        text: heroBanner.g?.title ?? ""
                        color: "#ffffff"
                        font: Tokens.font.headline.medium
                        maximumLineCount: 2
                        wrapMode: Text.WordWrap
                        elide: Text.ElideRight
                    }

                    // Metadata strip
                    StyledText {
                        Layout.fillWidth: true
                        text: [
                            root.protonLabel(heroBanner.g),
                            heroBanner.g?.size > 0 ? Units.formatBytes(heroBanner.g.size) : "",
                            root.formatLastPlayed(heroBanner.g?.lastPlayed ?? 0)
                        ].filter(Boolean).join(" · ")
                        color: Qt.rgba(1, 1, 1, 0.78)
                        font: Tokens.font.body.small
                        elide: Text.ElideRight
                    }

                    // Hero action buttons
                    RowLayout {
                        Layout.topMargin: Tokens.spacing.extraSmall
                        spacing: Tokens.spacing.small

                        TextButton {
                            visible: heroBanner.g?.state !== "updating"
                            text: Tr.tr("Play")
                            type: TextButton.Filled
                            onClicked: Games.playGame(heroBanner.g)
                        }

                        TextButton {
                            text: Tr.tr("Configure")
                            type: TextButton.Tonal
                            onClicked: root.hubState.openGame(heroBanner.g.key)
                        }

                        IconButton {
                            icon: "star"
                            label.fill: heroBanner.isFav ? 1 : 0
                            type: IconButton.Tonal
                            onClicked: Games.toggleFavorite(heroBanner.g.key)
                        }
                    }
                }

                // Right poster frame when cover art exists
                ClippingRectangle {
                    visible: !!heroBanner.coverSrc
                    Layout.alignment: Qt.AlignVCenter
                    implicitWidth: 122
                    implicitHeight: 180
                    radius: Tokens.rounding.medium
                    color: Colours.palette.m3surfaceContainerHighest

                    Image {
                        anchors.fill: parent
                        source: heroBanner.coverSrc ? `file://${heroBanner.coverSrc}` : ""
                        sourceSize.width: 244
                        fillMode: Image.PreserveAspectCrop
                        asynchronous: true
                    }
                }
            }
        }

        // ------------------------------------------------------------------
        // Filter chips, Sort, View mode & Add Game controls
        // ------------------------------------------------------------------
        ColumnLayout {
            Layout.fillWidth: true
            spacing: Tokens.spacing.small

            RowLayout {
                Layout.fillWidth: true
                spacing: Tokens.spacing.small

                Flow {
                    Layout.fillWidth: true
                    spacing: Tokens.spacing.small

                    Repeater {
                        model: {
                            const visibleCount = Games.games.filter(g => !Games.isHidden(g.key)).length;
                            const filters = [["all", `${Tr.tr("All")} ${visibleCount}`]];
                            if (root.favCount > 0)
                                filters.push(["favorites", `${Tr.tr("Favorites")} ${root.favCount}`]);
                            for (const l of ["steam", "lutris", "faugus", "heroic"]) {
                                const c = Games.games.filter(g => !Games.isHidden(g.key) && g.launcher === l).length;
                                if (c > 0)
                                    filters.push([l, `${Games.launcherNames[l]} ${c}`]);
                            }
                            if (root.hiddenCount > 0)
                                filters.push(["hidden", `${Tr.tr("Hidden")} ${root.hiddenCount}`]);
                            return filters;
                        }

                        TextButton {
                            required property var modelData

                            text: modelData[1]
                            isToggle: true
                            followChecked: true
                            checked: root.hubState.filter === modelData[0]
                            type: TextButton.Tonal
                            onClicked: root.hubState.filter = modelData[0]
                        }
                    }
                }

                IconButton {
                    icon: "grid_view"
                    type: Games.viewMode === "grid" ? IconButton.Filled : IconButton.Tonal
                    onClicked: Games.setViewMode("grid")
                }

                IconButton {
                    icon: "view_list"
                    type: Games.viewMode === "list" ? IconButton.Filled : IconButton.Tonal
                    onClicked: Games.setViewMode("list")
                }

                TextButton {
                    text: root.hubState.addingGame ? Tr.tr("Close") : Tr.tr("Add game")
                    type: root.hubState.addingGame ? TextButton.Filled : TextButton.Tonal
                    onClicked: {
                        if (!root.hubState.addingGame) {
                            root.addTitle = "";
                            root.addExe = "";
                            root.addProton = "";
                            root.addRuntimes = true;
                        }
                        root.hubState.addingGame = !root.hubState.addingGame;
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                visible: Games.games.length > 1
                spacing: Tokens.spacing.small

                StyledText {
                    Layout.alignment: Qt.AlignVCenter
                    text: Tr.tr("Sort:")
                    color: Colours.palette.m3outline
                    font: Tokens.font.label.medium
                    rightPadding: Tokens.padding.extraSmall
                }

                Flow {
                    Layout.fillWidth: true
                    spacing: Tokens.spacing.small

                    Repeater {
                        model: [["recent", Tr.tr("Recent")], ["name", Tr.tr("Name")], ["size", Tr.tr("Size")], ["custom", Tr.tr("Tweaked")]]

                        TextButton {
                            required property var modelData

                            text: modelData[1]
                            isToggle: true
                            followChecked: true
                            checked: root.hubState.sortBy === modelData[0]
                            type: TextButton.Tonal
                            onClicked: root.hubState.sortBy = modelData[0]
                        }
                    }
                }
            }
        }

        // ------------------------------------------------------------------
        // Collapsible Add-a-Game Panel
        // ------------------------------------------------------------------
        ColumnLayout {
            Layout.fillWidth: true
            visible: root.hubState.addingGame
            spacing: Tokens.spacing.extraSmall / 2

            SectionHeader {
                text: Tr.tr("Add a game")
                subtext: Tr.tr("Add a Windows .exe or Linux executable to Steam, Faugus, or Lutris")
            }

            RowButton {
                Layout.fillWidth: true
                icon: "folder_open"
                text: root.addExe ? root.addExe.split("/").pop() : Tr.tr("Choose its program")
                subtext: root.addExe ? Paths.shortenHome(root.addExe) : Tr.tr("The game's .exe (or its installer)")
                onClicked: exePicker.open()
            }

            TextFieldRow {
                label: Tr.tr("Name")
                placeholderText: Tr.tr("The game's name")
                value: root.addTitle
                onValueEdited: v => root.addTitle = v
            }

            ToggleRow {
                visible: !root.addExe || /\.(exe|msi|bat|lnk)$/i.test(root.addExe)
                text: Tr.tr("Install the usual runtimes")
                subtext: Tr.tr("Visual C++ and DirectX into its prefix right after adding it")
                checked: root.addRuntimes
                onToggled: root.addRuntimes = checked
            }

            Flow {
                Layout.fillWidth: true
                Layout.topMargin: Tokens.spacing.small
                spacing: Tokens.spacing.small

                StyledText {
                    text: Tr.tr("With:")
                    color: Colours.palette.m3onSurfaceVariant
                    font: Tokens.font.label.medium
                    topPadding: Tokens.padding.small
                }

                Repeater {
                    model: ["steam", "faugus", "lutris"].filter(l => !!Games.launchers[l]?.installed)

                    TextButton {
                        required property string modelData

                        text: Games.launcherNames[modelData]
                        isToggle: true
                        followChecked: true
                        checked: root.addLauncher === modelData
                        type: TextButton.Tonal
                        onClicked: {
                            root.addLauncher = modelData;
                            root.addProton = "";
                        }
                    }
                }
            }

            Flow {
                Layout.fillWidth: true
                Layout.topMargin: Tokens.spacing.small
                visible: !root.addExe || /\.(exe|msi|bat|lnk)$/i.test(root.addExe)
                spacing: Tokens.spacing.small

                StyledText {
                    text: Tr.tr("Proton:")
                    color: Colours.palette.m3onSurfaceVariant
                    font: Tokens.font.label.medium
                    topPadding: Tokens.padding.small
                }

                TextButton {
                    visible: root.addLauncher === "faugus"
                    readonly property string def: Games.launchers.faugus?.default ?? ""

                    text: !def ? Tr.tr("Faugus's default") : (Games.launchers.faugus.choices ?? []).some(c => c[0] === def) ? Tr.tr("Faugus's default (%1)").arg(def) : Tr.tr("Faugus's default (%1: not installed)").arg(def)
                    isToggle: true
                    followChecked: true
                    checked: root.addProton === ""
                    type: TextButton.Tonal
                    onClicked: root.addProton = ""
                }

                Repeater {
                    model: root.addChoices

                    TextButton {
                        required property var modelData

                        text: modelData[1]
                        isToggle: true
                        followChecked: true
                        checked: root.addProton === modelData[0]
                        type: TextButton.Tonal
                        onClicked: root.addProton = modelData[0]
                    }
                }
            }

            StyledText {
                Layout.fillWidth: true
                Layout.topMargin: Tokens.spacing.small
                visible: Games.blocked(root.addLauncher)
                text: Tr.tr("%1 is open: close it first (it rewrites its game list when it quits).").arg(Games.launcherNames[root.addLauncher])
                wrapMode: Text.WordWrap
                color: Colours.palette.m3error
                font: Tokens.font.label.small
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: Tokens.spacing.small
                spacing: Tokens.spacing.small

                Item {
                    Layout.fillWidth: true
                }

                TextButton {
                    text: Tr.tr("Cancel")
                    type: TextButton.Text
                    onClicked: root.hubState.addingGame = false
                }

                TextButton {
                    enabled: !!root.addExe && !!root.addTitle.trim() && !Games.blocked(root.addLauncher)
                    text: Tr.tr("Add")
                    type: TextButton.Filled
                    onClicked: Games.add({
                        launcher: root.addLauncher,
                        title: root.addTitle.trim(),
                        exe: root.addExe,
                        proton: root.addProton,
                        runtimes: root.addRuntimes
                    }, ok => {
                        if (ok)
                            root.hubState.addingGame = false;
                    })
                }
            }
        }

        // Empty state
        StyledText {
            Layout.fillWidth: true
            visible: !Games.loaded || root.shownGames.length === 0
            text: !Games.loaded ? Tr.tr("Reading your launchers…") : Games.games.length === 0 ? Tr.tr("No games found yet: install one in Steam or add one above.") : Tr.tr("No games match your current filter.")
            color: Colours.palette.m3onSurfaceVariant
            font: Tokens.font.body.medium
        }

        // ------------------------------------------------------------------
        // Poster Cover Grid View
        // ------------------------------------------------------------------
        Grid {
            id: coverGrid

            readonly property int gap: Tokens.spacing.medium
            readonly property int cols: Math.max(2, Math.floor((col.width + gap) / (180 + gap)))
            readonly property int cardWidth: Math.floor((col.width - (cols - 1) * gap) / cols)

            Layout.fillWidth: true
            visible: Games.viewMode === "grid" && root.shownGames.length > 0
            columns: cols
            spacing: gap

            Repeater {
                model: Games.viewMode === "grid" ? root.shownGames : []

                GameCard {
                    required property var modelData

                    width: coverGrid.cardWidth
                    game: modelData
                    onClicked: root.hubState.openGame(modelData.key)
                    onPlayClicked: Games.playGame(modelData)
                    onFavoriteToggled: Games.toggleFavorite(modelData.key)
                }
            }
        }

        // ------------------------------------------------------------------
        // Compact List View
        // ------------------------------------------------------------------
        ColumnLayout {
            Layout.fillWidth: true
            visible: Games.viewMode === "list" && root.shownGames.length > 0
            spacing: Tokens.spacing.extraSmall / 2

            Repeater {
                model: Games.viewMode === "list" ? root.shownGames : []

                ConnectedRect {
                    id: listRow

                    required property var modelData
                    readonly property string coverPath: Games.coverFor(modelData)
                    readonly property bool isFav: Games.isFavorite(modelData.key)
                    readonly property int own: root.ownCount(Games.withPending(modelData))

                    Layout.fillWidth: true
                    implicitHeight: listRowL.implicitHeight + Tokens.padding.medium * 2

                    StateLayer {
                        onClicked: root.hubState.openGame(listRow.modelData.key)
                    }

                    RowLayout {
                        id: listRowL

                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        anchors.leftMargin: Tokens.padding.medium
                        anchors.rightMargin: Tokens.padding.largeIncreased
                        spacing: Tokens.spacing.medium

                        ClippingRectangle {
                            implicitWidth: 42
                            implicitHeight: 60
                            radius: Tokens.rounding.small
                            color: Colours.palette.m3surfaceContainerHighest

                            Image {
                                anchors.fill: parent
                                visible: !!listRow.coverPath
                                source: listRow.coverPath ? `file://${listRow.coverPath}` : ""
                                sourceSize.width: 84
                                fillMode: Image.PreserveAspectCrop
                                asynchronous: true
                            }

                            MaterialIcon {
                                anchors.centerIn: parent
                                visible: !listRow.coverPath
                                text: "sports_esports"
                                color: Colours.palette.m3onSurfaceVariant
                                fontStyle: Tokens.font.icon.medium
                            }
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 0

                            StyledText {
                                Layout.fillWidth: true
                                text: listRow.modelData.title
                                font: Tokens.font.body.medium
                                elide: Text.ElideRight
                            }

                            StyledText {
                                Layout.fillWidth: true
                                text: [
                                    listRow.modelData.viaLauncher ? Tr.tr("%1 (via %2)").arg(Games.launcherNames[listRow.modelData.launcher] ?? listRow.modelData.launcher).arg(Games.launcherNames[listRow.modelData.viaLauncher] ?? listRow.modelData.viaLauncher) : listRow.modelData.shortcut ? Tr.tr("Steam (added)") : Games.launcherNames[listRow.modelData.launcher],
                                    root.protonLabel(listRow.modelData),
                                    listRow.modelData.size > 0 ? Units.formatBytes(listRow.modelData.size) : "",
                                    root.formatLastPlayed(listRow.modelData.lastPlayed ?? 0),
                                    listRow.own > 0 ? (listRow.own === 1 ? Tr.tr("1 tweak") : Tr.tr("%1 tweaks").arg(listRow.own)) : ""
                                ].filter(Boolean).join(" · ")
                                color: Colours.palette.m3outline
                                font: Tokens.font.label.small
                                elide: Text.ElideRight
                            }
                        }

                        IconButton {
                            icon: "star"
                            label.fill: listRow.isFav ? 1 : 0
                            type: IconButton.Text
                            inactiveOnColour: listRow.isFav ? "#ffd54f" : Colours.palette.m3onSurfaceVariant
                            onClicked: Games.toggleFavorite(listRow.modelData.key)
                        }

                        TextButton {
                            visible: listRow.modelData.state !== "updating"
                            text: Tr.tr("Play")
                            type: TextButton.Tonal
                            onClicked: Games.playGame(listRow.modelData)
                        }

                        MaterialIcon {
                            text: "chevron_right"
                            color: Colours.palette.m3onSurfaceVariant
                        }
                    }
                }
            }
        }
    }

    FileDialog {
        id: exePicker

        title: Tr.tr("The game's program")
        filterLabel: Tr.tr("Programs")
        filters: ["exe", "msi", "bat", "lnk", "sh", "x86_64", "AppImage"]
        onAccepted: path => {
            root.addExe = path;
            if (!root.addTitle) {
                const parts = path.split("/");
                const dir = parts[parts.length - 2] ?? "";
                root.addTitle = dir && !/^(bin|binaries|win64|x64|game)$/i.test(dir) ? dir : parts.pop().replace(/\.[^.]+$/, "");
            }
        }
    }
}
