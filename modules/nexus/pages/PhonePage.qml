pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.components.filedialog
import qs.services
import qs.modules.nexus
import qs.modules.nexus.common

// Phone link (PhoneLink): an Android phone or iPhone with the KDE Connect app on the same network
PageBase {
    id: root

    readonly property string installWhat: Tr.tr("Install phone link")
    readonly property string firewallWhat: Tr.tr("Let the phone through the firewall")
    // The firewall is on and has no rule for it
    property bool blocked
    property string sendTo

    title: Tr.tr("Phone")

    Component.onCompleted: PhoneLink.use()
    Component.onDestruction: PhoneLink.release()

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Lock when it leaves")
        }

        SelectRow {
            label: Tr.tr("Lock when this goes out of reach")
            subtext: PhoneLock.address === "" ? Tr.tr("A phone or watch connected over Bluetooth. Half a minute after it's gone the screen locks, unless you're using the laptop") : PhoneLock.near ? Tr.tr("Connected now. Locks half a minute after it's gone, unless you're using the laptop") : Tr.tr("Not connected now, so nothing locks. Connect it under Devices")
            menuItems: [off, ...devices.instances]
            active: menuItems.find(i => i.value === PhoneLock.address) ?? off
            fallbackText: Tr.tr("Off")
            onSelected: item => PhoneLock.choose(item.value)

            MenuItem {
                id: off

                text: Tr.tr("Off")
                value: ""
            }

            Variants {
                id: devices

                model: PhoneLock.choices

                MenuItem {
                    required property var modelData

                    text: modelData.name
                    value: modelData.address
                }
            }
        }

        SectionHeader {
            text: Tr.tr("Phone link")
        }

        RowButton {
            readonly property bool busy: Admin.jobs.some(j => j.what === root.installWhat)

            visible: PhoneLink.checked && !PhoneLink.installed
            icon: "download"
            text: root.installWhat
            subtext: busy ? Tr.tr("Installing…") : Tr.tr("Uses KDE Connect's service, about 15 MB (asks for your password)")
            disabled: busy
            onClicked: Admin.run("install", ["kdeconnect"], root.installWhat, () => PhoneLink.use())
        }

        ToggleRow {
            visible: PhoneLink.installed
            text: Tr.tr("Link a phone")
            subtext: Tr.tr("Its notifications, files and clipboard here, over your own network only. Nothing runs while this is off")
            checked: PhoneLink.enabled
            onToggled: PhoneLink.setEnabled(checked)
        }

        RowButton {
            readonly property bool busy: Admin.jobs.some(j => j.what === root.firewallWhat)

            visible: PhoneLink.enabled && root.blocked
            icon: "shield"
            text: root.firewallWhat
            subtext: busy ? Tr.tr("Working…") : Tr.tr("The firewall blocks it now. Opens ports 1714 to 1764 for devices on your own network only")
            disabled: busy
            onClicked: Admin.run("phone-link-firewall", ["on"], root.firewallWhat, () => firewall.running = true)
        }

        SectionHeader {
            visible: PhoneLink.running
            text: Tr.tr("Phones")
        }

        InfoRow {
            visible: PhoneLink.running && PhoneLink.loaded && PhoneLink.devices.length === 0
            icon: "search"
            label: Tr.tr("Looking for phones")
            subtext: Tr.tr("Install the free KDE Connect app on the phone (Android or iPhone), open it, and stay on the same Wi-Fi")
        }

        Repeater {
            model: PhoneLink.devices

            ColumnLayout {
                id: phone

                required property var modelData

                Layout.fillWidth: true
                spacing: Tokens.spacing.extraSmall / 2

                InfoRow {
                    icon: phone.modelData.type === "tablet" ? "tablet_android" : ["laptop", "desktop"].includes(phone.modelData.type) ? "computer" : "smartphone"
                    label: phone.modelData.name
                    subtext: phone.modelData.asking ? Tr.tr("Wants to link with this computer") : !phone.modelData.paired ? Tr.tr("Nearby, not linked") : phone.modelData.reachable ? Tr.tr("Connected") : Tr.tr("Linked, not in reach")
                    value: phone.modelData.reachable && phone.modelData.charge >= 0 ? `${phone.modelData.charge}%${phone.modelData.charging ? " ⚡" : ""}` : ""
                }

                RowButton {
                    visible: !phone.modelData.paired
                    icon: "link"
                    text: phone.modelData.asking ? Tr.tr("Accept") : Tr.tr("Link")
                    subtext: phone.modelData.asking ? "" : Tr.tr("Then accept on the phone")
                    onClicked: phone.modelData.asking ? PhoneLink.accept(phone.modelData.id) : PhoneLink.pair(phone.modelData.id)
                }

                RowButton {
                    visible: phone.modelData.paired && phone.modelData.reachable
                    icon: "upload_file"
                    text: Tr.tr("Send a file")
                    onClicked: {
                        root.sendTo = phone.modelData.id;
                        filePicker.open();
                    }
                }

                RowButton {
                    visible: phone.modelData.paired && phone.modelData.reachable
                    icon: "content_paste_go"
                    text: Tr.tr("Send what's copied")
                    onClicked: PhoneLink.sendClipboard(phone.modelData.id)
                }

                RowButton {
                    visible: phone.modelData.paired && phone.modelData.reachable
                    icon: "ring_volume"
                    text: Tr.tr("Find it: let it ring")
                    onClicked: PhoneLink.ring(phone.modelData.id)
                }

                RowButton {
                    visible: phone.modelData.paired
                    icon: "link_off"
                    text: Tr.tr("Unlink %1").arg(phone.modelData.name)
                    onClicked: confirmDialog.ask({
                        header: Tr.tr("Unlink %1?").arg(phone.modelData.name),
                        body: Tr.tr("To link it again, both sides have to accept."),
                        confirmLabel: Tr.tr("Unlink"),
                        icon: "link_off",
                        onConfirm: () => PhoneLink.unpair(phone.modelData.id)
                    })
                }
            }
        }

        FileDialog {
            id: filePicker

            title: Tr.tr("Select a file to send")
            onAccepted: path => PhoneLink.sendFile(root.sendTo, path)
        }

        // (only the rules' text is readable without a password)
        Process {
            id: firewall

            running: true
            command: ["sh", "-c", "systemctl is-active -q ufw && [ ! -e /etc/ufw/applications.d/caelestia-phone-link ]"]
            onExited: code => root.blocked = code === 0
        }

        ConfirmDialog {
            id: confirmDialog

            hostFlickable: root.flickable
        }
    }
}
