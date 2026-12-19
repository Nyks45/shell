pragma Singleton

import QtQuick
import Quickshell
import Caelestia
import qs.utils

// Whether there's a profile picture (the shell's face file): the terminal widget shows it
Singleton {
    id: root

    readonly property bool hasAvatar: CUtils.fileExists(Paths.face)
}
