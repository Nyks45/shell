pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Widgets
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus.common

// Which apps used the battery (caelestia-devices battery-use; its recorder is
// caelestia-battery-use.service). Shares are worked out from processor and graphics time.
PageBase {
    id: root

    property var use: null
    property int hours: 24
    property bool recording: true
    // One row per name (the desktop, the shell and sound are several programs each)
    readonly property var apps: {
        const rows = {};
        for (const a of use?.apps ?? []) {
            const info = BatteryUse.describe(a.name);
            const row = rows[info.title] ?? (rows[info.title] = Object.assign({
                wh: 0
            }, info));
            row.wh += a.wh;
        }
        return Object.values(rows).sort((a, b) => b.wh - a.wh);
    }
    readonly property var shown: apps.filter(a => share(a.wh) >= 0.5).slice(0, 20)

    function share(wh: real): real {
        return use?.wh > 0 ? wh / use.wh * 100 : 0;
    }

    function percent(wh: real): string {
        const p = share(wh);
        return p < 1 ? "< 1%" : `${Math.round(p)}%`;
    }

    // The last sleeps, the newest first
    readonly property var sleeps: [...(use?.sleeps ?? [])].reverse().slice(0, 8)

    function wakeText(woke: string): string {
        const known = {
            lid: Tr.tr("opened"),
            power: Tr.tr("power button"),
            clock: Tr.tr("woken by the clock"),
            touchpad: Tr.tr("touchpad"),
            keyboard: Tr.tr("a key"),
            usb: Tr.tr("something on USB"),
            charger: Tr.tr("the charger"),
            network: Tr.tr("the network"),
            firmware: Tr.tr("the firmware")
        };
        return woke ? Tr.tr("woke: %1").arg(known[woke] ?? woke) : "";
    }

    function wakeIcon(woke: string): string {
        return {
            lid: "laptop_windows",
            power: "power_settings_new",
            clock: "alarm",
            touchpad: "touchpad_mouse",
            keyboard: "keyboard",
            usb: "usb",
            charger: "power",
            network: "wifi"
        }[woke] ?? "bedtime";
    }

    title: Tr.tr("Battery use")
    isSubPage: true

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SelectRow {
            label: Tr.tr("Period")
            subtext: root.use?.wh > 0 ? Tr.tr("%1% of a full charge, over %2 on battery").arg(Math.round(root.use.wh / (root.use.full || root.use.wh) * 100)).arg(BatteryUse.duration(root.use.awake + root.use.asleep)) : ""
            menuItems: [
                MenuItem {
                    text: Tr.tr("Last 24 hours")
                    value: 24
                },
                MenuItem {
                    text: Tr.tr("Last 7 days")
                    value: 168
                }
            ]
            active: menuItems.find(i => i.value === root.hours) ?? null
            onSelected: item => {
                root.hours = item.value;
                useProc.running = true;
            }
        }

        RequirementRow {
            visible: !root.recording
            text: Tr.tr("Battery use isn't being noted")
            subtext: Tr.tr("A small helper looks once a minute, only while on battery.")
            actionText: Tr.tr("Turn on")
            onAction: Admin.exec(["systemctl", "--user", "enable", "--now", "caelestia-battery-use.service"], Tr.tr("Note battery use"), () => activeProc.running = true)
        }

        InfoRow {
            visible: root.recording && root.use !== null && !(root.use.wh > 0)
            icon: "hourglass_empty"
            label: Tr.tr("Nothing yet")
            subtext: Tr.tr("Use the laptop on battery for a few minutes, then look again")
        }

        SectionHeader {
            text: Tr.tr("Will it last?")
        }

        SelectRow {
            label: Tr.tr("I need it until")
            subtext: {
                if (!BatteryUse.asked)
                    return Tr.tr("Pick a time and see whether the battery gets there");
                if (BatteryUse.drain <= 0)
                    return Tr.tr("Not known yet: use the laptop on battery for a while first");
                if (BatteryUse.lasts)
                    return Tr.tr("Yes: about %1% left then, at %2 W as lately").arg(BatteryUse.levelThen).arg(BatteryUse.drain.toFixed(1));
                return Tr.tr("No: it lasts about %1 at %2 W. It would have to stay under %3 W").arg(BatteryUse.duration(BatteryUse.hoursLeft * 3600)).arg(BatteryUse.drain.toFixed(1)).arg(BatteryUse.wattsAllowed.toFixed(1));
            }
            segmentedAllowed: false
            menuItems: [noTime, ...times.instances]
            active: BatteryUse.asked ? times.instances.find(i => i.value === BatteryUse.until) ?? null : noTime
            fallbackText: BatteryUse.until
            onSelected: item => BatteryUse.ask(item.value)

            MenuItem {
                id: noTime

                text: Tr.tr("Not set")
                value: ""
            }

            Variants {
                id: times

                // The next twelve hours, by the half hour
                model: {
                    const at = new Date(Math.ceil(Date.now() / 1800000) * 1800000);
                    return Array.from({
                        length: 24
                    }, (_, i) => Qt.formatTime(new Date(at.getTime() + i * 1800000), "HH:mm"));
                }

                MenuItem {
                    required property string modelData

                    text: modelData
                    value: modelData
                }
            }
        }

        RowButton {
            visible: BatteryUse.asked && BatteryUse.drain > 0 && !BatteryUse.lasts && !BatterySaver.active && BatterySaver.laptop
            icon: "battery_saver"
            text: Tr.tr("Turn on Battery saver")
            subtext: Tr.tr("A slightly dimmer screen, and what works in the background rests")
            onClicked: BatterySaver.toggle()
        }

        ToggleRow {
            text: Tr.tr("Say when an app takes far more than usual")
            subtext: Tr.tr("Once a day per app, after it has gone on for a while")
            checked: BatteryUse.notices
            onToggled: Laptop.set("batteryNotices", checked)
        }

        SectionHeader {
            visible: root.shown.length > 0
            text: Tr.tr("Apps")
        }

        Repeater {
            model: root.shown

            UseRow {
                required property var modelData

                title: modelData.title
                symbol: modelData.symbol
                iconSource: modelData.icon
                wh: modelData.wh
            }
        }

        SectionHeader {
            visible: root.use?.wh > 0
            icon: "laptop_windows"
            text: Tr.tr("The laptop itself")
        }

        UseRow {
            visible: root.use?.wh > 0
            title: Tr.tr("Screen and idle hardware")
            subtext: Tr.tr("What it takes with nothing going on")
            symbol: "laptop_windows"
            wh: root.use?.idle ?? 0
        }

        UseRow {
            visible: root.use?.asleep > 0
            title: Tr.tr("Asleep")
            subtext: BatteryUse.duration(root.use?.asleep ?? 0)
            symbol: "bedtime"
            wh: root.use?.sleep ?? 0
        }

        SectionHeader {
            visible: root.sleeps.length > 0
            icon: "bedtime"
            text: Tr.tr("Sleep")
        }

        Repeater {
            model: root.sleeps

            InfoRow {
                required property var modelData

                icon: root.wakeIcon(modelData.woke)
                label: `${Qt.formatDateTime(new Date(modelData.end * 1000 - modelData.seconds * 1000), "ddd HH:mm")} – ${Qt.formatTime(new Date(modelData.end * 1000), "HH:mm")}`
                value: modelData.charging ? Tr.tr("On the charger") : Tr.tr("%1% used").arg((modelData.wh / (root.use.full || 72) * 100).toFixed(1))
                subtext: [BatteryUse.duration(modelData.seconds), !modelData.charging && modelData.seconds > 600 ? Tr.tr("%1% an hour").arg((modelData.wh / (root.use.full || 72) * 100 * 3600 / modelData.seconds).toFixed(1)) : "", modelData.deep >= 0 ? Tr.tr("%1% of it in deep sleep").arg(Math.round(modelData.deep * 100)) : "", root.wakeText(modelData.woke)].filter(x => x).join(" · ")
            }
        }

        SectionHeader {
            text: Tr.tr("Hidden apps")
        }

        ToggleRow {
            text: Tr.tr("Hidden apps rest on battery")
            subtext: Tr.tr("An app you haven't seen for %1 minutes that keeps the processor busy is paused and only takes a breath every two seconds. Never one that plays sound, listens, is in a call or downloads, and it runs again the moment you look at it").arg(AppRest.minutes)
            checked: AppRest.enabled
            onToggled: Laptop.set("restApps", checked)
        }

        InfoRow {
            visible: AppRest.enabled
            icon: "bedtime"
            label: Tr.tr("Resting now")
            value: !AppRest.active ? Tr.tr("On the charger, nothing rests") : AppRest.names.map(n => DesktopEntries.heuristicLookup(n)?.name ?? n).join(", ") || Tr.tr("None")
        }

        SectionHeader {
            visible: AppRest.enabled
            text: Tr.tr("Apps that never rest")
        }

        AppListEditor {
            visible: AppRest.enabled
            hostFlickable: root.flickable
            values: AppRest.except
            useWmClass: true
            includeRunning: true
            emptyText: Tr.tr("None of your own. Terminals, remote desktops, virtual machines, games, recorders and download managers never do")
            onEdited: values => Laptop.set("restExcept", values)
        }

        StyledText {
            Layout.fillWidth: true
            Layout.leftMargin: Tokens.padding.small
            Layout.topMargin: Tokens.spacing.small
            visible: root.use?.wh > 0
            text: Tr.tr("An estimate from each app's processor and graphics time. The battery's drop is measured.")
            wrapMode: Text.WordWrap
            color: Colours.palette.m3outline
            font: Tokens.font.label.small
        }

        // Non-visual helpers (the page takes one item: they live in its column)
        Process {
            id: useProc

            running: true
            command: [`${Paths.libdir}/caelestia-devices`, "battery-use", String(root.hours)]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        root.use = JSON.parse(text);
                    } catch (e) {}
                }
            }
        }

        Process {
            id: activeProc

            running: true
            command: ["systemctl", "--user", "is-active", "--quiet", "caelestia-battery-use.service"]
            onExited: code => root.recording = code === 0
        }
    }

    // One user of the battery: icon, name, its share as a bar and in percent
    component UseRow: ConnectedRect {
        id: row

        property string title
        property string subtext
        property string symbol
        property string iconSource
        property real wh

        Layout.fillWidth: true
        implicitHeight: Math.ceil(rowLayout.implicitHeight) + Tokens.padding.medium * 2

        RowLayout {
            id: rowLayout

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Tokens.padding.largeIncreased
            anchors.rightMargin: Tokens.padding.largeIncreased
            spacing: Tokens.spacing.medium

            Item {
                implicitWidth: 24
                implicitHeight: 24

                IconImage {
                    anchors.fill: parent
                    visible: !!row.iconSource
                    source: row.iconSource
                    asynchronous: true
                }

                MaterialIcon {
                    anchors.centerIn: parent
                    visible: !row.iconSource
                    text: row.symbol
                    color: Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.small
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Tokens.spacing.extraSmall

                StyledText {
                    Layout.fillWidth: true
                    text: row.title
                    font: Tokens.font.body.small
                    elide: Text.ElideRight
                }

                StyledText {
                    Layout.fillWidth: true
                    visible: !!row.subtext
                    text: row.subtext
                    color: Colours.palette.m3outline
                    font: Tokens.font.label.small
                    elide: Text.ElideRight
                }

                StyledRect {
                    Layout.fillWidth: true
                    implicitHeight: 4
                    radius: 2
                    color: Colours.palette.m3surfaceContainerHighest

                    StyledRect {
                        width: Math.max(4, parent.width * Math.min(1, root.share(row.wh) / 100))
                        height: parent.height
                        radius: 2
                        color: Colours.palette.m3primary
                    }
                }
            }

            StyledText {
                Layout.preferredWidth: 72
                horizontalAlignment: Text.AlignRight
                text: root.percent(row.wh)
                color: Colours.palette.m3onSurfaceVariant
                font: Tokens.font.body.small
            }
        }
    }
}
