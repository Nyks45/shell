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

// Kernels (the CachyOS Kernel Manager's job): the installed ones (the running
// one marked), more to install (with their headers and NVIDIA modules,
// signed for Secure Boot and added to the boot menu), removing one (never
// the running one or the last one).
PageBase {
    id: root

    // caelestia-system kernels: { installed, available }
    property var data: null
    property bool showAll

    readonly property var notInstalled: (data?.available ?? []).filter(a => !a.installed)
    // CachyOS's own first (tuned for this system), then Arch's
    readonly property var offered: [...notInstalled.filter(a => a.name.startsWith("linux-cachyos")), ...notInstalled.filter(a => !a.name.startsWith("linux-cachyos"))]

    function load(): void {
        proc.running = true;
    }

    function flavorDescription(name: string, desc: string): string {
        const n = (name ?? "").toLowerCase();
        if (n === "linux-cachyos")
            return Tr.tr("Default CachyOS kernel (BORE scheduler + gaming/desktop tuning)");
        if (n.includes("cachyos-lts"))
            return Tr.tr("Long-term support kernel with CachyOS tuning");
        if (n.includes("cachyos-eevdf"))
            return Tr.tr("CachyOS kernel using the mainline EEVDF scheduler");
        if (n.includes("cachyos-bore"))
            return Tr.tr("CachyOS kernel with BORE desktop responsiveness tuning");
        if (n.includes("cachyos-lto"))
            return Tr.tr("CachyOS kernel compiled with Link-Time Optimisation");
        if (n.includes("cachyos-server"))
            return Tr.tr("Server-tuned throughput kernel (fewer preemption interrupts)");
        if (n.includes("cachyos-rt") || n === "linux-rt" || n === "linux-rt-lts")
            return Tr.tr("Real-time low-latency kernel (for pro audio and realtime tasks)");
        if (n === "linux")
            return Tr.tr("Standard Arch mainline kernel");
        if (n === "linux-lts")
            return Tr.tr("Arch Long-Term Support kernel (conservative stability updates)");
        if (n === "linux-zen")
            return Tr.tr("Arch Zen kernel tuned for desktop and multimedia");
        if (n === "linux-hardened")
            return Tr.tr("Security-hardened Arch kernel with stricter exploit mitigations");
        return desc ?? "";
    }

    title: Tr.tr("Kernels")

    Component.onCompleted: load()

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Installed")
        }

        StyledText {
            Layout.fillWidth: true
            Layout.leftMargin: Tokens.padding.small
            visible: !root.data
            text: proc.running ? Tr.tr("Reading…") : Tr.tr("The kernels can't be read right now")
            color: Colours.palette.m3onSurfaceVariant
            font: Tokens.font.body.small
        }

        // One row per kernel (siblings: the group's corners are right),
        // Remove inside the row
        Repeater {
            model: root.data?.installed ?? []

            ConnectedRect {
                id: k

                required property var modelData

                readonly property string removeWhat: Tr.tr("Remove the kernel %1").arg(modelData.name)
                readonly property bool removing: Admin.jobs.some(j => j.what === removeWhat)

                Layout.fillWidth: true
                implicitHeight: kRow.implicitHeight + Tokens.padding.medium * 2

                RowLayout {
                    id: kRow

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.leftMargin: Tokens.padding.largeIncreased
                    anchors.rightMargin: Tokens.padding.largeIncreased
                    spacing: Tokens.spacing.medium

                    MaterialIcon {
                        text: k.modelData.running ? "play_circle" : "memory"
                        color: k.modelData.running ? Colours.palette.m3primary : Colours.palette.m3onSurfaceVariant
                        fontStyle: Tokens.font.icon.medium
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0

                        StyledText {
                            Layout.fillWidth: true
                            text: k.modelData.name
                            font: Tokens.font.body.small
                            elide: Text.ElideRight
                        }

                        StyledText {
                            Layout.fillWidth: true
                            text: [k.modelData.version, k.modelData.running ? Tr.tr("running now") : "", k.modelData.headers ? Tr.tr("headers") : "", k.modelData.nvidia ? Tr.tr("NVIDIA modules") : ""].filter(s => s).join(" · ")
                            color: Colours.palette.m3outline
                            font: Tokens.font.label.small
                            elide: Text.ElideRight
                        }
                    }

                    TextButton {
                        visible: !k.modelData.running && (root.data?.installed.length ?? 0) > 1
                        enabled: !k.removing
                        text: k.removing ? Tr.tr("Removing…") : Tr.tr("Remove")
                        type: TextButton.Tonal
                        onClicked: confirmDialog.ask({
                            header: Tr.tr("Remove %1?").arg(k.modelData.name),
                            body: Tr.tr("Removes this kernel package and updates the boot menu."),
                            confirmLabel: Tr.tr("Remove"),
                            onConfirm: () => Admin.run("kernel-remove", [k.modelData.name], k.removeWhat, () => root.load())
                        })
                    }
                }
            }
        }

        StyledText {
            Layout.fillWidth: true
            Layout.leftMargin: Tokens.padding.small
            Layout.topMargin: Tokens.spacing.small
            visible: (root.data?.installed.length ?? 0) > 1
            text: Tr.tr("In the boot menu, the other kernels are inside the CachyOS entry (its submenu: F2 or Insert on it).")
            wrapMode: Text.WordWrap
            color: Colours.palette.m3outline
            font: Tokens.font.label.small
        }

        SectionHeader {
            visible: root.offered.length > 0
            text: Tr.tr("More kernels")
        }

        Repeater {
            model: root.showAll ? root.offered : root.offered.slice(0, 8)

            RowButton {
                id: av

                required property var modelData

                readonly property string what: Tr.tr("Install the kernel %1").arg(modelData.name)
                readonly property bool working: Admin.jobs.some(j => j.what === what)

                Layout.fillWidth: true
                disabled: working
                icon: working ? "downloading" : "add"
                text: modelData.name
                subtext: working ? Tr.tr("Installing (with headers and modules), signing, adding to the boot menu…") : `${modelData.version} · ${root.flavorDescription(modelData.name, modelData.desc)}`
                onClicked: confirmDialog.ask({
                    header: Tr.tr("Install %1?").arg(modelData.name),
                    body: Tr.tr("Installs version %1 along with its headers and modules, signs it for Secure Boot, and adds it to the boot menu.").arg(modelData.version),
                    confirmLabel: Tr.trCtx("Install", "button"),
                    icon: "download",
                    onConfirm: () => Admin.run("kernel-install", [modelData.name], what, () => root.load())
                })
            }
        }

        RowButton {
            Layout.fillWidth: true
            visible: !root.showAll && root.offered.length > 8
            icon: "expand_more"
            text: Tr.tr("Show all %1").arg(root.offered.length)
            onClicked: root.showAll = true
        }

        Process {
            id: proc

            command: [`${Paths.libdir}/caelestia-system`, "kernels"]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        root.data = JSON.parse(text);
                    } catch (e) {}
                }
            }
        }

        ConfirmDialog {
            id: confirmDialog

            hostFlickable: root.flickable
        }
    }
}
