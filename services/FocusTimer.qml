pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.I18n
import qs.components.misc
import qs.services

// A focus session: popups stay silent (Notifs.effectiveDnd) and the pill counts the minutes down,
// then a sound and a toast say it's over and how many notifications waited. It wakes once a minute,
// and only while a session runs.
Singleton {
    id: root

    readonly property bool running: props.end > 0
    // Whole minutes left, the running one included
    property int left
    // Popups are held back (from a moment after the start, so its own message still shows)
    property bool quiet
    property int missed
    // This session's length in minutes, and one that ran to its end
    property int length

    signal completed(minutes: real)

    function start(minutes: int): void {
        missed = 0;
        length = minutes;
        props.end = Date.now() + minutes * 60000;
        quietDelay.restart();
        tick();
        Toaster.toast(Tr.tr("Focus: %1 minutes").arg(minutes), Tr.tr("Notifications wait silently until it ends"), "timer");
    }

    function stop(): void {
        props.end = 0;
        left = 0;
        quietDelay.stop();
        quiet = false;
        clock.stop();
    }

    function toggle(): void {
        if (running)
            stop();
        else
            start(NotifRules.focusMinutes);
    }

    function tick(): void {
        if (!running)
            return;
        const ms = props.end - Date.now();
        if (ms <= 0) {
            finish();
            return;
        }
        left = Math.ceil(ms / 60000);
        // To the moment the number changes (never early: a little after it)
        clock.interval = ms - (left - 1) * 60000 + 50;
        clock.restart();
    }

    function finish(): void {
        const n = missed;
        stop();
        completed(length > 0 ? length : NotifRules.focusMinutes);
        if (NotifRules.focusSound)
            NotifRules.play("/usr/share/sounds/freedesktop/stereo/complete.oga");
        Toaster.toast(Tr.tr("Focus session done"), n === 0 ? Tr.tr("Nothing came in. Time for a break") : n === 1 ? Tr.tr("1 notification is waiting. Time for a break") : Tr.tr("%1 notifications are waiting. Time for a break").arg(n), "timer");
    }

    // (Kept over a reload of the shell)
    PersistentProperties {
        id: props

        property real end: 0

        reloadableId: "focusTimer"
        onLoaded: {
            root.tick();
            root.quiet = root.running;
        }
    }

    Timer {
        id: quietDelay

        interval: 2000
        onTriggered: root.quiet = root.running
    }

    Timer {
        id: clock

        onTriggered: root.tick()
    }

    // qmllint disable unresolved-type
    CustomShortcut {
        // qmllint enable unresolved-type
        name: "focusTimer"
        description: "Start or stop a focus session"
        onPressed: root.toggle()
    }

    IpcHandler {
        // qs -c caelestia ipc call focus start 25
        function start(minutes: int): void {
            root.start(Math.max(1, Math.min(600, minutes)));
        }

        function stop(): void {
            root.stop();
        }

        function toggle(): void {
            root.toggle();
        }

        function left(): int {
            return root.left;
        }

        target: "focus"
    }
}
