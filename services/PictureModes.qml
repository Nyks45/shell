pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Caelestia.I18n
import qs.services

// The picture while an app fills the screen: colours by what it shows (games and films vivid, photos
// as they were made) or as chosen for that app, and dark scenes of films opened up. All of it by the
// display hardware (PanelColours, render:shadow_detail), and only while the app is fullscreen: the
// desktop keeps its own colours.
Singleton {
    id: root

    readonly property bool supported: PanelColours.supported
    // "" (as the desktop), vivid, balanced or natural
    readonly property var kindModes: Object.assign({
        game: "vivid",
        video: "vivid",
        photo: "natural"
    }, Laptop.saved.pictureKinds ?? {})
    // class -> mode, instead of its kind's
    readonly property var appModes: Laptop.saved.pictureApps ?? {}
    // Apps seen fullscreen, the last one first: [{ cls, name, kind }]
    readonly property var apps: Laptop.saved.pictureSeen ?? []
    // How far dark shades open up in films, 0 .. 0.5
    readonly property real shadows: Laptop.saved.filmShadows ?? 0
    // While its slider moves it shows on the whole screen (output name)
    property string preview
    property real previewShadows

    // Output -> the app filling it: { cls, name, kind }
    property var shown: ({})
    readonly property var modes: {
        const out = {};
        for (const [output, app] of Object.entries(shown)) {
            const mode = appModes[app.cls] || kindModes[app.kind];
            if (mode)
                out[output] = mode;
        }
        return out;
    }
    readonly property string shadowOption: {
        const out = {};
        for (const [output, app] of Object.entries(shown))
            if (app.kind === "video" && shadows > 0)
                out[output] = shadows;
        if (preview)
            out[preview] = previewShadows;
        return Object.entries(out).filter(([output]) => !HyprSettings.inHdr(output)).map(([output, v]) => `${output} ${v.toFixed(2)}`).join(";");
    }
    property string sentShadows

    onModesChanged: PanelColours.overrides = modes
    onShadowOptionChanged: sendShadows()
    onSupportedChanged: sendShadows()

    function sendShadows(): void {
        if (!supported || shadowOption === sentShadows)
            return;
        sentShadows = shadowOption;
        HyprSettings.setLive("render:shadow_detail", shadowOption);
    }

    function setKind(kind: string, mode: string): void {
        Laptop.set("pictureKinds", Object.assign({}, Laptop.saved.pictureKinds ?? {}, {
            [kind]: mode
        }));
    }

    function setApp(cls: string, mode: string): void {
        const next = Object.assign({}, appModes);
        if (mode)
            next[cls] = mode;
        else
            delete next[cls];
        Laptop.set("pictureApps", next);
    }

    function setShadows(output: string, value: real): void {
        previewShadows = value;
        preview = output;
        previewEnd.restart();
    }

    function kindOf(cls: string, content: string): string {
        if (["game", "video", "photo"].includes(content))
            return content;
        const c = cls.toLowerCase();
        if (/^steam_app_|^gamescope|\.exe$|minecraft|retroarch|dolphin-emu|pcsx2|rpcs3|ryujinx|cemu|ppsspp|duckstation|^hl2|supertux/.test(c))
            return "game";
        if (/(^|\.)(mpv|vlc|celluloid|haruna|arcadia|totem|showtime|clapper|kodi|stremio|jellyfin.*|plex.*|smplayer|dragonplayer)$/.test(c))
            return "video";
        if (/(^|\.)(imv.*|swayimg|loupe|eog|gwenview|gthumb|geeqie|nomacs|qimgv|feh|shotwell|ristretto|darktable|rawtherapee|digikam|gimp.*|krita|inkscape|pinta|photos)$/.test(c))
            return "photo";
        // A browser fills the screen for what it plays
        const name = AppControls.norm(cls.split(".").pop());
        return Players.list.some(p => p.isPlaying && [p.desktopEntry, p.identity].some(n => {
            const player = AppControls.norm(n);
            return player.length > 2 && (player.includes(name) || name.includes(player));
        })) ? "video" : "other";
    }

    function look(): void {
        const next = {};
        for (const m of Hyprland.monitors.values) {
            const full = m.activeWorkspace?.toplevels.values.find(t => (t.lastIpcObject?.fullscreen ?? 0) > 1)?.lastIpcObject;
            if (!full?.class)
                continue;
            const before = shown[m.name];
            const kind = kindOf(full.class, full.contentType ?? "");
            next[m.name] = {
                cls: full.class,
                name: DesktopEntries.heuristicLookup(full.class)?.name ?? full.class,
                // (a film that's paused is still one)
                kind: kind === "other" && before?.cls === full.class ? before.kind : kind
            };
        }
        if (JSON.stringify(next) === JSON.stringify(shown))
            return;
        shown = next;
        remember.restart();
    }

    // Seen for a while: listed in the settings
    Timer {
        id: remember

        interval: 5000
        onTriggered: {
            const now = Object.values(root.shown);
            const list = [...now, ...root.apps.filter(a => !now.some(n => n.cls === a.cls))].slice(0, 6);
            if (now.length && Laptop.loaded && JSON.stringify(list) !== JSON.stringify(root.apps))
                Laptop.set("pictureSeen", list);
        }
    }

    Timer {
        id: previewEnd

        interval: 2500
        onTriggered: {
            Laptop.set("filmShadows", root.previewShadows);
            root.preview = "";
        }
    }

    // (after Hypr has read the windows anew)
    Timer {
        id: soon

        interval: 60
        onTriggered: root.look()
    }

    readonly property string windows: Hyprland.monitors.values.map(m => `${m.name}:${m.activeWorkspace?.toplevels.values.filter(t => (t.lastIpcObject?.fullscreen ?? 0) > 1).map(t => t.address).join(",")}`).join(";")
    readonly property bool playing: Players.list.some(p => p.isPlaying)

    onWindowsChanged: soon.restart()
    onPlayingChanged: if (Object.keys(shown).length)
        soon.restart()
    Component.onCompleted: soon.restart()

    // The config files know nothing of this
    Connections {
        function onConfigReloaded(): void {
            root.sentShadows = "";
            root.sendShadows();
        }

        target: Hypr
    }
}
