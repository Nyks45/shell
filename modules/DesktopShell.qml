pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Caelestia
import Caelestia.Config
import qs.services
import qs.utils
import qs.modules.areapicker
import qs.modules.background
import qs.modules.bluetooth
import qs.modules.drawers
import qs.modules.lock
import qs.modules.desktopwidgets
import qs.modules.polkit
import qs.modules.taskmanager
import qs.daemons

Scope {
    id: root

    required property Lock lock

    Component.onCompleted: {
        // The shell's old Desktop clock lives on as the clock widget's digital face: if it was
        // on, the widgets come on and take it over (widgets/services/Widgets.qml adoptShellClock)
        if (GlobalConfig.background.desktopClock.enabled)
            GlobalConfig.appearance.style.desktopWidgets = true;
        Players;
        HyprSettings;
        LiveWallpaper;
    }

    Timer {
        interval: 1500
        running: true
        onTriggered: {
            BluetoothAgent;
            if (GlobalConfig.utilities.vpn.enabled)
                VPN;
            // Settings that waited for a launcher to close when the shell last ended
            if (CUtils.fileExists(`${Paths.state}/games-pending.json`))
                Games;
        }
    }

    Timer {
        interval: 4000
        running: true
        onTriggered: {
            Weather.reload();
            Packages;
        }
    }

    Background {}
    LiveWallpaperTransition {}

    // The desktop widgets (Settings > Wallpaper & style > Desktop), above the wallpaper and the desktop icons
    LazyLoader {
        active: GlobalConfig.appearance.style.desktopWidgets

        DesktopWidgets {}
    }
    Drawers {}
    AreaPicker {}
    PolkitOverlay {}
    BluetoothAgentOverlay {}
    TaskManager {}

    // Daemons
    Shortcuts {}
    BatteryMonitor {}
    LaptopMonitor {
        lock: root.lock
    }
    GameMode {}
    LiveWallpaperKeys {}
    IdleInhibit {}
    // (these work from the start, not from the first look at them in the settings)
    QtObject {
        readonly property bool due: PanelHours.due
        readonly property bool routine: ChargeRoutine.enabled
        readonly property bool notices: BatteryUse.notices
        readonly property bool warm: AppWarm.active
        readonly property var layouts: WindowLayouts.list
        readonly property var notes: Notes.list
        readonly property bool call: CallMode.active
        readonly property var picture: PictureModes.shown
        readonly property var gestures: Gestures.own
        readonly property bool phone: PhoneLock.near
        readonly property bool day: DayUse.loaded
        readonly property var dims: AppControls.dims
        readonly property var resting: AppRest.resting
    }
    IdleMonitors {
        lock: root.lock
    }
}
