pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import qs.utils

// Quick notes (the island on the right edge, modules/notes): short texts, newest first, kept in
// ~/.local/state/caelestia/notes.json as you type.
Singleton {
    id: root

    // { uid, body, done, at }
    readonly property ListModel list: ListModel {}
    // The last one taken away, to bring back
    property var removed: null

    function add(text: string): void {
        const body = text.trim();
        if (!body)
            return;
        list.insert(0, {
            uid: `${Date.now()}-${Math.floor(Math.random() * 1e6)}`,
            body,
            done: false,
            at: Date.now()
        });
        save.restart();
    }

    function find(uid: string): int {
        for (let i = 0; i < list.count; i++)
            if (list.get(i).uid === uid)
                return i;
        return -1;
    }

    function edit(uid: string, body: string): void {
        const i = find(uid);
        if (i < 0 || list.get(i).body === body)
            return;
        list.setProperty(i, "body", body);
        save.restart();
    }

    function toggle(uid: string): void {
        const i = find(uid);
        if (i < 0)
            return;
        list.setProperty(i, "done", !list.get(i).done);
        save.restart();
    }

    function remove(uid: string): void {
        const i = find(uid);
        if (i < 0)
            return;
        const n = list.get(i);
        removed = {
            index: i,
            note: {
                uid: n.uid,
                body: n.body,
                done: n.done,
                at: n.at
            }
        };
        list.remove(i);
        forget.restart();
        save.restart();
    }

    function undo(): void {
        if (!removed)
            return;
        list.insert(Math.min(removed.index, list.count), removed.note);
        removed = null;
        save.restart();
    }

    Timer {
        id: forget

        interval: 10000
        onTriggered: root.removed = null
    }

    Timer {
        id: save

        interval: 500
        onTriggered: {
            const out = [];
            for (let i = 0; i < root.list.count; i++) {
                const n = root.list.get(i);
                out.push({
                    uid: n.uid,
                    body: n.body,
                    done: n.done,
                    at: n.at
                });
            }
            file.setText(JSON.stringify(out, null, 1) + "\n");
        }
    }

    FileView {
        id: file

        property bool read

        path: `${Paths.state}/notes.json`
        printErrors: false
        onLoaded: {
            if (read)
                return;
            read = true;
            try {
                for (const n of JSON.parse(text()))
                    root.list.append({
                        uid: String(n.uid),
                        body: String(n.body),
                        done: !!n.done,
                        at: Number(n.at) || 0
                    });
            } catch (e) {
                // (the next note writes a new file: keep this one)
                console.warn("notes:", e, "- kept as notes.json.broken");
                Quickshell.execDetached(["cp", file.path, `${file.path}.broken`]);
            }
        }
    }

    // qs -c caelestia ipc call notes add "Buy milk"
    IpcHandler {
        function add(text: string): void {
            root.add(text);
        }

        target: "notes"
    }
}
