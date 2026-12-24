pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import qs.services
import qs.utils

// The clipboard's history (kept by cliphist) for the launcher's clipboard page, and what's pinned:
// pinned things are copied aside, so they stay when the history moves on or is cleared.
Singleton {
    id: root

    // {id, kind: "text" | "link" | "colour" | "file" | "image", text, info, pinned}; the pinned first
    property var history: []
    property var pins: []
    readonly property var entries: {
        const pinned = pins.map(p => Object.assign({}, p, {
                pinned: true
            }));
        const known = new Map(pins.map(p => [p.kind + p.key, p]));
        return [...pinned, ...history.filter(e => {
                if (!known.has(e.kind + e.key))
                    return true;
                // The same line doesn't make a picture or a long text the same thing: their content decides
                return cut(e) && sums[e.id] !== undefined && !pins.some(p => sums[`pin${p.id}`] === sums[e.id]);
            })];
    }
    // Checksums of what looks like something pinned: history id, or pin + its id
    property var sums: ({})
    readonly property var alike: {
        const known = new Set(pins.map(p => p.kind + p.key));
        return history.filter(e => cut(e) && known.has(e.kind + e.key));
    }

    onAlikeChanged: compare()

    // cliphist lists a picture by its size and format, and only the start of a long text
    function cut(entry: var): bool {
        return entry.kind === "image" || /(…|\.\.\.)\s*$/.test(entry.key);
    }

    function compare(): void {
        const ids = alike.map(e => String(e.id)).filter(id => sums[id] === undefined);
        if (summer.running || !ids.length)
            return;
        const keys = new Set(alike.map(e => e.kind + e.key));
        summer.command = ["sh", "-c", `cd "$PIN_DIR" || exit; for p in $PINS; do echo "pin$p $(sha1sum < "$p")"; done; for i; do echo "$i $(cliphist decode "$i" | sha1sum)"; done`, "sh", ...ids];
        summer.environment = {
            PIN_DIR: pinDir,
            PINS: pins.filter(p => keys.has(p.kind + p.key)).map(p => p.id).join(" ")
        };
        summer.running = true;
    }

    Process {
        id: summer

        stdout: StdioCollector {
            onStreamFinished: {
                const next = Object.assign({}, root.sums);
                for (const line of text.split("\n")) {
                    const [id, sum] = line.split(/\s+/);
                    if (sum)
                        next[id] = sum;
                }
                root.sums = next;
            }
        }
        onExited: code => {
            if (code === 0)
                Qt.callLater(root.compare);
        }
    }
    property bool loaded
    property bool available: true

    readonly property string pinDir: `${Paths.state}/clipboard-pins`
    readonly property string thumbDir: `${Quickshell.env("XDG_RUNTIME_DIR") || "/tmp"}/caelestia-clips`
    // Entry id -> its picture's file, once written
    property var pictures: ({})

    function refresh(): void {
        clear.stop();
        if (!reader.running)
            reader.running = true;
    }

    // The page closed: the pictures in memory go after a while
    function release(): void {
        clear.restart();
    }

    function parse(line: string): var {
        const i = line.indexOf("\t");
        if (i < 0)
            return null;
        const id = line.slice(0, i);
        const text = line.slice(i + 1);
        const e = {
            id,
            text: text.trim(),
            key: text,
            info: "",
            kind: "text",
            pinned: false
        };
        const image = text.match(/^\[\[ binary data (.+?) (\w+) (\d+)x(\d+) \]\]$/);
        if (image) {
            e.kind = "image";
            e.text = `${image[3]} × ${image[4]}`;
            e.info = `${image[2].toUpperCase()} · ${image[1]}`;
        } else if (/^#([0-9a-f]{3}|[0-9a-f]{6})$/i.test(e.text)) {
            e.kind = "colour";
        } else if (/^file:\/\/\S+$/.test(e.text)) {
            e.kind = "file";
            try {
                e.text = decodeURIComponent(e.text.slice(7));
            } catch (err) {}
        } else if (/^https?:\/\/\S+$/i.test(e.text)) {
            e.kind = "link";
        }
        return e;
    }

    function source(entry: var): string {
        return entry.pinned ? `cat -- "$CLIP_FILE"` : `cliphist decode "$CLIP_ID"`;
    }

    function env(entry: var): var {
        return {
            CLIP_ID: String(entry.id),
            CLIP_FILE: `${pinDir}/${entry.id}`,
            PIN_DIR: pinDir,
            THUMBS: thumbDir
        };
    }

    // Copies it again; paste: also into the window in use, once the launcher has let go of the keyboard
    function use(entry: var, paste: bool): void {
        const terminal = /^(foot|footclient|kitty|alacritty|com\.mitchellh\.ghostty|org\.wezfurlong\.wezterm|konsole|org\.kde\.konsole|org\.gnome\.(console|ptyxis|terminal)|xterm)$/i.test(Hypr.activeToplevel?.lastIpcObject?.class ?? "");
        const keys = terminal ? "wtype -M ctrl -M shift -k v -m shift -m ctrl" : "wtype -M ctrl -k v -m ctrl";
        job.createObject(root, {
            environment: env(entry),
            command: ["sh", "-c", `${source(entry)} | wl-copy${paste ? ` && sleep 0.25 && ${keys}` : ""}`]
        });
    }

    function remove(entry: var): void {
        if (entry.pinned) {
            unpin(entry);
            return;
        }
        history = history.filter(e => e.id !== entry.id);
        job.createObject(root, {
            environment: Object.assign(env(entry), {
                CLIP_LINE: `${entry.id}\t${entry.key}`
            }),
            command: ["sh", "-c", `printf '%s\\n' "$CLIP_LINE" | cliphist delete`]
        });
    }

    function pin(entry: var): void {
        const id = `${Date.now()}`;
        const p = job.createObject(root, {
            environment: Object.assign(env(entry), {
                CLIP_FILE: `${pinDir}/${id}`
            }),
            command: ["sh", "-c", `umask 077; mkdir -p "$PIN_DIR" && cliphist decode "$CLIP_ID" > "$CLIP_FILE" && [ -s "$CLIP_FILE" ]`]
        });
        p.exited.connect(code => {
            if (code !== 0)
                return;
            root.savePins([
                {
                    id,
                    kind: entry.kind,
                    text: entry.text,
                    key: entry.key,
                    info: entry.info
                },
                ...root.pins]);
        });
    }

    function unpin(entry: var): void {
        savePins(pins.filter(p => p.id !== entry.id));
        job.createObject(root, {
            environment: env(entry),
            command: ["sh", "-c", `rm -f -- "$CLIP_FILE"`]
        });
    }

    function savePins(list: var): void {
        pins = list;
        pinsFile.setText(JSON.stringify(list));
    }

    // The picture of an image entry, for its row (one at a time)
    property var wanted: []

    function wantPicture(entry: var): void {
        if (entry.pinned || pictures[entry.id] || wanted.some(e => e.id === entry.id))
            return;
        wanted.push(entry);
        nextPicture();
    }

    function nextPicture(): void {
        if (decoder.running || !wanted.length)
            return;
        const e = wanted.shift();
        decoder.entry = e.id;
        decoder.environment = env(e);
        decoder.running = true;
    }

    Process {
        id: decoder

        property string entry

        command: ["sh", "-c", `umask 077; mkdir -p "$THUMBS" && cliphist decode "$CLIP_ID" > "$THUMBS/$CLIP_ID.part" && mv "$THUMBS/$CLIP_ID.part" "$THUMBS/$CLIP_ID"`]
        onExited: code => {
            if (code === 0) {
                const next = Object.assign({}, root.pictures);
                next[entry] = `file://${root.thumbDir}/${entry}`;
                root.pictures = next;
            }
            root.nextPicture();
        }
    }

    Timer {
        id: clear

        interval: 30000
        onTriggered: {
            root.wanted = [];
            root.pictures = {};
            root.history = [];
            root.sums = {};
            root.loaded = false;
            job.createObject(root, {
                environment: {
                    THUMBS: root.thumbDir
                },
                command: ["sh", "-c", `rm -rf -- "$THUMBS"`]
            });
        }
    }

    Process {
        id: reader

        command: ["sh", "-c", "command -v cliphist >/dev/null || exit 3; cliphist list"]
        stdout: StdioCollector {
            onStreamFinished: {
                root.history = text.split("\n").map(root.parse).filter(e => e);
                root.loaded = true;
            }
        }
        onExited: code => root.available = code !== 3
    }

    FileView {
        id: pinsFile

        path: `${Paths.state}/clipboard-pins.json`
        printErrors: false
        onLoaded: root.pins = SavedFile.parse(this, [])
    }

    Component {
        id: job

        Process {
            running: true
            onExited: destroy()
        }
    }
}
