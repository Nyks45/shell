pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus

ItemList {
    id: root

    required property NexusState nState
    property int limit: 0 // 0 = show all
    property bool enableFilter

    property var held: [] // the rows as they were when a password field opened

    function connectTo(ap: Nmcli.AccessPoint): void {
        root.held = [...root.model.values];
        if (Nmcli.passwordWanted !== ap.ssid)
            NetworkConnection.dropPassword();
        NetworkConnection.handleConnect(ap);
    }

    function networkFilter(ap: Nmcli.AccessPoint): bool {
        return true;
    }

    showList: Nmcli.wifiEnabled
    placeholderIcon: Nmcli.wifiEnabled ? "wifi_find" : "signal_wifi_off"
    placeholderText: Nmcli.wifiEnabled ? Tr.tr("No networks found") : Tr.tr("Wi-Fi disabled")
    extraHeight: Nmcli.scanning ? Tokens.rounding.extraSmall : 0 // Inline so it isn't affected by anim
    list.anchors.top: scanningIndicator.bottom

    model: ScriptModel {
        values: {
            const connecting = Nmcli.connectingSsid();
            // Lower rank sorts higher in the list
            const wanted = Nmcli.passwordWanted;
            // While one is being joined or its password typed the rows stay where they are
            const busy = wanted || Nmcli.joining;
            if (busy && root.held.some(n => n?.ssid === busy))
                return root.held.filter(n => Nmcli.networks.includes(n));
            const rank = n => n.active ? 0 : n.ssid === connecting || n.ssid === wanted ? 1 : Nmcli.hasSavedProfile(n.ssid) ? 2 : 3;
            const sorted = [...Nmcli.networks].sort((a, b) => rank(a) - rank(b) || b.strength - a.strength);
            if (root.limit > 0 && sorted.length > root.limit)
                sorted.length = root.limit;
            return root.enableFilter ? sorted.filter(root.networkFilter) : sorted;
        }
    }

    delegate: Item {
        id: network

        required property int index
        required property var modelData
        readonly property bool busy: Nmcli.joining === modelData.ssid || Nmcli.connectingSsid() === modelData.ssid
        readonly property bool asking: Nmcli.passwordWanted === modelData.ssid
        property real textOpacity: busy ? 0.5 : 1

        anchors.left: root.list.contentItem.left
        anchors.right: root.list.contentItem.right
        implicitHeight: row.height + password.height

        Behavior on textOpacity {
            Anim {
                type: Anim.DefaultEffects
            }
        }

        StateLayer {
            id: row

            readonly property bool last: network.index === (root?.list.count ?? 0) - 1 && !network.asking

            anchors.fill: undefined
            anchors.left: parent.left
            anchors.right: parent.right
            height: Math.ceil(networkLayout.implicitHeight) + networkLayout.anchors.margins * 2
            disabled: network.busy
            radius: 0
            topLeftRadius: network.index === 0 ? (root?.topLeftRadius ?? 0) : 0
            topRightRadius: network.index === 0 ? (root?.topRightRadius ?? 0) : 0
            bottomLeftRadius: last ? (root?.bottomLeftRadius ?? 0) : 0
            bottomRightRadius: last ? (root?.bottomRightRadius ?? 0) : 0

            onClicked: {
                if (network.modelData.active) {
                    // Active network: open its detail/settings sub-page.
                    root.nState.selectedNetworkSsid = network.modelData.ssid;
                    root.nState.networkDetailsFromSaved = false;
                    root.nState.openSubPage(3);
                } else if (network.asking) {
                    NetworkConnection.dropPassword();
                } else {
                    root.connectTo(network.modelData);
                }
            }

            RowLayout {
                id: networkLayout

                anchors.fill: parent
                anchors.margins: Tokens.padding.large
                anchors.leftMargin: Tokens.padding.extraLarge
                anchors.rightMargin: Tokens.padding.extraLarge
                spacing: Tokens.spacing.medium

                MaterialIcon {
                    text: Icons.getNetworkIcon(network.modelData.strength)
                    color: network.modelData.active ? Colours.palette.m3primary : Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.medium
                    opacity: network.textOpacity
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0
                    opacity: network.textOpacity

                    StyledText {
                        Layout.fillWidth: true
                        text: network.modelData.ssid
                        font: Tokens.font.body.small
                        elide: Text.ElideRight
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: {
                            const net = network.modelData;
                                const security = net.security || Tr.trCtx("Open", "wifi security type");
                            let status = "";
                            if (net.active)
                                status = Tr.trCtx("Connected", "network connected");
                            else if (Nmcli.hasSavedProfile(net.ssid))
                                status = Tr.trCtx("Saved", "network saved");
                            if (status)
                                // TRANSLATORS: %1 = security type, %2 = connection status
                                return Tr.trCtx("Security: %1 • %2", "network security and status").arg(security).arg(status);
                            return Tr.trCtx("Security: %1", "network security").arg(security);
                        }
                        color: Colours.palette.m3outline
                        font: Tokens.font.label.small
                        elide: Text.ElideRight
                    }
                }

                AnimLoader {
                    sourceComp: network.busy ? loadingComp : iconComp

                    Component {
                        id: iconComp

                        MaterialIcon {
                            text: network.modelData.active ? "settings" : network.modelData.isSecure ? "lock" : "lock_open"
                            color: network.modelData.active ? Colours.palette.m3primary : Colours.palette.m3onSurfaceVariant
                            fontStyle: Tokens.font.icon.medium
                            opacity: network.textOpacity
                        }
                    }

                    Component {
                        id: loadingComp

                        LoadingIndicator {
                            implicitSize: Math.round(Tokens.font.icon.medium.pointSize * 1.3)
                        }
                    }
                }
            }
        }

        Loader {
            id: password

            anchors.top: row.bottom
            anchors.left: parent.left
            anchors.right: parent.right
            height: network.asking ? implicitHeight : 0
            active: network.asking
            clip: height !== implicitHeight
            opacity: network.asking ? 1 : 0

            // (closing at once: the list may sort itself anew at the same moment, and places rows by their height then)
            Behavior on height {
                enabled: network.asking

                Anim {}
            }

            Behavior on opacity {
                Anim {
                    type: Anim.DefaultEffects
                }
            }

            sourceComponent: Item {
                id: asked

                readonly property bool wep: network.modelData.security === "WEP"

                function submit(): void {
                    if (network.busy)
                        return;
                    if (!asked.wep && field.text.length < 8) {
                        field.isError = true;
                        field.forceActiveFocus();
                        return;
                    }
                    NetworkConnection.connect(network.modelData, field.text);
                }

                implicitHeight: form.implicitHeight + Tokens.padding.large + Tokens.padding.small

                RowLayout {
                    id: form

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.topMargin: Tokens.padding.small
                    anchors.leftMargin: Tokens.padding.extraLarge
                    anchors.rightMargin: Tokens.padding.extraLarge
                    spacing: Tokens.spacing.medium

                    StyledTextField {
                        id: field

                        Layout.fillWidth: true
                        placeholderText: Tr.tr("Password")
                        leadingIcon: "key"
                        echoMode: TextInput.Password
                        readOnly: network.busy
                        // TRANSLATORS: WPA is a protocol name, leave it untranslated
                        supportingText: asked.wep ? "" : Tr.tr("WPA passwords are at least 8 characters")
                        errorText: Nmcli.passwordWrong ? Tr.tr("That password didn't work") : Tr.tr("Password must be at least 8 characters")

                        // (kept outside: the row can be made anew when the list changes)
                        onTextEdited: {
                            Nmcli.passwordWrong = false;
                            Nmcli.passwordText = text;
                        }
                        onAccepted: asked.submit()
                        Keys.onEscapePressed: NetworkConnection.dropPassword()
                        Component.onCompleted: {
                            text = Nmcli.passwordText;
                            isError = Nmcli.passwordWrong;
                            Qt.callLater(() => field?.forceActiveFocus());
                        }

                        Connections {
                            function onPasswordWrongChanged(): void {
                                if (!Nmcli.passwordWrong)
                                    return;
                                field.isError = true;
                                field.forceActiveFocus();
                                Qt.callLater(() => field?.selectAll()); // (it can't be selected while still busy)
                            }

                            target: Nmcli
                        }
                    }

                    TextButton {
                        Layout.alignment: Qt.AlignTop
                        Layout.topMargin: Tokens.padding.small
                        isRound: true
                        horizontalPadding: Tokens.padding.extraLarge
                        verticalPadding: Tokens.padding.medium
                        disabled: network.busy
                        text: Tr.tr("Connect")
                        onClicked: asked.submit()
                    }
                }
            }
        }
    }

    StyledProgressBar {
        id: scanningIndicator

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.margins: 1
        implicitHeight: Nmcli.scanning ? Tokens.rounding.extraSmall : 0
        indeterminate: Nmcli.scanning

        Behavior on implicitHeight {
            Anim {
                type: Anim.DefaultEffects
            }
        }
    }

    // The page is left: what was typed doesn't stay about
    Component.onDestruction: NetworkConnection.dropPassword()
}
