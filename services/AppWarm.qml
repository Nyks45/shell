pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Services.UPower
import qs.services
import qs.utils

// The apps opened most, ready in memory before their first start (caelestia-devices warm): learns
// what an app reads as it opens, and reads it ahead a while after login or once the charger is in.
// Never on battery; only memory nothing else wants.
Singleton {
    id: root

    readonly property bool enabled: Laptop.saved.warmApps ?? true
    readonly property bool active: enabled && Laptop.loaded && !Quickshell.env("CAELESTIA_TEST_SHELL")
    property bool done
    // Windows opened a moment ago: [address, class]
    property var opened: []

    function run(args: list<string>): void {
        Quickshell.execDetached([`${Paths.libdir}/caelestia-devices`, "warm", ...args]);
    }

    onEnabledChanged: if (!enabled && Laptop.loaded)
        run(["forget"])

    Timer {
        interval: 60000
        running: root.active && !root.done && !UPower.onBattery
        onTriggered: {
            root.done = true;
            root.run(["load"]);
        }
    }

    Connections {
        function onRawEvent(event: HyprlandEvent): void {
            if (event.name !== "openwindow")
                return;
            const [address, , cls] = event.parse(4);
            // (an app's further windows are no new start)
            if (!cls || Hyprland.toplevels.values.some(t => t.address !== address && t.lastIpcObject?.class === cls))
                return;
            root.opened.push([address, cls]);
            settle.restart();
        }

        enabled: root.active
        target: Hyprland
    }

    // Once it has loaded what it needs
    Timer {
        id: settle

        interval: 25000
        onTriggered: {
            for (const [address, cls] of root.opened) {
                const pid = Hyprland.toplevels.values.find(t => t.address === address)?.lastIpcObject?.pid ?? 0;
                if (pid > 1)
                    root.run(["learn", cls, String(pid)]);
            }
            root.opened = [];
        }
    }
}
