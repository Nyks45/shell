pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io

// AirPods through librepodsd (LibrePods' protocol code running as a user service, no window):
// battery per bud and case, in-ear state, listening mode and every setting the AirPods report.
// The service pushes a snapshot whenever something changes, so nothing here polls; when it isn't
// running, it's looked for again with a growing pause (a few seconds up to a minute).
Singleton {
    id: root

    // Control command identifiers (AACP); booleans are 1 = on, 2 = off
    readonly property QtObject ids: QtObject {
        readonly property int micMode: 0x01
        readonly property int earDetection: 0x0A
        readonly property int listeningMode: 0x0D
        readonly property int pressSpeed: 0x17
        readonly property int holdDuration: 0x18
        readonly property int listeningModeCycle: 0x1A
        readonly property int oneBudAnc: 0x1B
        readonly property int toneVolume: 0x1F
        readonly property int autoConnect: 0x20
        readonly property int swipeSpeed: 0x23
        readonly property int callControls: 0x24
        readonly property int swipeVolume: 0x25
        readonly property int adaptiveVolume: 0x26
        readonly property int conversationAwareness: 0x28
        readonly property int adaptiveStrength: 0x2E
        readonly property int allowOff: 0x34
        readonly property int sleepDetection: 0x35
        readonly property int hearingProtection: 0x37
        readonly property int chargeLimit: 0x3B
    }

    property var devices: []
    // The AirPods in use: the connected ones (or the last known)
    readonly property var device: devices.find(d => d.connected) ?? null
    // Not connected, but their open case (or the buds) can be heard nearby: battery only
    readonly property var near: devices.find(d => !d.connected && d.nearby) ?? null
    readonly property bool running: sock.connected

    readonly property var models: ({
            "A2084": "AirPods Pro",
            "A2083": "AirPods Pro",
            "A2931": "AirPods Pro 2",
            "A2699": "AirPods Pro 2",
            "A2698": "AirPods Pro 2",
            "A3047": "AirPods Pro 2 (USB-C)",
            "A3048": "AirPods Pro 2 (USB-C)",
            "A3049": "AirPods Pro 2 (USB-C)",
            "A3063": "AirPods Pro 3",
            "A3064": "AirPods Pro 3",
            "A3065": "AirPods Pro 3",
            "A2564": "AirPods (3rd generation)",
            "A2565": "AirPods (3rd generation)",
            "A3053": "AirPods 4",
            "A3050": "AirPods 4",
            "A3054": "AirPods 4",
            "A3056": "AirPods 4 (ANC)",
            "A3055": "AirPods 4 (ANC)",
            "A3057": "AirPods 4 (ANC)"
        })

    function deviceFor(address: string): var {
        const a = (address ?? "").toUpperCase();
        return devices.find(d => d.address.toUpperCase() === a) ?? null;
    }

    function modelName(dev: var): string {
        return models[dev?.info?.model ?? ""] ?? "AirPods";
    }

    function control(dev: var, cid: int): var {
        return dev?.controls?.[String(cid)] ?? null;
    }

    function has(dev: var, cid: int): bool {
        return !!control(dev, cid);
    }

    function value(dev: var, cid: int, fallback: int): int {
        const v = control(dev, cid);
        return v && v.length ? v[0] : fallback;
    }

    function flag(dev: var, cid: int): bool {
        return value(dev, cid, 2) === 1;
    }

    function send(msg: var): void {
        // An unaddressed command lets the daemon choose another pair.
        // (whether to connect by itself is the laptop's own setting: it works without them)
        if (!sock.connected || !msg.address || !(deviceFor(msg.address)?.connected || msg.cmd === "autoConnect"))
            return;
        sock.write(JSON.stringify(msg) + "\n");
        sock.flush();
    }

    function set(dev: var, cid: int, bytes: var): void {
        send({
            cmd: "set",
            address: dev?.address,
            id: cid,
            value: bytes
        });
    }

    function setFlag(dev: var, cid: int, on: bool): void {
        set(dev, cid, [on ? 1 : 2]);
    }

    function setEq(dev: var, custom: bool, low: int, mid: int, high: int): void {
        send({
            cmd: "eq",
            address: dev?.address,
            custom,
            low,
            mid,
            high
        });
    }

    // Connect to them by itself when their case opens nearby
    function setAutoConnect(dev: var, on: bool): void {
        send({
            cmd: "autoConnect",
            address: dev?.address,
            on
        });
    }

    function rename(dev: var, name: string): void {
        send({
            cmd: "rename",
            address: dev?.address,
            name
        });
    }

    Socket {
        id: sock

        path: `${Quickshell.env("XDG_RUNTIME_DIR")}/librepods/daemon.sock`
        connected: true

        parser: SplitParser {
            onRead: line => {
                let msg;
                try {
                    msg = JSON.parse(line);
                } catch (e) {
                    return;
                }
                if (msg.type === "state")
                    root.devices = msg.devices ?? [];
                else if (msg.type === "error")
                    console.warn(`airpods: ${msg.message}`);
            }
        }

        onConnectedChanged: {
            if (connected) {
                retry.interval = 3000;
            } else {
                root.devices = [];
                retry.restart();
            }
        }
    }

    Timer {
        id: retry

        interval: 3000
        onTriggered: {
            if (sock.connected)
                return;
            sock.connected = true;
            interval = Math.min(interval * 2, 60000);
            restart();
        }
        Component.onCompleted: if (!sock.connected) restart()
    }
}
