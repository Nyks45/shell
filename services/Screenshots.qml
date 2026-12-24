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

    // The picker's area: `grabbed` when the picture is taken, so the picker can go while the file is
    // written. (Here and not there: it is gone by then)
    function takeArea(item: Item, area: rect, textOnly: bool, clipboardOnly: bool, grabbed: var): void {
        const file = `/tmp/caelestia-picker-${Quickshell.processId}-${Date.now()}.png`;
        CUtils.saveItem(item, Qt.resolvedUrl(file), area, () => {
            // Copied, saved and announced as set in Settings > Screenshots (no
            // editor popping up unless asked for)
            if (textOnly)
                readText(file);
            else
                handle(file, clipboardOnly);
        }, () => {
            Toaster.toast(Tr.tr("The screenshot couldn't be saved"), Tr.tr("Is the disk full?"), "error", Toast.Error);
            grabbed();
        }, grabbed);
    }

    // A captured image at `tmp`: copy, save, tell. `clipboardOnly` (the picker's
    // clipboard mode) only copies.
    function handle(tmp: string, clipboardOnly: bool): void {
        const stamp = Qt.formatDateTime(new Date(), "yyyy-MM-dd_HH-mm-ss");
        const saving = save && !clipboardOnly;
        const copied = copy || clipboardOnly;
        const steps = [];
        if (copied)
            steps.push(`wl-copy --type image/png < "$1" > /dev/null 2>&1`);
        // Copy-only shots stay for the notification's Edit, then go (an hour on)
        steps.push(`find /tmp -maxdepth 1 \\( -name 'caelestia-picker-*.png' -o -name 'caelestia-screenshot-*.png' \\) -mmin +60 -delete 2>/dev/null`);
        // Under a name nobody has yet (two in one second), which it says when the file is there
        if (saving)
            steps.push(`mkdir -p "$2" || exit 1; f="$2/$3.png"; n=1; until (set -C; : > "$f") 2>/dev/null; do n=$((n+1)); [ $n -gt 99 ] && exit 1; f="$2/$3_$n.png"; done; cp "$1" "$f" || { rm -f "$f"; exit 1; }; rm -f "$1"; printf %s "$f"`);
        storeComp.createObject(root, {
            tmp: tmp,
            saving: saving,
            copied: copied,
            command: ["sh", "-c", steps.join("; "), "sh", tmp, folder, `Screenshot_${stamp}`]
        });
        if (sound)
            Quickshell.execDetached(["pw-play", "/usr/share/sounds/freedesktop/stereo/camera-shutter.oga"]);
    }

    // Puts one capture where it belongs, then tells
    Component {
        id: storeComp

        Process {
            id: store

            required property string tmp
            required property bool saving
            required property bool copied

            running: true
            // (it says the file's name only once the file is there)
            stdout: StdioCollector {
                onStreamFinished: store.stored(text)
            }

            function stored(file: string): void {
                const path = saving ? file : tmp;
                if (!path)
                    Toaster.toast(Tr.tr("Screenshot not saved"), copied ? Tr.tr("It's in the clipboard, but %1 can't be written").arg(Paths.shortenHome(root.folder)) : Tr.tr("%1 can't be written").arg(Paths.shortenHome(root.folder)), "error", Toast.Error);
                else if (root.showNotification)
                    notifComp.createObject(root, {
                        path: path,
                        saved: saving,
                        copied: copied
                    });
                destroy();
            }
        }
    }

    // The text in a captured image (the picker's text mode), or what a QR code or barcode in it says,
    // copied. Read on this computer (tesseract, zbar), nothing is sent or kept; only its Translate
    // and Search buttons open a website with the text.
    function readText(path: string): void {
        textProc.createObject(root, {
            path
        });
    }

    function short(text: string): string {
        return text.length > 200 ? text.slice(0, 200) + "…" : text;
    }

    // (through the environment: a command line is there for all to see)
    function copyText(text: string): void {
        Quickshell.execDetached({
            command: ["sh", "-c", `printf %s "$T" | wl-copy`],
            environment: {
                T: text
            }
        });
    }

    function foundCode(text: string): void {
        // WIFI:T:WPA;S:name;P:password;;  (\ before ; , : " \)
        if (/^WIFI:/i.test(text)) {
            const part = k => (text.match(new RegExp(`[:;]${k}:((?:\\\\.|[^;\\\\])*)`, "i"))?.[1] ?? "").replace(/\\(.)/g, "$1");
            const password = part("P");
            copyText(password || part("S"));
            Toaster.toast(Tr.tr("Wi-Fi code: %1").arg(part("S")), password ? Tr.tr("Its password is copied") : Tr.tr("An open network; its name is copied"), "wifi");
            return;
        }
        copyText(text);
        foundComp.createObject(root, {
            title: Tr.tr("Code copied"),
            text,
            code: true
        });
    }

    // What was read, with what can be done with it
    Component {
        id: foundComp

        Process {
            id: result

            required property string title
            required property string text
            property bool code
            // A web address, alone
            readonly property string link: /^https?:\/\/\S+$/i.test(text) ? text : ""

            running: true
            command: ["setpriv", "--pdeathsig", "KILL", "notify-send", "-a", "Caelestia", "-h", `string:x-caelestia-icon:${code ? "qr_code_2" : "text_fields"}`, ...(link ? ["--action=link=" + Tr.tr("Open link")] : []), ...(!link && !code ? ["--action=translate=" + Tr.tr("Translate")] : []), ...(!link ? ["--action=search=" + Tr.tr("Search")] : []), "--", title, root.short(text)]
            stdout: StdioCollector {
                onStreamFinished: {
                    const action = text.trim();
                    // (a web address takes only so much)
                    const q = encodeURIComponent(result.text.slice(0, 1800));
                    if (action === "link")
                        Quickshell.execDetached(["xdg-open", result.link]);
                    else if (action === "translate")
                        Quickshell.execDetached(["xdg-open", `https://translate.google.com/?sl=auto&op=translate&text=${q}`]);
                    else if (action === "search")
                        Quickshell.execDetached(["xdg-open", `https://www.google.com/search?q=${q}`]);
                }
            }
            onExited: destroy()
        }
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
                if command -v zbarimg >/dev/null; then
                    # (zbar misses large, razor-sharp codes as they are: softened or halved it reads them)
                    for f in null gblur=1 scale=iw/2:-1:flags=area; do
                        ffmpeg -loglevel error -y -i "$1" -vf "$f,format=gray" "$1.pgm" || break
                        q=$(zbarimg -q --raw -Sdisable -Sqrcode.enable -Sean13.enable -Scode128.enable "$1.pgm" 2>/dev/null | head -c 4000)
                        [ -n "$q" ] && { printf 'code\\n%s' "$q"; exit 0; }
                    done
                fi
                command -v tesseract >/dev/null || exit 3
                langs=$(tesseract --list-langs 2>/dev/null | tail -n +2 | grep -vxE 'osd|equ|eng' | paste -sd+)
                tesseract --list-langs 2>/dev/null | grep -qx eng && langs="\${langs:+$langs+}eng"
                [ -n "$langs" ] || exit 3
                ffmpeg -loglevel error -y -i "$1" -vf scale=iw*2:-1:flags=lanczos,format=gray "$1.pgm" || exit 1
                t=$(OMP_THREAD_LIMIT=2 tesseract "$1.pgm" - -l "$langs" 2>/dev/null | sed -e 's/\\f//g' -e 's/[[:space:]]*$//' | sed -e '/./,$!d')
                [ -n "$t" ] || exit 4
                printf %s "$t" | wl-copy
                printf 'text\n%s' "$t"`, "sh", path]
            stdout: StdioCollector {
                id: found
            }
            onExited: code => {
                const cut = found.text.indexOf("\n");
                const text = found.text.slice(cut + 1).trim();
                if (code === 0 && found.text.slice(0, cut) === "code")
                    root.foundCode(text);
                else if (code === 0)
                    foundComp.createObject(root, {
                        title: Tr.tr("Text copied"),
                        text
                    });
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
        const tmp = `/tmp/caelestia-screenshot-${Quickshell.processId}-${Date.now()}-${shots++}.png`;
        screenComp.createObject(root, {
            tmp: tmp,
            command: ["grim", ...(mon ? ["-o", mon] : []), tmp]
        });
    }

    property int shots

    // (one each: a second shot can come while the first is still being written)
    Component {
        id: screenComp

        Process {
            required property string tmp

            running: true
            onExited: code => {
                if (code === 0)
                    root.handle(tmp, false);
                destroy();
            }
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
                        Quickshell.execDetached(["dbus-send", "--session", "--dest=org.freedesktop.FileManager1", "--type=method_call", "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1.ShowItems", `array:string:${Paths.fileUrl(notif.path)}`, "string:"]);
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
            root.prefs = SavedFile.parse(this, {});
        }
    }
}
