pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import qs.services
import qs.utils

// Around the battery recorder (caelestia-devices battery-record): what an app in it is called, the
// word about one that suddenly takes far more than usual, and "will it last?", which keeps an eye
// on the time you gave.
Singleton {
    id: root

    // A program's name, icon and what it is: its launcher entry, else the program itself
    function describe(name: string): var {
        const desktop = [Tr.tr("Desktop and windows"), "desktop_windows"];
        const sound = [Tr.tr("Sound"), "volume_up"];
        const own = {
            qs: [Tr.tr("Caelestia shell"), "dashboard"],
            quickshell: [Tr.tr("Caelestia shell"), "dashboard"],
            Hyprland: desktop,
            Xwayland: desktop,
            pipewire: sound,
            "pipewire-pulse": sound,
            wireplumber: sound,
            system: [Tr.tr("System"), "settings"],
            other: [Tr.tr("Other apps"), "more_horiz"],
            claude: ["Claude Code", "terminal"]
        }[name.startsWith("caelestia-") ? "qs" : name];
        if (own)
            return {
                title: own[0],
                symbol: own[1],
                icon: ""
            };
        const plain = name.replace(/^\.|-wrapped$|-bin$/g, "");
        // (by the id's last part first: "remmina" is org.remmina.Remmina)
        const e = DesktopEntries.applications.values.find(a => a.id?.split(".").pop().toLowerCase() === plain.toLowerCase()) ?? DesktopEntries.heuristicLookup(plain);
        const exec = (e?.command ?? [])[0]?.split("/").pop() ?? "";
        const sure = e && (exec === name || exec === plain || e.id?.toLowerCase().includes(plain.toLowerCase()));
        return {
            title: sure ? e.name : plain,
            symbol: "memory",
            icon: sure && e.icon ? Quickshell.iconPath(e.icon, true) : ""
        };
    }

    // --- will it last? -----------------------------------------------------------
    // The time it has to last until ("" = not asked), today or, once past, tomorrow
    property string until
    property double untilAt: 0
    // What to count on per hour in use (Wh/h), from the recorder; 0: not known yet
    property real watts: 0

    readonly property var battery: UPower.displayDevice
    // What's left until the critical level, where it hibernates or sleeps
    readonly property real usable: Math.max(0, battery.energy - battery.energyCapacity * GlobalConfig.general.battery.criticalLevel / 100)
    readonly property real drain: watts > 0 ? watts : UPower.onBattery ? Math.abs(battery.changeRate) : 0
    readonly property real hoursLeft: drain > 0 ? usable / drain : 0
    property double now: Date.now()
    readonly property real hoursNeeded: untilAt > 0 ? Math.max(0, (untilAt - now) / 3600000) : 0
    readonly property bool asked: untilAt > 0
    readonly property bool lasts: hoursLeft >= hoursNeeded
    // The battery's level then, in percent (if it lasts), and the most it may draw on average
    readonly property int levelThen: battery.energyCapacity > 0 ? Math.round((battery.energy - hoursNeeded * drain) / battery.energyCapacity * 100) : 0
    readonly property real wattsAllowed: hoursNeeded > 0 ? usable / hoursNeeded : 0
    property bool saidShort

    function ask(time: string): void {
        until = time;
        saidShort = false;
        now = Date.now();
        if (!time) {
            untilAt = 0;
            return;
        }
        const [h, m] = time.split(":").map(Number);
        const at = new Date();
        at.setHours(h, m, 0, 0);
        if (at.getTime() <= now)
            at.setDate(at.getDate() + 1);
        untilAt = at.getTime();
        useProc.running = true;
    }

    // Every ten minutes while a time is set and the charger is out
    Timer {
        interval: 600000
        running: root.asked && UPower.onBattery
        repeat: true
        onTriggered: {
            root.now = Date.now();
            if (root.now >= root.untilAt)
                root.ask("");
            else
                useProc.running = true;
        }
    }

    Process {
        id: useProc

        command: [`${Paths.libdir}/caelestia-devices`, "battery-use", "24"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.watts = JSON.parse(text).watts ?? 0;
                } catch (e) {}
                // (a tenth over: near misses come and go with every estimate)
                if (root.asked && UPower.onBattery && root.hoursLeft < root.hoursNeeded * 0.9 && !root.saidShort) {
                    root.saidShort = true;
                    Toaster.toast(Tr.tr("The battery won't last until %1").arg(root.until), Tr.tr("About %1 at this pace. Battery saver and a dimmer screen stretch it").arg(root.duration(root.hoursLeft * 3600)), "battery_alert", Toast.Warning);
                }
            }
        }
    }

    function duration(s: real): string {
        const m = Math.round(s / 60);
        if (m < 60)
            return Tr.tr("%1 min").arg(m);
        return m % 60 ? Tr.tr("%1 h %2 min").arg(Math.floor(m / 60)).arg(m % 60) : Tr.tr("%1 h").arg(m / 60);
    }

    // --- an app far above its usual ---------------------------------------------
    readonly property bool notices: Laptop.saved.batteryNotices ?? true

    FileView {
        id: noticeFile

        property bool seen

        path: `${Paths.state}/battery-notice.json`
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        // (only a file that's there can be watched)
        onLoadFailed: setText("{}\n")
        // (the one from before the shell started is old news)
        onLoaded: {
            const first = !noticeFile.seen;
            noticeFile.seen = true;
            if (first || !root.notices)
                return;
            try {
                const n = JSON.parse(text());
                if (!n.app)
                    return;
                Toaster.toast(Tr.tr("%1 is using a lot of battery").arg(root.describe(n.app).title), Tr.tr("About %1 W in the last hour or two, usually %2 W").arg(n.watts).arg(n.usual), "battery_alert", Toast.Warning);
            } catch (e) {}
        }
    }
}
