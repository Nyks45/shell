pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia.Config
import Caelestia.I18n
import qs.utils

// Apps and packages (Settings › Apps): installing, removing and updating
// system packages (pacman, through the settings' root helper), AUR packages
// (paru, its pacman step through the shell's password prompt) and Flatpak
// apps (flatpak, which asks polkit itself). Reading goes through
// caelestia-packages (JSON). Also checks for updates every few hours and
// notifies (GlobalConfig.services.updateCheckHours / updateNotify), and says
// when a restart is needed after a kernel or driver update.
Singleton {
    id: root

    readonly property string helper: `${Paths.libdir}/caelestia-packages`

    // Waiting updates: [{ name, from, to, appId? }]
    property var repo: []
    property var aur: []
    property var flatpak: []
    // Why a restart is needed: ["kernel", "nvidia"]
    property var restart: []
    property var held: []
    // Packages built here in place of a repository one: [{ name, base, version, built, repo, newer }]
    // (newer: the repository has a newer release than the one it was built from)
    property var own: []
    readonly property var ownOutdated: own.filter(o => o.newer)
    property var errors: ({})
    readonly property bool hasErrors: Object.keys(errors).length > 0
    property date checkedAt
    property bool checking
    readonly property int total: repo.length + aur.length + flatpak.length

    // Installed packages ({ packages, totalPackages }), loaded on demand
    property var installed: null
    property bool loadingInstalled

    // Packages being installed/removed/updated: "source:name" -> "install"|"remove"|"update"
    property var busy: ({})
    readonly property string updateWhat: Tr.tr("Install the updates")
    property string updateStep
    readonly property bool updating: updateStep !== ""

    // After any change (lists reload; open pages re-read their package)
    signal changed

    // The launcher entry people know a package by: one named like the
    // package, else the first shown one (nautilus also has "Run Software")
    function entryOf(item: var): DesktopEntry {
        const ids = item?.apps ?? (item?.appId ? [item.appId] : []);
        const entries = ids.map(id => DesktopEntries.byId(id)).filter(e => e);
        const n = (item?.name ?? "").toLowerCase().replace(/-(bin|git|nightly)$/, "");
        return entries.find(e => e.id.toLowerCase().includes(n)) ?? entries.find(e => !e.noDisplay) ?? entries[0] ?? null;
    }

    function displayName(item: var): string {
        return entryOf(item)?.name || item?.name || "";
    }

    function key(item: var): string {
        return `${item.source}:${item.appId || item.name}`;
    }

    function setBusy(item: var, what: string): void {
        const b = Object.assign({}, busy);
        if (what)
            b[key(item)] = what;
        else
            delete b[key(item)];
        busy = b;
    }

    // quiet: asked from Settings (no notification: it's on screen already)
    function check(quiet: bool): void {
        if (checking)
            return;
        quietCheck = !!quiet;
        checking = true;
        updatesProc.running = true;
    }

    property bool quietCheck

    // The package folders' times when `installed` was read: changed since (pacman in a terminal), it's read again
    property string installedStamp

    function wantInstalled(): void {
        if (!installedProc.running && !stampProc.running)
            stampProc.running = true;
    }

    Process {
        id: stampProc

        command: ["sh", "-c", 'stat -c %Y /var/lib/pacman/local /var/lib/flatpak/app "$HOME/.local/share/flatpak/app" 2>/dev/null; true']
        stdout: StdioCollector {
            onStreamFinished: {
                if (root.installed && text === root.installedStamp)
                    return;
                root.installedStamp = text;
                root.loadInstalled();
            }
        }
    }

    function loadInstalled(): void {
        loadingInstalled = true;
        installedProc.running = true;
    }

    function afterChange(): void {
        loadInstalled();
        check(true);
        changed();
    }

    function install(item: var, done: var): void {
        const name = item.appId || item.name;
        const what = Tr.tr("Install %1").arg(item.name);
        setBusy(item, "install");
        const end = (ok, out, cancelled) => {
            setBusy(item, "");
            afterChange();
            if (typeof done === "function")
                done(ok, out, cancelled);
        };
        if (item.source === "repo")
            Admin.run("install", [name], what, end);
        else if (item.source === "aur")
            // --skipreview: paru runs headless here. The callers show the recipe
            // first (AurReviewDialog: its PKGBUILD, not its dependencies' or patches)
            Admin.exec([...holdShutdown, "paru", "-S", "--noconfirm", "--skipreview", "--sudo", "pkexec", "--", name], what, end);
        else
            Admin.exec(["flatpak", "install", "--system", "-y", "--noninteractive", item.remote || "flathub", name], what, end);
    }

    // Shutting down asks first until the command after it is done (caelestia-admin does so itself)
    readonly property list<string> holdShutdown: ["systemd-inhibit", "--what=shutdown", "--mode=block", "--who=Settings", "--why=" + Tr.tr("Installing apps"), "--"]

    function remove(item: var, keepDeps: bool, done: var): void {
        const name = item.appId || item.name;
        const what = Tr.tr("Remove %1").arg(item.name);
        setBusy(item, "remove");
        const end = (ok, out, cancelled) => {
            setBusy(item, "");
            afterChange();
            if (typeof done === "function")
                done(ok, out, cancelled);
        };
        if (item.source === "flatpak")
            Admin.exec(["flatpak", "uninstall", "-y", "--noninteractive", name], what, end);
        else
            Admin.run("remove", [...(keepDeps ? ["--keep-deps"] : []), name], what, end);
    }

    // The chosen updates: all system packages together when `includeRepo` is true
    // (unsupported partial repo upgrades are disallowed; use Hold on a package
    // page if needed), then the chosen AUR packages, then the chosen Flatpak apps.
    function update(includeRepo: bool, aurNames: list<string>, flatpakIds: list<string>, done: var): void {
        const finish = ok => {
            updateStep = "";
            afterChange();
            if (restart.length === 0)
                restartCheck.running = true;
            if (typeof done === "function")
                done(ok);
        };
        const flatpakStep = () => {
            if (flatpakIds.length === 0)
                return finish(true);
            updateStep = "flatpak";
            Admin.exec(["flatpak", "update", "-y", "--noninteractive", ...flatpakIds], updateWhat, ok => finish(ok));
        };
        const aurStep = () => {
            if (aurNames.length === 0)
                return flatpakStep();
            updateStep = "aur";
            // --skipreview: paru runs headless here. The Updates page asks before
            // building any AUR update whose recipe wasn't opened with Review
            Admin.exec([...holdShutdown, "paru", "-S", "--noconfirm", "--skipreview", "--sudo", "pkexec", "--", ...aurNames], updateWhat, ok => ok ? flatpakStep() : finish(false));
        };
        if (!includeRepo || repo.length === 0)
            return aurStep();
        updateStep = "repo";
        Admin.run("upgrade", [], updateWhat, ok => ok ? aurStep() : finish(false));
    }

    function hold(name: string, on: bool): void {
        Admin.run(on ? "hold" : "unhold", [name], on ? Tr.tr("Keep %1 at its version").arg(name) : Tr.tr("Update %1 again").arg(name), () => afterChange());
    }

    // One notification of each kind (updates, own builds, restart) at a time: a newer one takes the
    // place of the last, and the process waiting for the last one's button ends (setpriv: with the
    // shell too)
    property var notified: ({})

    function notify(kind: string, title: string, body: string): void {
        if (!GlobalConfig.services.updateNotify)
            return;
        const last = notified[kind];
        const replaces = last?.notifId ? ["-r", last.notifId] : [];
        if (last)
            last.signal(9);
        const next = notifyComp.createObject(root, {
            kind,
            command: ["setpriv", "--pdeathsig", "KILL", "notify-send", "-p", ...replaces, "-a", "Updates", "-i", "system-software-update", "--action=default=Open", "--action=open=Open", title, body]
        });
        notified[kind] = next;
        next.running = true;
    }

    // Notified for this set of updates already (only a new one notifies again)
    property string notifiedKey
    property string notifiedOwnKey

    Process {
        id: updatesProc

        command: [root.helper, "updates"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(text);
                    root.repo = d.repo ?? [];
                    root.aur = d.aur ?? [];
                    root.flatpak = d.flatpak ?? [];
                    root.held = d.held ?? [];
                    root.own = d.own ?? [];
                    root.restart = d.restart ?? [];
                    root.errors = d.errors ?? {};
                } catch (e) {
                    root.errors = {
                        check: Tr.tr("Couldn't read update information.")
                    };
                }
                root.checkedAt = new Date();
                root.checking = false;
                // An own build fell behind its repository package: updates don't touch it, so say so
                const ok = root.ownOutdated.map(o => `${o.name}<${o.repo}`).sort().join(" ");
                if (ok && ok !== root.notifiedOwnKey && !root.quietCheck)
                    root.notify("own", root.ownOutdated.length === 1 ? Tr.tr("%1 needs rebuilding").arg(root.ownOutdated[0].name) : Tr.tr("%1 of your own builds need rebuilding").arg(root.ownOutdated.length), root.ownOutdated.map(o => Tr.tr("%1 %2 is out (built from %3)").arg(o.base).arg(o.repo).arg(o.built)).join(", "));
                root.notifiedOwnKey = ok;
                const k = [...root.repo, ...root.aur, ...root.flatpak].map(u => `${u.name}=${u.to}`).sort().join(" ");
                if (root.total > 0 && k !== root.notifiedKey && !root.updating) {
                    root.notifiedKey = k;
                    if (!root.quietCheck)
                        root.notify("updates", root.total === 1 ? Tr.tr("1 update available") : Tr.tr("%1 updates available").arg(root.total), [root.repo.length > 0 ? Tr.tr("%1 system").arg(root.repo.length) : "", root.aur.length > 0 ? Tr.tr("%1 AUR").arg(root.aur.length) : "", root.flatpak.length > 0 ? Tr.tr("%1 Flatpak").arg(root.flatpak.length) : ""].filter(s => s).join(", "));
                }
            }
        }
        onExited: code => {
            if (code !== 0) {
                root.checking = false;
                if (Object.keys(root.errors).length === 0)
                    root.errors = {
                        check: Tr.tr("The update check stopped unexpectedly.")
                    };
            }
        }
    }

    Process {
        id: restartCheck

        command: [root.helper, "restart"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.restart = JSON.parse(text).reasons ?? [];
                } catch (e) {}
                if (root.restart.length > 0)
                    root.notify("restart", Tr.tr("Restart to finish updating"), root.restart.includes("kernel") ? Tr.tr("A new kernel was installed.") : Tr.tr("The graphics driver was updated."));
            }
        }
    }

    Process {
        id: installedProc

        command: [root.helper, "installed"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.installed = JSON.parse(text);
                } catch (e) {}
                root.loadingInstalled = false;
            }
        }
    }

    // notify-send waits for the action: "open" opens Settings › Apps › Updates (one each: a
    // second notification can come while the first is still open)
    Component {
        id: notifyComp

        Process {
            id: notifyProc

            property string kind
            property string notifId

            onExited: {
                if (root.notified[kind] === notifyProc)
                    delete root.notified[kind];
                notifyProc.destroy();
            }
            // Its id first (-p), then the button pressed (a click on it: "default")
            stdout: SplitParser {
                onRead: line => {
                    const t = line.trim();
                    if (["open", "default"].includes(t))
                        Quickshell.execDetached(["caelestia", "shell", "nexus", "openPage", "updates", ""]);
                    else if (/^\d+$/.test(t))
                        notifyProc.notifId = t;
                }
            }
        }
    }

    // A first check a while after login, then every few hours
    Timer {
        running: GlobalConfig.services.updateCheckHours > 0 && !BatterySaver.active
        interval: 3 * 60 * 1000
        onTriggered: root.check()
    }

    Timer {
        running: GlobalConfig.services.updateCheckHours > 0 && !BatterySaver.active
        repeat: true
        interval: Math.max(1, GlobalConfig.services.updateCheckHours) * 3600 * 1000
        onTriggered: root.check()
    }
}
