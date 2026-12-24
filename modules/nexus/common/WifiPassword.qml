import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components.controls
import qs.services
import qs.utils

// The password field that opens in a Wi-Fi network's row (while Nmcli.passwordWanted is its name)
Item {
    id: root

    required property var network
    property bool busy
    property bool compact // in the island
    readonly property bool wep: network.security === "WEP"

    function submit(): void {
        if (busy)
            return;
        if (!wep && field.text.length < 8) {
            field.isError = true;
            field.forceActiveFocus();
            return;
        }
        NetworkConnection.connect(network, field.text);
    }

    implicitHeight: form.implicitHeight + (compact ? Tokens.padding.medium : Tokens.padding.large) + Tokens.padding.small

    RowLayout {
        id: form

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.topMargin: Tokens.padding.small
        anchors.leftMargin: root.compact ? Tokens.padding.medium : Tokens.padding.extraLarge
        anchors.rightMargin: anchors.leftMargin
        spacing: root.compact ? Tokens.spacing.small : Tokens.spacing.medium

        StyledTextField {
            id: field

            Layout.fillWidth: true
            placeholderText: Tr.tr("Password")
            leadingIcon: "key"
            echoMode: TextInput.Password
            readOnly: root.busy
            // TRANSLATORS: WPA is a protocol name, leave it untranslated
            supportingText: root.wep ? "" : Tr.tr("WPA passwords are at least 8 characters")
            errorText: Nmcli.passwordWrong ? Tr.tr("That password didn't work") : Tr.tr("Password must be at least 8 characters")

            // (kept outside: the row can be made anew when the list changes)
            onTextEdited: {
                Nmcli.passwordWrong = false;
                Nmcli.passwordText = text;
            }
            onAccepted: root.submit()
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
            horizontalPadding: root.compact ? Tokens.padding.large : Tokens.padding.extraLarge
            verticalPadding: Tokens.padding.medium
            disabled: root.busy
            text: Tr.tr("Connect")
            onClicked: root.submit()
        }
    }
}
