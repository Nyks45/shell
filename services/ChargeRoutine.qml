pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.services
import qs.utils

// Full just before you leave: the battery stays at its care limit (80 %, say) while plugged in and
// is charged to 100 % so that it gets there around the time you usually unplug, learnt from the
// days before (or the time you set). The limit comes back when you leave or once it's full.
Singleton {
    id: root

    readonly property bool enabled: Laptop.saved.chargeRoutine ?? true
    // "HH:mm", or "" = learnt
    readonly property string setTime: Laptop.saved.chargeRoutineTime ?? ""
    readonly property var battery: UPower.displayDevice
    readonly property bool usable: battery.ready && battery.isLaptopBattery && Laptop.chargeLimit >= 40

    // [ms]: when the charger was pulled after a while on it, the last two months
    property list<double> unplugs
    property bool loaded
    // The limit to go back to while it charges past it (saved: a restart in between restores it)
    property int limitBefore: 0
    property double pluggedAt: 0
    property double target: 0
    // The last one it was full for before its time
    property double served: 0

    // About 80 -> 100 %: the last part goes slowly
    readonly property int minutesFor: 85

    // Minutes after midnight you usually leave on such a day; -1: no habit seen
    function usual(day: int): int {
        const weekend = day === 0 || day === 6;
        const from = Date.now() - 35 * 86400000;
        const seen = {};
        for (const at of unplugs) {
            const d = new Date(at);
            const minutes = d.getHours() * 60 + d.getMinutes();
            // The day's first, not in the night
            if (at < from || (d.getDay() === 0 || d.getDay() === 6) !== weekend || minutes < 300)
                continue;
            const key = d.toDateString();
            seen[key] = Math.min(seen[key] ?? 1440, minutes);
        }
        const all = Object.values(seen).sort((a, b) => a - b);
        if (all.length < 4)
            return -1;
        const middle = all[Math.floor(all.length / 2)];
        const off = all.map(m => Math.abs(m - middle)).sort((a, b) => a - b)[Math.floor(all.length / 2)];
        return off <= 45 ? middle : -1;
    }

    // The next time it should be full by, in ms; 0: none
    function nextFull(): double {
        for (let i = 0; i < 2; i++) {
            const d = new Date();
            d.setDate(d.getDate() + i);
            let m = -1;
            if (setTime) {
                const [h, min] = setTime.split(":").map(Number);
                m = h * 60 + min;
            } else {
                m = usual(d.getDay());
            }
            if (m < 0)
                continue;
            d.setHours(Math.floor(m / 60), m % 60, 0, 0);
            if (d.getTime() > Date.now())
                return d.getTime();
        }
        return 0;
    }

    function look(): void {
        if (!loaded || !usable)
            return;
        const now = Date.now();
        if (limitBefore > 0) {
            // Full, gone, or you stayed
            if (UPower.onBattery || battery.percentage >= 0.995 || !enabled || now > target + 7200000)
                restore();
            return;
        }
        if (!enabled || UPower.onBattery || Laptop.chargeLimit >= 100)
            return;
        target = nextFull();
        // (full in time already, for this one)
        if (served > 0 && Math.abs(target - served) < 6 * 3600000)
            return;
        if (target > 0 && now >= target - minutesFor * 60000) {
            limitBefore = Laptop.chargeLimit;
            save();
            console.info(`charge-routine: charging to 100 % until ${new Date(target).toLocaleTimeString()}, then ${limitBefore} % again`);
            setLimit(100);
        }
    }

    function restore(): void {
        const back = limitBefore;
        if (target > Date.now())
            served = target;
        limitBefore = 0;
        save();
        // (a limit changed by hand meanwhile stays)
        if (back > 0 && Laptop.chargeLimit >= 100)
            setLimit(back);
    }

    // asusd takes it from the user, no password; never from a test shell
    function setLimit(percent: int): void {
        if (Quickshell.env("CAELESTIA_TEST_SHELL"))
            console.info(`charge-routine: test, would set ${percent}`);
        else
            Quickshell.execDetached(["busctl", "--system", "set-property", "xyz.ljones.Asusd", "/xyz/ljones", "xyz.ljones.Platform", "ChargeControlEndThreshold", "y", String(percent)]);
        refreshSoon.restart();
    }

    function save(): void {
        file.setText(JSON.stringify({
            unplugs: Array.from(unplugs),
            limitBefore,
            target,
            served
        }) + "\n");
    }

    Timer {
        id: refreshSoon

        interval: 1500
        onTriggered: Laptop.refresh()
    }

    Timer {
        interval: 600000
        running: root.enabled && root.loaded && root.usable && (!UPower.onBattery || root.limitBefore > 0)
        repeat: true
        triggeredOnStart: true
        onTriggered: root.look()
    }

    Connections {
        function onOnBatteryChanged(): void {
            const now = Date.now();
            if (!UPower.onBattery) {
                root.pluggedAt = now;
                return;
            }
            // An hour on it at least: not a cable moved
            if (root.loaded && (root.pluggedAt === 0 || now - root.pluggedAt > 3600000)) {
                root.unplugs = [...root.unplugs, now].slice(-90);
                root.save();
            }
            root.look();
        }

        target: UPower
    }

    FileView {
        id: file

        path: `${Paths.state}/charge-routine.json`
        printErrors: false
        onLoaded: {
            try {
                const d = JSON.parse(text());
                root.unplugs = (d.unplugs ?? []).filter(x => typeof x === "number");
                root.limitBefore = d.limitBefore ?? 0;
                root.target = d.target ?? 0;
                root.served = d.served ?? 0;
            } catch (e) {}
            root.loaded = true;
        }
        onLoadFailed: root.loaded = true
    }
}
