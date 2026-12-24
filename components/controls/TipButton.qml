import QtQuick
import qs.services

// An icon button with a tooltip (`tip`, optionally with its shortcut): under the pointer, or while a
// finger holds it (letting go then does nothing)
IconButton {
    id: root

    property string tip
    property string keys
    property int tipSide: Tip.Below

    objectName: `btn:${icon}`
    type: IconButton.Text
    holdable: tip !== ""

    Timer {
        id: delay

        interval: 450
        running: root.hovered && root.tip !== ""
    }

    Tip {
        target: root
        side: root.tipSide
        text: root.keys !== "" && !root.stateLayer.byTouch ? `${root.tip}  (${root.keys})` : root.tip
        shown: root.held || (root.hovered && !root.stateLayer.byTouch && !delay.running && !root.pressed)
    }
}
