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
            const info = describe(a.name);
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

    function duration(s: real): string {
        const m = Math.round(s / 60);
        if (m < 60)
            return Tr.tr("%1 min").arg(m);
        return m % 60 ? Tr.tr("%1 h %2 min").arg(Math.floor(m / 60)).arg(m % 60) : Tr.tr("%1 h").arg(m / 60);
    }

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

    title: Tr.tr("Battery use")
    isSubPage: true

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SelectRow {
            label: Tr.tr("Period")
            subtext: root.use?.wh > 0 ? Tr.tr("%1% of a full charge, over %2 on battery").arg(Math.round(root.use.wh / (root.use.full || root.use.wh) * 100)).arg(root.duration(root.use.awake + root.use.asleep)) : ""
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
            subtext: root.duration(root.use?.asleep ?? 0)
            symbol: "bedtime"
            wh: root.use?.sleep ?? 0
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
