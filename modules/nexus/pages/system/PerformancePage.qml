pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell.Io
import Caelestia.Config
import Caelestia.I18n
import Caelestia.Services
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus.common

// Performance: CPU scheduler (sched-ext / scx_loader), process priorities
// (ananicy-cpp), and shell monitoring intervals / GPU override.
PageBase {
    id: root

    property var scx: null
    readonly property string what: Tr.tr("Change the CPU scheduler")
    readonly property bool busy: Admin.jobs.some(j => j.what === root.what)
    // The one running: "running lavd in Gaming mode" (scxctl get)
    readonly property string running: {
        const m = (scx?.current ?? "").match(/running\s+(\S+)(?:\s+in\s+(\S+)\s+mode)?/i);
        return m ? (m[1].startsWith("scx_") ? m[1] : `scx_${m[1]}`) : "";
    }
    readonly property string runningMode: ((scx?.current ?? "").match(/in\s+(\S+)\s+mode/i) ?? [])[1] ?? ""
    readonly property string chosen: scx?.loader ? (running || scx?.config?.default_sched || "") : ""
    readonly property string mode: runningMode || scx?.config?.default_mode || "Auto"
    readonly property var described: ({
            scx_lavd: Tr.tr("Made for gaming: keeps frame times steady when the processor is busy (latency-aware)"),
            scx_bpfland: Tr.tr("Prefers interactive work (games, the desktop) over background jobs"),
            scx_flash: Tr.tr("Fair and predictable timing; good for audio and games"),
            scx_cosmos: Tr.tr("Light and general-purpose; keeps tasks on the same cores (cache-friendly)"),
            scx_pandemonium: Tr.tr("Adapts to what runs: interactive or throughput"),
            scx_p2dq: Tr.tr("General-purpose, good for many cores and mixed work"),
            scx_rusty: Tr.tr("Balances load across cores; for heavy multi-core work"),
            scx_cake: Tr.tr("Gaming-focused (experimental)"),
            scx_beerland: Tr.tr("Keeps tasks near their cache; general-purpose"),
            scx_tickless: Tr.tr("Fewer timer interrupts; for servers and power saving")
        })
    // The rest are examples or for testing (sched-ext's own words)
    readonly property var order: ["scx_lavd", "scx_bpfland", "scx_flash", "scx_cosmos", "scx_pandemonium", "scx_p2dq", "scx_rusty", "scx_cake", "scx_beerland", "scx_tickless"]
    readonly property var modes: [["Auto", Tr.tr("Automatic")], ["Gaming", Tr.tr("Gaming")], ["LowLatency", Tr.tr("Low latency")], ["PowerSave", Tr.tr("Power saving")], ["Server", Tr.tr("Server")]]

    // GPU types by their config::GpuType value (Auto 0, Generic 2, None 3; the
    // enum's Nvidia (1) stays for old config files but isn't offered here)
    readonly property list<MenuItem> gpuItems: [
        MenuItem {
            text: Tr.trCtx("Auto", "gpu type")
            value: 0
        },
        MenuItem {
            text: Tr.trCtx("Generic", "gpu type")
            value: 2
        },
        MenuItem {
            text: Tr.trCtx("None", "gpu type")
            value: 3
        }
    ]

    function load(): void {
        if (!proc.running)
            proc.running = true;
    }

    function schedulerTitle(name: string): string {
        const titles = {
            scx_lavd: `LAVD (${name})`,
            scx_bpfland: `Bpfland (${name})`,
            scx_flash: `Flash (${name})`,
            scx_cosmos: `Cosmos (${name})`,
            scx_pandemonium: `Pandemonium (${name})`,
            scx_p2dq: `P2DQ (${name})`,
            scx_rusty: `Rusty (${name})`,
            scx_cake: `Cake (${name})`,
            scx_beerland: `Beerland (${name})`,
            scx_tickless: `Tickless (${name})`
        };
        if (titles[name])
            return titles[name];
        const short = name.replace(/^scx_/, "");
        return `${short.charAt(0).toUpperCase() + short.slice(1)} (${name})`;
    }

    function pick(sched: string, mode: string): void {
        Admin.run("scx", sched ? [sched, mode] : ["off"], root.what, () => root.load());
    }

    title: Tr.tr("Performance")

    Component.onCompleted: load()

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        StyledText {
            Layout.fillWidth: true
            Layout.leftMargin: Tokens.padding.small
            Layout.bottomMargin: Tokens.spacing.small
            visible: root.scx !== null
            text: root.busy ? Tr.tr("Changing…") : root.scx?.kernelState === "unsupported" ? Tr.tr("This kernel has no sched-ext: only its own scheduler") : root.running ? Tr.tr("Running: %1 (%2 mode); started again at boot").arg(root.running.replace("scx_", "")).arg(root.mode) : Tr.tr("Running: the kernel's own scheduler (EEVDF)")
            wrapMode: Text.WordWrap
            color: root.running ? Colours.palette.m3primary : Colours.palette.m3outline
            font: Tokens.font.label.small
        }

        SectionHeader {
            text: Tr.tr("CPU scheduler")
        }

        RowButton {
            Layout.fillWidth: true
            visible: root.scx !== null
            disabled: root.busy
            icon: !root.chosen ? "radio_button_checked" : "radio_button_unchecked"
            text: Tr.tr("The kernel's own (EEVDF)")
            subtext: Tr.tr("Good for most use; nothing extra runs")
            onClicked: if (root.chosen)
                root.pick("", "")
        }

        Repeater {
            model: root.scx && root.scx.kernelState !== "unsupported" ? root.order.filter(s => root.scx.available.includes(s)) : []

            RowButton {
                required property string modelData

                Layout.fillWidth: true
                disabled: root.busy
                icon: root.chosen === modelData ? "radio_button_checked" : "radio_button_unchecked"
                text: root.schedulerTitle(modelData)
                subtext: root.described[modelData]
                onClicked: if (root.chosen !== modelData)
                    root.pick(modelData, root.mode)
            }
        }

        SectionHeader {
            visible: !!root.chosen
            text: Tr.tr("Mode")
        }

        Flow {
            Layout.fillWidth: true
            Layout.topMargin: Tokens.spacing.extraSmall
            visible: !!root.chosen
            spacing: Tokens.spacing.small

            Repeater {
                model: root.modes

                TextButton {
                    required property var modelData

                    enabled: !root.busy
                    text: modelData[1]
                    isToggle: true
                    followChecked: true
                    checked: root.mode === modelData[0]
                    type: TextButton.Tonal
                    onClicked: root.pick(root.chosen, modelData[0])
                }
            }
        }

        StyledText {
            Layout.fillWidth: true
            Layout.leftMargin: Tokens.padding.small
            Layout.topMargin: Tokens.spacing.small
            visible: !!root.chosen
            text: Tr.tr("\"Performance mode\" (per game in Gaming › Library) switches to Gaming mode for that game only.")
            wrapMode: Text.WordWrap
            color: Colours.palette.m3outline
            font: Tokens.font.label.small
        }

        SectionHeader {
            text: Tr.tr("Priorities")
        }

        ToggleRow {
            visible: root.scx !== null
            text: Tr.tr("Automatic priorities (ananicy-cpp)")
            subtext: Tr.tr("Gives known apps and games higher or lower priority by rules. Turn off if a game stutters with a scheduler above, and don't use it together with GameMode")
            checked: !!root.scx?.ananicy
            onToggled: {
                const want = checked;
                checked = Qt.binding(() => !!root.scx?.ananicy);
                Admin.run("ananicy", [want ? "on" : "off"], want ? Tr.tr("Turn on automatic priorities") : Tr.tr("Turn off automatic priorities"), () => root.load());
            }
        }

        SectionHeader {
            text: Tr.tr("Shell monitoring")
        }

        SelectRow {
            label: Tr.tr("Update frequency")
            subtext: Tr.tr("How often system stats, media and network status refresh")
            segmentedAllowed: active !== null
            menuItems: [
                MenuItem {
                    text: Tr.tr("Fast")
                    value: [250, 500, 10000]
                },
                MenuItem {
                    text: Tr.tr("Normal")
                    value: [500, 1000, 15000]
                },
                MenuItem {
                    text: Tr.tr("Power saver")
                    value: [1000, 3000, 60000]
                }
            ]
            active: menuItems.find(i => i.value[0] === GlobalConfig.dashboard.mediaUpdateInterval && i.value[1] === GlobalConfig.dashboard.resourceUpdateInterval && i.value[2] === GlobalConfig.nexus.networkRescanInterval) ?? null
            fallbackText: Tr.tr("Custom")
            onSelected: item => {
                GlobalConfig.dashboard.mediaUpdateInterval = item.value[0];
                GlobalConfig.dashboard.resourceUpdateInterval = item.value[1];
                GlobalConfig.nexus.networkRescanInterval = item.value[2];
            }
        }

        SelectRow {
            label: Tr.tr("GPU monitoring")
            subtext: Gpu.name ? Tr.tr("Detected: %1").arg(Gpu.name) : Tr.tr("Override which GPU the shell monitors")
            menuOnTop: true
            menuItems: root.gpuItems
            active: root.gpuItems.find(i => i.value === GlobalConfig.services.gpuType) ?? root.gpuItems[0]
            onSelected: item => GlobalConfig.services.gpuType = item.value
        }

        Process {
            id: proc

            command: [`${Paths.libdir}/caelestia-gaming`, "scx"]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        root.scx = JSON.parse(text);
                    } catch (e) {}
                }
            }
        }
    }
}
