pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Caelestia
import Caelestia.Config
import qs.components.misc
import qs.services

Scope {
    id: root

    property alias lock: lock
    readonly property string bootSentinel: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/caelestia-boot-" + (Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE") || "default")
    readonly property bool startLocked: Quickshell.env("CAELESTIA_BOOT_LOCK") === "1" && !CUtils.fileExists(bootSentinel)
    property bool bootLockActive: startLocked
    property bool bootCursorRestored: false
    property bool bootSplashHidden: false

    function hideBootSplash(): void {
        if (bootSplashHidden)
            return;
        bootSplashHidden = true;
        // The boot splash (extras/boot-splash) has done its part: the lock screen covers it now
        Quickshell.execDetached(["sh", "-c", 'sleep 0.3; f="$XDG_RUNTIME_DIR/caelestia-boot-splash.pid"; p=$(cat "$f" 2>/dev/null); [ -n "$p" ] && [ "$(cat /proc/$p/comm 2>/dev/null)" = caelestia-boot- ] && kill "$p"; true']);
    }

    function revealBootCursor(): void {
        if (bootCursorRestored)
            return;
        bootCursorRestored = true;
        const rt = Quickshell.env("XDG_RUNTIME_DIR") || "/tmp";
        const sig = Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE") || "default";
        Quickshell.execDetached([
            "sh", "-c",
            ': > "$1" 2>/dev/null; exec hyprctl eval "hl.config({ cursor = { invisible = false } })"',
            "sh", rt + "/caelestia-boot-cursor-" + sig
        ]);
    }

    // The startup apps (~/.config/autostart), once the boot lock opens; not when Settings >
    // Apps > Startup apps is off (the Lua autostart is skipped under the boot lock)
    function runBootAutostart(): void {
        if (HyprSettings.saved.autostart === false)
            return;
        const sentinel = root.bootSentinel;
        Quickshell.execDetached(["sh", "-c", `
SENT="$1"
[ -e "$SENT" ] && exit 0
touch "$SENT"
# A keyring prompt left from before the unlock (only on this first run)
pkill -x gcr-prompter >/dev/null 2>&1 || true
# Unlocked by face, nothing opened the keyring: with the kept password (Settings > Account),
# before the apps below can ask for it
if "$2" status 2>/dev/null | grep -q '"kept": true' && busctl --user get-property org.freedesktop.secrets /org/freedesktop/secrets/collection/login org.freedesktop.Secret.Collection Locked 2>/dev/null | grep -q true; then
    timeout 10 pkexec "$2" open >/dev/null 2>&1 || true
fi
python3 - "$3" <<'PY'
import glob, os, re, shutil, subprocess, sys
d = os.path.expanduser("~/.config/autostart")
for p in sorted(glob.glob(os.path.join(d, "*.desktop"))):
    try:
        txt = open(p, encoding="utf-8", errors="ignore").read()
    except OSError:
        continue
    if re.search(r"^Hidden=true$", txt, re.M) or re.search(r"^X-GNOME-Autostart-enabled=false$", txt, re.M):
        continue
    # Meant for other desktops, or its program is gone
    here = set(os.environ.get("XDG_CURRENT_DESKTOP", "Hyprland").split(":"))
    only, never = (set(filter(None, v[0].split(";"))) if v else set() for v in (re.findall(r"^%s=(.*)$" % k, txt, re.M) for k in ("OnlyShowIn", "NotShowIn")))
    if only and not only & here or never & here:
        continue
    t = re.search(r"^TryExec=(.+)$", txt, re.M)
    if t and not shutil.which(t.group(1).strip()):
        continue
    m = re.search(r"^Exec=(.+)$", txt, re.M)
    if not m:
        continue
    cmd = re.sub(r"%[fFuUdDnNickvm]", "", m.group(1)).strip()
    if cmd:
        # Ordinary priority and an own systemd scope for each
        own = [sys.argv[1], os.path.basename(p)[:-8]] if os.access(sys.argv[1], os.X_OK) else []
        subprocess.Popen([*own, "sh", "-c", cmd], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
PY
`, "sh", sentinel, Keyring.helper, `${Quickshell.shellDir}/assets/caelestia-launch`]);
    }

    WlSessionLock {
        id: lock

        signal unlock

        locked: root.startLocked

        onLockedChanged: {
            ShellState.locked = locked;
            if (!locked && root.bootLockActive) {
                root.bootLockActive = false;
                root.runBootAutostart();
            }
        }

        LockSurface {
            lock: lock
            pam: pam
            bootLock: root.bootLockActive
            onFirstFrameDrawn: {
                root.hideBootSplash();
                if (!root.bootLockActive)
                    root.revealBootCursor();
            }
            onBootLoadingFinished: root.revealBootCursor()
        }
    }

    Pam {
        id: pam

        lock: lock
    }

    // The shell went away while the session was locked (a crash, an update): the compositor stays locked, but with no
    // lock screen there is nothing to type the password into. Take the lock over again.
    Process {
        running: !root.startLocked
        command: ["hyprctl", "locked"]
        stdout: StdioCollector {
            onStreamFinished: {
                if (text.trim() !== "true" || lock.locked)
                    return;
                console.info("lock: the session was locked without a lock screen, locking again");
                lock.locked = true;
            }
        }
    }

    Loader {
        asynchronous: true
        active: !GlobalConfig.lock.useWallpaper && !root.startLocked
        onLoaded: active = false

        // Force a load of a screencopy so the one in the lock works
        // My guess is the ICC backend loads async on first request, which if the lock is
        // the first request it fails to capture (because it's async and the compositor
        // refuses capture when locked)
        sourceComponent: ScreencopyView {
            captureSource: Quickshell.screens[0]
        }
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "lock"
        description: "Lock the current session"
        onPressed: lock.locked = true
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "unlock"
        description: "Unlock the current session"
        onPressed: lock.unlock()
    }

    IpcHandler {
        function lock(): void {
            lock.locked = true;
        }

        function bootLock(): void {
            root.bootLockActive = true;
            lock.locked = true;
        }

        function unlock(): void {
            lock.unlock();
        }

        function isLocked(): bool {
            return lock.locked;
        }

        target: "lock"
    }
}
