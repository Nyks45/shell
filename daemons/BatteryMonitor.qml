import QtQuick
import Quickshell
import Quickshell.Services.UPower
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import Caelestia.Services
import qs.services

Scope {
    id: root

    readonly property list<var> warnLevels: [...GlobalConfig.general.battery.warnLevels.values].sort((a, b) => a.level - b.level)
    property real lastPercentage: 100
    // Paused by this (BatterySaver keeps it over a restart)
    readonly property bool pausedLiveByBattery: BatterySaver.kept.live ?? false

    readonly property string automaticPowerMode: {
        const battery = UPower.displayDevice;
        if (BatterySaver.active)
            return "battery";
        if (!GlobalConfig.general.battery.powerSaverOnBattery || !battery.ready || !battery.isLaptopBattery || !battery.isPresent)
            return "";
        return UPower.onBattery ? "battery" : "pluggedIn";
    }

    property string lastPowerMode
    // The power mode in use before the battery's Power saver: -1 = not known
    readonly property int profileBefore: BatterySaver.kept.profile ?? -1

    onAutomaticPowerModeChanged: syncPowerMode()

    // The charger went in while the shell wasn't running: back to what was before
    Connections {
        function onSettledChanged(): void {
            if (!BatterySaver.settled)
                return;
            if (root.automaticPowerMode !== "battery" && root.profileBefore >= 0) {
                root.lastPowerMode = "battery";
                root.syncPowerMode();
            }
            root.syncLiveWallpaperPower();
        }

        target: BatterySaver
    }

    function syncPowerMode(): void {
        if (automaticPowerMode === "battery") {
            if (PowerProfiles.profile !== PowerProfile.PowerSaver) {
                // (not again after a restart: what's known from before counts)
                if (profileBefore < 0)
                    BatterySaver.keep("profile", PowerProfiles.profile);
                PowerProfiles.profile = PowerProfile.PowerSaver;
            }
        } else if (lastPowerMode === "battery") {
            // Only what this changed itself: not a mode chosen meanwhile, nor at the shell's start
            if (PowerProfiles.profile === PowerProfile.PowerSaver)
                PowerProfiles.profile = profileBefore >= 0 ? profileBefore : PowerProfile.Balanced;
            if (profileBefore >= 0)
                BatterySaver.keep("profile", undefined);
        }
        lastPowerMode = automaticPowerMode;
    }

    readonly property string automaticWallpaperMode: {
        const battery = UPower.displayDevice;
        if (BatterySaver.active)
            return "battery";
        if (!GlobalConfig.general.battery.pauseLiveWallpaperOnBattery || !battery.ready || !battery.isLaptopBattery || !battery.isPresent)
            return "off";
        return UPower.onBattery ? "battery" : "pluggedIn";
    }

    function syncLiveWallpaperPower(): void {
        if (automaticWallpaperMode === "battery") {
            if (LiveWallpaper.running && !LiveWallpaper.paused) {
                BatterySaver.keep("live", true);
                LiveWallpaper.togglePause();
            }
        } else if (pausedLiveByBattery && BatterySaver.settled) {
            BatterySaver.keep("live", undefined);
            if (LiveWallpaper.paused)
                LiveWallpaper.togglePause();
        }
    }

    onAutomaticWallpaperModeChanged: syncLiveWallpaperPower()

    Connections {
        function onRunningChanged(): void {
            if (LiveWallpaper.running && root.automaticWallpaperMode === "battery" && !LiveWallpaper.paused)
                root.syncLiveWallpaperPower();
        }

        function onPausedChanged(): void {
            if (!LiveWallpaper.paused && root.pausedLiveByBattery)
                BatterySaver.keep("live", undefined);
        }

        target: LiveWallpaper
    }

    readonly property bool criticalBattery: {
        const battery = UPower.displayDevice;
        return UPower.onBattery && battery.ready && battery.isPresent && battery.isLaptopBattery
            && battery.percentage >= 0 && battery.percentage * 100 <= GlobalConfig.general.battery.criticalLevel;
    }

    onCriticalBatteryChanged: {
        if (!criticalBattery) {
            hibernateTimer.stop();
            return;
        }
        // Without hibernation, sleep: it uses little and keeps everything open until the charger
        // is in (at 2% UPower turns the PC off)
        if (SessionManager.canHibernate())
            Toaster.toast(Tr.tr("Hibernating in 5 seconds"), Tr.tr("Hibernating to prevent data loss"), "battery_android_alert", Toast.Error);
        else
            Toaster.toast(Tr.tr("Sleeping in 5 seconds"), Tr.tr("The battery is almost empty: plug in the charger and save your work"), "battery_android_alert", Toast.Error);
        hibernateTimer.start();
    }

    function handleBatteryWarnings(): void {
        const p = UPower.displayDevice.percentage * 100;

        if (!UPower.onBattery) {
            root.lastPercentage = p;
            return;
        }

        if (root.lastPercentage >= 0) {
            for (const level of root.warnLevels) {
                if (p <= level.level && root.lastPercentage > level.level) {
                    // (the battery saver says it itself when it comes on at this level)
                    if (BatterySaver.active && BatterySaver.choice !== "on" && Laptop.batterySaverLevel === level.level)
                        break;
                    const minutes = Math.round(UPower.displayDevice.timeToEmpty / 60);
                    const left = minutes > 0 ? " " + (minutes < 60 ? Tr.tr("(about %1 min left)").arg(minutes) : Tr.tr("(about %1 h left)").arg((minutes / 60).toFixed(1))) : "";
                    Toaster.toast(Tr.trMarked(level.title ?? Tr.tr("Battery warning")), Tr.trMarked(level.message ?? Tr.tr("Battery level is low")) + left, level.icon ?? "battery_android_alert", level.critical ? Toast.Error : Toast.Warning);
                    break;
                }
            }
        }

        root.lastPercentage = p;
    }

    Connections {
        function onOnBatteryChanged(): void {
            if (!UPower.displayDevice.ready)
                return;

            if (UPower.onBattery) {
                if (GlobalConfig.utilities.toasts.chargingChanged)
                    Toaster.toast(Tr.tr("Charger unplugged"), Tr.tr("Battery is discharging"), "power_off");
                root.handleBatteryWarnings();
            } else {
                if (GlobalConfig.utilities.toasts.chargingChanged)
                    Toaster.toast(Tr.tr("Charger plugged in"), Tr.tr("Battery is charging"), "power");
                root.lastPercentage = 100;
            }
        }

        target: UPower
    }

    Connections {
        function onReadyChanged(): void {
            if (!UPower.displayDevice.ready)
                return;
            root.handleBatteryWarnings();
        }

        target: UPower.displayDevice
    }

    Connections {
        function onPercentageChanged(): void {
            if (!UPower.displayDevice.ready)
                return;
            root.handleBatteryWarnings();
        }

        target: UPower.displayDevice
    }

    Timer {
        id: hibernateTimer

        interval: 5000
        onTriggered: {
            if (!root.criticalBattery)
                return;
            if (SessionManager.canHibernate())
                SessionManager.hibernate();
            else
                SessionManager.suspend();
        }
    }
}
