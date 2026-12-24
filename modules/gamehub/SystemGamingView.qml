pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Caelestia.Components
import Caelestia.Config
import Caelestia.I18n
import Caelestia.Services
import Caelestia.State
import qs.components
import qs.components.containers
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus.common
import qs.modules.gamehub

// Game Mode, live telemetry cards, inline VRR / Fullscreen Inhibit / Fullscreen
// Notifications / Tearing / Games open fullscreen, and CPU scheduler (scx) controls.
VerticalFadeFlickable {
    id: root

    required property GameHubState hubState

    property var focusedMonitor: null
    property var allMonitors: []
    property var scx: null
    readonly property string scxWhat: Tr.tr("Change the CPU scheduler")
    readonly property bool scxBusy: Admin.jobs.some(j => j.what === root.scxWhat)
    readonly property string scxRunning: {
        const m = (scx?.current ?? "").match(/running\s+(\S+)(?:\s+in\s+(\S+)\s+mode)?/i);
        const s = m ? m[1].toLowerCase() : "";
        return s ? (s.startsWith("scx_") ? s : `scx_${s}`) : "";
    }
    readonly property string scxRunningMode: ((scx?.current ?? "").match(/in\s+(\S+)\s+mode/i) ?? [])[1] ?? ""
    readonly property string scxChosen: scx?.loader ? (scxRunning || (scx?.config?.default_sched ?? "").toLowerCase() || "") : ""
    readonly property string scxMode: scxRunningMode || scx?.config?.default_mode || "Auto"
    readonly property var scxOrder: ["scx_lavd", "scx_bpfland", "scx_flash", "scx_cosmos", "scx_pandemonium", "scx_p2dq", "scx_rusty"]
    readonly property var scxModes: [["Auto", Tr.tr("Automatic")], ["Gaming", Tr.tr("Gaming")], ["LowLatency", Tr.tr("Low latency")], ["PowerSave", Tr.tr("Power saving")]]
    readonly property int contentCap: Math.min(Tokens.sizes.nexus.maxContentWidth + 120, Math.max(400, width))

    function refreshSystem(): void {
        if (!monProc.running)
            monProc.running = true;
        if (!scxProc.running)
            scxProc.running = true;
    }

    function applyVrr(mode: int): void {
        const m = focusedMonitor;
        if (!m)
            return;
        const saved = HyprSettings.saved.monitors?.[m.name] ?? {};
        // (all that is saved for the screen stays: 10-bit colour, HDR for films...)
        HyprSettings.setMonitor(m.name, Object.assign({}, saved, {
            description: saved.description ?? m.description,
            mode: saved.mode ?? `${m.width}x${m.height}@${m.refreshRate.toFixed(2)}`,
            position: saved.position ?? `${m.x}x${m.y}`,
            scale: saved.scale ?? m.scale,
            vrr: mode,
            transform: saved.transform ?? m.transform,
            hdr: saved.hdr ?? (m.colorManagementPreset === "hdr"),
            disabled: !!m.disabled,
            mirror: saved.mirror ?? HyprSettings.mirrorSource(m, allMonitors),
            icc: saved.icc ?? "",
            sdrbrightness: saved.sdrbrightness ?? (m.sdrBrightness ?? 1.0)
        }));
        monRefreshTimer.restart();
    }

    function pickScx(sched: string, mode: string): void {
        Admin.run("scx", sched ? [sched, mode] : ["off"], root.scxWhat, () => root.refreshSystem());
    }

    topMargin: Tokens.padding.large
    bottomMargin: Tokens.padding.extraLarge
    contentHeight: Math.ceil(col.implicitHeight)

    Component.onCompleted: refreshSystem()
    onVisibleChanged: if (visible)
        refreshSystem()

    ServiceRef {
        service: root.visible && root.Exposure.exposed && ShellState.desktopSeen ? Gpu : null
    }

    ServiceRef {
        service: root.visible && root.Exposure.exposed && ShellState.desktopSeen ? SystemStats : null
    }

    Timer {
        id: monRefreshTimer

        interval: 250
        onTriggered: root.refreshSystem()
    }

    Process {
        id: monProc

        command: ["hyprctl", "-j", "monitors"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const list = JSON.parse(text);
                    root.allMonitors = list;
                    root.focusedMonitor = list.find(m => m.focused) ?? list[0] ?? null;
                } catch (e) {}
            }
        }
    }

    Process {
        id: scxProc

        command: [`${Paths.libdir}/caelestia-gaming`, "scx"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.scx = JSON.parse(text);
                } catch (e) {}
            }
        }
    }

    TapHandler {
        gesturePolicy: TapHandler.DragThreshold
        grabPermissions: PointerHandler.ApprovesTakeOverByAnything
        onTapped: root.focus = true
    }

    ColumnLayout {
        id: col

        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.contentCap
        spacing: Tokens.spacing.large

        StyledText {
            Layout.fillWidth: true
            text: Tr.tr("Game Mode & System")
            font: Tokens.font.title.large
        }

        // Live Telemetry Strip (4 cards)
        GridLayout {
            Layout.fillWidth: true
            columns: col.width >= 760 ? 4 : 2
            columnSpacing: Tokens.spacing.medium
            rowSpacing: Tokens.spacing.medium

            // Card 1: Game Mode toggle
            StyledRect {
                Layout.fillWidth: true
                implicitHeight: gmCol.implicitHeight + Tokens.padding.large * 2
                radius: Tokens.rounding.large
                color: RuntimeState.gameMode ? Colours.palette.m3primaryContainer : Colours.tPalette.m3surfaceContainer

                StateLayer {
                    color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurface
                    onClicked: RuntimeState.gameMode = !RuntimeState.gameMode
                }

                ColumnLayout {
                    id: gmCol

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Tokens.padding.large
                    spacing: Tokens.spacing.extraSmall

                    RowLayout {
                        Layout.fillWidth: true

                        MaterialIcon {
                            text: "bolt"
                            color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3primary
                            fontStyle: Tokens.font.icon.medium
                        }

                        Item {
                            Layout.fillWidth: true
                        }

                        StyledText {
                            text: RuntimeState.gameMode ? Tr.tr("ON") : Tr.tr("OFF")
                            color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3outline
                            font: Tokens.font.label.medium
                        }
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: Tr.tr("Game Mode")
                        color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurface
                        font: Tokens.font.title.small
                        elide: Text.ElideRight
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: RuntimeState.gameMode ? Tr.tr("Blur & animations off") : Tr.tr("Click to activate")
                        color: RuntimeState.gameMode ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurfaceVariant
                        opacity: RuntimeState.gameMode ? 0.85 : 1
                        font: Tokens.font.label.small
                        elide: Text.ElideRight
                    }
                }
            }

            // Card 2: GPU
            StyledRect {
                Layout.fillWidth: true
                implicitHeight: gpuCol.implicitHeight + Tokens.padding.large * 2
                radius: Tokens.rounding.large
                color: Colours.tPalette.m3surfaceContainer

                ColumnLayout {
                    id: gpuCol

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Tokens.padding.large
                    spacing: Tokens.spacing.extraSmall

                    RowLayout {
                        Layout.fillWidth: true

                        MaterialIcon {
                            text: "memory"
                            color: Colours.palette.m3primary
                            fontStyle: Tokens.font.icon.medium
                        }

                        Item {
                            Layout.fillWidth: true
                        }

                        StyledText {
                            text: Units.formatSensorTemp(Gpu.temperature)
                            color: Colours.palette.m3onSurfaceVariant
                            font: Tokens.font.label.medium
                        }
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: Tr.tr("GPU %1%").arg(Math.round(Gpu.percentage * 100))
                        font: Tokens.font.title.small
                        elide: Text.ElideRight
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: Gpu.memoryTotal > 0 ? Units.formatKibUsage(Gpu.memoryUsed / 1024, Gpu.memoryTotal / 1024) : Tr.tr("VRAM ready")
                        color: Colours.palette.m3onSurfaceVariant
                        font: Tokens.font.label.small
                        elide: Text.ElideRight
                    }
                }
            }

            // Card 3: CPU
            StyledRect {
                Layout.fillWidth: true
                implicitHeight: cpuCol.implicitHeight + Tokens.padding.large * 2
                radius: Tokens.rounding.large
                color: Colours.tPalette.m3surfaceContainer

                ColumnLayout {
                    id: cpuCol

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Tokens.padding.large
                    spacing: Tokens.spacing.extraSmall

                    RowLayout {
                        Layout.fillWidth: true

                        MaterialIcon {
                            text: "speed"
                            color: Colours.palette.m3primary
                            fontStyle: Tokens.font.icon.medium
                        }

                        Item {
                            Layout.fillWidth: true
                        }

                        StyledText {
                            text: SystemStats.frequency > 0 ? `${(SystemStats.frequency / 1000).toFixed(2)} GHz` : ""
                            color: Colours.palette.m3onSurfaceVariant
                            font: Tokens.font.label.medium
                        }
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: Tr.tr("CPU %1%").arg(Math.round(SystemStats.cpu * 100))
                        font: Tokens.font.title.small
                        elide: Text.ElideRight
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: root.scxRunning ? `${root.scxRunning} (${root.scxMode})` : Tr.tr("EEVDF scheduler")
                        color: Colours.palette.m3onSurfaceVariant
                        font: Tokens.font.label.small
                        elide: Text.ElideRight
                    }
                }
            }

            // Card 4: RAM
            StyledRect {
                Layout.fillWidth: true
                implicitHeight: ramCol.implicitHeight + Tokens.padding.large * 2
                radius: Tokens.rounding.large
                color: Colours.tPalette.m3surfaceContainer

                ColumnLayout {
                    id: ramCol

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Tokens.padding.large
                    spacing: Tokens.spacing.extraSmall

                    RowLayout {
                        Layout.fillWidth: true

                        MaterialIcon {
                            text: "storage"
                            color: Colours.palette.m3primary
                            fontStyle: Tokens.font.icon.medium
                        }

                        Item {
                            Layout.fillWidth: true
                        }

                        StyledText {
                            text: SystemStats.memTotal > 0 ? `${Math.round(SystemStats.memUsed / SystemStats.memTotal * 100)}%` : ""
                            color: Colours.palette.m3onSurfaceVariant
                            font: Tokens.font.label.medium
                        }
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: Tr.tr("Memory")
                        font: Tokens.font.title.small
                        elide: Text.ElideRight
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: SystemStats.memTotal > 0 ? Units.formatKibUsage(SystemStats.memUsed / 1024, SystemStats.memTotal / 1024) : ""
                        color: Colours.palette.m3onSurfaceVariant
                        font: Tokens.font.label.small
                        elide: Text.ElideRight
                    }
                }
            }
        }

        // Game Mode, Display VRR, Power & Fullscreen Notifications
        ColumnLayout {
            Layout.alignment: Qt.AlignHCenter
            Layout.fillWidth: true
            Layout.maximumWidth: Tokens.sizes.nexus.maxContentWidth
            spacing: Tokens.spacing.extraSmall / 2

            SectionHeader {
                text: Tr.tr("Game mode & compositor")
            }

            ToggleRow {
                text: Tr.tr("Game mode")
                subtext: Tr.tr("Turns off animations, blur, shadows, gaps and rounding, and allows tearing, until it's turned off")
                checked: RuntimeState.gameMode
                onToggled: RuntimeState.gameMode = checked
            }

            ToggleRow {
                text: Tr.tr("Allow screen tearing")
                subtext: Tr.tr("Lower input lag for games that ask for it; per app under Settings › Windows › App rules")
                checked: HyprSettings.value("general:allow_tearing", false)
                onToggled: HyprSettings.setOption("general:allow_tearing", checked)
            }

            ToggleRow {
                disabled: HyprSettings.values["plugin:hyprscrolling:fullscreen_screen_sized"] === undefined
                text: Tr.tr("Games open fullscreen")
                subtext: HyprSettings.values["plugin:hyprscrolling:fullscreen_screen_sized"] === undefined ? Tr.tr("Needs the hyprscroller plugin") : Tr.tr("Older games that open at the screen's size go fullscreen instead of into a column")
                checked: HyprSettings.value("plugin:hyprscrolling:fullscreen_screen_sized", false)
                onToggled: HyprSettings.setOption("plugin:hyprscrolling:fullscreen_screen_sized", checked ? 1 : 0)
            }

            ToggleRow {
                text: Tr.tr("Stay awake in fullscreen apps")
                subtext: Tr.tr("No screen lock or sleep while a game or video is fullscreen")
                checked: HyprSettings.saved.fullscreenInhibit ?? false
                onToggled: HyprSettings.setFullscreenInhibit(checked)
            }

            SelectRow {
                id: vrrRow

                visible: !!root.focusedMonitor
                label: Tr.tr("Variable refresh rate")
                subtext: root.focusedMonitor ? Tr.tr("FreeSync / G-Sync on %1").arg(root.focusedMonitor.name) : Tr.tr("FreeSync / G-Sync")
                menuItems: [
                    MenuItem {
                        text: Tr.tr("Off")
                        value: 0
                    },
                    MenuItem {
                        text: Tr.tr("On")
                        value: 1
                    },
                    MenuItem {
                        text: Tr.tr("Fullscreen only")
                        value: 2
                    }
                ]
                active: menuItems.find(i => i.value === (HyprSettings.saved.monitors?.[root.focusedMonitor?.name]?.vrr ?? (root.focusedMonitor?.vrr ? 1 : 0))) ?? null
                onSelected: item => root.applyVrr(item.value)
            }

            SelectRow {
                label: Tr.tr("Notifications over fullscreen")
                subtext: Tr.tr("How notifications appear while a game is fullscreen")
                menuItems: [
                    MenuItem {
                        text: Tr.tr("Show")
                        value: "show"
                    },
                    MenuItem {
                        text: Tr.tr("Brief (2s)")
                        value: "brief"
                    },
                    MenuItem {
                        text: Tr.tr("Off")
                        value: "off"
                    }
                ]
                active: {
                    const mode = GlobalConfig.notifs.fullscreen === NotifsFullscreen.Off ? "off" : (GlobalConfig.notifs.fullscreenExpireTimeout === 2000 ? "brief" : "show");
                    return menuItems.find(i => i.value === mode) ?? null;
                }
                onSelected: item => {
                    if (item.value === "off") {
                        GlobalConfig.notifs.fullscreen = NotifsFullscreen.Off;
                    } else {
                        GlobalConfig.notifs.fullscreen = NotifsFullscreen.On;
                        GlobalConfig.notifs.fullscreenExpireTimeout = item.value === "brief" ? 2000 : GlobalConfig.notifs.defaultExpireTimeout;
                    }
                }
            }

            SectionHeader {
                visible: root.scx !== null && root.scx?.kernelState !== "unsupported"
                text: Tr.tr("CPU scheduler (sched-ext)")
                subtext: root.scxBusy ? Tr.tr("Changing scheduler…") : root.scxRunning ? Tr.tr("Active: %1 (%2 mode); persists across reboots").arg(root.scxRunning).arg(root.scxMode) : Tr.tr("Active: kernel EEVDF (default)")
            }

            RowButton {
                Layout.fillWidth: true
                visible: root.scx !== null && root.scx?.kernelState !== "unsupported"
                disabled: root.scxBusy
                icon: !root.scxChosen ? "radio_button_checked" : "radio_button_unchecked"
                text: Tr.tr("Kernel default (EEVDF)")
                subtext: Tr.tr("Standard Linux scheduler; nothing extra running")
                onClicked: if (root.scxChosen)
                    root.pickScx("", "")
            }

            Repeater {
                model: root.scx && root.scx.kernelState !== "unsupported" ? root.scxOrder.filter(s => (root.scx.available ?? []).includes(s)) : []

                RowButton {
                    required property string modelData

                    Layout.fillWidth: true
                    disabled: root.scxBusy
                    icon: root.scxChosen === modelData ? "radio_button_checked" : "radio_button_unchecked"
                    text: modelData
                    subtext: modelData === "scx_lavd" ? Tr.tr("Latency-aware virtual deadline — recommended for gaming") : modelData === "scx_bpfland" ? Tr.tr("Prioritizes interactive desktop & games over background tasks") : modelData === "scx_flash" ? Tr.tr("Low-latency predictable scheduling for games and audio") : Tr.tr("sched-ext user-space CPU scheduler")
                    onClicked: if (root.scxChosen !== modelData)
                        root.pickScx(modelData, root.scxMode)
                }
            }

            Flow {
                Layout.fillWidth: true
                Layout.topMargin: Tokens.spacing.small
                visible: !!root.scxChosen
                spacing: Tokens.spacing.small

                StyledText {
                    text: Tr.tr("Scheduler mode:")
                    color: Colours.palette.m3onSurfaceVariant
                    font: Tokens.font.label.medium
                    topPadding: Tokens.padding.small
                }

                Repeater {
                    model: root.scxModes

                    TextButton {
                        required property var modelData

                        enabled: !root.scxBusy
                        text: modelData[1]
                        isToggle: true
                        followChecked: true
                        checked: root.scxMode === modelData[0]
                        type: TextButton.Tonal
                        onClicked: if (root.scxMode !== modelData[0])
                            root.pickScx(root.scxChosen, modelData[0])
                    }
                }
            }
        }
    }
}
