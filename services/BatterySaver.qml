pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import Caelestia
import Caelestia.I18n
import qs.services
import qs.utils

// Battery saver: on by hand (quick settings) or by itself when the battery runs low. Nothing that
// moves on screen changes: the screen gets a little dimmer (LaptopMonitor), the live wallpaper
// pauses and the power mode is Power saver (BatteryMonitor), the presence sensor and its webcam
// stay off (Laptop) and the checks in the background wait (Packages, Weather).
Singleton {
    id: root

    readonly property bool laptop: UPower.displayDevice.ready && UPower.displayDevice.isLaptopBattery && UPower.displayDevice.isPresent
    readonly property int level: Math.round(UPower.displayDevice.percentage * 100)
    // "on" or "off" by hand, until the charger is plugged in
    property string choice
    readonly property bool low: laptop && UPower.onBattery && Laptop.loaded && Laptop.batterySaverAuto && level > 0 && level <= Laptop.batterySaverLevel
    readonly property bool active: laptop && (choice === "on" || (choice !== "off" && low))
    // What the screen's brightness is multiplied by
    readonly property real brightness: active ? 0.8 : 1

    // What was before it: { brightness, profile, live }. On disk, so a restart or a shutdown while
    // it's on doesn't make its changes the user's own. (brightness -1: changed by hand since)
    property var kept: ({})
    // Known for sure whether it's on: the battery and the settings have been read
    readonly property bool settled: early.done && UPower.displayDevice.ready && Laptop.loaded

    function keep(name: string, value: var): void {
        const next = Object.assign({}, kept);
        if (value === undefined)
            delete next[name];
        else
            next[name] = value;
        kept = next;
        file.setText(JSON.stringify(next) + "\n");
    }

    Timer {
        id: early

        property bool done

        interval: 4000
        running: true
        onTriggered: done = true
    }

    FileView {
        id: file

        path: `${Paths.state}/battery-saver.json`
        printErrors: false
        // (read right away: a change before it's known would write over it)
        blockLoading: true
    }

    Component.onCompleted: {
        try {
            kept = JSON.parse(file.text() || "{}") ?? {};
        } catch (e) {}
    }

    function toggle(): void {
        choice = active ? "off" : "on";
    }

    onActiveChanged: {
        if (active)
            Toaster.toast(choice === "on" ? Tr.tr("Battery saver on") : Tr.tr("Battery saver on: %1% left").arg(level), Tr.tr("A slightly dimmer screen; the live wallpaper and the presence sensor rest until you charge"), "battery_saver");
        else
            Toaster.toast(Tr.tr("Battery saver off"), Tr.tr("Everything is back as it was"), "battery_full");
    }

    Connections {
        function onOnBatteryChanged(): void {
            if (!UPower.onBattery)
                root.choice = "";
        }

        target: UPower
    }

    IpcHandler {
        // qs -c caelestia ipc call batterySaver toggle
        function toggle(): void {
            root.toggle();
        }

        function isActive(): bool {
            return root.active;
        }

        target: "batterySaver"
    }
}
