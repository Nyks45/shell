pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell.Io
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus.common

// The integrated Intel GPU (Arc, xe driver): live load per engine group
// (graphics and media, from their idle residency), clocks and throttling, the
// driver's power profile and clock limits (caelestia-admin gpu-xe, kept across
// restarts by tmpfiles.d), and the graphics stack.
PageBase {
    id: root

    property var gpu: null
    // The previous read: busy % is the change in idle time over the change in time
    property var prev: null
    property var busy: ({})
    // Clock limits being chosen, per GT (applied with Apply)
    property var pendingClocks: ({})
    readonly property string what: Tr.tr("Change the graphics settings")
    readonly property bool working: Admin.jobs.some(j => j.what === root.what)
    readonly property var gfx: gpu?.gts?.find(g => g.id === "gt0") ?? null

    function load(): void {
        if (!proc.running)
            proc.running = true;
    }

    function update(d: var): void {
        if (prev && d.t > prev.t) {
            const b = {};
            for (const g of d.gts) {
                const p = prev.gts.find(x => x.id === g.id);
                if (p)
                    b[g.id] = Math.max(0, Math.min(1, 1 - (g.idleMs - p.idleMs) / (d.t - prev.t)));
            }
            busy = b;
        }
        prev = d;
        gpu = Object.assign({}, gpu, d);
    }

    function reasonLabel(r: string): string {
        return ({
                pl1: Tr.tr("sustained power limit"),
                pl2: Tr.tr("burst power limit"),
                pl4: Tr.tr("peak current limit"),
                prochot: Tr.tr("processor too hot"),
                thermal: Tr.tr("temperature"),
                ratl: Tr.tr("running-average temperature"),
                vr_tdc: Tr.tr("voltage regulator current"),
                vr_thermalert: Tr.tr("voltage regulator temperature")
            })[r] ?? r;
    }

    function setProfile(p: string): void {
        Admin.run("gpu-xe", ["profile", p], root.what, () => root.load());
    }

    title: Tr.tr("Graphics")

    Component.onCompleted: load()

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        StyledText {
            Layout.fillWidth: true
            Layout.leftMargin: Tokens.padding.small
            visible: root.gpu !== null && !root.gpu.intel
            text: Tr.tr("No Intel graphics (xe driver) found.")
            color: Colours.palette.m3onSurfaceVariant
            font: Tokens.font.body.small
        }

        SectionHeader {
            visible: !!root.gpu?.intel
            text: root.gpu?.name ?? ""
        }

        Repeater {
            model: root.gpu?.gts ?? []

            InfoRow {
                required property var modelData

                icon: modelData.id === "gt1" ? "movie" : "deployed_code"
                label: modelData.id === "gt1" ? Tr.tr("Media engines") : Tr.tr("Graphics engines")
                value: root.busy[modelData.id] !== undefined ? `${Math.round(root.busy[modelData.id] * 100)} %` : "…"
                subtext: {
                    const clk = modelData.act > 0 ? Tr.tr("%1 MHz now").arg(modelData.act) : Tr.tr("asleep between frames");
                    const range = Tr.tr("limits %1–%2 MHz").arg(modelData.min).arg(modelData.max);
                    const what = modelData.id === "gt1" ? Tr.tr("video decode and encode") : Tr.tr("3D, compute and copy");
                    return `${what} · ${clk} · ${range}`;
                }
            }
        }

        InfoRow {
            visible: !!root.gfx?.throttled
            icon: "warning"
            label: Tr.tr("Slowed down")
            subtext: Tr.tr("Held back by: %1").arg((root.gfx?.throttleReasons ?? []).map(r => root.reasonLabel(r)).join(", "))
        }

        // The driver's power profile (every GT at once)
        SectionHeader {
            visible: (root.gfx?.powerProfiles?.length ?? 0) > 1
            text: Tr.tr("Power")
        }

        SelectRow {
            visible: (root.gfx?.powerProfiles?.length ?? 0) > 1
            label: Tr.tr("Graphics power profile")
            subtext: root.working ? Tr.tr("Applying…") : Tr.tr("Power saving clocks the GPU up more slowly: longer battery life, a little less smooth in games")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Balanced (driver default)")
                    icon: "balance"
                    value: "base"
                },
                MenuItem {
                    text: Tr.tr("Power saving")
                    icon: "eco"
                    value: "power_saving"
                }
            ]
            active: menuItems.find(i => i.value === root.gfx?.powerProfile) ?? null
            onSelected: item => root.setProfile(item.value)
        }

        // Clock limits per GT
        Repeater {
            model: root.gpu?.gts ?? []

            ColumnLayout {
                id: gtRow

                required property var modelData
                readonly property var pending: root.pendingClocks[modelData.id] ?? null
                readonly property int lo: pending?.[0] ?? modelData.min
                readonly property int hi: pending?.[1] ?? modelData.max

                function choose(l: int, h: int): void {
                    const p = Object.assign({}, root.pendingClocks);
                    p[modelData.id] = [Math.min(l, h), Math.max(l, h)];
                    root.pendingClocks = p;
                }

                Layout.fillWidth: true
                spacing: Tokens.spacing.extraSmall / 2

                StepperRow {
                    label: gtRow.modelData.id === "gt1" ? Tr.tr("Media: lowest clock") : Tr.tr("Graphics: lowest clock")
                    subtext: Tr.tr("MHz. Raising it keeps the GPU ready (smoother, more power); driver default %1").arg(gtRow.modelData.rpe)
                    from: gtRow.modelData.rpn
                    to: gtRow.hi
                    stepSize: 50
                    value: gtRow.lo
                    onMoved: v => gtRow.choose(v, gtRow.hi)
                }

                StepperRow {
                    label: gtRow.modelData.id === "gt1" ? Tr.tr("Media: highest clock") : Tr.tr("Graphics: highest clock")
                    subtext: Tr.tr("MHz. Lowering it runs cooler and quieter; most is %1").arg(gtRow.modelData.rp0)
                    from: gtRow.lo
                    to: gtRow.modelData.rp0
                    stepSize: 50
                    value: gtRow.hi
                    onMoved: v => gtRow.choose(gtRow.lo, v)
                }

                RowLayout {
                    Layout.fillWidth: true
                    visible: !!gtRow.pending && (gtRow.lo !== gtRow.modelData.min || gtRow.hi !== gtRow.modelData.max)
                    spacing: Tokens.spacing.small

                    StyledText {
                        Layout.fillWidth: true
                        Layout.leftMargin: Tokens.padding.small
                        text: Tr.tr("Kept after a restart too")
                        color: Colours.palette.m3primary
                        font: Tokens.font.body.small
                    }

                    TextButton {
                        text: Tr.tr("Apply")
                        type: TextButton.Filled
                        enabled: !root.working
                        onClicked: Admin.run("gpu-xe", ["clocks", gtRow.modelData.id, String(gtRow.lo), String(gtRow.hi)], root.what, () => {
                            const p = Object.assign({}, root.pendingClocks);
                            delete p[gtRow.modelData.id];
                            root.pendingClocks = p;
                            root.load();
                        })
                    }
                }
            }
        }

        RowButton {
            visible: !!root.gpu?.kept
            icon: "restart_alt"
            text: Tr.tr("Restore the driver's defaults")
            subtext: Tr.tr("Balanced profile and the full clock range")
            disabled: root.working
            onClicked: Admin.run("gpu-xe", ["default"], root.what, () => {
                root.pendingClocks = {};
                root.load();
            })
        }

        // The graphics stack
        SectionHeader {
            visible: !!root.gpu?.intel
            text: Tr.tr("Driver")
        }

        InfoRow {
            visible: !!root.gpu?.intel
            icon: "developer_board"
            label: Tr.tr("Kernel driver")
            value: root.gpu?.driver ?? ""
            subtext: {
                const p = root.gpu?.params ?? {};
                const parts = [];
                if (p.enable_psr === "0")
                    parts.push(Tr.tr("panel self refresh off (avoids OLED flicker)"));
                if (p.enable_fbc === "0")
                    parts.push(Tr.tr("frame buffer compression off"));
                if (p.enable_dpcd_backlight === "1")
                    parts.push(Tr.tr("OLED brightness through the panel"));
                return parts.join(" · ");
            }
        }

        InfoRow {
            visible: !!root.gpu?.packages?.mesa
            icon: "view_in_ar"
            label: Tr.tr("OpenGL and Vulkan")
            value: `Mesa ${root.gpu?.packages?.mesa ?? ""}`
            subtext: root.gpu?.packages?.["vulkan-intel"] ? Tr.tr("Vulkan: ANV (vulkan-intel %1)").arg(root.gpu.packages["vulkan-intel"]) : Tr.tr("vulkan-intel isn't installed: Vulkan games and DXVK won't run")
        }

        InfoRow {
            visible: !!root.gpu?.intel
            icon: "smart_display"
            label: Tr.tr("Video acceleration")
            value: root.gpu?.packages?.["intel-media-driver"] ? "VA-API iHD" : Tr.tr("Missing")
            subtext: root.gpu?.packages?.["intel-media-driver"] ? Tr.tr("intel-media-driver %1%2 · hardware AV1, HEVC and H.264 decode and encode").arg(root.gpu.packages["intel-media-driver"]).arg(root.gpu?.packages?.["vpl-gpu-rt"] ? Tr.tr(", oneVPL") : "") : Tr.tr("Install intel-media-driver for hardware video decoding (browsers, mpv, live wallpapers)")
        }

        // Live readings while shown
        Timer {
            running: root.seen
            repeat: true
            interval: 2500
            onTriggered: root.load()
        }

        Process {
            id: proc

            // The name and the packages once; then only the readings
            command: [`${Paths.libdir}/caelestia-gaming`, "gpu", ...(root.gpu?.intel ? ["live"] : [])]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        root.update(JSON.parse(text));
                    } catch (e) {}
                }
            }
        }
    }
}
