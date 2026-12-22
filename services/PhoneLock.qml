pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Bluetooth
import Quickshell.Wayland
import Caelestia.Services
import qs.services

// Locks when your phone (or watch) goes: a chosen Bluetooth device that was connected drops out,
// stays away for half a minute, and nobody has touched the laptop meanwhile. Never on its own
// otherwise: a phone that isn't connected, or that comes back, changes nothing.
Singleton {
    id: root

    readonly property string address: Laptop.saved.phoneLock ?? ""
    readonly property BluetoothDevice device: address ? Bluetooth.devices.values.find(d => d.address === address) ?? null : null
    readonly property bool near: device?.connected ?? false
    // What can be chosen
    readonly property list<BluetoothDevice> choices: Bluetooth.devices.values.filter(d => d.paired)

    function choose(addr: string): void {
        Laptop.set("phoneLock", addr);
    }

    onNearChanged: {
        gone.stop();
        // (Bluetooth switched off here is not the phone leaving)
        if (!near && device && Bluetooth.defaultAdapter?.enabled)
            gone.restart();
    }

    Timer {
        id: gone

        interval: 30000
        onTriggered: {
            if (!root.near && still.isIdle && Bluetooth.defaultAdapter?.enabled && !Quickshell.env("CAELESTIA_TEST_SHELL"))
                SessionManager.lockRequested();
        }
    }

    // Nobody at the laptop for as long (a film or a call counts as somebody)
    IdleMonitor {
        id: still

        enabled: root.address !== ""
        timeout: 25
        respectInhibitors: true
    }
}
