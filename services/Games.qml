pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.I18n
import qs.utils

// Every launcher's games (Steam, Lutris, Faugus, Heroic) with their own
// settings, read by caelestia-gaming library. Kept up to date while a page
// shows them: check() compares a stamp of the launchers' files (a game
// installed in Steam or added in Faugus changes it) and reloads on a change.
Singleton {
    id: root

    readonly property string helper: `${Paths.libdir}/caelestia-gaming`
    property var games: []
    // Per launcher: { installed, running, choices: [[value, label]], default, perf }
    property var launchers: ({})
    property string stamp
    property string _gamesText
    property bool loaded
    // The games' options set for all of them (caelestia-gaming env)
    property var globalEnv: ({})

    readonly property var launcherNames: ({
            steam: "Steam",
            lutris: "Lutris",
            faugus: "Faugus",
            heroic: "Heroic"
        })
    // Launchers that rewrite their settings from memory: changes wait until they're closed
    readonly property var closeFirst: ["steam", "faugus", "heroic"]

    // [key, title, "on" value, "off" value, on by default (without the key)]
    readonly property var mesaOptions: [["mesa_glthread", Tr.tr("Threaded OpenGL"), "true", "false"]]
    readonly property var protonOptions: [["DXVK_HDR", Tr.tr("HDR"), "1", "0"], ["PROTON_NO_NTSYNC", Tr.tr("NTSync"), "0", "1", true], ["PROTON_USE_PIPEWIRE", Tr.tr("PipeWire audio"), "1", "0", true], ["PROTON_ENABLE_WAYLAND", Tr.tr("Native Wayland"), "1", "0"], ["PROTON_LOCAL_SHADER_CACHE", Tr.tr("Shader cache per game"), "1", "0"], ["PROTON_PREFER_SDL", Tr.tr("SDL for controllers"), "1", "0"], ["PROTON_DXVK_LOWLATENCY", Tr.tr("Low-latency DXVK"), "1", "0"], ["PROTON_LOG", Tr.tr("Proton logs"), "1", "0"]]
    readonly property var optionDescriptions: ({
            mesa_glthread: Tr.tr("Mesa runs OpenGL work on a second thread: faster in many OpenGL games"),
            DXVK_HDR: Tr.tr("HDR in games that support it (requires an HDR display with HDR on)"),
            PROTON_NO_NTSYNC: Tr.tr("Faster kernel ntsync thread syncing; turn off if a game misbehaves"),
            PROTON_USE_PIPEWIRE: Tr.tr("Talk to PipeWire directly instead of PulseAudio"),
            PROTON_ENABLE_WAYLAND: Tr.tr("Run natively as a Wayland window instead of XWayland"),
            PROTON_LOCAL_SHADER_CACHE: Tr.tr("Keeps each game's compiled shaders locally"),
            PROTON_PREFER_SDL: Tr.tr("Try when a controller isn't detected or misbehaves"),
            PROTON_DXVK_LOWLATENCY: Tr.tr("Lower frame-pacing latency in DX9-11 games"),
            PROTON_LOG: Tr.tr("Write ~/steam-<id>.log for troubleshooting")
        })

    function load(): void {
        if (!libProc.running)
            libProc.running = true;
        if (!envProc.running)
            envProc.running = true;
    }

    // Reload if a launcher's games changed (cheap: file times only)
    function check(): void {
        if (!loaded)
            load();
        else if (!stampProc.running && !libProc.running)
            stampProc.running = true;
    }

    function find(key: string): var {
        return games.find(g => g.key === key) ?? null;
    }

    function blocked(launcher: string): bool {
        return closeFirst.includes(launcher) && !!launchers[launcher]?.running;
    }

    // An option for all games: on?
    function globalOn(o: var): bool {
        const v = globalEnv[o[0]];
        return o[4] ? v === undefined || v !== o[3] : v === o[2];
    }

    // change: { proton?, env?: { KEY: value | null }, mangohud?, perf? }
    function set(key: string, change: var, what: string): void {
        // Its launcher is open and would write its old settings back when it quits: the change
        // waits (shown already) and is made as soon as the launcher is closed
        const g = find(key);
        const effKey = g?.settingsKey || key;
        const effLauncher = g?.settingsLauncher || g?.launcher || key.split(":")[0];
        if (g && blocked(effLauncher)) {
            const p = Object.assign({}, pending);
            const merged = Object.assign({}, p[key] ?? {}, change);
            if (change.env)
                merged.env = Object.assign({}, p[key]?.env ?? {}, change.env);
            p[key] = merged;
            pending = p;
            savePending();
            return;
        }
        Admin.exec([helper, "game-set"], what, () => root.load(), JSON.stringify(Object.assign({
            key: effKey
        }, change)));
    }

    // Changes waiting for their launcher to close: { key: change } (kept across restarts)
    property var pending: ({})

    // Other jobs waiting for a launcher to close: [{ launcher, command, what }] (kept too)
    property var queued: []

    // Run `command` now, or (its launcher open, which would undo it) once it's closed
    function whenClosed(launcher: string, command: list<string>, what: string, done: var): void {
        if (!blocked(launcher)) {
            Admin.exec(command, what, ok => {
                root.load();
                if (typeof done === "function")
                    done(ok);
            });
            return;
        }
        queued = [...queued.filter(q => q.what !== what), {
                launcher,
                command: Array.from(command),
                what
            }];
        savePending();
    }

    function isQueued(what: string): bool {
        return queued.some(q => q.what === what);
    }

    function unqueue(what: string): void {
        queued = queued.filter(q => q.what !== what);
        savePending();
    }

    function savePending(): void {
        if (!waiting) {
            Quickshell.execDetached(["rm", "-f", pendingFile.path]);
            return;
        }
        pendingFile.setText(JSON.stringify({
            games: pending,
            jobs: queued
        }));
    }

    function hasPending(key: string): bool {
        return pending[key] !== undefined;
    }

    // The game as it will be: its settings with the waiting changes on top
    function withPending(g: var): var {
        const p = g ? pending[g.key] : undefined;
        if (!p)
            return g;
        const out = Object.assign({}, g, p);
        if (p.env) {
            const env = Object.assign({}, g.env ?? {});
            for (const [k, v] of Object.entries(p.env)) {
                if (v === null)
                    delete env[k];
                else
                    env[k] = v;
            }
            out.env = env;
        }
        return out;
    }

    // Keys whose waiting changes were just made (shown as "Saved")
    property var savedKeys: []
    function noteSaved(keys: var): void {
        savedKeys = [...savedKeys, ...keys];
        savedTimer.restart();
    }

    // Launchers closed by "Save now" to start again once their waiting changes are made
    property var restartAfter: []

    function waitingFor(launcher: string): bool {
        return queued.some(q => q.launcher === launcher) || Object.keys(pending).some(k => {
            const g = find(k);
            return (g?.settingsLauncher || g?.launcher || k.split(":")[0]) === launcher;
        });
    }

    // "Save now": close the launcher (Steam: its own clean shutdown), make the waiting changes,
    // start it again
    function saveNow(launcher: string): void {
        if (launcher !== "steam" || !blocked(launcher))
            return;
        if (!restartAfter.includes(launcher))
            restartAfter = [...restartAfter, launcher];
        Quickshell.execDetached(["steam", "-shutdown"]);
        load();
    }

    function flushPending(): void {
        let changed = false;
        const p = Object.assign({}, pending);
        for (const key of Object.keys(p)) {
            const g = find(key);
            if (!g) {
                // Gone from its launcher
                if (loaded) {
                    delete p[key];
                    changed = true;
                    Toaster.toast(Tr.tr("A game's settings weren't changed"), Tr.tr("The game isn't in its launcher any more (%1)").arg(key), "sports_esports");
                }
                continue;
            }
            const effKey = g.settingsKey || key;
            const effLauncher = g.settingsLauncher || g.launcher;
            if (blocked(effLauncher))
                continue;
            const change = p[key];
            delete p[key];
            changed = true;
            Admin.exec([helper, "game-set"], Tr.tr("Change %1's settings").arg(g.title), ok => {
                if (ok)
                    root.noteSaved([key]);
                root.load();
            }, JSON.stringify(Object.assign({
                key: effKey
            }, change)));
        }
        const waiting = [];
        for (const q of queued) {
            if (blocked(q.launcher) || !loaded)
                waiting.push(q);
            else {
                Admin.exec(q.command, q.what, () => root.load());
                changed = true;
            }
        }
        if (changed) {
            pending = p;
            queued = waiting;
            savePending();
        }
        // Closed by "Save now": started again when nothing waits for it any more
        for (const l of restartAfter) {
            if (!blocked(l) && loaded && !waitingFor(l)) {
                restartAfter = restartAfter.filter(x => x !== l);
                restartTimer.restart();
            }
        }
    }

    Timer {
        id: savedTimer

        interval: 8000
        onTriggered: root.savedKeys = []
    }

    // A moment for the saving jobs to finish before Steam reads its settings again
    Timer {
        id: restartTimer

        interval: 2500
        onTriggered: Quickshell.execDetached(["steam"])
    }

    onLaunchersChanged: flushPending()

    // A game writes Proton logs (its own option or the one for all games): each launch's log is
    // filed apart (caelestia-gamelogs.path), so the unit is on
    property bool logsUnitOn: false
    readonly property bool anyLogs: globalEnv.PROTON_LOG === "1" || games.some(g => g.env?.PROTON_LOG === "1") || Object.values(pending).some(p => p.env?.PROTON_LOG === "1")

    onAnyLogsChanged: {
        if (anyLogs && !logsUnitOn) {
            logsUnitOn = true;
            Quickshell.execDetached(["systemctl", "--user", "enable", "--now", "caelestia-gamelogs.path"]);
        }
    }

    // While changes wait, look for their launcher closing. Only that is read; the library when one has closed
    readonly property bool waiting: Object.keys(pending).length > 0 || queued.length > 0

    Timer {
        running: root.waiting && !ShellState.dpmsOff
        repeat: true
        interval: 15000
        onTriggered: {
            if (!root.loaded)
                root.load();
            else if (!openProc.running)
                openProc.running = true;
        }
    }

    Process {
        id: openProc

        command: [root.helper, "launchers"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const open = JSON.parse(text);
                    if (Object.keys(open).some(l => open[l] !== !!root.launchers[l]?.running && root.launchers[l]))
                        root.load();
                } catch (e) {}
            }
        }
    }

    FileView {
        id: pendingFile

        path: `${Paths.state}/games-pending.json`
        printErrors: false
        onLoaded: {
            const d = SavedFile.parse(this, {});
            root.pending = d.games ?? {};
            root.queued = d.jobs ?? [];
            if (root.waiting) // (from before a restart)
                root.load();
        }
    }

    // spec.runtimes: install the usual runtimes (Visual C++, DirectX) into a Windows game's
    // prefix right after adding it (game-add says the new game's key: "KEY steam:123")
    function add(spec: var, done: var): void {
        Admin.exec([helper, "game-add"], Tr.tr("Add %1").arg(spec.title), (ok, out) => {
            root.load();
            const key = (/^KEY (\S+)$/m.exec(out ?? "") ?? [])[1];
            if (ok && key && spec.runtimes !== false && /\.(exe|msi|bat|lnk)$/i.test(spec.exe))
                root.installRuntimes(key, spec.title);
            if (typeof done === "function")
                done(ok);
        }, JSON.stringify(spec));
    }

    // The usual runtimes of the Windows games added by hand (Steam shortcuts, Faugus, Lutris,
    // Heroic; Steam installs them for its own games): { key: { title, prefixExists, missing,
    // runtimes: [{ id, name, installed }], canInstall } } (caelestia-gaming runtimes)
    property var runtimes: ({})
    property bool runtimesLoaded

    function loadRuntimes(): void {
        rtProc.running = true;
    }

    function runtimesWhat(title: string): string {
        return Tr.tr("Install game runtimes for %1").arg(title);
    }

    function installRuntimes(key: string, title: string): void {
        if (Admin.jobs.some(j => j.what === runtimesWhat(title)))
            return;
        Admin.exec([helper, "runtimes-install", key], runtimesWhat(title), ok => {
            root.loadRuntimes();
            if (ok)
                Toaster.toast(Tr.tr("Game runtimes installed"), title, "deployed_code");
        });
    }

    Process {
        id: rtProc

        command: [root.helper, "runtimes"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const m = {};
                    for (const g of JSON.parse(text).games ?? [])
                        m[g.key] = g;
                    root.runtimes = m;
                    root.runtimesLoaded = true;
                } catch (e) {}
            }
        }
    }

    function remove(key: string, title: string): void {
        Admin.exec([helper, "game-remove", key], Tr.tr("Take %1 off the list").arg(title), () => root.load());
    }

    function play(game: var): void {
        Quickshell.execDetached(game.play);
    }

    function playGame(game: var): void {
        if (!game)
            return;
        play(game);
        Toaster.toast(Tr.tr("Launching"), game.title ?? "", "sports_esports");
    }

    function openFolder(path: string): void {
        if (!path)
            return;
        const dir = /\.(exe|msi|bat|lnk|sh|x86_64|AppImage)$/i.test(path) ? path.replace(/\/[^/]*$/, "") : path;
        if (dir)
            Quickshell.execDetached(["xdg-open", dir]);
    }

    function openPrefix(game: var): void {
        if (game?.prefix)
            Quickshell.execDetached(["xdg-open", game.prefix]);
    }

    function clearShaderCache(key: string, title: string): void {
        Admin.exec([helper, "shader-clear", key], Tr.tr("Clear shader cache for %1").arg(title), ok => {
            root.load();
            if (ok)
                Toaster.toast(Tr.tr("Shader cache cleared"), title, "delete_sweep");
        });
    }

    // R.E.P.O. (Steam 3241660) save backup & restore ----------------------------------
    readonly property var repoGame: games.find(g => g.key === "steam:3241660" || (g.launcher === "steam" && g.id === "3241660")) ?? null
    readonly property bool repoInstalled: !!repoGame
    property var repoSaves: ({
            installed: false,
            savesDir: "",
            backupsDir: "",
            gameRunning: false,
            looseFileCount: 0,
            totalSize: 0,
            saves: [],
            allBackups: []
        })
    property bool repoSavesLoaded: false

    onRepoInstalledChanged: {
        if (repoInstalled) {
            loadRepoSaves();
        } else {
            repoSaves = ({
                    installed: false,
                    savesDir: "",
                    backupsDir: "",
                    gameRunning: false,
                    looseFileCount: 0,
                    totalSize: 0,
                    saves: [],
                    allBackups: []
                });
            repoSavesLoaded = false;
        }
    }

    function loadRepoSaves(): void {
        if (!repoSavesProc.running)
            repoSavesProc.running = true;
    }

    function repoBackupAll(): void {
        Admin.exec([helper, "repo-saves", "backup-all"], Tr.tr("Back up all R.E.P.O. saves"), ok => {
            root.loadRepoSaves();
            if (ok)
                Toaster.toast(Tr.tr("R.E.P.O. saves backed up"), Tr.tr("Full snapshot saved"), "save");
        });
    }

    function repoBackupSave(saveId: string, label: string): void {
        if (!saveId)
            return;
        Admin.exec([helper, "repo-saves", "backup", saveId], Tr.tr("Back up R.E.P.O. save %1").arg(label || saveId), ok => {
            root.loadRepoSaves();
            if (ok)
                Toaster.toast(Tr.tr("Save backed up"), label || saveId, "save");
        });
    }

    function repoRestoreAll(backupId: string): void {
        if (!backupId)
            return;
        Admin.exec([helper, "repo-saves", "restore-all", backupId], Tr.tr("Restore all R.E.P.O. saves"), ok => {
            root.loadRepoSaves();
            if (ok)
                Toaster.toast(Tr.tr("All R.E.P.O. saves restored"), Tr.tr("Safety backup created first"), "restore");
        });
    }

    function repoRestoreSave(saveId: string, backupId: string, label: string): void {
        if (!saveId || !backupId)
            return;
        Admin.exec([helper, "repo-saves", "restore", saveId, backupId], Tr.tr("Restore R.E.P.O. save %1").arg(label || saveId), ok => {
            root.loadRepoSaves();
            if (ok)
                Toaster.toast(Tr.tr("Save restored"), label || saveId, "restore");
        });
    }

    function repoDeleteAllBackup(backupId: string): void {
        if (!backupId)
            return;
        Admin.exec([helper, "repo-saves", "delete-all", backupId], Tr.tr("Delete R.E.P.O. full backup"), ok => {
            root.loadRepoSaves();
            if (ok)
                Toaster.toast(Tr.tr("Backup deleted"), backupId, "delete");
        });
    }

    function repoDeleteSaveBackup(saveId: string, backupId: string): void {
        if (!saveId || !backupId)
            return;
        Admin.exec([helper, "repo-saves", "delete", saveId, backupId], Tr.tr("Delete R.E.P.O. save backup"), ok => {
            root.loadRepoSaves();
            if (ok)
                Toaster.toast(Tr.tr("Backup deleted"), backupId, "delete");
        });
    }

    // Game Hub preferences (favorites, hidden games, custom artwork, view mode)
    property var favorites: []
    property var hiddenGames: []
    property var customCovers: ({})
    property var customHeroes: ({})
    property string viewMode: "grid"

    function isFavorite(key: string): bool {
        return !!key && favorites.includes(key);
    }

    function toggleFavorite(key: string): void {
        if (!key)
            return;
        favorites = favorites.includes(key) ? favorites.filter(k => k !== key) : [...favorites, key];
        saveHubState();
    }

    function isHidden(key: string): bool {
        return !!key && hiddenGames.includes(key);
    }

    function toggleHidden(key: string): void {
        if (!key)
            return;
        hiddenGames = hiddenGames.includes(key) ? hiddenGames.filter(k => k !== key) : [...hiddenGames, key];
        saveHubState();
    }

    function coverFor(g: var): string {
        if (!g)
            return "";
        return customCovers[g.key] || g.cover || "";
    }

    function heroFor(g: var): string {
        if (!g)
            return "";
        return customHeroes[g.key] || g.hero || coverFor(g);
    }

    function logoFor(g: var): string {
        return g?.logo ?? "";
    }

    function setCustomCover(key: string, path: string): void {
        if (!key)
            return;
        const next = Object.assign({}, customCovers);
        if (path)
            next[key] = path;
        else
            delete next[key];
        customCovers = next;
        saveHubState();
    }

    function setCustomHero(key: string, path: string): void {
        if (!key)
            return;
        const next = Object.assign({}, customHeroes);
        if (path)
            next[key] = path;
        else
            delete next[key];
        customHeroes = next;
        saveHubState();
    }

    function setViewMode(mode: string): void {
        if (mode !== "grid" && mode !== "list")
            return;
        viewMode = mode;
        saveHubState();
    }

    function saveHubState(): void {
        hubStateFile.setText(JSON.stringify({
            favorites,
            hiddenGames,
            customCovers,
            customHeroes,
            viewMode
        }));
    }

    FileView {
        id: hubStateFile

        path: `${Paths.state}/gamehub.json`
        printErrors: false
        onLoaded: {
            try {
                const d = JSON.parse(text()) ?? {};
                root.favorites = Array.isArray(d.favorites) ? d.favorites : [];
                root.hiddenGames = Array.isArray(d.hiddenGames) ? d.hiddenGames : [];
                root.customCovers = d.customCovers && typeof d.customCovers === "object" ? d.customCovers : ({});
                root.customHeroes = d.customHeroes && typeof d.customHeroes === "object" ? d.customHeroes : ({});
                if (d.viewMode === "grid" || d.viewMode === "list")
                    root.viewMode = d.viewMode;
            } catch (e) {}
        }
    }

    Process {
        id: libProc

        command: [root.helper, "library"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(text);
                    // (the same games again: the rows stay, a finger on one too)
                    const games = JSON.stringify(d.games ?? []);
                    if (games !== root._gamesText) {
                        root._gamesText = games;
                        root.games = d.games ?? [];
                    }
                    root.launchers = d.launchers ?? {};
                    root.stamp = d.stamp ?? "";
                    root.loaded = true;
                    // (the launchers may be as they were: what waited from before a restart is looked at too)
                    if (root.waiting)
                        root.flushPending();
                } catch (e) {
                    console.warn("games: the library can't be read:", e);
                }
            }
        }
    }

    Process {
        id: stampProc

        command: [root.helper, "library-stamp"]
        stdout: StdioCollector {
            onStreamFinished: {
                if (text.trim() && text.trim() !== root.stamp)
                    root.load();
            }
        }
    }

    Process {
        id: envProc

        command: [root.helper, "env"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.globalEnv = JSON.parse(text).values ?? {};
                } catch (e) {}
            }
        }
    }

    Process {
        id: repoSavesProc

        command: [root.helper, "repo-saves", "list"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(text);
                    if (d && typeof d === "object")
                        root.repoSaves = d;
                } catch (e) {}
                root.repoSavesLoaded = true;
            }
        }
    }
}
