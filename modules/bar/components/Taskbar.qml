pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Quickshell
import Quickshell.Hyprland
import Quickshell.Widgets
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.components.effects
import qs.services
import qs.utils

// Taskbar in the middle of the bar, in the style of the workspaces: a pill of
// app icons (pinned apps, then running ones) with the workspaces' stretchy
// indicator under the focused app. The focused app is in colour, others in
// grey, minimized ones faded too. Click focuses (cycling through several
// windows), minimizes the focused one, restores minimized ones, launches
// pinned apps; middle click opens a new window, right click a menu; hovering
// shows previews. See services/TaskbarApps.qml.
StyledRect {
    id: root

    required property ShellScreen screen
    required property var bar

    readonly property int wsId: Hypr.monitorFor(screen)?.activeWorkspace?.id ?? 1
    readonly property var apps: {
        CUtils.dependency(Hypr.toplevels.values);
        return TaskbarApps.appsFor(wsId, true);
    }
    readonly property Item activeItem: {
        CUtils.dependency(items.count);
        for (let i = 0; i < items.count; i++) {
            const item = items.itemAt(i) as TaskbarApp;
            if (item?.active)
                return item;
        }
        return null;
    }

    // Tell hyprflow where each window's icon is, so minimizing pours the window
    // right into it (its genie animation). Relative to the bar itself, so it's
    // right even while an auto-hiding bar is slid away.
    property string lastIconReport

    function reportIcons(force: bool): void {
        const msgs = [];
        for (let i = 0; i < items.count; i++) {
            const item = items.itemAt(i) as TaskbarApp;
            if (!item?.modelData)
                continue;
            const p = item.mapToItem(bar, 0, 0);
            for (const t of item.modelData.toplevels)
                msgs.push(`eval hl.plugin.hyprflow.taskbar_icon("address:0x${t.address}", ${screen.x + p.x}, ${screen.y + p.y}, ${item.width}, ${item.height})`);
        }
        // Only what changed: the check below runs every second.
        const report = msgs.join("\n");
        if (msgs.length > 0 && (force || report !== lastIconReport))
            Hypr.extras.batchMessage(msgs);
        lastIconReport = report;
    }

    clip: true
    visible: height > 0

    implicitWidth: Tokens.sizes.bar.innerWidth
    implicitHeight: items.count > 0 ? layout.implicitHeight + Tokens.padding.extraSmall * 2 : 0

    color: Colours.tPalette.m3surfaceContainer
    radius: Tokens.rounding.full

    // The workspaces' indicator: its leading edge moves first, the trailing one
    // follows (stretching on the way), under the focused app.
    StyledRect {
        id: indicator

        property real start
        property real end

        function runAnim(): void {
            const item = root.activeItem;
            if (!item)
                return;
            const newStart = layout.y + item.y;
            const newEnd = newStart + item.height;
            startAnim.stop();
            endAnim.stop();
            if (indicator.opacity === 0 || indicator.end <= indicator.start) {
                indicator.start = newStart;
                indicator.end = newEnd;
                return;
            }
            const goingUp = newStart < start;
            const leading = Tokens.anim.durations.expressiveDefaultSpatial;
            const trailing = leading * (Config.bar.workspaces.activeTrail ? 1.5 : 1);
            startAnim.to = newStart;
            endAnim.to = newEnd;
            startAnim.duration = goingUp ? leading : trailing;
            endAnim.duration = goingUp ? trailing : leading;
            startAnim.start();
            endAnim.start();
        }

        anchors.horizontalCenter: parent.horizontalCenter
        y: start
        implicitWidth: parent.width - Tokens.padding.extraSmall * 2
        implicitHeight: Math.max(0, end - start)
        radius: Tokens.rounding.full
        color: Colours.palette.m3primary
        opacity: root.activeItem ? 1 : 0

        Anim on start {
            id: startAnim
        }

        Anim on end {
            id: endAnim
        }

        Behavior on opacity {
            Anim {
                type: Anim.DefaultEffects
            }
        }

        Connections {
            function onActiveItemChanged(): void {
                indicator.runAnim();
            }

            target: root
        }

        Connections {
            function onYChanged(): void {
                indicator.runAnim();
            }

            function onHeightChanged(): void {
                indicator.runAnim();
            }

            target: root.activeItem
        }

        Component.onCompleted: runAnim()
    }

    Column {
        id: layout

        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        anchors.topMargin: Tokens.padding.extraSmall
        spacing: Tokens.spacing.extraSmall

        add: Transition {
            Anim {
                properties: "scale"
                from: 0
                to: 1
                easing: Tokens.anim.standardDecel
            }
        }

        move: Transition {
            Anim {
                properties: "scale"
                to: 1
                easing: Tokens.anim.standardDecel
            }
            Anim {
                properties: "x,y"
            }
        }

        Repeater {
            id: items

            model: ScriptModel {
                values: root.apps
                objectProp: "key"
            }

            TaskbarApp {}
        }
    }

    Behavior on implicitHeight {
        Anim {}
    }

    // An app's windows, with its volume and dimming
    function showPanel(key: string, item: Item): void {
        const popouts = root.bar.popouts;
        popouts.currentName = "taskbar";
        popouts.taskbarWs = root.wsId;
        popouts.taskbarKey = key;
        popouts.currentCenter = Qt.binding(() => item.mapToItem(root.bar, 0, item.implicitHeight / 2).y);
        popouts.hasCurrent = true;
    }

    // Right-click menu, filled for the app it's opened on (and not changed
    // while open).
    Menu {
        id: menu

        property var app: null

        property Item from

        function openFor(app: var, item: Item, finger: bool): void {
            menu.app = app;
            menu.from = item;
            const list = [];
            if (app.entry) {
                list.push(newWindowItem);
                list.push(app.pinned ? unpinItem : pinItem);
                list.push(addToDesktopItem);
            }
            if (app.toplevels.length > 0) {
                list.push(TaskbarApps.allMinimized(app) ? restoreItem : minimizeItem);
                // (by finger there is no hovering that opens it)
                if (finger && root.Config.bar.popouts.taskbar)
                    list.push(panelItem);
                list.push(app.toplevels.length > 1 ? closeAllItem : closeItem);
            }
            menu.items = list;
            menu.attachTo = item;
            menu.expanded = true;
        }

        onExpandedChanged: TaskbarApps.menuOpen = expanded
        Component.onDestruction: TaskbarApps.menuOpen = false

        attachTo: root
        attachSideX: Menu.Right
        attachSideY: Menu.Top
        thisSideX: Menu.Left
        thisSideY: Menu.Top
        // (with the pill: past its edge, a gap away like the previews)
        // (with the pill: the same small gap as the previews)
        marginX: Tokens.spacing.medium + Tokens.padding.small
        active: null
    }

    MenuItem {
        id: newWindowItem

        text: Tr.tr("New window")
        icon: "open_in_new"
        onClicked: TaskbarApps.launch(menu.app)
    }
    MenuItem {
        id: pinItem

        text: Tr.tr("Pin to taskbar")
        icon: "keep"
        onClicked: TaskbarApps.pin(menu.app.key)
    }
    MenuItem {
        id: addToDesktopItem

        text: Tr.tr("Add to desktop")
        icon: "add_to_home_screen"
        onClicked: DesktopFiles.addApp(menu.app.entry)
    }
    MenuItem {
        id: unpinItem

        text: Tr.tr("Unpin from taskbar")
        icon: "keep_off"
        onClicked: TaskbarApps.unpin(menu.app.key)
    }
    MenuItem {
        id: minimizeItem

        text: Tr.tr("Minimize")
        icon: "minimize"
        onClicked: menu.app.toplevels.forEach(t => TaskbarApps.hyprflow("minimize", t))
    }
    MenuItem {
        id: restoreItem

        text: Tr.tr("Restore")
        icon: "open_in_full"
        onClicked: menu.app.toplevels.forEach(t => TaskbarApps.hyprflow("restore", t))
    }
    MenuItem {
        id: panelItem

        text: Tr.tr("Volume and dimming")
        icon: "tune"
        onClicked: {
            root.bar.screenState.touchOpened = true;
            root.showPanel(menu.app.key, menu.from);
        }
    }
    MenuItem {
        id: closeItem

        text: Tr.tr("Close window")
        icon: "close"
        onClicked: menu.app.toplevels.forEach(t => TaskbarApps.close(t))
    }
    MenuItem {
        id: closeAllItem

        text: Tr.tr("Close all windows")
        icon: "close"
        onClicked: menu.app.toplevels.forEach(t => TaskbarApps.close(t))
    }

    // After the icons settle (they animate in and move).
    Timer {
        id: reportTimer

        property bool force

        interval: 400
        onTriggered: {
            root.reportIcons(force);
            force = false;
        }
    }

    // Re-report icon positions when the surrounding bar layout changes size
    Connections {
        function onPillTopChanged(): void {
            reportTimer.restart();
        }
        function onPillBottomChanged(): void {
            reportTimer.restart();
        }
        function onHeightChanged(): void {
            reportTimer.restart();
        }

        target: root.bar
    }

    Connections {
        function onYChanged(): void {
            reportTimer.restart();
        }
        function onHeightChanged(): void {
            reportTimer.restart();
        }

        target: root.parent
    }

    // hyprflow forgets them when it's reloaded (hyprpm update): resend.
    Connections {
        function onRawEvent(event: HyprlandEvent): void {
            if (event.name === "hyprflowloaded") {
                reportTimer.force = true;
                reportTimer.restart();
            }
        }

        target: Hyprland
    }

    onVisibleChanged: if (visible) reportTimer.restart()
    onAppsChanged: reportTimer.restart()
    onYChanged: reportTimer.restart()
    Component.onCompleted: reportTimer.restart()

    component TaskbarApp: Item {
        id: item

        required property var modelData
        readonly property int count: modelData.toplevels.length
        readonly property bool active: TaskbarApps.isActive(modelData)
        readonly property bool minimized: TaskbarApps.allMinimized(modelData)

        implicitWidth: Tokens.sizes.bar.innerWidth - Tokens.padding.extraSmall * 2
        implicitHeight: implicitWidth

        StateLayer {
            radius: Tokens.rounding.full
            acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton

            // This item tracks hover (for its highlight), so the bar's own hover
            // handling doesn't see it: open the previews from here. The drawers
            // close them once the pointer leaves the bar and the popout.
            // (a moment later: a finger landing here counts as hovering first, and is no hover)
            onContainsMouseChanged: if (containsMouse)
                Qt.callLater(hoverPreviews)

            function hoverPreviews(): void {
                if (containsMouse && !byTouch)
                    showPreviews();
            }

            function showPreviews(): void {
                if (root.Config.bar.popouts.taskbar && !Hypr.windowDragging && !menu.expanded)
                    root.showPanel(item.modelData.key, item);
            }

            function showMenu(): void {
                root.bar.popouts.hasCurrent = false;
                menu.openFor(item.modelData, item, byTouch);
            }

            onHeld: showMenu()
            onClicked: event => {
                if (event.button === Qt.RightButton) {
                    showMenu();
                } else if (byTouch && item.count > 1 && root.Config.bar.popouts.taskbar) {
                    // Several windows: a finger picks one from the previews (a tap outside closes them)
                    root.bar.screenState.touchOpened = true;
                    showPreviews();
                } else if (event.button === Qt.MiddleButton) {
                    TaskbarApps.launch(item.modelData);
                } else {
                    // Like Windows: the previews go away once you pick from the
                    // taskbar (until the pointer comes back to an icon).
                    root.bar.popouts.hasCurrent = false;
                    TaskbarApps.click(item.modelData);
                }
            }
        }

        // In colour when focused, grey otherwise; minimized ones fainter and
        // smaller; pinned apps that aren't open fainter still.
        ThemedIcon {
            id: icon

            property real saturation: item.active ? 0 : -1

            anchors.centerIn: parent
            implicitSize: Math.round(parent.implicitWidth * 0.62)
            asynchronous: true
            source: item.modelData.entry?.icon ? Quickshell.iconPath(item.modelData.entry.icon, "application-x-executable") : Icons.getAppIcon(item.modelData.cls, "application-x-executable")
            opacity: item.minimized ? 0.4 : item.count === 0 ? 0.5 : item.active ? 1 : 0.8
            scale: item.minimized ? 0.82 : 1

            layer.enabled: saturation < -0.001 // only while (partly) grey
            layer.effect: MultiEffect {
                saturation: icon.saturation
            }

            Behavior on saturation {
                Anim {
                    type: Anim.DefaultEffects
                }
            }
            Behavior on opacity {
                Anim {
                    type: Anim.DefaultEffects
                }
            }
            Behavior on scale {
                Anim {}
            }
        }

        // Several windows: a dot for each (up to three) on the outer edge.
        Column {
            anchors.right: parent.right
            anchors.rightMargin: 1
            anchors.verticalCenter: parent.verticalCenter
            spacing: 2
            visible: item.count > 1

            Repeater {
                model: Math.min(item.count, 3)

                StyledRect {
                    required property int index

                    implicitWidth: 3
                    implicitHeight: 3
                    radius: Tokens.rounding.full
                    color: item.active ? Colours.palette.m3onPrimary : Colours.palette.m3onSurfaceVariant

                    Behavior on color {
                        CAnim {}
                    }
                }
            }
        }
    }
}
