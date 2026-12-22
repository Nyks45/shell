pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Services.Mpris
import Quickshell.Services.Pipewire
import Caelestia
import Caelestia.I18n
import Caelestia.State
import qs.services

// A call: an app that listens to the microphone and plays sound at the same time. While it lasts,
// music pauses, popups wait (Notifs.effectiveDnd) and the laptop stays awake; afterwards all is as
// it was. Nothing is recorded or listened to here: it's only seen that the app has both open.
Singleton {
    id: root

    readonly property bool enabled: Laptop.saved.callMode ?? true
    // The app in a call, "" without one
    readonly property string app: {
        for (const mic of Audio.recordingStreams) {
            const p = mic.properties ?? {};
            const name = p["application.name"] ?? mic.name ?? "";
            const binary = p["application.process.binary"] ?? "";
            // Recorders and music makers aren't calls
            if (/obs|record|audacity|tenacity|ardour|reaper|easyeffects|carla|cava/i.test(`${name} ${binary}`))
                continue;
            const both = Audio.streams.some(s => {
                const q = s.properties ?? {};
                return (p["application.process.id"] && q["application.process.id"] === p["application.process.id"]) || (binary && q["application.process.binary"] === binary) || (name && q["application.name"] === name);
            });
            if (both)
                return name || binary;
        }
        return "";
    }
    property bool active
    property bool told
    // What it changed, to put back
    property list<MprisPlayer> paused: []
    property bool keptAwake

    onAppChanged: settle.restart()
    onEnabledChanged: settle.restart()

    // (a page trying the microphone, or a call reconnecting, is no change)
    Timer {
        id: settle

        interval: root.active ? 6000 : 4000
        onTriggered: {
            const call = root.enabled && root.app !== "";
            if (call !== root.active)
                call ? root.begin() : root.end();
        }
    }

    function begin(): void {
        const caller = AppControls.norm(app);
        const music = Players.list.filter(p => p.isPlaying && p.canPause && AppControls.norm(Players.getIdentity(p)) !== caller);
        if (Quickshell.env("CAELESTIA_TEST_SHELL")) {
            // (the hidden test session sees the real session's players)
            console.log("call mode: begin,", app, "- would pause", music.length);
        } else {
            for (const p of music)
                p.pause();
            paused = music;
        }
        if (!told) {
            told = true;
            Toaster.toast(Tr.tr("Call mode"), music.length ? Tr.tr("Music is paused and notifications wait until your call ends") : Tr.tr("Notifications wait until your call ends"), "call");
        }
        active = true;
        if (!RuntimeState.inhibitIdle) {
            keptAwake = true;
            RuntimeState.inhibitIdle = true;
        }
    }

    function end(): void {
        active = false;
        if (keptAwake)
            RuntimeState.inhibitIdle = false;
        keptAwake = false;
        // Only what still stands as it was left
        for (const p of paused)
            if (Players.list.includes(p) && p.playbackState === MprisPlaybackState.Paused)
                p.play();
        paused = [];
        if (Quickshell.env("CAELESTIA_TEST_SHELL"))
            console.log("call mode: end");
    }
}
