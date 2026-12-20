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
    property bool pausedLiveByBattery: false

    readonly property string automaticPowerMode: {
        const battery = UPower.displayDevice;
        if (!GlobalConfig.general.battery.powerSaverOnBattery || !battery.ready || !battery.isLaptopBattery || !battery.isPresent)
            return "";
        return UPower.onBattery ? "battery" : "pluggedIn";
    }

    onAutomaticPowerModeChanged: {
        if (automaticPowerMode !== "")
            PowerProfiles.profile = automaticPowerMode === "battery" ? PowerProfile.PowerSaver : PowerProfile.Balanced;
    }

    readonly property string automaticWallpaperMode: {
        const battery = UPower.displayDevice;
        if (!GlobalConfig.general.battery.pauseLiveWallpaperOnBattery || !battery.ready || !battery.isLaptopBattery || !battery.isPresent)
            return "off";
        return UPower.onBattery ? "battery" : "pluggedIn";
    }

    function syncLiveWallpaperPower(): void {
        if (automaticWallpaperMode === "battery") {
            if (LiveWallpaper.running && !LiveWallpaper.paused) {
                pausedLiveByBattery = true;
                LiveWallpaper.togglePause();
            }
        } else if (pausedLiveByBattery) {
            pausedLiveByBattery = false;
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
            if (!LiveWallpaper.paused)
                root.pausedLiveByBattery = false;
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
        Toaster.toast(Tr.tr("Hibernating in 5 seconds"), Tr.tr("Hibernating to prevent data loss"), "battery_android_alert", Toast.Error);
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
                    Toaster.toast(Tr.trMarked(level.title ?? Tr.tr("Battery warning")), Tr.trMarked(level.message ?? Tr.tr("Battery level is low")), level.icon ?? "battery_android_alert", level.critical ? Toast.Error : Toast.Warning);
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
            if (root.criticalBattery)
                SessionManager.hibernate();
        }
    }
}
