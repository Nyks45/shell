pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Services.UPower
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.services

// The dashboard as a hiding island: touching the top edge brings out a small pill with the time
// and date and a button per page (two rows a side); a button opens that page alone, clicking
// the time and date or the shortcut the overview (hovering only shows the pill). Moving away shrinks it
// back into the edge. The shortcut opens the dashboard at once. It grows like a media island: the shape eases
// out over about half a second, revealing the page at full size, which fades in near the end.
Item {
    id: root

    required property ScreenState screenState

    // Set by the drawers (drawers/Interactions.qml): the pointer is at the top edge / on the pill
    property bool peeking
    // The pointer is on the pill itself (its buttons included)
    readonly property bool pointerOnPill: pillHover.hovered && morph < 0.05

    readonly property real nonAnimHeight: (content.item as Item)?.nonAnimHeight ?? 0
    readonly property bool dashEnabled: Config.dashboard.enabled
    readonly property bool shouldBeActive: screenState.dashboard && dashEnabled

    // 0 closed .. 1 open (may pass 1 by a hair while settling)
    readonly property real morph: spring.value
    // 0 hidden .. 1 the pill
    readonly property real peek: peekSpring.value
    // For the drawers that still read it (1 hidden .. 0 shown)
    readonly property real offsetScale: 1 - Math.min(1, Math.max(0, morph))

    readonly property real fullWidth: content.implicitWidth > 0 ? content.implicitWidth : 854 // Hard coded fallback for first open
    readonly property real fullHeight: content.implicitHeight > 0 ? content.implicitHeight : 420
    // Where hovering the top edge brings out the pill (and keeps it, and the dashboard, out): its
    // full width, centred, even while its shape is small or closed (drawers/Interactions.qml)
    readonly property real hoverWidth: fullWidth
    // and as tall as it's going to be (the pointer can run ahead of it while it grows)
    // (the pill's settings tab under it counts too)
    readonly property real hoverHeight: shouldBeActive ? Math.max(height, fullHeight) : height + (peek > 0.05 ? settingsTab.height + settingsTab.anchors.topMargin : 0)
    // It floats this far below the top edge, as an island (its shape stays apart from the frame)
    readonly property real floatGap: Tokens.spacing.medium
    // The pill: the time, with buttons that open one page alone either side
    readonly property real pillWidth: Math.min(fullWidth, face.implicitWidth + Tokens.padding.medium * 2)
    readonly property real pillHeight: face.implicitHeight + Tokens.padding.small * 2

    // A finger pulling it, like a macOS/tablet sheet: down from the top edge a short pull brings
    // out the pill, further grows it into the dashboard under the finger; up, the reverse. Let go,
    // it settles at the nearest of closed, the pill and open (a flick carries on its way).
    // `pull` is px from closed, -1 with no finger on it.
    property real pull: -1
    property real pullBase
    readonly property bool pulling: pull >= 0
    readonly property real pillPull: pillHeight + floatGap
    readonly property real openPull: pillPull + fullHeight * 0.6
    readonly property real pullPeek: Math.max(0, Math.min(1, pull / pillPull))
    readonly property real pullMorph: Math.max(0, Math.min(1, (pull - pillPull) / (openPull - pillPull)))

    // A finger is on the open island (or just left it)
    property bool fingerIn

    function beginPull(): void {
        content.warm = true;
        if (!shouldBeActive && !screenState.dashboardSolo) {
            const i = pages.findIndex(p => p.key === "dashboard");
            screenState.dashboardTab = Math.max(0, i);
            screenState.dashboardSolo = true;
        }
        pullBase = shouldBeActive ? openPull : (screenState.touchPeek || peeking) ? pillPull : 0;
        pull = pullBase;
    }

    function pullBy(dy: real): void {
        if (pulling)
            pull = Math.max(0, pullBase + dy);
    }

    // vel: px/ms, down
    function endPull(vel: real): void {
        if (!pulling)
            return;
        const projected = pull + Math.max(-1.5, Math.min(1.5, vel)) * 160;
        pull = -1;
        const stops = [0, pillPull, openPull];
        let best = 0;
        for (let i = 1; i < stops.length; i++)
            if (Math.abs(projected - stops[i]) < Math.abs(projected - stops[best]))
                best = i;
        if (best === 2) {
            screenState.touchOpened = true;
            screenState.dashboard = true;
            screenState.touchPeek = false;
        } else if (best === 1) {
            screenState.touchOpened = true;
            // Keep touchShowing true throughout so the outside-tap grab survives.
            screenState.touchPeek = true;
            screenState.dashboard = false;
        } else {
            screenState.dashboard = false;
            screenState.touchPeek = false;
            peeking = false;
        }
    }

    // Open, a finger pulling it up takes it back the same way; the pill also goes on down into the
    // dashboard. Above everything and passive until it moves, so its buttons and lists still get
    // taps; then it takes the touch over.
    Item {
        anchors.fill: parent
        z: 1000
        visible: root.shouldBeActive || root.screenState.touchPeek || root.peeking || root.pulling

        // Opened by a shortcut or the pointer and now used by finger: it's touch's from here on, so it
        // doesn't go when the finger lifts, and a tap outside puts it away
        PointHandler {
            acceptedDevices: PointerDevice.TouchScreen
            onActiveChanged: {
                if (active) {
                    fingerOff.stop();
                    root.fingerIn = root.shouldBeActive;
                } else if (root.fingerIn) {
                    fingerOff.restart();
                }
            }
        }

        // (only once the tap is through: the grab for taps outside would cancel it)
        Timer {
            id: fingerOff

            interval: 80
            onTriggered: {
                if (root.shouldBeActive)
                    root.screenState.touchOpened = true;
                root.fingerIn = false;
            }
        }

        DragHandler {
            id: pullUp

            target: null
            acceptedDevices: PointerDevice.TouchScreen
            xAxis.enabled: false
            dragThreshold: root.shouldBeActive ? Qt.styleHints.startDragDistance : 6
            property bool fromPill
            function followFinger(): void {
                if (!active)
                    return;
                if (fromPill) {
                    // Up, from the middle of the pill there's only half its height
                    // to the edge. Count the movement before the grab as well.
                    const dy = centroid.scenePosition.y - centroid.scenePressPosition.y;
                    if (!root.pulling && Math.abs(dy) > 6)
                        root.beginPull();
                    if (root.pulling)
                        root.pullBy(dy < 0 ? 2 * dy : dy);
                    return;
                }
                if (!root.pulling && activeTranslation.y < -Tokens.padding.large) {
                    root.beginPull();
                    root.pullBase -= activeTranslation.y; // follows from here, no jump
                }
                root.pullBy(activeTranslation.y);
            }
            onActiveTranslationChanged: followFinger()
            onActiveChanged: {
                if (active) {
                    fromPill = !root.shouldBeActive;
                    followFinger();
                } else {
                    root.endPull(centroid.velocity.y / 1000);
                }
            }
        }
    }

    // The pages (as the dashboard lists them: its tab order, the ones turned on)
    readonly property var pages: [
        {
            key: "dashboard",
            icon: "dashboard",
            on: Config.dashboard.showDashboard
        },
        {
            key: "media",
            icon: "queue_music",
            on: Config.dashboard.showMedia
        },
        {
            key: "performance",
            icon: "speed",
            on: Config.dashboard.showPerformance
        },
        {
            key: "weather",
            icon: "cloud",
            on: Config.dashboard.showWeather
        },
        {
            key: "notifications",
            icon: "notifications",
            on: true
        },
        {
            key: "quick",
            icon: "tune",
            on: true
        },
        {
            key: "wallpapers",
            icon: "wallpaper",
            on: Config.dashboard.showWallpapers
        },
        {
            key: "settings",
            icon: "settings",
            on: true
        },
        {
            key: "power",
            icon: "power_settings_new",
            on: true
        }
    ].filter(p => p.on)
    // The pill keeps to what's reached for most (the other pages are a tab away inside): the
    // notifications and media left of the time, the quick settings and power right of it
    readonly property var pillLeft: ["notifications", "media"].map(k => pages.find(p => p.key === k)).filter(p => !!p)
    readonly property var pillRight: ["quick", "power"].map(k => pages.find(p => p.key === k)).filter(p => !!p)

    // One page alone, at once
    function openPage(key: string): void {
        const i = pages.findIndex(p => p.key === key);
        if (i < 0)
            return;
        screenState.dashboardTab = i;
        screenState.dashboardSolo = true;
        screenState.dashboardSticky = key === "settings";
        screenState.dashboard = true;
    }

    // The same shortcut again closes it
    function togglePage(key: string): void {
        if (shouldBeActive && pages[screenState.dashboardTab]?.key === key)
            screenState.dashboard = false;
        else
            openPage(key);
    }

    Binding {
        target: root.screenState
        property: "islandPage"
        value: root.shouldBeActive ? root.pages[root.screenState.dashboardTab]?.key ?? "" : ""
    }

    // The overview page (the first page shown when it's turned off)
    function openAll(): void {
        openPage(pages.some(p => p.key === "dashboard") ? "dashboard" : (pages[0]?.key ?? ""));
    }

    onPeekingChanged: {
        if (peeking)
            content.warm = true;
    }

    // Opened some other way (the shortcut): the overview page, alone too
    onShouldBeActiveChanged: {
        if (shouldBeActive && !pulling)
            screenState.touchPeek = false;
        if (shouldBeActive) {
            content.warm = true;
            if (!screenState.dashboardSolo) {
                const i = pages.findIndex(p => p.key === "dashboard");
                screenState.dashboardTab = Math.max(0, i);
                screenState.dashboardSolo = true;
            }
        }
    }

    // A click on the pill's time: the quick settings
    function openNotifications(): void {
        openPage("quick");
    }

    // The island replaces the old edge panels: asked for (shortcuts, IPC),
    // they open its page instead (the notifications sidebar, the quick toggles, the power menu)
    Connections {
        function onSidebarChanged(): void {
            if (root.screenState.sidebar) {
                root.screenState.sidebar = false;
                root.togglePage("notifications");
            }
        }

        function onUtilitiesChanged(): void {
            if (root.screenState.utilities) {
                root.screenState.utilities = false;
                root.togglePage("quick");
            }
        }

        function onSessionChanged(): void {
            if (root.screenState.session) {
                root.screenState.session = false;
                root.togglePage("power");
            }
        }

        target: root.screenState
    }

    // Another page asked for from inside the island (the quick settings' "open in settings")
    Connections {
        function onDashboardRequestChanged(): void {
            if (root.screenState.dashboardRequest === "")
                return;
            root.openPage(root.screenState.dashboardRequest);
            root.screenState.dashboardRequest = "";
        }

        target: root.screenState
    }

    // Closed: the next opening picks its page again
    onMorphChanged: {
        if (morph < 0.002 && !shouldBeActive && !pulling) {
            if (screenState.dashboardSolo) {
                screenState.dashboardSolo = false;
                screenState.dashboardSticky = false;
            }
            screenState.dashboardSettingsPage = "";
            screenState.dashboardQuickDetail = "";
        }
    }

    visible: morph > 0.002 || peek > 0.002 || shouldBeActive || peeking || pulling || screenState.touchPeek
    // The page is revealed by the growing shape (not scaled with it)
    implicitWidth: visible ? pillWidth * Math.max(0, peek) + (fullWidth - pillWidth * Math.max(0, peek)) * morph : 0
    implicitHeight: Math.max(0, pillHeight * Math.max(0, peek) + (fullHeight - pillHeight * Math.max(0, peek)) * morph)

    // The opening: like a media island, about half a second, slowing to a stop with no
    // bounce (a spring just past critical, so turning around mid-way stays smooth)
    HoverHandler {
        id: pillHover
    }

    SpringValue {
        id: spring

        // Under a finger it tracks it closely (critically damped), else the island's own ease
        stiffness: root.pulling ? 1600 : 170
        damping: root.pulling ? 80 : 27
        target: root.pulling ? root.pullMorph : root.shouldBeActive ? 1 : 0
    }

    SpringValue {
        id: peekSpring

        stiffness: root.pulling ? 1600 : 560
        damping: root.pulling ? 80 : 44
        target: root.pulling ? root.pullPeek : (root.peeking || root.shouldBeActive || root.screenState.touchPeek) && root.dashEnabled ? 1 : 0
    }


    // The pill's face: page buttons, the time, page buttons
    Row {
        id: face

        anchors.centerIn: parent
        spacing: Tokens.spacing.medium
        opacity: Math.max(0, Math.min(1, root.peek) - root.morph * 5)
        scale: 0.6 + 0.4 * Math.max(0, Math.min(1, root.peek))
        visible: opacity > 0.01

        Grid {
            anchors.verticalCenter: parent.verticalCenter
            rows: 1
            columnSpacing: Tokens.spacing.small

            Repeater {
                model: root.pillLeft

                PillButton {}
            }
        }

        // The time and date: a click opens the notifications and quick settings
        StyledRect {
            id: clock

            anchors.verticalCenter: parent.verticalCenter
            implicitWidth: clockRow.implicitWidth + Tokens.padding.medium * 2
            implicitHeight: clockRow.implicitHeight + Tokens.padding.extraSmall
            radius: height / 2
            color: "transparent"

            StateLayer {
                onClicked: root.openAll()
            }

            Column {
                id: clockRow

                anchors.centerIn: parent
                spacing: -2

                StyledText {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: Time.timeStr.replace(/:(AM|PM)$/i, " $1")
                    font: Tokens.font.title.medium
                    color: Colours.palette.m3onSurface
                }

                StyledText {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: Time.formatMinute("ddd d MMM")
                    font: Tokens.font.label.small
                    color: Colours.palette.m3onSurfaceVariant
                }
            }
        }

        Grid {
            anchors.verticalCenter: parent.verticalCenter
            rows: 1
            columnSpacing: Tokens.spacing.small

            Repeater {
                model: root.pillRight

                PillButton {}
            }
        }
    }

    // The settings & laptop battery pill hanging under the clock
    Row {
        id: settingsTab

        readonly property real showT: Math.max(0, Math.min(1, root.peek)) * Math.max(0, 1 - root.morph * 8)

        anchors.top: parent.bottom
        anchors.topMargin: 4
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: Tokens.spacing.small
        visible: showT > 0.01
        opacity: showT
        transform: Translate {
            y: -8 * (1 - settingsTab.showT)
        }

        StatusBubble {
            id: battery

            readonly property UPowerDevice device: UPower.displayDevice
            readonly property int level: Math.round(device.percentage * 100)
            readonly property bool charging: device.state === UPowerDeviceState.Charging
            readonly property bool low: device.state === UPowerDeviceState.Discharging && level <= 15
            readonly property color foreground: low ? Colours.palette.m3error : Colours.palette.m3onSurfaceVariant

            anchors.verticalCenter: parent.verticalCenter
            visible: device.ready && device.isLaptopBattery && device.isPresent
            implicitWidth: batteryRow.implicitWidth + Tokens.padding.medium * 2
            implicitHeight: gear.implicitHeight
            Accessible.role: Accessible.Button
            Accessible.name: Tr.tr("Battery %1%. Open Power & sleep").arg(level)
            Accessible.onPressAction: openPowerSettings()

            function openPowerSettings(): void {
                root.screenState.dashboardSettingsPage = "power";
                root.openPage("settings");
            }

            StateLayer {
                radius: battery.radius
                onClicked: battery.openPowerSettings()
            }

            Row {
                id: batteryRow

                anchors.centerIn: parent
                spacing: 3

                MaterialIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    text: battery.charging ? "battery_charging_full" : BatterySaver.active ? "battery_saver" : battery.low ? "battery_alert" : "battery_full"
                    color: battery.foreground
                    fontStyle: Tokens.font.icon.small
                }

                StyledText {
                    anchors.verticalCenter: parent.verticalCenter
                    text: `${battery.level}%`
                    font: Tokens.font.label.small
                    color: battery.foreground
                }
            }
        }

        // A focus session's minutes; a click opens the quick settings, where it's stopped
        StatusBubble {
            id: focusLeft

            anchors.verticalCenter: parent.verticalCenter
            visible: FocusTimer.running
            implicitWidth: focusRow.implicitWidth + Tokens.padding.medium * 2
            implicitHeight: gear.implicitHeight
            Accessible.role: Accessible.Button
            Accessible.name: Tr.tr("Focus session: %1 minutes left").arg(FocusTimer.left)
            Accessible.onPressAction: root.openPage("quick")

            StateLayer {
                radius: focusLeft.radius
                onClicked: root.openPage("quick")
            }

            Row {
                id: focusRow

                anchors.centerIn: parent
                spacing: 3

                MaterialIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    text: "timer"
                    color: Colours.palette.m3primary
                    fontStyle: Tokens.font.icon.small
                }

                StyledText {
                    anchors.verticalCenter: parent.verticalCenter
                    text: Tr.tr("%1 min").arg(FocusTimer.left)
                    font: Tokens.font.label.small
                    color: Colours.palette.m3primary
                }
            }
        }

        // Connected AirPods: the buds (one number when they match) and the case. Not connected but
        // near with the case open: the same, faded
        StatusBubble {
            id: pods

            readonly property bool near: !AirPods.device
            readonly property var dev: AirPods.device ?? (AirPods.near?.inUse ? null : AirPods.near)
            readonly property var podL: dev?.battery?.left ?? null
            readonly property var podR: dev?.battery?.right ?? null
            readonly property var podCase: dev?.battery?.case ?? null
            readonly property string budsText: {
                if (podL && podR)
                    return podL.level === podR.level ? `${podL.level}%` : `${podL.level}% ${podR.level}%`;
                const one = podL ?? podR;
                return one ? `${one.level}%` : "";
            }
            readonly property bool budsCharging: !!(podL?.charging || podR?.charging)
            readonly property bool budsLow: [podL, podR].some(b => b && !b.charging && b.level <= 10)

            anchors.verticalCenter: parent.verticalCenter
            visible: !!dev && (budsText.length > 0 || !!podCase)
            implicitWidth: podsRow.implicitWidth + Tokens.padding.medium * 2
            implicitHeight: gear.implicitHeight
            Accessible.role: Accessible.Button
            Accessible.name: Tr.tr("AirPods %1, case %2. Open AirPods settings").arg(budsText || "—").arg(podCase ? `${podCase.level}%` : "—")
            Accessible.onPressAction: openAirPodsSettings()

            function openAirPodsSettings(): void {
                root.screenState.dashboardSettingsPage = "airpods";
                root.openPage("settings");
            }

            StateLayer {
                radius: pods.radius
                onClicked: pods.openAirPodsSettings()
            }

            Row {
                id: podsRow

                anchors.centerIn: parent
                opacity: pods.near ? 0.6 : 1
                spacing: 3

                MaterialIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    visible: pods.budsText.length > 0
                    text: pods.budsCharging ? "battery_charging_full" : "earbuds"
                    color: pods.budsLow ? Colours.palette.m3error : Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.small
                }

                StyledText {
                    anchors.verticalCenter: parent.verticalCenter
                    visible: pods.budsText.length > 0
                    text: pods.budsText
                    font: Tokens.font.label.small
                    color: pods.budsLow ? Colours.palette.m3error : Colours.palette.m3onSurfaceVariant
                }

                MaterialIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    visible: !!pods.podCase
                    leftPadding: pods.budsText.length > 0 ? 4 : 0
                    text: pods.podCase?.charging ? "battery_charging_full" : "inventory_2"
                    color: Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.small
                }

                StyledText {
                    anchors.verticalCenter: parent.verticalCenter
                    visible: !!pods.podCase
                    text: pods.podCase ? `${pods.podCase.level}%` : ""
                    font: Tokens.font.label.small
                    color: Colours.palette.m3onSurfaceVariant
                }
            }
        }

        StatusBubble {
            id: gear

            implicitWidth: tabRow.implicitWidth + Tokens.padding.medium * 2
            implicitHeight: tabRow.implicitHeight + 6 + 10 * ShellState.touch
            color: tabLayer.containsMouse ? Colours.palette.m3primaryContainer : Qt.alpha(Colours.palette.m3surface, 0.6)

            Behavior on color {
                CAnim {}
            }

            StateLayer {
                id: tabLayer

                radius: gear.height / 2
                color: Colours.palette.m3onPrimaryContainer
                onClicked: root.openPage("settings")
            }

            Row {
                id: tabRow

                anchors.centerIn: parent
                spacing: 2

                MaterialIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    text: "settings"
                    color: tabLayer.containsMouse ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.small
                }

                MaterialIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    text: "keyboard_arrow_down"
                    color: tabLayer.containsMouse ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.small
                }
            }
        }
    }

    component StatusBubble: StyledRect {
        radius: height / 2
        color: Qt.alpha(Colours.palette.m3surface, 0.6)
        border.width: 1
        border.color: Qt.alpha(Colours.palette.m3outlineVariant, 0.4)
    }

    component PillButton: StyledRect {
        id: btn

        required property var modelData

        // (placed by its grid)
        implicitWidth: 30 + 10 * ShellState.touch
        implicitHeight: implicitWidth
        radius: height / 2
        color: Colours.layer(Colours.palette.m3surfaceContainerHigh, 2)

        // The notifications button shows when there are some: a filled bell in the accent
        // colour and a count badge on its corner
        readonly property int unread: btn.modelData.key === "notifications" ? Notifs.notClosed.length : 0

        StateLayer {
            onClicked: root.openPage(btn.modelData.key)
        }

        MaterialIcon {
            anchors.centerIn: parent
            text: btn.unread > 0 ? "notifications_unread" : btn.modelData.icon
            color: btn.unread > 0 ? Colours.palette.m3primary : Colours.palette.m3onSurfaceVariant
            fontStyle: Tokens.font.icon.small
            fill: btn.unread > 0 ? 1 : 0
        }

        StyledRect {
            visible: btn.unread > 0
            anchors.top: parent.top
            anchors.right: parent.right
            anchors.topMargin: -3
            anchors.rightMargin: -4
            implicitWidth: Math.max(implicitHeight, countText.implicitWidth + 8)
            implicitHeight: 15
            radius: implicitHeight / 2
            color: Colours.palette.m3primary
            border.width: 2
            border.color: Qt.alpha(Colours.palette.m3surface, 0.9)

            StyledText {
                id: countText

                anchors.centerIn: parent
                text: btn.unread > 99 ? "99+" : btn.unread
                color: Colours.palette.m3onPrimary
                font.family: Tokens.font.label.small.family
                font.pixelSize: 9
                font.weight: Font.Bold
            }
        }
    }

    // The page, revealed by the growing shape
    Item {
        anchors.fill: parent
        clip: true

    Loader {
        id: content

        property bool warm: false

        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top

        // At full size, revealed by the growing shape; fades in over the last part of the way
        // (as a media island does)
        opacity: Math.min(1, Math.max(0, (root.morph - 0.4) / 0.45))
        visible: root.morph > 0.002
        enabled: root.shouldBeActive

        active: root.dashEnabled && (root.shouldBeActive || root.morph > 0.002 || warm)
        sourceComponent: Content {
            screenState: root.screenState
            open: root.shouldBeActive || root.morph > 0.002
            animateSize: root.morph > 0.98 && root.shouldBeActive
        }

        Timer {
            id: idleUnloadTimer

            interval: 60000
            running: content.warm && !root.shouldBeActive && root.morph <= 0.002 && !root.peeking
            onTriggered: content.warm = false
        }
    }
    }

}
