pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import qs.services

// Phone link: KDE Connect's service, without its windows or tray. Off until switched on; then the
// shell runs it (it ends with the shell) and the phone's notifications, files and clipboard arrive
// by themselves. What the page shows is read only while the page is open (use()/release()).
Singleton {
    id: root

    readonly property bool enabled: Laptop.saved.phoneLink ?? false
    property bool installed
    property bool checked
    readonly property bool running: daemon.running
    // {id, name, type, paired, reachable, asking, charge, charging}
    property var devices: []
    property bool loaded
    property int users

    function setEnabled(on: bool): void {
        Laptop.set("phoneLink", on);
        if (!on) {
            devices = [];
            loaded = false;
        }
    }

    function use(): void {
        users++;
        probe.running = true;
        refresh();
    }

    function release(): void {
        users = Math.max(0, users - 1);
    }

    function refresh(): void {
        if (running && !reader.running)
            reader.running = true;
    }

    function call(id: string, sub: string, iface: string, method: string, args: list<string>): void {
        action.createObject(root, {
            command: ["busctl", "--user", "call", "org.kde.kdeconnect", `/modules/kdeconnect/devices/${id}${sub}`, `org.kde.kdeconnect.device${iface}`, method, ...args]
        });
    }

    function pair(id: string): void {
        call(id, "", "", "requestPairing", []);
    }

    function accept(id: string): void {
        call(id, "", "", "acceptPairing", []);
    }

    function unpair(id: string): void {
        call(id, "", "", "unpair", []);
    }

    function ring(id: string): void {
        call(id, "/findmyphone", ".findmyphone", "ring", []);
    }

    function sendClipboard(id: string): void {
        call(id, "/clipboard", ".clipboard", "sendClipboard", []);
    }

    function sendFile(id: string, path: string): void {
        call(id, "/share", ".share", "shareUrl", ["s", "file://" + path.split("/").map(encodeURIComponent).join("/")]);
    }

    Component {
        id: action

        Process {
            running: true
            onExited: {
                soon.restart();
                destroy();
            }
        }
    }

    Process {
        id: daemon

        running: root.enabled && root.installed && Laptop.loaded
        command: ["setpriv", "--pdeathsig", "TERM", "kdeconnectd"]
        property double startedAt: 0

        onRunningChanged: {
            if (running) {
                startedAt = Date.now();
                soon.restart();
            } else if (root.enabled && root.installed) {
                // It ended by itself: again soon, less and less often when it keeps ending
                startAgain.interval = Date.now() - startedAt > 60000 ? 3000 : Math.min(600000, startAgain.interval * 4);
                startAgain.start();
            }
        }
    }

    Timer {
        id: startAgain

        interval: 3000
        onTriggered: daemon.running = Qt.binding(() => root.enabled && root.installed && Laptop.loaded)
    }

    Process {
        id: probe

        running: root.enabled
        command: ["sh", "-c", "command -v kdeconnectd"]
        onExited: code => {
            root.installed = code === 0;
            root.checked = true;
        }
    }

    Timer {
        id: soon

        interval: 700
        onTriggered: root.refresh()
    }

    Timer {
        running: root.users > 0 && root.running
        interval: 3000
        repeat: true
        onTriggered: root.refresh()
    }

    // One line per device, tab separated
    Process {
        id: reader

        command: ["sh", "-c", `
            b() { busctl --user "$@" 2>/dev/null; }
            v() { b get-property org.kde.kdeconnect "$1" "$2" "$3" | cut -d' ' -f2- | sed 's/^"//; s/"$//'; }
            r=/modules/kdeconnect
            for d in $(b call org.kde.kdeconnect $r org.kde.kdeconnect.daemon devices bb false false | grep -o '"[^"]*"' | tr -d '"'); do
                i=org.kde.kdeconnect.device
                printf '%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' "$d" "$(v $r/devices/$d $i name)" "$(v $r/devices/$d $i type)" "$(v $r/devices/$d $i isPaired)" "$(v $r/devices/$d $i isReachable)" "$(v $r/devices/$d $i isPairRequestedByPeer)" "$(v $r/devices/$d/battery $i.battery charge)" "$(v $r/devices/$d/battery $i.battery isCharging)"
            done`]
        stdout: StdioCollector {
            onStreamFinished: {
                root.devices = text.split("\n").filter(l => l).map(l => {
                    const [id, name, type, paired, reachable, asking, charge, charging] = l.split("\t");
                    return {
                        id,
                        name,
                        type,
                        paired: paired === "true",
                        reachable: reachable === "true",
                        asking: asking === "true",
                        charge: charge ? parseInt(charge) : -1,
                        charging: charging === "true"
                    };
                }).filter(d => d.paired || d.reachable).sort((a, b) => b.paired - a.paired || a.name.localeCompare(b.name));
                root.loaded = true;
            }
        }
    }
}
