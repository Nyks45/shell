pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import Caelestia.Services
import qs.components
import qs.components.containers
import qs.services

// The task manager's window: an overlay layer over the focused screen (above fullscreen apps),
// taking the keyboard so it works whatever has hung. Click outside or Esc to close.
StyledWindow {
    id: win

    signal closeRequested

    property string page: "processes"

    // A minute of readings, kept while the window is open (each page reads them)
    property var histories: ({})

    // The Intel NPU (intel_vpu, /dev/accel/accel0): busy share since the last
    // reading, clock, memory; null when there is none
    property var npu: null
    property var npuPrev: null

    function history(key: string): CircularBuffer {
        if (!histories[key])
            histories[key] = bufferComponent.createObject(win);
        return histories[key];
    }

    function bytes(v: real): string {
        const units = ["B", "KiB", "MiB", "GiB", "TiB"];
        let i = 0;
        while (Math.abs(v) >= 1024 && i < units.length - 1) {
            v /= 1024;
            i++;
        }
        return `${v.toFixed(i === 0 ? 0 : v < 10 ? 2 : v < 100 ? 1 : 0)} ${units[i]}`;
    }

    function rate(v: real): string {
        return `${bytes(v)}/s`;
    }

    function percent(v: real): string {
        return `${(v * 100).toFixed(v < 0.1 ? 1 : 0)}%`;
    }

    screen: Quickshell.screens.find(s => s.name === Hypr.focusedMonitor?.name) ?? Quickshell.screens[0]
    // (where it opened: it doesn't follow the focus to another screen)
    Component.onCompleted: screen = screen
    name: "taskmanager"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.exclusionMode: ExclusionMode.Ignore
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive

    anchors.top: true
    anchors.bottom: true
    anchors.left: true
    anchors.right: true

    Component {
        id: bufferComponent

        CircularBuffer {
            capacity: 60
        }
    }

    ServiceRef {
        service: ShellState.desktopSeen ? SystemStats : null
    }

    ServiceRef {
        service: ShellState.desktopSeen ? Gpu : null
    }

    Connections {
        function onUpdated(): void {
            win.history("cpu").push(SystemStats.cpu);
            const cores = SystemStats.cores;
            for (let i = 0; i < cores.length; i++)
                win.history(`core${i}`).push(cores[i]);
            win.history("memory").push(SystemStats.memTotal > 0 ? SystemStats.memUsed / SystemStats.memTotal : 0);
            win.history("swap").push(SystemStats.swapTotal > 0 ? SystemStats.swapUsed / SystemStats.swapTotal : 0);
            for (const d of SystemStats.disks) {
                win.history(`disk:${d.name}`).push(d.busy);
                win.history(`diskr:${d.name}`).push(d.read);
                win.history(`diskw:${d.name}`).push(d.write);
            }
            for (const n of SystemStats.networks) {
                win.history(`netr:${n.name}`).push(n.rx);
                win.history(`nett:${n.name}`).push(n.tx);
            }
            win.history("gpu").push(Gpu.percentage);
            if (!npuProc.running && !npuProc.unavailable)
                npuProc.running = true;
            win.history("vram").push(Gpu.memoryTotal > 0 ? Gpu.memoryUsed / Gpu.memoryTotal : 0);
        }

        target: SystemStats
    }

    Process {
        id: npuProc

        property bool unavailable: false

        command: ["sh", "-c", "d=/sys/class/accel/accel0/device; [ -r $d/npu_busy_time_us ] || exit 1; cat $d/npu_busy_time_us $d/npu_current_frequency_mhz $d/npu_max_frequency_mhz $d/npu_memory_utilization $d/power_state; date +%s%6N"]
        onExited: code => {
            if (code !== 0)
                unavailable = true;
        }
        stdout: StdioCollector {
            onStreamFinished: {
                const f = text.trim().split("\n");
                if (f.length < 6)
                    return;
                const now = {
                    busyUs: Number(f[0]),
                    at: Number(f[5])
                };
                const busy = win.npuPrev && now.at > win.npuPrev.at ? Math.max(0, Math.min(1, (now.busyUs - win.npuPrev.busyUs) / (now.at - win.npuPrev.at))) : 0;
                win.npuPrev = now;
                win.npu = {
                    busy: busy,
                    freq: Number(f[1]),
                    maxFreq: Number(f[2]),
                    memory: Number(f[3]),
                    state: f[4]
                };
                win.history("npu").push(busy);
            }
        }
    }

    // The dimmed screen: a click on it closes
    Rectangle {
        anchors.fill: parent
        color: Qt.rgba(0, 0, 0, 0.45)

        MouseArea {
            anchors.fill: parent
            onClicked: win.closeRequested()
        }
    }

    StyledRect {
        id: card

        anchors.centerIn: parent
        width: Math.min(1240, parent.width - 64)
        height: Math.min(800, parent.height - 64)
        radius: Tokens.rounding.large
        color: Colours.palette.m3surface
        // (its only edge in front of a black window)
        border.width: Colours.black ? 1 : 0
        border.color: Qt.alpha(Colours.palette.m3outlineVariant, 0.55)
        focus: true

        Keys.onEscapePressed: win.closeRequested()
        Keys.onPressed: event => {
            if (event.modifiers & Qt.ControlModifier && event.key === Qt.Key_F) {
                win.page = "processes";
                processesLoader.item?.focusSearch();
                event.accepted = true;
            } else if (event.modifiers & Qt.ControlModifier && event.key >= Qt.Key_1 && event.key <= Qt.Key_4) {
                win.page = ["processes", "performance", "startup", "services"][event.key - Qt.Key_1];
                event.accepted = true;
            }
        }

        // (clicks inside don't close)
        MouseArea {
            anchors.fill: parent
            onPressed: card.forceActiveFocus()
        }

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: Tokens.padding.large
            spacing: Tokens.spacing.medium

            // Title and pages
            RowLayout {
                Layout.fillWidth: true
                spacing: Tokens.spacing.small

                MaterialIcon {
                    text: "monitoring"
                    color: Colours.palette.m3primary
                    font: Tokens.font.icon.medium
                }

                StyledText {
                    Layout.rightMargin: Tokens.spacing.large
                    text: Tr.tr("Task manager")
                    font: Tokens.font.title.medium
                    color: Colours.palette.m3onSurface
                }

                Repeater {
                    model: [
                        {
                            id: "processes",
                            label: Tr.tr("Processes"),
                            icon: "apps"
                        },
                        {
                            id: "performance",
                            label: Tr.tr("Performance"),
                            icon: "speed"
                        },
                        {
                            id: "startup",
                            label: Tr.tr("Startup"),
                            icon: "rocket_launch"
                        },
                        {
                            id: "services",
                            label: Tr.tr("Services"),
                            icon: "settings_applications"
                        }
                    ]

                    TabButton {
                        required property var modelData

                        label: modelData.label
                        icon: modelData.icon
                        selected: win.page === modelData.id
                        onClicked: win.page = modelData.id
                    }
                }

                Item {
                    Layout.fillWidth: true
                }

                StyledText {
                    Layout.maximumWidth: 160
                    elide: Text.ElideRight
                    text: Tr.tr("Up %1").arg(win.uptimeText(SystemStats.uptime))
                    font: Tokens.font.label.medium
                    color: Colours.palette.m3onSurfaceVariant
                }

                TabButton {
                    icon: "close"
                    onClicked: win.closeRequested()
                }
            }

            Loader {
                id: processesLoader

                Layout.fillWidth: true
                Layout.fillHeight: true
                active: win.page === "processes"
                visible: active

                sourceComponent: ProcessesPage {
                    window: win
                }
            }

            Loader {
                Layout.fillWidth: true
                Layout.fillHeight: true
                active: win.page === "performance"
                visible: active

                sourceComponent: PerformancePage {
                    window: win
                }
            }

            Loader {
                Layout.fillWidth: true
                Layout.fillHeight: true
                active: win.page === "startup"
                visible: active

                sourceComponent: StartupPage {
                    window: win
                }
            }

            Loader {
                Layout.fillWidth: true
                Layout.fillHeight: true
                active: win.page === "services"
                visible: active

                sourceComponent: ServicesPage {
                    window: win
                }
            }
        }
    }

    function uptimeText(s: real): string {
        const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
        return d > 0 ? `${d}d ${h}h ${m}m` : h > 0 ? `${h}h ${m}m` : `${m}m`;
    }
}
