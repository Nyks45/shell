pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import Caelestia
import Caelestia.I18n
import Caelestia.Services
import qs.services
import qs.utils

// The day at the laptop: how long each app was in front (not while you're away), focus sessions,
// and a word when it's time for a break. Kept on this laptop for two weeks. It counts when the
// window in front changes; no clock runs for it but the one to the next break.
Singleton {
    id: root

    // Minutes at a stretch before a break is due; 0: no reminders
    readonly property int breakEvery: Laptop.saved.breakEvery ?? 0
    readonly property bool eveningNote: Laptop.saved.dayNote ?? false

    // "yyyy-MM-dd" -> { total, apps: { name: s }, sessions, focus } in seconds
    property var days: ({})
    property bool loaded
    // What's in front, since when (0: away)
    property string app
    property double from: 0
    // The present stretch without a break began
    property double stretchFrom: Date.now()

    function key(at: double): string {
        return Qt.formatDate(new Date(at), "yyyy-MM-dd");
    }

    function day(k: string): var {
        return days[k] ?? {
            total: 0,
            apps: {},
            sessions: 0,
            focus: 0
        };
    }

    function count(until: double): void {
        if (from > 0 && app && until > from) {
            const s = (until - from) / 1000;
            // (longer than half a day in one go: it slept in between)
            if (s < 43200) {
                const k = key(from);
                const d = day(k);
                d.total += s;
                d.apps[app] = (d.apps[app] ?? 0) + s;
                days[k] = d;
                saveSoon.start();
            }
        }
        from = until;
    }

    function changed(): void {
        const now = Date.now();
        const t = Hyprland.activeToplevel;
        const entry = t ? TaskbarApps.lookupEntry(t.lastIpcObject?.class ?? "") : null;
        const name = t ? entry?.name ?? t.lastIpcObject?.class ?? "" : "";
        if (name === app && from > 0)
            return;
        if (away.isIdle)
            return;
        count(now);
        app = name;
    }

    // A focus session ended after so many minutes
    function noteFocus(minutes: real): void {
        const k = key(Date.now());
        const d = day(k);
        d.sessions++;
        d.focus += minutes * 60;
        days[k] = d;
        saveSoon.start();
    }

    // { total, top: [[name, s]...], sessions, focus } of today, or of a day before it
    function summary(ago: int): var {
        const d = day(key(Date.now() - ago * 86400000));
        // (with what's in front right now, not yet counted; looked at, never changed, here)
        const running = ago === 0 && from > 0 && app ? Math.max(0, Date.now() - from) / 1000 : 0;
        const apps = Object.assign({}, d.apps);
        if (running > 0)
            apps[app] = (apps[app] ?? 0) + running;
        return {
            total: d.total + running,
            top: Object.entries(apps).sort((a, b) => b[1] - a[1]).slice(0, 3),
            sessions: d.sessions,
            focus: d.focus
        };
    }

    function summaryText(ago: int): string {
        const s = summary(ago);
        if (s.total < 60)
            return "";
        const parts = s.top.filter(t => t[1] >= 60).map(t => `${t[0]} ${BatteryUse.duration(t[1])}`);
        if (s.sessions > 0)
            parts.push(Tr.tr("focused %1").arg(BatteryUse.duration(s.focus)));
        return parts.join(" · ");
    }

    Connections {
        function onActiveToplevelChanged(): void {
            root.changed();
        }

        target: Hyprland
    }

    Connections {
        function onCompleted(minutes: real): void {
            root.noteFocus(minutes);
        }

        target: FocusTimer
    }

    // Asleep isn't in use, and isn't work either
    property double sleptAt: 0

    Connections {
        function onAboutToSleep(): void {
            const now = Date.now();
            if (root.from > 0)
                root.count(now);
            root.from = 0;
            root.sleptAt = now;
            breakTimer.stop();
        }

        function onResumed(): void {
            const now = Date.now();
            if (!away.isIdle)
                root.from = now;
            root.changed();
            if (root.sleptAt > 0 && now - root.sleptAt > 300000)
                root.stretchFrom = now;
            else
                root.plan();
            root.sleptAt = 0;
            // (nine o'clock passed asleep: now)
            if (noteTimer.at > 0 && noteTimer.at <= now)
                root.showNote();
            root.planNote();
        }

        target: SessionManager
    }

    // Two minutes without input: away. A film counts as using it, but also as no work: no break is due
    IdleMonitor {
        id: away

        timeout: 120
        respectInhibitors: true
        onIsIdleChanged: {
            const now = Date.now();
            if (isIdle) {
                root.count(now - 120000);
                root.from = 0;
                breakTimer.stop();
            } else {
                root.from = now;
                root.changed();
                root.plan();
            }
        }
    }

    // Five minutes away is a break
    IdleMonitor {
        id: rested

        timeout: 300
        respectInhibitors: false
        onIsIdleChanged: if (!isIdle)
            root.stretchFrom = Date.now()
    }

    onStretchFromChanged: plan()
    onBreakEveryChanged: plan()

    function plan(): void {
        breakTimer.stop();
        if (breakEvery <= 0)
            return;
        breakTimer.interval = Math.max(1000, stretchFrom + breakEvery * 60000 - Date.now());
        breakTimer.start();
    }

    Timer {
        id: breakTimer

        onTriggered: {
            const stretch = (Date.now() - root.stretchFrom) / 60000;
            // (slept meanwhile, a focus session, do not disturb, something fullscreen: later)
            if (stretch > root.breakEvery * 4)
                root.stretchFrom = Date.now();
            else if (Notifs.effectiveDnd || Hyprland.activeToplevel?.lastIpcObject?.fullscreen === 2) {
                interval = 300000;
                restart();
            } else {
                Toaster.toast(Tr.tr("Time for a short break"), Tr.tr("%1 at it without one. Look into the distance, stretch, have some water").arg(BatteryUse.duration(stretch * 60)), "self_improvement");
                interval = 900000;
                restart();
            }
        }
    }

    // The evening's note, at nine
    function planNote(): void {
        noteTimer.stop();
        noteTimer.at = 0;
        if (!eveningNote || !loaded)
            return;
        const d = new Date();
        d.setHours(21, 0, 0, 0);
        if (d.getTime() <= Date.now())
            d.setDate(d.getDate() + 1);
        noteTimer.at = d.getTime();
        noteTimer.interval = Math.max(1000, noteTimer.at - Date.now());
        noteTimer.start();
    }

    function showNote(): void {
        const text = summaryText(0);
        if (text)
            Toaster.toast(Tr.tr("Today: %1").arg(BatteryUse.duration(summary(0).total)), text, "today");
    }

    onEveningNoteChanged: planNote()
    onLoadedChanged: planNote()

    Timer {
        id: noteTimer

        property double at: 0

        onTriggered: {
            root.showNote();
            root.planNote();
        }
    }

    Timer {
        id: saveSoon

        interval: 30000
        onTriggered: {
            const keep = {};
            for (const k of Object.keys(root.days).sort().slice(-14))
                keep[k] = root.days[k];
            root.days = keep;
            file.setText(JSON.stringify(keep) + "\n");
        }
    }

    FileView {
        id: file

        path: `${Paths.state}/day-use.json`
        printErrors: false
        onLoaded: {
            try {
                const d = JSON.parse(text());
                if (d && typeof d === "object" && !root.loaded)
                    root.days = d;
            } catch (e) {}
            root.loaded = true;
            root.changed();
        }
        onLoadFailed: {
            root.loaded = true;
            root.changed();
        }
    }
}
