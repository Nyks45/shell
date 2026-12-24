pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import Quickshell.Services.Mpris
import Caelestia.I18n
import qs.services
import qs.utils

// The island's music: Spotify's library (caelestia-spotify: playlists, liked songs, recent) and
// playing it in the Spotify app, which is started hidden (a special workspace) when it isn't
// running. The last track played is remembered, so it shows (and plays) while Spotify is closed.
Singleton {
    id: root

    readonly property string helper: `${Paths.libdir}/caelestia-spotify`
    readonly property MprisPlayer spotify: Players.list.find(p => (p.identity ?? "").toLowerCase().includes("spotify")) ?? null

    property bool loggedIn
    property bool offline // (a login is kept, but Spotify can't be asked)
    property real recentAt
    property string user
    property bool loading
    property string error
    property var playlists: []
    property var recent: []
    // The playlist opened in the library: {id, name, context, tracks}
    property var openList: null

    // A search: its text and the results (songs, artists, albums, playlists in one list)
    property string query
    property var results: []
    property bool searching

    // The last thing played (any player), kept in the state dir
    property var last: null

    // Waiting for Spotify to start, to play this
    property string pendingUri
    // Spotify started by the shell to play: its window is never seen. It opens on a hidden
    // workspace (only while it starts: closing it earlier makes Spotify show it again) and, once
    // playing, is closed to the tray (Spotify's "minimize to tray": it keeps running there). Its
    // tray's "Show Spotify" then opens it normally, on the current workspace.
    readonly property string holdWs: "special:caelestia-hold"
    property bool hideNext

    // A named window rule, on only while the shell has Spotify play without its window being
    // open (starting it, or from its tray, where playing makes Spotify show its window): its window
    // opens there unfocused and cannot activate/warp the cursor while hidden
    function holdSpotify(on: bool): void {
        if (on)
            releaseHold.stop();
        // (twice: the music_player tag's rules run last, e.g. a "workspace = unset" one keeping
        // Spotify on the current workspace; one matching that tag too comes after them and wins)
        const hold = `workspace = "${holdWs} silent", no_initial_focus = true, no_focus = true, no_anim = true, focus_on_activate = false, suppress_event = "activate activatefocus"`;
        const specs = [
            ["caelestia-spotify-hold", 'class = "^Spotify$"'],
            ["caelestia-spotify-hold-tag", 'tag = "music_player", class = "^Spotify$"'],
            ["caelestia-spotify-hold-title", 'initial_title = "^Spotify( Free)?$"'],
            ["caelestia-spotify-hold-tag-title", 'tag = "music_player", initial_title = "^Spotify( Free)?$"']
        ];
        Hypr.extras.message("eval " + specs.map(([name, m]) => `hl.window_rule({ name = "${name}", enabled = ${on}, match = { ${m} }, ${hold} })`).join("; "));
    }

    // Spotify running with no window of its own shown (in its tray)
    readonly property bool spotifyInTray: !!spotify && !Hyprland.toplevels.values.some(t => /spotify/i.test(t.lastIpcObject?.class ?? "") && t.workspace?.name !== holdWs)

    function heldWindow(): var {
        return Hyprland.toplevels.values.find(t => t.workspace?.name === holdWs && (/spotify/i.test(t.lastIpcObject?.class ?? "") || /^Spotify/.test(t.title ?? ""))) ?? null;
    }

    function showHeldWindow(): void {
        const t = heldWindow();
        holdSpotify(false);
        if (t)
            Hypr.dispatch(`hl.dsp.window.move({ workspace = "${Hypr.activeWsId}", window = "address:0x${t.address}" })`);
    }

    // Its window, if it's in the hidden holding place (never one the user brought up), to the tray
    function closeHeldWindow(): void {
        hideNext = false;
        const t = heldWindow();
        if (t)
            Hypr.dispatch(`hl.dsp.window.close({ window = "address:0x${t.address}" })`);
        releaseHold.restart();
    }

    Timer {
        id: releaseHold

        // (a moment after the close: Spotify may show it again once more while settling)
        interval: 1500
        onTriggered: root.holdSpotify(false)
    }

    Timer {
        id: closeHeld

        // (after the song was handed to it, playLater: Spotify has settled by then)
        interval: 2500
        onTriggered: root.closeHeldWindow()
    }

    function refresh(): void {
        statusProc.running = true;
    }

    function login(): void {
        error = "";
        loginProc.running = true;
    }

    function logout(): void {
        Quickshell.execDetached([helper, "logout"]);
        loggedIn = false;
        playlists = [];
        recent = [];
        recentAt = 0;
        openList = null;
    }

    function loadLibrary(): void {
        if (!loggedIn)
            return;
        listsProc.running = true;
        loadRecent();
    }

    // Played lately: asked again when it is looked at, at most every 3 minutes
    function loadRecent(): void {
        if (!loggedIn || Date.now() - recentAt < 180000)
            return;
        recentAt = Date.now();
        recentProc.running = true;
    }

    // Its page was opened: what couldn't be had before
    function opened(): void {
        if (offline || (loggedIn && playlists.length === 0))
            refresh();
    }

    // The network came up
    Connections {
        function onNetworkChanged(): void {
            if (root.offline)
                onlineAgain.restart();
        }

        target: Nmcli
    }

    Timer {
        id: onlineAgain

        interval: 3000
        onTriggered: root.refresh()
    }

    // Searched as it's typed (a short pause first; the newest search wins)
    function search(text: string): void {
        query = text.trim();
        if (!query) {
            results = [];
            searchDelay.stop();
            return;
        }
        searchDelay.restart();
    }

    Timer {
        id: searchDelay

        interval: 350
        onTriggered: {
            searchProc.running = false;
            searchProc.asked = root.query;
            searchProc.command = [root.helper, "search", root.query];
            searchProc.running = true;
        }
    }

    function openPlaylist(p: var): void {
        openList = {
            id: p.id,
            name: p.name,
            context: "",
            tracks: []
        };
        tracksProc.running = false;
        tracksProc.asked = p.id;
        tracksProc.command = [helper, "tracks", p.id];
        tracksProc.running = true;
    }

    function holdAndCloseSoon(): void {
        holdSpotify(true);
        hideNext = true;
        closeHeld.restart();
    }

    // Play a Spotify URI (a track, a playlist): in the running app, else start it hidden first
    function play(uri: string): void {
        if (!uri)
            return;
        if (spotify) {
            // In its tray: playing would make it show its window, so that one is held hidden
            if (spotifyInTray)
                holdAndCloseSoon();
            spotify.openUri(uri);
            Players.manualActive = spotify;
            return;
        }
        pendingUri = uri;
        // Started for this, so out of sight (see holdWs; launch rules only apply to this first
        // window, so Spotify opened later is a normal window)
        hideNext = true;
        holdSpotify(true);
        Hypr.dispatch(`hl.dsp.exec_cmd("spotify")`);
        pendingTimeout.restart();
    }

    // Play/pause: the active player; nothing playing, the last track (Spotify started hidden)
    function toggle(): void {
        if (Players.active) {
            // Waking Spotify from its tray can open and activate its window; hold it hidden too
            if (Players.active === spotify && spotifyInTray && !Players.active.isPlaying)
                holdAndCloseSoon();
            Players.active.togglePlaying();
        } else if (last?.uri)
            play(last.uri);
        else
            play("spotify:collection:tracks");
    }

    onSpotifyChanged: {
        if (spotify && pendingUri) {
            const uri = pendingUri;
            pendingUri = "";
            // (it takes a moment to accept commands after it appears)
            Qt.callLater(() => playLater.start());
            playLater.uri = uri;
        }
    }

    Timer {
        id: playLater

        property string uri

        interval: 1500
        onTriggered: {
            root.spotify?.openUri(uri);
            if (root.spotify)
                Players.manualActive = root.spotify;
            if (root.hideNext)
                closeHeld.restart();
        }
    }

    Timer {
        id: pendingTimeout

        interval: 30000
        onTriggered: {
            // It never came up as a player (an update, its login page): show what it has to show,
            // and don't hide it the next time it's opened
            if (root.pendingUri)
                root.showHeldWindow();
            root.pendingUri = "";
            root.hideNext = false;
        }
    }

    // Remember what's playing (Spotify's track URI when it's Spotify)
    Connections {
        function onPostTrackChanged(): void {
            root.remember();
        }

        target: Players.active
        ignoreUnknownSignals: true
    }

    function remember(): void {
        const p = Players.active;
        if (!p || !p.trackTitle)
            return;
        const id = String(p.metadata?.["mpris:trackid"] ?? "");
        const uri = id.startsWith("spotify:") ? id : id.includes("/com/spotify/track/") ? "spotify:track:" + id.split("/").pop() : "";
        const next = {
            title: p.trackTitle,
            artist: p.trackArtist,
            art: Players.getArtUrl(p),
            player: Players.getIdentity(p),
            uri: uri
        };
        if (JSON.stringify(next) === JSON.stringify(last))
            return;
        last = next;
        lastFile.setText(JSON.stringify(next));
    }

    Component.onCompleted: refresh()

    FileView {
        id: lastFile

        path: `${Paths.state}/music-last.json`
        printErrors: false
        onLoaded: {
            try {
                root.last = JSON.parse(text());
            } catch (e) {}
        }
    }

    Process {
        id: statusProc

        command: [root.helper, "status"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const s = JSON.parse(text);
                    root.loggedIn = s.loggedIn;
                    root.user = s.user ?? "";
                    root.offline = !!s.offline;
                    if (root.loggedIn && !root.offline && root.playlists.length === 0)
                        root.loadLibrary();
                } catch (e) {}
            }
        }
    }

    Process {
        id: loginProc

        command: [root.helper, "login"]
        stdout: StdioCollector {
            onStreamFinished: root.refresh()
        }
        stderr: StdioCollector {
            onStreamFinished: {
                if (text.trim())
                    root.error = text.trim();
            }
        }
    }

    Process {
        id: listsProc

        command: [root.helper, "playlists"]
        onRunningChanged: root.loading = running
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.playlists = JSON.parse(text);
                } catch (e) {}
            }
        }
        stderr: StdioCollector {
            onStreamFinished: {
                if (text.trim())
                    root.error = text.trim();
            }
        }
    }

    Process {
        id: recentProc

        command: [root.helper, "recent"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.recent = JSON.parse(text);
                } catch (e) {}
            }
        }
    }

    Process {
        id: searchProc

        property string asked

        onRunningChanged: root.searching = running
        stdout: StdioCollector {
            onStreamFinished: {
                if (searchProc.asked !== root.query)
                    return;
                try {
                    const r = JSON.parse(text);
                    // Songs first, then the rest under their own headings
                    const head = (key, title) => r[key]?.length ? [
                        {
                            header: title
                        }
                    ].concat(r[key]) : [];
                    root.results = r.tracks.concat(head("artists", Tr.tr("Artists")), head("albums", Tr.tr("Albums")), head("playlists", Tr.tr("Playlists")));
                } catch (e) {}
            }
        }
    }

    Process {
        id: tracksProc

        property string asked

        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const r = JSON.parse(text);
                    // (closed or another one opened meanwhile)
                    if (root.openList?.id !== tracksProc.asked)
                        return;
                    root.openList = Object.assign({}, root.openList, {
                        context: r.context,
                        tracks: r.tracks,
                        restricted: !!r.restricted,
                        loaded: true
                    });
                } catch (e) {}
            }
        }
    }
}
