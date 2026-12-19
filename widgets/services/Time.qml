pragma Singleton

import QtQuick
import Quickshell
import Caelestia.I18n
import qs.services as Shell

Singleton {
    id: root

    // The shell's own clock setting (Settings › Time & language)
    readonly property bool use24h: !Units.twelveHourClock

    readonly property date now: Shell.Time.minuteDate
    readonly property string time: Qt.formatDateTime(now, use24h ? "HH:mm" : "h:mm AP")
    readonly property string date: now.toLocaleString(Qt.locale("en_US"), "ddd, MMM d")
}
