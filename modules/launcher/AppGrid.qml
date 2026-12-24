pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Widgets
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.containers
import qs.components.controls
import qs.components.effects
import qs.services
import qs.modules.launcher.services

// The centred launcher's apps (the "grid" style): icons with their names, the search's results;
// the current one is highlighted (arrows move it, Enter starts it)
GridView {
    id: root

    required property string query
    required property ScreenState screenState
    property int columns: 6
    // How far the launcher is open: the icons come in row by row as it opens (a cascade)
    property real open: 1

    function launchCurrent(): void {
        if (currentItem)
            launch((currentItem as Cell).modelData);
    }

    function launch(entry: var): void {
        Apps.launch(entry);
        screenState.launcher = false;
    }

    model: ScriptModel {
        values: Apps.search(root.query)
        onValuesChanged: root.currentIndex = 0
    }

    WheelGlide {
        view: root
    }

    clip: true
    cellWidth: width / columns
    cellHeight: 96
    boundsBehavior: Flickable.StopAtBounds
    keyNavigationWraps: false
    highlightFollowsCurrentItem: true
    highlightMoveDuration: 120

    highlight: StyledRect {
        radius: Tokens.rounding.large
        color: Qt.alpha(Colours.palette.m3onSurface, 0.08)
    }

    delegate: Cell {}

    // An app's menu (a right-click, or a finger held on it)
    function showMenu(cell: Item): void {
        appMenu.app = (cell as Cell).modelData;
        appMenu.items = [addToDesktopItem, TaskbarApps.pinned.includes(appMenu.app.id) ? unpinItem : pinItem];
        appMenu.attachTo = cell;
        appMenu.expanded = true;
    }

    Menu {
        id: appMenu

        property var app: null

        attachTo: root
        attachSideX: Menu.Left
        attachSideY: Menu.Bottom
        thisSideX: Menu.Left
        thisSideY: Menu.Top
        active: null
    }

    MenuItem {
        id: addToDesktopItem

        text: Tr.tr("Add to desktop")
        icon: "add_to_home_screen"
        onClicked: DesktopFiles.addApp(appMenu.app)
    }

    MenuItem {
        id: pinItem

        text: Tr.tr("Pin to taskbar")
        icon: "keep"
        onClicked: TaskbarApps.pin(appMenu.app.id)
    }

    MenuItem {
        id: unpinItem

        text: Tr.tr("Unpin from taskbar")
        icon: "keep_off"
        onClicked: TaskbarApps.unpin(appMenu.app.id)
    }

    component Cell: Item {
        id: cell

        required property var modelData
        required property int index

        // (rows further down a little later; the first screenful only)
        readonly property real shown: Math.min(1, Math.max(0, (root.open - 0.25 - Math.floor(Math.min(index, 24) / root.columns) * 0.08) / 0.4))

        width: root.cellWidth
        height: root.cellHeight
        opacity: shown
        transform: Translate {
            y: (1 - cell.shown) * 14
        }

        StateLayer {
            anchors.fill: parent
            anchors.margins: 2
            radius: Tokens.rounding.large
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            onHeld: root.showMenu(cell)
            onClicked: event => {
                if (event.button === Qt.RightButton)
                    root.showMenu(cell);
                else
                    root.launch(cell.modelData);
            }
        }

        Column {
            anchors.centerIn: parent
            width: parent.width - Tokens.padding.small * 2
            spacing: Tokens.spacing.small

            ThemedIcon {
                anchors.horizontalCenter: parent.horizontalCenter
                implicitSize: 48
                asynchronous: true
                source: Quickshell.iconPath(cell.modelData?.icon, "image-missing")
            }

            StyledText {
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                text: cell.modelData?.name ?? ""
                font: Tokens.font.label.medium
                elide: Text.ElideRight
            }
        }
    }
}
