pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Bluetooth
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus.common

PageBase {
    id: root

    readonly property BluetoothAdapter adapter: Bluetooth.defaultAdapter
    property string pairError
    property bool showUnnamed: false

    function isNamed(d: BluetoothDevice): bool {
        return !!d?.name && d.name !== d.address && !/^[0-9A-Fa-f]{2}([-:][0-9A-Fa-f]{2}){5}$/.test(d.name);
    }

    function setScan(on: bool): void {
        if (adapter?.enabled) {
            if (on)
                adapter.pairable = true;
            adapter.discovering = on;
        }
    }

    title: Tr.tr("Pair new device")
    isSubPage: true

    // (not behind the lock or on a hidden workspace: the radio would go on searching)
    Component.onDestruction: setScan(false)
    onSeenChanged: setScan(seen)

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        Connections {
            function onEnabledChanged(): void {
                if (root.adapter && !root.adapter.enabled)
                    root.nState.closeSubPage();
            }

            target: root.adapter
        }

        InfoRow {
            visible: root.pairError !== ""
            icon: "error"
            iconColour: Colours.palette.m3error
            label: Tr.tr("Pairing failed")
            subtext: root.pairError
        }

        ToggleRow {
            visible: Bluetooth.devices.values.some(d => !d.bonded && !root.isNamed(d))
            text: Tr.tr("Show unnamed devices")
            subtext: Tr.tr("Include nearby devices that only broadcast a hardware address")
            checked: root.showUnnamed
            onToggled: root.showUnnamed = checked
        }

        ConnectedRect {
            Layout.fillWidth: true
            groupStart: true
            implicitHeight: headerText.implicitHeight + Tokens.padding.medium * 2

            StyledText {
                id: headerText

                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: Tokens.padding.large
                anchors.verticalCenterOffset: Math.round(fontInfo.pointSize * 0.2)

                text: Tr.tr("Available devices")
                color: Colours.palette.m3onSurfaceVariant
                font: Tokens.font.body.small
            }
        }

        ItemList {
            id: deviceList

            Layout.fillWidth: true
            showList: true
            extraHeight: scanIndicator.implicitHeight
            placeholderIcon: "bluetooth_searching"
            placeholderText: Tr.tr("Searching for devices…")
            list.anchors.top: scanIndicator.bottom

            model: ScriptModel {
                values: Bluetooth.devices.values.filter(d => !d.bonded && (root.showUnnamed || d.pairing || root.isNamed(d))).sort((a, b) => (b.pairing - a.pairing) || a.name.localeCompare(b.name))
            }

            delegate: Item {
                id: newDevice

                required property BluetoothDevice modelData
                required property int index
                property real textOpacity: modelData?.pairing ? 0.5 : 1
                property bool wasPairing

                anchors.left: deviceList.list.contentItem.left
                anchors.right: deviceList.list.contentItem.right
                implicitHeight: newLayout.implicitHeight + newLayout.anchors.margins * 2

                Behavior on textOpacity {
                    Anim {
                        type: Anim.DefaultEffects
                    }
                }

                Connections {
                    function onPairedChanged(): void {
                        if (newDevice.wasPairing && newDevice.modelData?.paired) {
                            newDevice.wasPairing = false;
                            root.pairError = "";
                            newDevice.modelData.trusted = true;
                            newDevice.modelData.connect();
                            root.nState.closeSubPage();
                        }
                    }

                    function onPairingChanged(): void {
                        if (newDevice.wasPairing && !newDevice.modelData?.pairing && !newDevice.modelData?.paired) {
                            newDevice.wasPairing = false;
                            root.pairError = Tr.tr("Couldn't pair with %1. Make sure it's in pairing mode and try again.").arg(newDevice.modelData?.name || newDevice.modelData?.address || Tr.tr("that device"));
                        }
                    }

                    target: newDevice.modelData
                }

                StateLayer {
                    radius: 0
                    topLeftRadius: newDevice.index === 0 ? (deviceList?.topLeftRadius ?? 0) : 0
                    topRightRadius: newDevice.index === 0 ? (deviceList?.topRightRadius ?? 0) : 0
                    bottomLeftRadius: newDevice.index === (deviceList?.list.count ?? 0) - 1 ? (deviceList?.bottomLeftRadius ?? 0) : 0
                    bottomRightRadius: newDevice.index === (deviceList?.list.count ?? 0) - 1 ? (deviceList?.bottomRightRadius ?? 0) : 0
                    disabled: newDevice.modelData?.pairing ?? false

                    onClicked: {
                        root.pairError = "";
                        newDevice.wasPairing = true;
                        newDevice.modelData?.pair();
                    }
                }

                RowLayout {
                    id: newLayout

                    anchors.fill: parent
                    anchors.margins: Tokens.padding.medium
                    anchors.leftMargin: Tokens.padding.largeIncreased
                    anchors.rightMargin: Tokens.padding.largeIncreased
                    spacing: Tokens.spacing.medium

                    MaterialIcon {
                        text: Icons.getBluetoothIcon(newDevice.modelData?.icon ?? "")
                        color: Colours.palette.m3onSurfaceVariant
                        fontStyle: Tokens.font.icon.medium
                        opacity: newDevice.textOpacity
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0
                        opacity: newDevice.textOpacity

                        StyledText {
                            Layout.fillWidth: true
                            text: newDevice.modelData?.name || Tr.tr("Unknown device")
                            font: Tokens.font.body.small
                            elide: Text.ElideRight
                        }

                        StyledText {
                            Layout.fillWidth: true
                            text: newDevice.modelData?.pairing ? Tr.tr("Pairing...") : (newDevice.modelData?.address ?? "")
                            color: Colours.palette.m3outline
                            font: Tokens.font.label.small
                            elide: Text.ElideRight
                            animate: true
                        }
                    }

                    Loader {
                        asynchronous: true
                        active: opacity > 0
                        opacity: newDevice.modelData?.pairing ? 1 : 0

                        sourceComponent: LoadingIndicator {
                            implicitSize: Math.round(Tokens.font.icon.medium.pointSize * 1.3)
                        }

                        Behavior on opacity {
                            Anim {
                                type: Anim.DefaultEffects
                            }
                        }
                    }

                    TextButton {
                        visible: newDevice.modelData?.pairing ?? false
                        text: Tr.trCtx("Cancel", "button")
                        type: TextButton.Text
                        onClicked: {
                            newDevice.wasPairing = false;
                            newDevice.modelData?.cancelPair();
                        }
                    }
                }
            }

            StyledProgressBar {
                id: scanIndicator

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: 1
                implicitHeight: Tokens.rounding.extraSmall
                indeterminate: true

                Behavior on implicitHeight {
                    Anim {
                        type: Anim.DefaultEffects
                    }
                }
            }
        }
    }
}
