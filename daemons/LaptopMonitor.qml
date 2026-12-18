import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.services

// The laptop's automation (settings on the Zenbook page, Laptop service):
// dynamic refresh rate: the internal panel at 60 Hz on battery and at its
// highest rate on the charger. Changed live (a Hyprland monitor rule through
// a Lua function), never written to the monitor settings, so Settings ›
// Display keeps the panel's own mode.
Scope {
    id: root

    readonly property bool onBattery: UPower.displayDevice.ready && UPower.displayDevice.isLaptopBattery && UPower.onBattery
    readonly property bool want60: Laptop.loaded && Laptop.dynamicRefresh && onBattery
    property bool applied60

    function apply(): void {
        if (!probe.running)
            probe.running = true;
    }

    onWant60Changed: apply()

    // (Hyprland's config language is known a moment after start: Lua or not)
    Timer {
        running: true
        interval: 1500
        onTriggered: root.apply()
    }

    Connections {
        function onUsingLuaChanged(): void {
            root.apply();
        }

        target: Hypr
    }

    // The internal panel now: its name, size, scale, position, and the rates it offers
    Process {
        id: probe

        command: ["hyprctl", "monitors", "all", "-j"]
        stdout: StdioCollector {
            onStreamFinished: {
                let mons;
                try {
                    mons = JSON.parse(text);
                } catch (e) {
                    return;
                }
                const m = mons.find(x => /^(eDP|LVDS|DSI)/.test(x.name) && !x.disabled);
                if (!m)
                    return;
                const rates = (m.availableModes ?? []).map(s => s.match(/^(\d+)x(\d+)@([\d.]+)Hz$/)).filter(r => r && Number(r[1]) === m.width && Number(r[2]) === m.height).map(r => Number(r[3]));
                if (rates.length < 2)
                    return;
                const top = Math.max(...rates);
                const low = rates.filter(r => r >= 59 && r <= 61)[0] ?? Math.min(...rates);
                const target = root.want60 ? low : top;
                if (Math.abs(m.refreshRate - target) < 0.5) {
                    root.applied60 = root.want60;
                    return;
                }
                const rule = `{ output = "${m.name}", mode = "${m.width}x${m.height}@${target}", position = "${m.x}x${m.y}", scale = ${m.scale}, transform = ${m.transform} }`;
                Hypr.dispatch(Hypr.usingLua ? `function() hl.monitor(${rule}) end` : `keyword monitor ${m.name},${m.width}x${m.height}@${target},${m.x}x${m.y},${m.scale}`);
                root.applied60 = root.want60;
            }
        }
    }
}
