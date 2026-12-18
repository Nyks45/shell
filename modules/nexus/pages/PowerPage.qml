pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import Caelestia.Config
import Caelestia.I18n
import qs.components.controls
import qs.utils
import qs.services
import qs.modules.nexus.common

// Like Windows' Power & sleep: when the screen locks, turns off and the PC
// sleeps (general.idle.timeouts), and the power mode (power-profiles-daemon).
PageBase {
    id: root

    // logind's HandlePowerKey, and what this page shows for it
    property string logindPowerKey
    property bool powerKeyPending
    readonly property string powerKey: HyprSettings.saved.powerKey === "menu" && logindPowerKey === "ignore" ? "menu" : logindPowerKey

    function setPowerKey(value: string): void {
        HyprSettings.setPowerKey(value === "menu" ? "menu" : "");
        const want = value === "menu" ? "ignore" : value;
        if (want === logindPowerKey)
            return;
        powerKeyPending = true;
        Admin.run("power-key", [want], Tr.tr("Set what the power button does"), () => {
            powerKeyPending = false;
            powerKeyProc.running = true;
        });
    }

    // A command list for the sleep action. (A JS array would arrive as a
    // generic list, which the option's string-or-string-list type drops.)
    readonly property list<string> suspendAction: ["suspend"]

    readonly property bool laptopBattery: UPower.displayDevice.ready && UPower.displayDevice.isLaptopBattery && UPower.displayDevice.isPresent
    property string lidUndocked
    property string lidDocked
    property bool lidPending

    function setLidAction(condition: string, action: string): void {
        if (lidPending)
            return;
        lidPending = true;
        Admin.run("lid-switch", [condition, action], Tr.tr("Set what happens when the laptop lid closes"), () => {
            lidPending = false;
            lidProc.running = true;
        });
    }

    property bool hasChargeLimit
    property int chargeLimit: 0
    property bool chargeLimitPending

    function setChargeLimit(pct: int): void {
        if (chargeLimitPending)
            return;
        chargeLimitPending = true;
        Admin.run("battery-limit", [String(pct)], Tr.tr("Set battery charge limit"), () => {
            chargeLimitPending = false;
            chargeLimitProc.running = true;
        });
    }

    function requestOneShotCharge(): void {
        if (chargeLimitPending)
            return;
        chargeLimitPending = true;
        Admin.run("battery-oneshot", [], Tr.tr("Charge battery to 100% once"), () => {
            chargeLimitPending = false;
            chargeLimitProc.running = true;
        });
    }

    // Minutes; 0 = never
    readonly property list<int> minutes: [0, 1, 2, 3, 5, 10, 15, 20, 30, 45, 60, 90, 120]

    property string powerProfile
    property list<string> powerProfiles
    property bool powerProfilesChecked
    property var activeInhibitors: []

    readonly property string inhibitorSummary: {
        const reasons = [];
        for (const item of activeInhibitors)
            if (!reasons.includes(item))
                reasons.push(item);
        if (GlobalConfig.general.idle.inhibitWhenAudio) {
            for (const p of Players.list) {
                if (p?.isPlaying) {
                    const name = Players.getIdentity(p) || Tr.tr("Media playback");
                    if (!reasons.includes(name))
                        reasons.push(name);
                }
            }
        }
        return reasons.join(", ");
    }

    // The idle timeout doing `kind` (lock, screen, sleep), or null
    function timeoutFor(kind: string): var {
        const list = GlobalConfig.general.idle.timeouts;
        for (let i = 0; i < list.count; i++) {
            if (kindOf(list.at(i).idleAction) === kind)
                return list.at(i);
        }
        return null;
    }

    function kindOf(action: var): string {
        // A string, or a command list (its first word)
        const a = String((typeof action === "string" ? action : action?.[0]) ?? "").toLowerCase();
        if (a === "lock")
            return "lock";
        if (a.startsWith("dpms"))
            return "screen";
        if (a.includes("suspend") || a.includes("hibernate"))
            return "sleep";
        return "";
    }

    function setTimeout(kind: string, mins: int): void {
        const list = GlobalConfig.general.idle.timeouts;
        for (let i = 0; i < list.count; i++) {
            if (kindOf(list.at(i).idleAction) !== kind)
                continue;
            if (mins === 0)
                list.remove(i);
            else {
                list.at(i).timeout = mins * 60;
                // Plain sleep: this setting is "Sleep after"
                if (kind === "sleep")
                    list.at(i).idleAction = root.suspendAction;
            }
            return;
        }
        if (mins === 0)
            return;
        if (kind === "lock")
            list.insert({
                timeout: mins * 60,
                idleAction: "lock"
            });
        else if (kind === "screen")
            list.insert({
                timeout: mins * 60,
                idleAction: "dpms off",
                returnAction: "dpms on"
            });
        else
            list.insert({
                timeout: mins * 60,
                idleAction: root.suspendAction
            });
    }

    function minutesLabel(m: int): string {
        if (m === 0)
            return Tr.tr("Never");
        if (m % 60 === 0)
            return m === 60 ? Tr.tr("1 hour") : Tr.tr("%1 hours").arg(m / 60);
        return m === 1 ? Tr.tr("1 minute") : Tr.tr("%1 minutes").arg(m);
    }

    function profileLabel(p: string): string {
        if (p === "performance")
            return Tr.tr("Best performance");
        if (p === "balanced")
            return Tr.tr("Balanced");
        if (p === "power-saver")
            return Tr.tr("Power saver");
        return p;
    }

    title: Tr.tr("Power & sleep")

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Screen & sleep")
        }

        TimeoutRow {
            kind: "screen"
            label: Tr.tr("Turn off the screen after")
            subtext: Tr.tr("It comes back on when you move the mouse or press a key")
        }

        TimeoutRow {
            kind: "lock"
            label: Tr.tr("Lock the screen after")
            subtext: Tr.tr("Time without input before the lock screen shows")
        }

        TimeoutRow {
            kind: "sleep"
            label: Tr.tr("Sleep after")
            subtext: Tr.tr("The PC goes to sleep; press a key or the power button to wake it")
        }

        ToggleRow {
            text: Tr.tr("Lock before sleeping")
            subtext: Tr.tr("Waking up shows the lock screen")
            checked: GlobalConfig.general.idle.lockBeforeSleep
            onToggled: GlobalConfig.general.idle.lockBeforeSleep = checked
        }

        SectionHeader {
            text: Tr.tr("Keep awake")
        }

        ToggleRow {
            text: Tr.tr("Stay awake while audio plays")
            subtext: Tr.tr("Music or a video playing keeps the screen on and the PC awake")
            checked: GlobalConfig.general.idle.inhibitWhenAudio
            onToggled: GlobalConfig.general.idle.inhibitWhenAudio = checked
        }

        ToggleRow {
            text: Tr.tr("Stay awake in fullscreen apps")
            subtext: Tr.tr("No screen lock or sleep while a game or video is fullscreen")
            checked: HyprSettings.saved.fullscreenInhibit ?? false
            onToggled: HyprSettings.setFullscreenInhibit(checked)
        }

        InfoRow {
            visible: root.inhibitorSummary.length > 0
            icon: "bolt"
            label: Tr.tr("Currently kept awake by")
            subtext: root.inhibitorSummary
        }

        SectionHeader {
            text: Tr.tr("Performance")
        }

        SelectRow {
            visible: root.powerProfiles.length > 0
            label: Tr.tr("Power mode")
            subtext: Tr.tr("Trade speed against power use and heat")
            menuItems: profileItems.instances
            active: profileItems.instances.find(i => i.value === root.powerProfile) ?? null
            onSelected: item => {
                root.powerProfile = item.value;
                Quickshell.execDetached(["powerprofilesctl", "set", item.value]);
            }

            Variants {
                id: profileItems

                model: root.powerProfiles

                MenuItem {
                    required property string modelData

                    text: root.profileLabel(modelData)
                    value: modelData
                }
            }
        }

        RequirementRow {
            visible: root.powerProfilesChecked && root.powerProfiles.length === 0
            neutral: true
            icon: "speed"
            text: Tr.tr("Power modes aren't available")
            subtext: Tr.tr("power-profiles-daemon isn't running or isn't installed.")
        }

        // The power button: logind handles it (shut down, sleep, nothing);
        // "the power menu" has logind ignore it and Hyprland open the menu
        SectionHeader {
            text: Tr.tr("Power button")
        }

        SelectRow {
            label: Tr.tr("When the power button is pressed")
            subtext: root.powerKeyPending ? Tr.tr("Applying…") : ""
            menuOnTop: true
            menuItems: [
                MenuItem {
                    text: Tr.tr("Show the power menu")
                    icon: "menu"
                    value: "menu"
                },
                MenuItem {
                    text: Tr.tr("Shut down")
                    icon: "power_settings_new"
                    value: "poweroff"
                },
                MenuItem {
                    text: Tr.tr("Sleep")
                    icon: "bedtime"
                    value: "suspend"
                },
                MenuItem {
                    text: Tr.tr("Do nothing")
                    icon: "block"
                    value: "ignore"
                }
            ]
            active: menuItems.find(i => i.value === root.powerKey) ?? null
            onSelected: item => root.setPowerKey(item.value)
        }

        SectionHeader {
            visible: root.laptopBattery
            text: Tr.tr("Laptop & OLED power")
        }

        ToggleRow {
            visible: root.laptopBattery
            text: Tr.tr("Switch to Power saver on battery")
            subtext: Tr.tr("Automatically use Power saver when unplugged and Balanced on AC")
            checked: GlobalConfig.general.battery.powerSaverOnBattery
            onToggled: GlobalConfig.general.battery.powerSaverOnBattery = checked
        }

        ToggleRow {
            visible: root.laptopBattery
            text: Tr.tr("Pause live wallpaper on battery")
            subtext: Tr.tr("Pauses animated wallpapers while unplugged to save battery and keep the OLED cool")
            checked: GlobalConfig.general.battery.pauseLiveWallpaperOnBattery
            onToggled: GlobalConfig.general.battery.pauseLiveWallpaperOnBattery = checked
        }

        SelectRow {
            visible: root.laptopBattery
            label: Tr.tr("When the lid is closed")
            subtext: root.lidPending ? Tr.tr("Applying…") : Tr.tr("Action when running on the built-in display")
            menuOnTop: true
            menuItems: [
                MenuItem {
                    text: Tr.tr("Sleep")
                    icon: "bedtime"
                    value: "suspend"
                },
                MenuItem {
                    text: Tr.tr("Lock")
                    icon: "lock"
                    value: "lock"
                },
                MenuItem {
                    text: Tr.tr("Do nothing")
                    icon: "block"
                    value: "ignore"
                }
            ]
            active: menuItems.find(i => i.value === root.lidUndocked) ?? null
            onSelected: item => root.setLidAction("undocked", item.value)
        }

        SelectRow {
            visible: root.laptopBattery
            label: Tr.tr("When the lid is closed (docked)")
            subtext: root.lidPending ? Tr.tr("Applying…") : Tr.tr("Action when an external monitor is connected")
            menuOnTop: true
            menuItems: [
                MenuItem {
                    text: Tr.tr("Sleep")
                    icon: "bedtime"
                    value: "suspend"
                },
                MenuItem {
                    text: Tr.tr("Lock")
                    icon: "lock"
                    value: "lock"
                },
                MenuItem {
                    text: Tr.tr("Do nothing")
                    icon: "block"
                    value: "ignore"
                }
            ]
            active: menuItems.find(i => i.value === root.lidDocked) ?? null
            onSelected: item => root.setLidAction("docked", item.value)
        }

        SectionHeader {
            visible: root.hasChargeLimit
            text: Tr.tr("Battery care")
        }

        SelectRow {
            visible: root.hasChargeLimit
            label: Tr.tr("Maximum battery charge")
            subtext: root.chargeLimitPending ? Tr.tr("Applying…") : Tr.tr("Stops charging early to extend long-term battery health (ASUS Battery Care)")
            menuOnTop: true
            menuItems: [
                MenuItem {
                    text: Tr.tr("60% — Maximum lifespan")
                    icon: "battery_charging_60"
                    value: 60
                },
                MenuItem {
                    text: Tr.tr("80% — Balanced (Recommended)")
                    icon: "battery_charging_80"
                    value: 80
                },
                MenuItem {
                    text: Tr.tr("100% — Full capacity")
                    icon: "battery_charging_full"
                    value: 100
                }
            ]
            active: menuItems.find(i => i.value === root.chargeLimit) ?? null
            fallbackText: root.chargeLimit > 0 ? `${root.chargeLimit}%` : ""
            onSelected: item => root.setChargeLimit(item.value)
        }

        RowButton {
            visible: root.hasChargeLimit && root.chargeLimit > 0 && root.chargeLimit < 100
            icon: "bolt"
            text: Tr.tr("Charge to 100% once")
            subtext: Tr.tr("Temporarily lift the charge cap for travel; your saved limit returns on next reboot")
            disabled: root.chargeLimitPending
            onClicked: root.requestOneShotCharge()
        }

        Process {
            id: lidProc

            running: true
            command: ["sh", "-c", "busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager HandleLidSwitch HandleLidSwitchDocked"]
            stdout: StdioCollector {
                onStreamFinished: {
                    const m = Strings.allMatches(text, /"([^"]+)"/g).map(x => x[1]);
                    if (m.length >= 1)
                        root.lidUndocked = m[0];
                    if (m.length >= 2)
                        root.lidDocked = m[1];
                    root.lidPending = false;
                }
            }
        }

        Process {
            id: chargeLimitProc

            running: true
            command: ["sh", "-c", "for f in /sys/class/power_supply/BAT*/charge_control_end_threshold; do [ -r \"$f\" ] && cat \"$f\" && exit 0; done"]
            stdout: StdioCollector {
                onStreamFinished: {
                    const n = parseInt(text.trim(), 10);
                    root.hasChargeLimit = Number.isFinite(n) && n > 0;
                    if (root.hasChargeLimit)
                        root.chargeLimit = n;
                    root.chargeLimitPending = false;
                }
            }
        }

        Process {
            id: powerKeyProc

            running: true
            command: ["busctl", "get-property", "org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "HandlePowerKey"]
            stdout: StdioCollector {
                onStreamFinished: {
                    root.logindPowerKey = (text.match(/"(.*)"/) ?? [])[1] ?? "";
                    root.powerKeyPending = false;
                }
            }
        }

        // Non-visual helpers (the page takes one item: they live in its column)
        Variants {
            id: minuteItems

            model: root.minutes

            MenuItem {
                required property int modelData

                text: root.minutesLabel(modelData)
                value: modelData
            }
        }

        Process {
            running: true
            command: ["powerprofilesctl", "list"]
            stdout: StdioCollector {
                onStreamFinished: root.powerProfiles = Strings.allMatches(text, /^[ *]+([a-z-]+):\s*$/gm).map(m => m[1])
            }
            onExited: root.powerProfilesChecked = true
        }

        Process {
            running: true
            command: ["powerprofilesctl", "get"]
            stdout: StdioCollector {
                onStreamFinished: root.powerProfile = text.trim()
            }
        }

        Process {
            id: inhibitProc

            running: true
            command: ["systemd-inhibit", "--list", "--json=short"]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        const list = JSON.parse(text);
                        root.activeInhibitors = list
                            .filter(e => e.mode === "block" && String(e.what ?? "").split(":").some(w => w === "idle" || w === "sleep"))
                            .map(e => e.why ? `${e.who} (${e.why})` : String(e.who ?? ""));
                    } catch (e) {}
                }
            }
        }

        Timer {
            interval: 5000
            running: root.visible
            repeat: true
            onTriggered: {
                inhibitProc.running = false;
                inhibitProc.running = true;
            }
        }
    }

    // (One list for all three: a Variants inside each row's menu broke the
    // menus of the rows after the first.) A time that's not one of these shows
    // as the row's text.
    component TimeoutRow: SelectRow {
        required property string kind
        readonly property int current: Math.round((root.timeoutFor(kind)?.timeout ?? 0) / 60)

        menuItems: minuteItems.instances
        active: minuteItems.instances.find(i => i.value === current) ?? null
        fallbackText: root.minutesLabel(current)
        onSelected: item => root.setTimeout(kind, item.value)
    }
}
