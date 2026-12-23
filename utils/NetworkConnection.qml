pragma Singleton

import QtQuick
import Caelestia
import Caelestia.I18n
import qs.services

/**
 * Joining a Wi-Fi network by a tap, the same from every list. The present connection stays
 * until the new one stands. A new network with a password isn't tried without one: its row
 * in the network lists opens a field for it (Nmcli.passwordWanted).
 */
QtObject {
    id: root

    // onPasswordNeeded: for a list without a password field, to lead to one that has it
    function handleConnect(network: var, onPasswordNeeded: var): void {
        if (!network)
            return;
        if (!network.isSecure || Nmcli.hasSavedProfile(network.ssid)) {
            connect(network, "", onPasswordNeeded);
        } else if (network.security === "OWE") {
            connect(network, "", onPasswordNeeded); // encrypted, but without a password
        } else if (/802\.1X/.test(network.security)) {
            Toaster.toast(Tr.tr("%1 asks for a user name").arg(network.ssid), Tr.tr("Company and university networks have to be set up in a terminal: nmtui"), "badge", Toast.Warning);
        } else {
            ask(network.ssid, false);
            onPasswordNeeded?.();
        }
    }

    function ask(ssid: string, wrong: bool): void {
        if (Nmcli.passwordWanted !== ssid)
            Nmcli.passwordText = "";
        Nmcli.passwordWrong = wrong;
        Nmcli.passwordWanted = ssid;
    }

    function dropPassword(): void {
        Nmcli.passwordWanted = "";
        Nmcli.passwordText = "";
        Nmcli.passwordWrong = false;
    }

    function connect(network: var, password: string, onPasswordNeeded: var): void {
        const ssid = network.ssid; // (the row may be gone by the time nmcli answers)
        Nmcli.passwordWrong = false;
        Nmcli.join(ssid, password, false, result => {
            if (result.success) {
                if (Nmcli.passwordWanted === ssid)
                    dropPassword();
            } else if (result.needsPassword) {
                ask(ssid, password !== "");
                onPasswordNeeded?.();
            } else {
                Toaster.toast(Tr.tr("Couldn't connect to %1").arg(ssid), result.error.trim().replace(/^Error: /, ""), "wifi_off", Toast.Warning);
            }
        });
    }
}
