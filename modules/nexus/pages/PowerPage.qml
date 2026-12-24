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

    readonly property bool laptopBattery: UPower.displayDevice.ready && UPower.displayDevice.isLaptopBattery && UPower.displayDevice.isPresent
    property var lidActions: []
    property bool lidPending

    function setLidAction(condition: string, action: string): void {
        if (lidPending)
            return;
        lidPending = true;
        Admin.run("lid-switch", [condition, action], Tr.tr("Set what happens when the laptop lid closes"), () => {
            lidRefresh.restart();
        });
    }

    // A command list for the sleep action. (A JS array would arrive as a
    // generic list, which the option's string-or-string-list type drops.)
    readonly property list<string> suspendAction: ["suspend"]

    // Minutes; 0 = never
    readonly property list<int> minutes: [0, 1, 2, 3, 5, 10, 15, 20, 30, 45, 60, 90, 120]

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

    function profileLabel(p: int): string {
        if (p === PowerProfile.Performance)
            return Tr.tr("Best performance");
        if (p === PowerProfile.Balanced)
            return Tr.tr("Balanced");
        if (p === PowerProfile.PowerSaver)
            return Tr.tr("Power saver");
        return "";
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
            visible: root.lidActions.length === 2
            text: Tr.tr("When the lid closes")
        }

        LidRow {
            condition: "undocked"
            actionIndex: 0
            label: Tr.tr("Undocked")
        }

        LidRow {
            condition: "docked"
            actionIndex: 1
            label: Tr.tr("Docked")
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
            active: profileItems.instances.find(i => i.value === PowerProfiles.profile) ?? null
            onSelected: item => PowerProfiles.profile = item.value

            Variants {
                id: profileItems

                model: [
                    { name: "power-saver", profile: PowerProfile.PowerSaver },
                    { name: "balanced", profile: PowerProfile.Balanced },
                    { name: "performance", profile: PowerProfile.Performance },
                ].filter(mode => root.powerProfiles.includes(mode.name))

                MenuItem {
                    required property var modelData

                    text: root.profileLabel(modelData.profile)
                    value: modelData.profile
                }
            }
        }

        ToggleRow {
            visible: root.laptopBattery && root.powerProfiles.includes("power-saver")
            text: Tr.tr("Use Power Saver on battery")
            subtext: Tr.tr("Selects Power Saver when unplugged and Balanced when plugged in. You can change modes manually until the next power change.")
            checked: GlobalConfig.general.battery.powerSaverOnBattery
            onToggled: GlobalConfig.general.battery.powerSaverOnBattery = checked
        }

        RequirementRow {
            visible: root.powerProfilesChecked && root.powerProfiles.length === 0
            neutral: true
            icon: "speed"
            text: Tr.tr("Power modes aren't available")
            subtext: Tr.tr("power-profiles-daemon isn't running or isn't installed.")
        }

        SectionHeader {
            text: Tr.tr("Streaming mode")
        }

        ToggleRow {
            enabled: !StreamingMode.busy
            text: Tr.tr("Streaming mode")
            subtext: StreamingMode.busy ? Tr.tr("Applying…") : GlobalConfig.general.streamingMode.stopDesktop
                ? Tr.tr("Stops Hyprland and all non-essential services, turns off the screen, stays awake while Arcadia is in use (even on battery), enables Power Saver, and keeps Arcadia + Tailscale online")
                : Tr.tr("Enables Power Saver, never sleeps or suspends on lid close (even on battery), and keeps Arcadia + Tailscale online while keeping your desktop open")
            checked: StreamingMode.active
            onToggled: {
                if (!checked)
                    StreamingMode.disable();
                else if (GlobalConfig.general.streamingMode.stopDesktop)
                    confirmDialog.ask({
                        header: Tr.tr("Enter headless streaming mode?"),
                        body: Tr.tr("Hyprland, open desktop apps, and non-essential services will stop to minimize power draw. Arcadia, networking, and Tailscale stay running with the screen off (awake while Arcadia is in use, even on battery)."),
                        warning: Tr.tr("Save any open work first. Press any key to see restore instructions, then Enter (or reboot) to return to the desktop."),
                        confirmLabel: Tr.tr("Enter streaming mode"),
                        icon: "cast",
                        onConfirm: () => StreamingMode.enable()
                    });
                else
                    StreamingMode.enable();
            }
        }

        ToggleRow {
            text: Tr.tr("Stop Hyprland & desktop (lowest power)")
            subtext: Tr.tr("Closes Hyprland and stops every service not on the keep allowlist (keeps Arcadia, Tailscale, networking, and power daemons)")
            checked: GlobalConfig.general.streamingMode.stopDesktop
            onToggled: GlobalConfig.general.streamingMode.stopDesktop = checked
        }

        SelectRow {
            visible: GlobalConfig.general.streamingMode.stopDesktop
            label: Tr.tr("Auto-sleep when idle")
            subtext: Tr.tr("Sleeps the laptop (with Wake-on-WLAN) after Arcadia is unused for this long, waking back into Streaming mode")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Off (stay awake)")
                    value: 0
                },
                MenuItem {
                    text: Tr.tr("15 minutes")
                    value: 15
                },
                MenuItem {
                    text: Tr.tr("30 minutes")
                    value: 30
                },
                MenuItem {
                    text: Tr.tr("35 minutes")
                    value: 35
                },
                MenuItem {
                    text: Tr.tr("45 minutes")
                    value: 45
                },
                MenuItem {
                    text: Tr.tr("60 minutes")
                    value: 60
                }
            ]
            active: menuItems.find(i => i.value === GlobalConfig.general.streamingMode.autoSleepMinutes) ?? null
            onSelected: item => GlobalConfig.general.streamingMode.autoSleepMinutes = item.value
        }

        SelectRow {
            visible: StreamingMode.hasChargeThresholds
            label: Tr.tr("Battery charge limit in streaming mode")
            subtext: Tr.tr("Caps Huawei battery charging while plugged in during Streaming mode, then restores your previous limit")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Off (keep current)")
                    value: 0
                },
                MenuItem {
                    text: Tr.tr("40–60% (best battery health)")
                    value: 60
                },
                MenuItem {
                    text: Tr.tr("50–70% (balanced)")
                    value: 70
                },
                MenuItem {
                    text: Tr.tr("70–80% (ready to unplug)")
                    value: 80
                }
            ]
            active: menuItems.find(i => i.value === GlobalConfig.general.streamingMode.chargeLimit) ?? null
            onSelected: item => GlobalConfig.general.streamingMode.chargeLimit = item.value
        }

        ToggleRow {
            text: Tr.tr("Turn off Bluetooth in streaming mode")
            subtext: Tr.tr("Disables Bluetooth radio while Streaming mode is active and restores it afterward")
            checked: GlobalConfig.general.streamingMode.disableBluetooth
            onToggled: GlobalConfig.general.streamingMode.disableBluetooth = checked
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

        Timer {
            id: lidRefresh

            interval: 250
            onTriggered: lidProc.running = true
        }

        Process {
            id: lidProc

            running: root.laptopBattery
            command: ["busctl", "--json=short", "get-property", "org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "HandleLidSwitch", "HandleLidSwitchDocked"]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        root.lidActions = text.trim().split("\n").map(line => JSON.parse(line).data);
                    } catch (error) {
                        root.lidActions = [];
                    }
                }
            }
            onExited: root.lidPending = false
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

        Connections {
            function onActiveChanged(): void {
                inhibitProc.running = false;
                inhibitProc.running = true;
            }

            target: StreamingMode
        }

        ConfirmDialog {
            id: confirmDialog

            hostFlickable: root.flickable
        }
    }

    // (One list for all three: a Variants inside each row's menu broke the
    // menus of the rows after the first.) A time that's not one of these shows
    // as the row's text.
    component LidRow: SelectRow {
        required property string condition
        required property int actionIndex

        visible: root.lidActions.length === 2
        enabled: !root.lidPending
        menuItems: [
            MenuItem {
                text: Tr.tr("Sleep")
                value: "suspend"
            },
            MenuItem {
                text: Tr.tr("Lock")
                value: "lock"
            },
            MenuItem {
                text: Tr.tr("Do nothing")
                value: "ignore"
            }
        ]
        active: menuItems.find(item => item.value === root.lidActions[actionIndex]) ?? null
        onSelected: item => root.setLidAction(condition, item.value)
    }

    component TimeoutRow: SelectRow {
        required property string kind
        readonly property int current: Math.round((root.timeoutFor(kind)?.timeout ?? 0) / 60)

        menuItems: minuteItems.instances
        active: minuteItems.instances.find(i => i.value === current) ?? null
        fallbackText: root.minutesLabel(current)
        onSelected: item => root.setTimeout(kind, item.value)
    }
}
