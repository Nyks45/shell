pragma Singleton

import QtQuick
import Quickshell
import Caelestia.I18n
import Caelestia.Services
import qs.services

Singleton {
    id: root

    property bool enabled: true
    // Off and on again: the clocks' own timers stand still during sleep
    property bool setAnew
    property int secondsUsers: 0
    readonly property date date: minuteClock.date
    readonly property date minuteDate: minuteClock.date
    readonly property int hours: minuteClock.hours
    readonly property int minutes: minuteClock.minutes
    readonly property int seconds: clock.enabled ? clock.seconds : 0

    readonly property string timeStr: formatMinute(Units.twelveHourClock ? "hh:mm:A" : "hh:mm")
    readonly property list<string> timeComponents: timeStr.split(":")
    readonly property string hourStr: timeComponents[0] ?? ""
    readonly property string minuteStr: timeComponents[1] ?? ""
    readonly property string amPmStr: timeComponents[2] ?? ""

    function format(fmt: string): string {
        return Qt.formatDateTime(minuteClock.date, fmt);
    }

    function formatMinute(fmt: string): string {
        return Qt.formatDateTime(minuteClock.date, fmt);
    }

    Connections {
        function onResumed(): void {
            root.setAnew = true;
            root.setAnew = false;
        }

        target: SessionManager
    }

    SystemClock {
        id: clock

        enabled: minuteClock.enabled && root.secondsUsers > 0
        precision: SystemClock.Seconds
    }

    SystemClock {
        id: minuteClock

        enabled: root.enabled && !root.setAnew
        precision: SystemClock.Minutes
    }
}
