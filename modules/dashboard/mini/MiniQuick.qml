pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Bluetooth
import Quickshell.Services.UPower
import Caelestia.Config
import Caelestia.I18n
import Caelestia.State
import qs.components
import qs.components.containers
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus

// The island's page from a click on its pill: quick settings and notifications, side by side
// as two panes switched left and right (the header, the wheel or a swipe)
Item {
    id: root

    required property ScreenState screenState

    // 0 quick settings, 1 notifications; a page of its own shows one (fixedPane) without the
    // switch
    property int fixedPane: -1
    property int pane: fixedPane >= 0 ? fixedPane : 0

    // The island turns into the settings, at this page
    function openSettings(id: string): void {
        screenState.dashboardSettingsPage = id;
        screenState.dashboardRequest = "settings";
    }
    readonly property Brightness.Monitor brightnessMonitor: Brightness.getMonitorForScreen((QsWindow.window as QsWindow)?.screen)
    readonly property var notifs: Notifs.notClosed
    readonly property list<string> knownRoundIds: ["desktop", "mic", "dnd", "gameMode", "vpn", "wallpaperPlaying", "keepAwake", "recorder", "batterySaver", "focus", "nightLight", "reading"]
    // The pill's own toggles (Config.utilities.pillQuickToggles, not the full
    // style's quickToggles): known ids once each, missing ones shown at the end
    readonly property list<string> enabledRoundIds: {
        const entries = Config.utilities.pillQuickToggles.values;
        const out = [];
        const seen = {};
        for (const e of entries) {
            if (!knownRoundIds.includes(e.id) || seen[e.id])
                continue;
            seen[e.id] = true;
            if (e.id === "batterySaver" && !BatterySaver.laptop)
                continue;
            if (e.enabled)
                out.push(e.id);
        }
        for (const id of knownRoundIds) {
            if (!seen[id] && (id !== "batterySaver" || BatterySaver.laptop))
                out.push(id);
        }
        return out;
    }

    function toggleEnabled(id: string): bool {
        const entry = Config.utilities.pillQuickToggles.values.find(e => e.id === id);
        return entry ? entry.enabled : true;
    }

    // (a recording can also be started and stopped by key)
    readonly property bool showsRecorder: visible && enabledRoundIds.includes("recorder")
    onShowsRecorderChanged: Recorder.refCount += showsRecorder ? 1 : -1
    Component.onDestruction: {
        if (showsRecorder)
            Recorder.refCount--;
    }

    readonly property bool expandedAudio: detail.kind === "audio" && detail.t > 0.01

    function consumeQuickDetail(): void {
        if (screenState.dashboardQuickDetail === "audio") {
            screenState.dashboardQuickDetail = "";
            detail.open("audio", track);
        }
    }

    implicitWidth: expandedAudio ? 620 : Tokens.sizes.dashboard.islandWidth
    implicitHeight: expandedAudio ? Math.min(540, ((QsWindow.window as QsWindow)?.screen?.height ?? 1080) - 180) : fixedPane === 1 ? Tokens.sizes.dashboard.islandHeight : Math.max(Tokens.sizes.dashboard.islandHeight, body.implicitHeight + quickColumn.implicitHeight + Tokens.padding.medium * 2)

    Component.onCompleted: Qt.callLater(consumeQuickDetail)

    Connections {
        function onDashboardQuickDetailChanged(): void {
            root.consumeQuickDetail();
        }

        target: root.screenState
    }

    ColumnLayout {
        id: body

        // (the panes below take what's left: none of their height counts here)
        anchors.fill: parent
        anchors.margins: Tokens.padding.medium
        spacing: Tokens.spacing.small

        // Which pane
        RowLayout {
            Layout.fillWidth: true
            spacing: Tokens.spacing.extraSmall

            PaneButton {
                visible: root.fixedPane < 0
                index: 0
                icon: "tune"
                text: Tr.tr("Quick settings")
            }

            PaneButton {
                visible: root.fixedPane < 0
                index: 1
                icon: "notifications"
                text: root.notifs.length ? Tr.tr("Notifications (%1)").arg(root.notifs.length) : Tr.tr("Notifications")
            }

            // (a page of its own: just its title)
            StyledText {
                visible: root.fixedPane === 1
                leftPadding: Tokens.padding.small
                text: root.notifs.length ? Tr.tr("Notifications (%1)").arg(root.notifs.length) : Tr.tr("Notifications")
                font: Tokens.font.title.small
            }

            Item {
                Layout.fillWidth: true
            }

            IconButton {
                visible: root.pane === 1 && root.notifs.length > 0
                type: IconButton.Text
                icon: "clear_all"
                // The cards in view slide out one after another (to the right), then all of
                // them, seen or not, are closed at once. The service does that: this page may
                // be gone by then, and a card closing itself rebuilt the list under the others
                onClicked: {
                    const shown = [];
                    for (let i = 0; i < list.count; i++) {
                        const c = list.itemAtIndex(i);
                        if (c)
                            shown.push(c);
                    }
                    shown.forEach((c, i) => c.slideAfter(i * 70));
                    Notifs.clearAfter(Math.max(0, shown.length - 1) * 70 + Tokens.anim.durations.normal + 40);
                }
            }
        }

        // The two panes, sliding
        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true

            WheelHandler {
                enabled: root.fixedPane < 0
                acceptedDevices: PointerDevice.TouchPad
                orientation: Qt.Horizontal
                onWheel: event => {
                    if (event.angleDelta.x < -30)
                        root.pane = 1;
                    else if (event.angleDelta.x > 30)
                        root.pane = 0;
                }
            }

            Row {
                x: root.fixedPane >= 0 ? 0 : -root.pane * parent.width
                height: parent.height

                Behavior on x {
                    Anim {}
                }

                // Quick settings: the network and Bluetooth as wide tiles (they open their lists), the switches as round buttons, then the power
                // mode and the volume (which opens the sound outputs)
                Item {
                    id: quickPane

                    width: parent.parent.width
                    height: parent.height
                    visible: root.fixedPane !== 1

                    ColumnLayout {
                        id: quickColumn

                        anchors.fill: parent
                        spacing: Tokens.spacing.small
                        // (fades away while a list is open over it)
                        opacity: 1 - detail.t
                        visible: opacity > 0.01

                        RowLayout {
                            Layout.fillWidth: true
                            // (not the tiles' own "visible": that's false while the row is hidden, so it stayed hidden)
                            visible: root.toggleEnabled("wifi") || root.toggleEnabled("bluetooth")
                            spacing: Tokens.spacing.small

                            WideTile {
                                id: netTile

                                readonly property bool wired: !!Nmcli.activeEthernet && !Nmcli.active

                                visible: root.toggleEnabled("wifi")
                                icon: wired ? "lan" : Nmcli.wifiEnabled ? "wifi" : "wifi_off"
                                text: wired ? Tr.tr("Ethernet") : Tr.tr("Wi-Fi")
                                sub: wired ? (Nmcli.activeEthernet.connection || Tr.tr("Connected")) : Nmcli.active?.ssid || (Nmcli.wifiEnabled ? Tr.tr("Not connected") : Tr.tr("Off"))
                                on: wired || Nmcli.wifiEnabled
                                expandable: true
                                onToggled: {
                                    if (!wired)
                                        Nmcli.toggleWifi();
                                }
                                onExpand: detail.open("network", netTile)
                            }

                            WideTile {
                                id: btTile

                                readonly property var connected: Bluetooth.devices.values.filter(d => d.connected)

                                visible: root.toggleEnabled("bluetooth")
                                icon: (Bluetooth.defaultAdapter?.enabled ?? false) ? "bluetooth" : "bluetooth_disabled"
                                text: Tr.tr("Bluetooth")
                                sub: !(Bluetooth.defaultAdapter?.enabled ?? false) ? Tr.tr("Off") : connected.length === 1 ? (connected[0].name || connected[0].deviceName) : connected.length > 1 ? Tr.tr("%1 devices").arg(connected.length) : Tr.tr("On")
                                on: Bluetooth.defaultAdapter?.enabled ?? false
                                expandable: true
                                onToggled: {
                                    const a = Bluetooth.defaultAdapter;
                                    if (a)
                                        BluetoothAgent.setAdapterEnabled(a, !a.enabled);
                                }
                                onExpand: detail.open("bluetooth", btTile)
                            }
                        }

                        Item {
                            Layout.fillHeight: true
                        }

                        GridLayout {
                            Layout.fillWidth: true
                            visible: root.enabledRoundIds.length > 0
                            // Two rows once one gets tight
                            columns: root.enabledRoundIds.length > 8 ? Math.ceil(root.enabledRoundIds.length / 2) : Math.max(1, root.enabledRoundIds.length)
                            columnSpacing: 0
                            rowSpacing: Tokens.spacing.small

                            Repeater {
                                model: root.enabledRoundIds

                                RoundToggle {
                                    required property string modelData

                                    icon: {
                                        switch (modelData) {
                                        case "desktop":
                                            return Hypr.desktopMode ? "desktop_windows" : "view_week";
                                        case "mic":
                                            return Audio.sourceMuted ? "mic_off" : "mic";
                                        case "dnd":
                                            return "notifications_off";
                                        case "gameMode":
                                            return "sports_esports";
                                        case "vpn":
                                            return "vpn_key";
                                        case "wallpaperPlaying":
                                            return "smart_display";
                                        case "keepAwake":
                                            return "coffee";
                                        case "recorder":
                                            return Recorder.running ? "stop_circle" : "screen_record";
                                        case "batterySaver":
                                            return "battery_saver";
                                        case "focus":
                                            return "timer";
                                        case "nightLight":
                                            return "nightlight";
                                        case "reading":
                                            return "menu_book";
                                        default:
                                            return "toggle_on";
                                        }
                                    }
                                    text: {
                                        switch (modelData) {
                                        case "desktop":
                                            return Tr.tr("Desktop");
                                        case "mic":
                                            return Tr.tr("Mic");
                                        case "dnd":
                                            return Tr.tr("Silent");
                                        case "gameMode":
                                            return Tr.tr("Game");
                                        case "vpn":
                                            return Tr.tr("VPN");
                                        case "wallpaperPlaying":
                                            return Tr.tr("Live");
                                        case "keepAwake":
                                            return Tr.tr("Awake");
                                        case "recorder":
                                            return Recorder.running ? Tr.tr("Stop") : Tr.tr("Record");
                                        case "batterySaver":
                                            return Tr.tr("Saver");
                                        case "focus":
                                            return FocusTimer.running ? Tr.tr("%1 min").arg(FocusTimer.left) : Tr.tr("Focus");
                                        case "nightLight":
                                            return Tr.tr("Night");
                                        case "reading":
                                            return Tr.tr("Reading");
                                        default:
                                            return modelData;
                                        }
                                    }
                                    on: {
                                        switch (modelData) {
                                        case "desktop":
                                            return Hypr.desktopMode;
                                        case "mic":
                                            return !Audio.sourceMuted;
                                        case "dnd":
                                            return PersistentState.doNotDisturb;
                                        case "gameMode":
                                            return RuntimeState.gameMode;
                                        case "vpn":
                                            return VPN.connected || VPN.connectingNow;
                                        case "wallpaperPlaying":
                                            return PersistentState.wallpaperPlaying;
                                        case "keepAwake":
                                            return RuntimeState.inhibitIdle;
                                        case "recorder":
                                            return Recorder.running;
                                        case "batterySaver":
                                            return BatterySaver.active;
                                        case "focus":
                                            return FocusTimer.running;
                                        case "nightLight":
                                            return ScreenTone.nightOn;
                                        case "reading":
                                            return ScreenTone.reading;
                                        default:
                                            return false;
                                        }
                                    }
                                    onToggled: {
                                        switch (modelData) {
                                        case "desktop":
                                            Hypr.toggleDesktopMode();
                                            break;
                                        case "mic":
                                            {
                                                const audio = Audio.source?.audio;
                                                if (audio)
                                                    audio.muted = !audio.muted;
                                                break;
                                            }
                                        case "dnd":
                                            PersistentState.doNotDisturb = !PersistentState.doNotDisturb;
                                            break;
                                        case "gameMode":
                                            RuntimeState.gameMode = !RuntimeState.gameMode;
                                            break;
                                        case "vpn":
                                            VPN.toggle();
                                            break;
                                        case "wallpaperPlaying":
                                            PersistentState.wallpaperPlaying = !PersistentState.wallpaperPlaying;
                                            break;
                                        case "keepAwake":
                                            RuntimeState.inhibitIdle = !RuntimeState.inhibitIdle;
                                            break;
                                        case "recorder":
                                            Recorder.running ? Recorder.stop() : Recorder.start(["-s"]);
                                            break;
                                        case "batterySaver":
                                            BatterySaver.toggle();
                                            break;
                                        case "focus":
                                            FocusTimer.toggle();
                                            break;
                                        case "nightLight":
                                            ScreenTone.setNight({
                                                enabled: !ScreenTone.nightOn
                                            });
                                            break;
                                        case "reading":
                                            ScreenTone.setReading(!ScreenTone.reading);
                                            break;
                                        }
                                    }
                                    onAltToggled: {
                                        if (modelData === "recorder" && !Recorder.running)
                                            Recorder.start(["-sr"]);
                                        else if (modelData === "batterySaver")
                                            root.openSettings("power");
                                        else if (modelData === "focus")
                                            root.openSettings("notifications");
                                        else if (modelData === "nightLight" || modelData === "reading")
                                            root.openSettings("display");
                                    }
                                }
                            }
                        }

                        Item {
                            Layout.fillHeight: true
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            Layout.preferredHeight: 38
                            visible: root.brightnessMonitor?.available ?? false
                            spacing: Tokens.spacing.small

                            MaterialIcon {
                                text: "brightness_6"
                                Layout.preferredWidth: 38
                                horizontalAlignment: Text.AlignHCenter
                            }

                            StyledSlider {
                                Layout.fillWidth: true
                                Accessible.name: Tr.tr("Screen brightness")
                                value: root.brightnessMonitor?.brightness ?? 0
                                onInteraction: level => root.brightnessMonitor?.setBrightness(Math.max(0.01, level))
                            }

                            StyledText {
                                Layout.preferredWidth: 40
                                horizontalAlignment: Text.AlignRight
                                font: Tokens.font.label.small
                                text: `${Math.round((root.brightnessMonitor?.brightness ?? 0) * 100)}%`
                            }
                        }

                        // The power mode, then the volume
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: Tokens.spacing.small

                            // The power mode: three fixed buttons, one highlight sliding between them
                            // (nothing changes size, so nothing shifts)
                            StyledRect {
                                id: modesBox

                                readonly property var modes: [
                                    {
                                        p: PowerProfile.PowerSaver,
                                        icon: "energy_savings_leaf"
                                    },
                                    {
                                        p: PowerProfile.Balanced,
                                        icon: "balance"
                                    },
                                    {
                                        p: PowerProfile.Performance,
                                        icon: "rocket_launch"
                                    }
                                ].filter(mode => mode.p !== PowerProfile.Performance || PowerProfiles.hasPerformanceProfile)
                                readonly property int chosen: Math.max(0, modes.findIndex(m => m.p === PowerProfiles.profile))
                                readonly property real cell: 38

                                implicitWidth: cell * modes.length + 6
                                implicitHeight: cell + 6
                                radius: height / 2
                                color: Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.45)

                                StyledRect {
                                    x: 3 + modesBox.chosen * modesBox.cell
                                    y: 3
                                    width: modesBox.cell
                                    height: modesBox.cell
                                    radius: height / 2
                                    color: Colours.palette.m3primary

                                    Behavior on x {
                                        Anim {
                                            type: Anim.DefaultSpatial
                                        }
                                    }
                                }

                                Row {
                                    x: 3
                                    y: 3

                                    Repeater {
                                        model: modesBox.modes

                                        Item {
                                            id: mode

                                            required property var modelData
                                            required property int index
                                            readonly property bool isChosen: modesBox.chosen === index

                                            width: modesBox.cell
                                            height: modesBox.cell

                                            StateLayer {
                                                radius: height / 2
                                                color: mode.isChosen ? Colours.palette.m3onPrimary : Colours.palette.m3onSurface
                                                onClicked: PowerProfiles.profile = mode.modelData.p
                                            }

                                            MaterialIcon {
                                                anchors.centerIn: parent
                                                text: mode.modelData.icon
                                                color: mode.isChosen ? Colours.palette.m3onPrimary : Colours.palette.m3onSurfaceVariant
                                                fontStyle: Tokens.font.icon.small
                                                fill: mode.isChosen ? 1 : 0

                                                Behavior on color {
                                                    CAnim {}
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            // The volume: the speaker icon (a click mutes), a smooth bar with a knob
                            // (drag or wheel), and the arrow to the outputs. No text.
                            RowLayout {
                                id: vol

                                readonly property real maxVol: Math.max(1, GlobalConfig.services.maxVolume)
                                readonly property real level: Audio.muted ? 0 : Math.max(0, Math.min(1, Audio.volume / maxVol))

                                Layout.fillWidth: true
                                spacing: Tokens.spacing.small

                                StyledRect {
                                    implicitWidth: 38
                                    implicitHeight: 38
                                    radius: 19
                                    color: Audio.muted ? Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.45) : Colours.palette.m3primaryContainer

                                    Behavior on color {
                                        CAnim {}
                                    }

                                    StateLayer {
                                        radius: 19
                                        onClicked: {
                                            const audio = Audio.sink?.audio;
                                            if (audio)
                                                audio.muted = !audio.muted;
                                        }
                                    }

                                    MaterialIcon {
                                        anchors.centerIn: parent
                                        text: Audio.muted ? "volume_off" : vol.level < 0.34 ? "volume_mute" : vol.level < 0.67 ? "volume_down" : "volume_up"
                                        color: Audio.muted ? Colours.palette.m3onSurfaceVariant : Colours.palette.m3onPrimaryContainer
                                        fontStyle: Tokens.font.icon.small
                                        fill: 1
                                    }
                                }

                                Item {
                                    id: track

                                    Layout.fillWidth: true
                                    implicitHeight: 38

                                    // The groove
                                    StyledRect {
                                        anchors.left: parent.left
                                        anchors.right: parent.right
                                        anchors.verticalCenter: parent.verticalCenter
                                        height: 12
                                        radius: 6
                                        color: Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.45)
                                    }

                                    // The fill, a soft gradient
                                    Rectangle {
                                        anchors.left: parent.left
                                        anchors.verticalCenter: parent.verticalCenter
                                        width: Math.max(height, knob.x + knob.width / 2)
                                        height: 12
                                        radius: 6
                                        opacity: Audio.muted ? 0.35 : 1
                                        gradient: Gradient {
                                            orientation: Gradient.Horizontal

                                            GradientStop {
                                                position: 0
                                                color: Colours.palette.m3primary
                                            }
                                            GradientStop {
                                                position: 1
                                                color: Colours.palette.m3tertiary
                                            }
                                        }
                                    }

                                    // The knob: grows while held
                                    StyledRect {
                                        id: knob

                                        x: (track.width - width) * vol.level
                                        anchors.verticalCenter: parent.verticalCenter
                                        width: volArea.pressed ? 26 : volArea.containsMouse ? 22 : 18
                                        height: width
                                        radius: width / 2
                                        color: Colours.palette.m3onSurface
                                        border.width: 3
                                        border.color: Colours.palette.m3primary

                                        Behavior on x {
                                            enabled: !volArea.pressed

                                            Anim {}
                                        }

                                        Behavior on width {
                                            Anim {}
                                        }
                                    }

                                    MouseArea {
                                        id: volArea

                                        function set(x: real): void {
                                            Audio.setVolume(Math.max(0, Math.min(1, x / width)) * vol.maxVol);
                                        }

                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onPressed: event => set(event.x)
                                        onPositionChanged: event => {
                                            if (pressed)
                                                set(event.x);
                                        }
                                        // By how far it was turned: a touchpad sends many small steps. Sideways is the panes'
                                        onWheel: event => {
                                            if (Math.abs(event.angleDelta.x) >= Math.abs(event.angleDelta.y)) {
                                                event.accepted = false;
                                                return;
                                            }
                                            Audio.setVolume(Math.max(0, Math.min(vol.maxVol, Audio.volume + 0.05 * event.angleDelta.y / 120)));
                                        }
                                    }
                                }

                                IconButton {
                                    type: IconButton.Text
                                    icon: "chevron_right"
                                    onClicked: detail.open("audio", track)
                                }
                            }
                        }
                    }

                    // A tile's list (Wi-Fi networks, Bluetooth devices, sound outputs: the bar's own
                    // popouts): it grows out of the tile into the whole pane, and shrinks back
                    // into it, with the bar popouts' motion
                    Item {
                        id: detail

                        property string kind
                        property Item from
                        property rect start
                        property bool _stickySet
                        // 0 at the tile .. 1 the whole pane
                        property real t: 0
                        readonly property rect full: Qt.rect(0, 0, quickPane.width, quickPane.height)

                        function open(k: string, item: Item): void {
                            const p = item.mapToItem(quickPane, 0, 0);
                            start = Qt.rect(p.x, p.y, item.width, item.height);
                            from = item;
                            kind = k;
                            if (k === "audio")
                                keepOpen();
                            t = 1;
                        }

                        // The pointer may leave: the island stays (and takes the keyboard)
                        function keepOpen(): void {
                            if (root.screenState.dashboardSticky)
                                return;
                            _stickySet = true;
                            root.screenState.dashboardSticky = true;
                        }

                        // A Wi-Fi password being typed
                        Connections {
                            function onPasswordWantedChanged(): void {
                                if (Nmcli.passwordWanted && detail.kind === "network" && detail.t > 0)
                                    detail.keepOpen();
                            }

                            target: Nmcli
                        }

                        function close(): void {
                            if (_stickySet) {
                                _stickySet = false;
                                root.screenState.dashboardSticky = false;
                            }
                            t = 0;
                        }

                        Component.onDestruction: {
                            if (_stickySet) {
                                _stickySet = false;
                                root.screenState.dashboardSticky = false;
                            }
                        }

                        Shortcut {
                            sequence: "Escape"
                            enabled: detail.t > 0.5
                            // (the password field first)
                            onActivated: detail.kind === "network" && Nmcli.passwordWanted ? NetworkConnection.dropPassword() : detail.close()
                        }

                        visible: t > 0.001
                        z: 10
                        x: start.x + (full.x - start.x) * t
                        y: start.y + (full.y - start.y) * t
                        width: start.width + (full.width - start.width) * t
                        height: start.height + (full.height - start.height) * t

                        Behavior on t {
                            Anim {
                                type: Anim.DefaultSpatial
                            }
                        }

                        // Leaving the pane or closing the dashboard closes the detail view
                        Connections {
                            function onPaneChanged(): void {
                                detail.close();
                            }

                            target: root
                        }

                        Connections {
                            function onDashboardChanged(): void {
                                if (!root.screenState.dashboard)
                                    detail.close();
                            }

                            target: root.screenState
                        }

                        // See-through: the island's own blurred glass shows, with a soft rim (the
                        // tiles fade out under it)
                        StyledRect {
                            anchors.fill: parent
                            radius: Tokens.rounding.large + (Tokens.rounding.extraLarge - Tokens.rounding.large) * detail.t
                            color: Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.25)
                            border.width: 1
                            border.color: Qt.alpha(Colours.palette.m3outlineVariant, 0.35)
                        }

                        Loader {
                            anchors.fill: parent
                            anchors.margins: Tokens.padding.small
                            active: detail.t > 0.001
                            opacity: Math.max(0, (detail.t - 0.5) * 2)
                            sourceComponent: QuickDetail {
                                clip: true
                                kind: detail.kind || "network"
                                onCloseRequested: detail.close()
                                onSettingsRequested: id => {
                                    // (the settings keep the island open themselves: not to be undone when this goes)
                                    detail._stickySet = false;
                                    root.openSettings(id);
                                }
                            }
                        }
                    }
                }

                // Notifications
                Item {
                    width: parent.parent.width
                    height: parent.height
                    visible: root.fixedPane !== 0

                    ListView {
                        id: list

                        WheelGlide {
                            view: list
                            step: Math.floor((list.height - list.spacing * 2) / 3) + list.spacing
                        }

                        anchors.fill: parent
                        clip: true
                        spacing: Tokens.spacing.extraSmall
                        // (kept by notification: a new one or a dismissed one doesn't rebuild the other cards)
                        model: ScriptModel {
                            values: root.fixedPane === 0 ? [] : [...root.notifs]
                        }
                        // Scrolls whole cards
                        snapMode: ListView.SnapToItem
                        boundsBehavior: Flickable.StopAtBounds

                        // The cards under a dismissed one glide up into its place
                        displaced: Transition {
                            Anim {
                                property: "y"
                            }
                        }

                        ViewTransitionCullFix {
                            view: list
                        }

                        delegate: StyledRect {
                            id: card

                            required property var modelData
                            // Dragged sideways (and slid out when dismissed)
                            property real dx
                            property bool leaving
                            property bool wasSticky
                            readonly property real fullHeight: Math.floor((list.height - list.spacing * 2) / 3)

                            // Away: slides out that way (dir -1 left, 1 right) fading, its space
                            // closes, then it's gone
                            // Only out of sight (clear all closes it)
                            function slideAfter(ms: int): void {
                                if (leaving)
                                    return;
                                leaving = true;
                                stagger.interval = Math.max(1, ms);
                                stagger.start();
                            }

                            Timer {
                                id: stagger

                                onTriggered: away.start()
                            }

                            Anim {
                                id: away

                                target: card
                                property: "dx"
                                to: card.width + card.Tokens.padding.large
                                duration: Tokens.anim.durations.normal
                                easing: Tokens.anim.emphasizedAccel
                            }

                            function dismiss(dir: int): void {
                                if (leaving)
                                    return;
                                leaving = true;
                                slideOut.to = dir * (width + Tokens.padding.large);
                                leave.start();
                            }

                            width: list.width
                            // Fixed: three always fit whole in the pane
                            implicitHeight: fullHeight
                            radius: Tokens.rounding.large
                            color: Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.45)
                            opacity: 1 - Math.min(1, Math.abs(dx) / width) * 0.9
                            transform: Translate {
                                x: card.dx
                            }

                            SequentialAnimation {
                                id: leave

                                Anim {
                                    id: slideOut

                                    target: card
                                    property: "dx"
                                    duration: Tokens.anim.durations.normal
                                    easing: Tokens.anim.emphasizedAccel
                                }
                                Anim {
                                    target: card
                                    property: "implicitHeight"
                                    to: 0
                                    duration: Tokens.anim.durations.small
                                    easing: Tokens.anim.emphasized
                                }
                                ScriptAction {
                                    script: card.modelData.close()
                                }
                            }

                            // Not dismissed: back into place
                            Anim {
                                id: settle

                                target: card
                                property: "dx"
                                to: 0
                                easing: Tokens.anim.emphasizedDecel
                            }

                            StateLayer {
                                enabled: !card.leaving
                                onClicked: Notifs.activate(card.modelData)
                            }

                            // A sideways drag: past a third of its width it goes that way
                            DragHandler {
                                target: null
                                enabled: !card.leaving
                                xAxis.enabled: true
                                yAxis.enabled: false
                                // (px a second, as the finger last moved: a flick sends it off too)
                                property real vel
                                onTranslationChanged: {
                                    if (active) {
                                        card.dx = translation.x;
                                        vel = centroid.velocity.x;
                                    }
                                }
                                onActiveChanged: {
                                    // (the island stays open while a card is dragged, even past its edge)
                                    if (active) {
                                        card.wasSticky = root.screenState.dashboardSticky;
                                        root.screenState.dashboardSticky = true;
                                        return;
                                    }
                                    root.screenState.dashboardSticky = card.wasSticky;
                                    if (card.leaving)
                                        return;
                                    if (Math.abs(card.dx) > card.width / 3 || (Math.abs(vel) > 700 && Math.abs(card.dx) > 24 && vel * card.dx > 0))
                                        card.dismiss(card.dx < 0 ? -1 : 1);
                                    else
                                        settle.start();
                                }
                            }

                            RowLayout {
                                id: cardRow

                                anchors.fill: parent
                                anchors.margins: Tokens.padding.small
                                spacing: Tokens.spacing.small

                                // The app's icon, or the notification's picture
                                ClipRect {
                                    implicitWidth: 34
                                    implicitHeight: 34
                                    radius: Tokens.rounding.medium
                                    color: Colours.palette.m3secondaryContainer

                                    MaterialIcon {
                                        anchors.centerIn: parent
                                        visible: appImg.status !== Image.Ready
                                        text: card.modelData.materialIcon || "notifications"
                                        color: Colours.palette.m3onSecondaryContainer
                                        fontStyle: Tokens.font.icon.small
                                    }

                                    Image {
                                        id: appImg

                                        anchors.fill: parent
                                        anchors.margins: card.modelData.image ? 0 : 6
                                        source: card.modelData.image || (card.modelData.appIcon ? Quickshell.iconPath(card.modelData.appIcon, true) : "")
                                        fillMode: card.modelData.image ? Image.PreserveAspectCrop : Image.PreserveAspectFit
                                        asynchronous: true
                                        sourceSize.width: 72
                                    }
                                }

                                // Two lines: what it says, then the app, when and the rest
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: 0

                                    StyledText {
                                        Layout.fillWidth: true
                                        text: card.modelData.summary
                                        font: Tokens.font.body.small
                                        elide: Text.ElideRight
                                    }

                                    StyledText {
                                        Layout.fillWidth: true
                                        text: {
                                            const body = Strings.unescaped(card.modelData.body.replace(/<[^>]*>/g, "")).replace(/\n/g, " ");
                                            return `${card.modelData.appName || Tr.tr("App")} · ${card.modelData.timeStr}${body ? " — " + body : ""}`;
                                        }
                                        color: Colours.palette.m3onSurfaceVariant
                                        font: Tokens.font.label.small
                                        elide: Text.ElideRight
                                    }
                                }

                                IconButton {
                                    type: IconButton.Text
                                    icon: "close"
                                    onClicked: card.dismiss(1)
                                }
                            }
                        }
                    }

                    ColumnLayout {
                        anchors.centerIn: parent
                        visible: root.notifs.length === 0
                        spacing: Tokens.spacing.extraSmall

                        MaterialIcon {
                            Layout.alignment: Qt.AlignHCenter
                            text: "notifications_none"
                            color: Colours.palette.m3outline
                            fontStyle: Tokens.font.icon.large
                        }

                        StyledText {
                            Layout.alignment: Qt.AlignHCenter
                            text: Tr.tr("No notifications")
                            color: Colours.palette.m3onSurfaceVariant
                        }
                    }
                }
            }
        }
    }

    component PaneButton: StyledRect {
        id: pb

        required property int index
        property string icon
        property string text
        readonly property bool chosen: root.pane === index

        implicitWidth: pbRow.implicitWidth + Tokens.padding.medium * 2
        implicitHeight: pbRow.implicitHeight + Tokens.padding.small * 2
        radius: height / 2
        color: chosen ? Colours.palette.m3primary : Colours.layer(Colours.palette.m3surfaceContainerHighest, 2)

        StateLayer {
            color: pb.chosen ? Colours.palette.m3onPrimary : Colours.palette.m3onSurface
            onClicked: root.pane = pb.index
        }

        Row {
            id: pbRow

            anchors.centerIn: parent
            spacing: Tokens.spacing.extraSmall

            MaterialIcon {
                anchors.verticalCenter: parent.verticalCenter
                text: pb.icon
                color: pb.chosen ? Colours.palette.m3onPrimary : Colours.palette.m3onSurfaceVariant
                fontStyle: Tokens.font.icon.small
            }

            StyledText {
                anchors.verticalCenter: parent.verticalCenter
                text: pb.text
                color: pb.chosen ? Colours.palette.m3onPrimary : Colours.palette.m3onSurfaceVariant
                font: Tokens.font.label.medium
            }
        }
    }

    // A wide tile: its icon in a circle, its name and what it's on (the network, the device)
    component WideTile: StyledRect {
        id: wt

        property string icon
        property string text
        property string sub
        property bool on
        // An arrow on its right opens its list
        property bool expandable

        signal toggled
        signal expand

        Layout.fillWidth: true
        Layout.preferredWidth: 1
        // The ones with an arrow get a little more of the row
        Layout.horizontalStretchFactor: expandable ? 6 : 4
        implicitHeight: 58
        radius: Tokens.rounding.extraLarge
        color: on ? Colours.palette.m3primaryContainer : Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.45)

        Behavior on color {
            CAnim {}
        }

        StateLayer {
            color: wt.on ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurface
            onClicked: wt.toggled()
        }

        RowLayout {
            anchors.fill: parent
            anchors.margins: Tokens.padding.small
            anchors.rightMargin: wt.expandable ? 2 : Tokens.padding.medium
            spacing: Tokens.spacing.small

            StyledRect {
                implicitWidth: 36
                implicitHeight: 36
                radius: 18
                color: wt.on ? Colours.palette.m3primary : Colours.layer(Colours.palette.m3surfaceContainerHighest, 2)

                MaterialIcon {
                    anchors.centerIn: parent
                    text: wt.icon
                    color: wt.on ? Colours.palette.m3onPrimary : Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.medium
                    fill: wt.on ? 1 : 0
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: -2

                StyledText {
                    Layout.fillWidth: true
                    text: wt.text
                    color: wt.on ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurface
                    font: Tokens.font.label.large
                    elide: Text.ElideRight
                }

                StyledText {
                    Layout.fillWidth: true
                    text: wt.sub
                    color: wt.on ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurfaceVariant
                    opacity: 0.8
                    font: Tokens.font.label.small
                    elide: Text.ElideRight
                }
            }

            IconButton {
                visible: wt.expandable
                type: IconButton.Text
                icon: "chevron_right"
                inactiveOnColour: wt.on ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurfaceVariant
                onClicked: wt.expand()
            }
        }
    }

    // A round switch with its name under it
    component RoundToggle: ColumnLayout {
        id: rt

        property string icon
        property string text
        property bool on

        signal toggled
        signal altToggled

        Layout.fillWidth: true
        Layout.preferredWidth: 1
        Layout.maximumWidth: 10000
        spacing: 2

        StyledRect {
            Layout.alignment: Qt.AlignHCenter
            implicitWidth: 48
            implicitHeight: 42
            radius: rt.on ? Tokens.rounding.large : 21
            color: rt.on ? Colours.palette.m3primary : Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.45)

            Behavior on radius {
                Anim {}
            }

            Behavior on color {
                CAnim {}
            }

            StateLayer {
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                color: rt.on ? Colours.palette.m3onPrimary : Colours.palette.m3onSurface
                onHeld: rt.altToggled()
                onClicked: event => event.button === Qt.RightButton ? rt.altToggled() : rt.toggled()
            }

            MaterialIcon {
                anchors.centerIn: parent
                text: rt.icon
                color: rt.on ? Colours.palette.m3onPrimary : Colours.palette.m3onSurfaceVariant
                fontStyle: Tokens.font.icon.small
                fill: rt.on ? 1 : 0
            }
        }

        StyledText {
            Layout.alignment: Qt.AlignHCenter
            text: rt.text
            color: Colours.palette.m3onSurfaceVariant
            font: Tokens.font.label.small
        }
    }
}
