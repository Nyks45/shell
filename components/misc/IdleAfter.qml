pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Wayland

// Nothing touched for `after` seconds. Like Quickshell's IdleMonitor, but its delay can change while it
// runs: there a changed one may never fire again (its new timer can land on the old one's address, and it
// goes on listening to the old one), so here a change makes a new monitor.
Scope {
    id: root

    property bool on: true
    property int after
    property bool respectInhibitors: true
    readonly property bool isIdle: made.instances[0]?.isIdle ?? false

    Variants {
        id: made

        model: root.on ? [`${root.after} ${root.respectInhibitors}`] : []

        IdleMonitor {
            required property string modelData

            timeout: parseInt(modelData)
            respectInhibitors: modelData.endsWith("true")
        }
    }
}
