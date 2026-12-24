pragma ComponentBehavior: Bound

import QtQuick
import M3Shapes
import Caelestia.I18n
import qs.services

Item {
    id: root

    required property Pam pam
    property bool unlocking: false

    property real t: 0
    // The eye: what was typed, until it's sent or taken back
    property bool shown: false

    readonly property int typed: pam.buffer.length
    readonly property bool typing: typed > 0
    readonly property bool checking: pam.passwd.active
    readonly property bool howdyFailed: !typing && !checking && !pam.howdy.active && (pam.howdy.state === Pam.Failed || pam.howdy.state === Pam.Error || pam.howdy.state === Pam.MaxTries)
    readonly property bool failed: !typing && !checking && (pam.state === Pam.Failed || pam.state === Pam.Error || pam.state === Pam.MaxTries || pam.lockMessage !== "" || howdyFailed)
    readonly property string failMessage: {
        if (pam.lockMessage)
            return pam.lockMessage;
        if (pam.state === Pam.MaxTries)
            return Tr.tr("Too many attempts");
        if (pam.state === Pam.Error)
            return Tr.tr("Authentication error");
        if (pam.state === Pam.Failed)
            return Tr.tr("Wrong password");
        if (pam.howdy.state === Pam.MaxTries)
            return Tr.tr("Face unlock limit reached");
        if (pam.howdy.state === Pam.Error)
            return Tr.tr("Face unlock unavailable");
        if (pam.howdy.state === Pam.Failed)
            return Tr.tr("Face not recognised — tap or Enter to retry");
        return "";
    }
    readonly property string promptText: {
        if (failed && failMessage !== "")
            return failMessage;
        if (Hypr.capsLock)
            return Tr.tr("Caps Lock is on");
        if (pam.howdy.active)
            return Tr.tr("Looking for face...");
        if (pam.fprint.active)
            return Tr.tr("Touch sensor or type password");
        if (pam.cameraOff)
            return Tr.tr("Enter password · camera off (F10)");
        return Tr.tr("Enter password");
    }
    readonly property var dotShapes: [
        MaterialShape.Cookie6Sided,
        MaterialShape.Clover4Leaf,
        MaterialShape.Flower,
        MaterialShape.Cookie9Sided,
        MaterialShape.Pentagon,
        MaterialShape.Sunny
    ]
    readonly property var dotColors: [
        LockTheme.colors.primary,
        LockTheme.colors.tertiary,
        LockTheme.colors.secondary
    ]

    function submit(): void {
        if (pam.passwd.active || root.unlocking)
            return;
        if (pam.buffer.length > 0) {
            pam.passwd.start();
        } else if (pam.howdy.canAttempt && !pam.howdy.active) {
            pam.howdy.start();
        }
    }

    function syncDots(): void {
        // As many shapes as fit the field (15px + 4px gap each, plus the caret), never more than dotMax
        const fit = Math.floor((dotArea.width - 7 + 4) / 19);
        const cap = Math.max(1, Math.min(LockTheme.lock.dotMax, dotArea.width > 0 ? fit : LockTheme.lock.dotMax));
        if (root.typed <= 0) {
            dotModel.clear();
            return;
        }
        // Taken back: from the end; the ones before that had moved out come in again
        while (dotModel.count > 0 && (dotModel.count > cap || dotModel.get(dotModel.count - 1).glyphIdx >= root.typed))
            dotModel.remove(dotModel.count - 1);
        while (dotModel.count > 0 && dotModel.count < cap && dotModel.get(0).glyphIdx > 0)
            dotModel.insert(0, {
                glyphIdx: dotModel.get(0).glyphIdx - 1
            });
        const startIdx = Math.max(dotModel.count > 0 ? dotModel.get(dotModel.count - 1).glyphIdx + 1 : 0, root.typed - cap);
        for (let idx = startIdx; idx < root.typed; idx++) {
            if (dotModel.count >= cap)
                dotModel.remove(0);
            dotModel.append({
                glyphIdx: idx
            });
        }
    }

    onTypedChanged: {
        syncDots();
        if (typed === 0)
            shown = false;
    }
    Component.onCompleted: syncDots()

    ListModel {
        id: dotModel
    }

    GlassRect {
        anchors.fill: parent
        radius: height / 2
        fill: LockTheme.colors.surfaceContainerHigh
        tint: LockTheme.lock.surfaceTint
        light: 0
    }

    FrameAnimation {
        running: root.typing && root.visible
        onTriggered: root.t += frameTime
    }

    Rectangle {
        anchors.fill: parent
        radius: height / 2
        color: "transparent"
        border.width: 1.5
        border.color: root.failed
            ? LockTheme.colors.errorColor
            : (root.typing || root.checking ? Qt.alpha(LockTheme.colors.primary, 0.7) : Qt.alpha(LockTheme.colors.textOnSurface, 0.06))

        Behavior on border.color {
            ColorAnimation {
                duration: LockTheme.anim.fast
            }
        }
    }

    Item {
        id: lockBox

        x: 6
        anchors.verticalCenter: parent.verticalCenter
        width: parent.height - 12
        height: width

        MaterialShape {
            id: lockShape

            anchors.fill: parent
            shape: root.failed ? MaterialShape.Pentagon
                : root.unlocking ? MaterialShape.Sunny
                : root.checking ? MaterialShape.Clover4Leaf
                : root.typing ? MaterialShape.Cookie12Sided
                : MaterialShape.Cookie9Sided
            color: root.failed ? Qt.alpha(LockTheme.colors.errorColor, 0.28) : Qt.alpha(LockTheme.colors.primary, 0.28)
            animationDuration: LockTheme.anim.slow

            RotationAnimation on rotation {
                from: 0
                to: 360
                duration: 2400
                loops: Animation.Infinite
                running: root.checking || root.unlocking
            }
        }

        Text {
            anchors.centerIn: parent
            anchors.verticalCenterOffset: 1
            text: root.failed ? "lock_reset" : root.unlocking ? "lock_open" : "lock"
            font.family: LockTheme.font.icons
            font.pixelSize: 21
            color: root.failed ? LockTheme.colors.errorColor : LockTheme.colors.primary
        }
    }

    Item {
        id: dotArea

        anchors.left: lockBox.right
        anchors.leftMargin: 10
        anchors.right: extras.left
        anchors.rightMargin: 10
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        clip: true
        onWidthChanged: root.syncDots()

        Text {
            anchors.centerIn: parent
            anchors.verticalCenterOffset: 1
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
            visible: !root.typing && !root.checking
            text: root.promptText
            font.family: LockTheme.font.family
            font.pixelSize: LockTheme.font.large
            font.weight: Font.Medium
            color: root.failed ? LockTheme.colors.errorColor : Qt.alpha(LockTheme.colors.textOnSurface, 0.55)
        }

        // (the end of it: that's where one is typing)
        Text {
            anchors.centerIn: parent
            anchors.verticalCenterOffset: 1
            width: Math.min(implicitWidth, parent.width)
            visible: root.shown && root.typing && !root.checking
            text: visible ? root.pam.buffer : ""
            textFormat: Text.PlainText
            elide: Text.ElideLeft
            font.family: LockTheme.font.family
            font.pixelSize: LockTheme.font.large
            font.weight: Font.Medium
            color: LockTheme.colors.textOnSurface
        }

        Row {
            anchors.centerIn: parent
            spacing: 4
            visible: (root.typing && !root.shown) || root.checking

            SequentialAnimation on opacity {
                loops: Animation.Infinite
                running: root.checking
                NumberAnimation {
                    to: 0.4
                    duration: 380
                    easing.type: Easing.InOutSine
                }
                NumberAnimation {
                    to: 1
                    duration: 380
                    easing.type: Easing.InOutSine
                }
            }

            Repeater {
                model: dotModel

                Item {
                    id: piece

                    required property int index
                    required property int glyphIdx

                    property real targetW: 15
                    property real enterRot: -60

                    width: 0
                    height: 20
                    scale: 0
                    opacity: 0

                    Component.onCompleted: enterAnim.start()

                    ParallelAnimation {
                        id: enterAnim

                        NumberAnimation {
                            target: piece
                            property: "width"
                            from: 0
                            to: piece.targetW
                            duration: 220
                            easing.type: Easing.OutCubic
                        }
                        NumberAnimation {
                            target: piece
                            property: "scale"
                            from: 0
                            to: 1
                            duration: 220
                            easing.type: Easing.OutBack
                            easing.overshoot: 1.35
                        }
                        NumberAnimation {
                            target: piece
                            property: "opacity"
                            from: 0
                            to: 1
                            duration: 180
                            easing.type: Easing.OutCubic
                        }
                        NumberAnimation {
                            target: piece
                            property: "enterRot"
                            from: -60
                            to: 0
                            duration: 220
                            easing.type: Easing.OutCubic
                        }
                    }

                    MaterialShape {
                        id: shapeItem

                        anchors.centerIn: parent
                        anchors.verticalCenterOffset: Math.sin(root.t * 3.0 + piece.index * 0.7) * 1.5
                        width: 15
                        height: 15
                        implicitSize: 15
                        rotation: piece.enterRot + Math.sin(root.t * 1.8 + piece.index * 0.5) * 12
                        shape: root.dotShapes[piece.glyphIdx % root.dotShapes.length]
                        color: root.dotColors[piece.glyphIdx % root.dotColors.length]
                    }
                }
            }

            Rectangle {
                width: 3
                height: 20
                radius: 1.5
                color: LockTheme.colors.primary
                visible: !root.checking

                SequentialAnimation on opacity {
                    loops: Animation.Infinite
                    running: (root.typing && !root.checking) && root.visible
                    NumberAnimation {
                        to: 0
                        duration: 500
                    }
                    NumberAnimation {
                        to: 1
                        duration: 500
                    }
                }
            }
        }
    }

    // Caps Lock, the layout if there are several, and the eye
    Row {
        id: extras

        anchors.right: button.left
        anchors.rightMargin: 2
        anchors.verticalCenter: parent.verticalCenter
        spacing: 4

        Text {
            anchors.verticalCenter: parent.verticalCenter
            visible: Hypr.capsLock && root.typing
            text: "keyboard_capslock"
            font.family: LockTheme.font.icons
            font.pixelSize: 21
            color: LockTheme.colors.errorColor
        }

        Text {
            anchors.verticalCenter: parent.verticalCenter
            visible: Hypr.severalLayouts
            text: Hypr.kbLayout.toUpperCase()
            font.family: LockTheme.font.family
            font.pixelSize: LockTheme.font.small
            font.weight: Font.DemiBold
            color: Qt.alpha(LockTheme.colors.textOnSurface, 0.55)
        }

        Item {
            anchors.verticalCenter: parent.verticalCenter
            visible: root.typing && !root.checking && !root.unlocking
            width: 34
            height: root.height

            Text {
                anchors.centerIn: parent
                text: root.shown ? "visibility_off" : "visibility"
                font.family: LockTheme.font.icons
                font.pixelSize: 21
                color: Qt.alpha(LockTheme.colors.textOnSurface, eyeArea.containsMouse ? 0.9 : 0.55)
            }

            MouseArea {
                id: eyeArea

                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.shown = !root.shown
            }
        }
    }

    Item {
        id: button

        anchors.right: parent.right
        anchors.rightMargin: 6
        anchors.verticalCenter: parent.verticalCenter
        width: parent.height - 12
        height: width
        scale: sendArea.pressed ? 0.88 : sendArea.containsMouse ? 1.06 : 1

        Behavior on scale {
            NumberAnimation {
                duration: LockTheme.anim.fast
                easing.type: Easing.OutCubic
            }
        }

        MaterialShape {
            anchors.fill: parent
            visible: !root.checking
            shape: root.typing ? MaterialShape.Cookie9Sided : MaterialShape.Circle
            color: root.typing ? LockTheme.colors.primary : Qt.alpha(LockTheme.colors.textOnSurface, 0.08)
            animationDuration: LockTheme.anim.slow

            Behavior on color {
                ColorAnimation {
                    duration: LockTheme.anim.fast
                }
            }
        }

        Text {
            anchors.centerIn: parent
            visible: !root.checking
            text: "arrow_forward"
            font.family: LockTheme.font.icons
            font.pixelSize: 22
            color: root.typing ? LockTheme.colors.textOnPrimary : Qt.alpha(LockTheme.colors.textOnSurface, 0.4)
        }

        MouseArea {
            id: sendArea

            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.submit()
        }

        LoadingIndicator {
            anchors.centerIn: parent
            width: parent.width
            height: width
            contained: false
            running: root.checking
            visible: running
        }
    }
}
