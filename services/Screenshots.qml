pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import qs.services
import qs.utils

// What happens to a screenshot once taken (the area picker, the whole screen):
// copied to the clipboard, saved to a folder, a notification with Edit / Open /
// Show in folder, optionally a sound or the editor right away. The choices are
// the settings app's, kept in screenshot.json.
Singleton {
    id: root

    property var prefs: ({})
    readonly property bool copy: prefs.copy ?? true
    readonly property bool save: prefs.save ?? true
    readonly property bool showNotification: prefs.notify ?? true
    readonly property bool sound: prefs.sound ?? false
    // "caelestia": the shell's own Paint (modules/paint); or an installed editor's command
    readonly property string editor: prefs.editor || "caelestia"
    readonly property string defaultFolder: Quickshell.env("CAELESTIA_SCREENSHOTS_DIR") || `${Paths.pictures}/Screenshots`
    readonly property string folder: prefs.folder || defaultFolder

    function set(key: string, value: var): void {
        const next = Object.assign({}, prefs);
        next[key] = value;
        prefs = next;
        file.setText(JSON.stringify(next, null, 4) + "\n");
    }

    // Open a screenshot in the chosen editor
    function edit(path: string): void {
        if (editor === "caelestia")
            Paint.open(path);
        else
            Quickshell.execDetached(editCommand(path));
    }

    function editCommand(path: string): list<string> {
        // swappy and satty take the file with -f; others get it as the argument
        return editor === "swappy" || editor === "satty" ? [editor, "-f", path] : [editor, path];
    }

    // A captured image at `tmp`: copy, save, tell. `clipboardOnly` (the picker's
    // clipboard mode) only copies.
    function handle(tmp: string, clipboardOnly: bool): void {
        const stamp = Qt.formatDateTime(new Date(), "yyyy-MM-dd_HH-mm-ss");
        const dest = clipboardOnly || !save ? tmp : `${folder}/Screenshot_${stamp}.png`;
        const steps = [];
        if (copy || clipboardOnly)
            steps.push(`wl-copy --type image/png < "$1"`);
        if (dest !== tmp)
            steps.push(`mkdir -p "$(dirname "$2")" && cp "$1" "$2" && rm -f "$1"`);
        // Copy-only shots stay for the notification's Edit, then go (an hour on)
        steps.push(`find /tmp -maxdepth 1 \\( -name 'caelestia-picker-*.png' -o -name 'caelestia-screenshot-*.png' \\) -mmin +60 -delete 2>/dev/null`);
        Quickshell.execDetached(["sh", "-c", steps.join("; "), "sh", tmp, dest]);
        if (sound)
            Quickshell.execDetached(["pw-play", "/usr/share/sounds/freedesktop/stereo/camera-shutter.oga"]);
        if (showNotification)
            notifComp.createObject(root, {
                path: dest,
                saved: dest !== tmp,
                copied: copy || clipboardOnly
            });
    }

    // The text in a captured image (the picker's text mode), copied. Read on this computer
    // (tesseract), nothing is sent or kept.
    function readText(path: string): void {
        textProc.createObject(root, {
            path
        });
    }

    Component {
        id: textProc

        Process {
            id: reader

            required property string path

            running: true
            // Twice the size reads small screen text far better. English comes last: put first, it
            // takes the letters other languages add (ğ, ş, ı) for plain ones.
            command: ["sh", "-c", `
                trap 'rm -f "$1" "$1.pgm"' EXIT
                command -v tesseract >/dev/null || exit 3
                langs=$(tesseract --list-langs 2>/dev/null | tail -n +2 | grep -vxE 'osd|equ|eng' | paste -sd+)
                tesseract --list-langs 2>/dev/null | grep -qx eng && langs="\${langs:+$langs+}eng"
                [ -n "$langs" ] || exit 3
                ffmpeg -loglevel error -y -i "$1" -vf scale=iw*2:-1:flags=lanczos,format=gray "$1.pgm" || exit 1
                t=$(OMP_THREAD_LIMIT=2 tesseract "$1.pgm" - -l "$langs" 2>/dev/null | sed -e 's/\\f//g' -e 's/[[:space:]]*$//' | sed -e '/./,$!d')
                [ -n "$t" ] || exit 4
                printf %s "$t" | wl-copy
                printf %s "$t"`, "sh", path]
            stdout: StdioCollector {
                id: found
            }
            onExited: code => {
                const text = found.text.trim();
                if (code === 0)
                    Toaster.toast(Tr.tr("Text copied"), text.length > 200 ? text.slice(0, 200) + "…" : text, "text_fields");
                else if (code === 3)
                    Toaster.toast(Tr.tr("Can't read text yet"), Tr.tr("Install text recognition in Settings › Screenshots & recording"), "text_fields");
                else
                    Toaster.toast(Tr.tr("No text found"), Tr.tr("Select an area with text in it"), "text_fields");
                destroy();
            }
        }
    }

    // The whole focused screen
    function captureScreen(): void {
        const mon = Hypr.focusedMonitor?.name ?? "";
        screenProc.tmp = `/tmp/caelestia-screenshot-${Quickshell.processId}-${Date.now()}.png`;
        screenProc.command = ["grim", ...(mon ? ["-o", mon] : []), screenProc.tmp];
        screenProc.running = true;
    }

    Process {
        id: screenProc

        property string tmp

        onExited: code => {
            if (code === 0)
                root.handle(tmp, false);
        }
    }

    // One notification each: notify-send waits for the action picked on it
    Component {
        id: notifComp

        Process {
            id: notif

            required property string path
            required property bool saved
            required property bool copied

            running: true
            command: ["setpriv", "--pdeathsig", "KILL", "notify-send", "-a", "Screenshot", "-i", path, "-h", `string:image-path:${path}`, "--action=default=Edit", ...(saved ? ["--action=open=Open", "--action=folder=Show in folder"] : []), saved ? (copied ? "Screenshot saved and copied" : "Screenshot saved") : "Screenshot copied", saved ? Paths.shortenHome(path) : "In the clipboard, ready to paste"]
            stdout: StdioCollector {
                onStreamFinished: {
                    const action = text.trim();
                    // A click on the notification opens the editor (never on its own)
                    if (action === "default" || action === "edit")
                        root.edit(notif.path);
                    else if (action === "open")
                        Quickshell.execDetached(["xdg-open", notif.path]);
                    else if (action === "folder")
                        Quickshell.execDetached(["dbus-send", "--session", "--dest=org.freedesktop.FileManager1", "--type=method_call", "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1.ShowItems", `array:string:file://${notif.path}`, "string:"]);
                }
            }
            onExited: destroy()
        }
    }

    FileView {
        id: file

        path: `${Paths.config}/screenshot.json`
        printErrors: false
        blockAllReads: true
        onLoaded: {
            try {
                root.prefs = JSON.parse(text());
            } catch (e) {
                root.prefs = {};
            }
        }
    }
}
