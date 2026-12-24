pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.components.effects
import qs.services

MouseArea {
    id: root

    required property LazyLoader loader
    required property ShellScreen screen

    property bool onClient

    property real realBorderWidth: onClient ? (Hypr.options["general:border_size"] ?? 1) : 2
    property real realRounding: onClient ? (Hypr.options["decoration:rounding"] ?? 0) : 0

    property real ssx
    property real ssy
    // Past a small slip: an area is being drawn. Below that the press is a click or tap on a window
    property bool dragged
    // One picture each time: a double click would take two while the first is being written
    property bool taken

    property real sx: 0
    property real sy: 0
    property real ex: screen.width
    property real ey: screen.height

    property real rsx: Math.min(sx, ex)
    property real rsy: Math.min(sy, ey)
    property real sw: Math.abs(sx - ex)
    property real sh: Math.abs(sy - ey)

    property list<var> clients: {
        const mon = Hypr.monitorFor(screen);
        if (!mon)
            return [];

        const special = mon.lastIpcObject?.specialWorkspace;
        const wsId = special?.name ? special.id : mon.activeWorkspace?.id;
        if (wsId === undefined)
            return [];

        // (a minimized one is still on the workspace, but there is nothing to see of it)
        return Hypr.toplevelsForWs(wsId).filter(t => !t.lastIpcObject?.hidden).sort((a, b) => {
            // Pinned first, then fullscreen, then floating, then any other
            const ac = a?.lastIpcObject;
            const bc = b?.lastIpcObject;
            if (!ac || !bc)
                return !ac - !bc; // Missing IPC last
            return (bc.pinned - ac.pinned) || ((bc.fullscreen !== 0) - (ac.fullscreen !== 0)) || (bc.floating - ac.floating);
        });
    }

    // The part of a window that is on this screen
    function mark(x: real, y: real, w: real, h: real): void {
        onClient = true;
        sx = Math.max(0, x);
        sy = Math.max(0, y);
        ex = Math.min(screen.width, x + w);
        ey = Math.min(screen.height, y + h);
    }

    // Marks the window at that spot; false if there is none
    function checkClientRects(x: real, y: real): bool {
        for (const client of clients) {
            if (!client)
                continue;

            const ipc = client.lastIpcObject;
            if (!ipc?.at || !ipc?.size)
                continue;

            let {
                at: [cx, cy],
                size: [cw, ch]
            } = ipc;
            cx -= screen.x;
            cy -= screen.y;
            if (cx <= x && cy <= y && cx + cw >= x && cy + ch >= y) {
                mark(cx, cy, cw, ch);
                return true;
            }
        }
        return false;
    }

    function wholeScreen(): void {
        onClient = false;
        sx = sy = 0;
        ex = screen.width;
        ey = screen.height;
    }

    function take(): void {
        if (taken || closeAnim.running)
            return;
        taken = true;
        if (root.loader.freeze) {
            save();
        } else {
            overlay.visible = border.visible = touchBar.shown = false;
            adjusting = false;
            screencopy.visible = false;
            screencopy.active = true;
        }
    }

    function save(): void {
        // Where the selection is, not where its frame is on its way there
        const area = Qt.rect(Math.ceil(Math.min(sx, ex)), Math.ceil(Math.min(sy, ey)), Math.floor(Math.abs(sx - ex)), Math.floor(Math.abs(sy - ey)));
        Screenshots.takeArea(screencopy, area, root.loader.textOnly, root.loader.clipboardOnly, () => closeAnim.start());
    }

    // Drawn with a finger, which can't hit the pixel at the first go: the area waits, its corners and
    // edges can be pulled and the inside moved, until "Take it" (or a tap in it)
    property bool adjusting
    property string grip // "l", "tr", "move"...
    property var gripFrom

    function gripAt(x: real, y: real): string {
        const near = 28;
        if (x < rsx - near || x > rsx + sw + near || y < rsy - near || y > rsy + sh + near)
            return "";
        // (a small area: the inside third stays for moving it)
        const mx = Math.min(near, sw / 3);
        const my = Math.min(near, sh / 3);
        const h = x < rsx + mx ? "l" : x > rsx + sw - mx ? "r" : "";
        const v = y < rsy + my ? "t" : y > rsy + sh - my ? "b" : "";
        return v + h || "move";
    }

    function pull(dx: real, dy: real): void {
        const f = gripFrom;
        if (grip === "move") {
            const x = Math.max(0, Math.min(screen.width - f.w, f.x + dx));
            const y = Math.max(0, Math.min(screen.height - f.h, f.y + dy));
            sx = x;
            sy = y;
            ex = x + f.w;
            ey = y + f.h;
            return;
        }
        const least = 8;
        sx = grip.includes("l") ? Math.max(0, Math.min(f.x + f.w - least, f.x + dx)) : f.x;
        ex = grip.includes("r") ? Math.min(screen.width, Math.max(f.x + least, f.x + f.w + dx)) : f.x + f.w;
        sy = grip.includes("t") ? Math.max(0, Math.min(f.y + f.h - least, f.y + dy)) : f.y;
        ey = grip.includes("b") ? Math.min(screen.height, Math.max(f.y + least, f.y + f.h + dy)) : f.y + f.h;
    }

    onClientsChanged: if (!adjusting && !dragged)
        checkClientRects(mouseX, mouseY)

    anchors.fill: parent
    opacity: 0
    hoverEnabled: true
    cursorShape: Qt.CrossCursor

    Component.onCompleted: {
        Hypr.extras.refreshOptions();
        Hyprland.refreshToplevels(); // where the windows are now (a moved one isn't always told)

        // Break binding if frozen
        if (loader.freeze)
            clients = clients;

        opacity = 1;

        const ipc = clients[0]?.lastIpcObject;
        if (ipc?.at && ipc?.size) {
            mark(ipc.at[0] - screen.x, ipc.at[1] - screen.y, ipc.size[0], ipc.size[1]);
        } else {
            sx = screen.width / 2 - 100;
            sy = screen.height / 2 - 100;
            ex = screen.width / 2 + 100;
            ey = screen.height / 2 + 100;
        }
    }

    onPressed: event => {
        ssx = event.x;
        ssy = event.y;
        dragged = false;
        grip = adjusting ? gripAt(ssx, ssy) : "";
        if (grip) {
            gripFrom = {
                x: rsx,
                y: rsy,
                w: sw,
                h: sh
            };
            return;
        }
        adjusting = false;
        // A finger doesn't hover: what it touches is marked now (bare desktop: the whole screen)
        if (!checkClientRects(ssx, ssy) && event.source !== Qt.MouseEventNotSynthesized)
            wholeScreen();
    }

    onReleased: event => {
        if (grip) {
            if (!dragged && grip === "move")
                take(); // (a tap in it)
            grip = "";
            return;
        }
        // A line isn't a picture: nothing is taken, and another area can be drawn
        if (dragged && (Math.abs(sx - ex) < 4 || Math.abs(sy - ey) < 4))
            return;
        if (dragged && event.source !== Qt.MouseEventNotSynthesized)
            adjusting = true;
        else
            take();
    }

    onPositionChanged: event => {
        const x = event.x;
        const y = event.y;

        if (pressed) {
            if (!dragged && Math.hypot(x - ssx, y - ssy) < (event.source === Qt.MouseEventNotSynthesized ? 5 : 14))
                return;
            dragged = true;
            if (grip) {
                pull(x - ssx, y - ssy);
                return;
            }
            onClient = false;
            sx = ssx;
            sy = ssy;
            ex = x;
            ey = y;
        } else if (!adjusting) {
            checkClientRects(x, y);
        }
    }

    focus: true
    Keys.onEscapePressed: closeAnim.start()

    SequentialAnimation {
        id: closeAnim

        PropertyAction {
            target: root.loader
            property: "closing"
            value: true
        }
        ParallelAnimation {
            Anim {
                target: root
                property: "opacity"
                to: 0
                type: Anim.StandardLarge
            }
            Anim {
                target: root
                properties: "rsx,rsy"
                to: 0
            }
            Anim {
                target: root
                property: "sw"
                to: root.screen.width
            }
            Anim {
                target: root
                property: "sh"
                to: root.screen.height
            }
        }
        PropertyAction {
            target: root.loader
            property: "activeAsync"
            value: false
        }
    }

    Process {
        running: true
        command: ["hyprctl", "cursorpos", "-j"]
        stdout: StdioCollector {
            onStreamFinished: {
                const pos = JSON.parse(text);
                root.checkClientRects(pos.x - root.screen.x, pos.y - root.screen.y);
            }
        }
    }

    Loader {
        id: screencopy

        asynchronous: true
        anchors.fill: parent

        active: root.loader.freeze

        sourceComponent: ScreencopyView {
            captureSource: root.screen

            onHasContentChanged: {
                if (hasContent && !root.loader.freeze) {
                    overlay.visible = border.visible = touchBar.shown = true;
                    root.save();
                }
            }
        }
    }

    StyledRect {
        id: overlay

        anchors.fill: parent
        color: Colours.palette.m3secondaryContainer
        opacity: 0.3

        layer.enabled: true
        layer.effect: Mask {
            maskSource: selectionWrapper
            maskInverted: true
        }
    }

    Item {
        id: selectionWrapper

        anchors.fill: parent
        layer.enabled: true
        visible: false

        Rectangle {
            id: selectionRect

            radius: root.realRounding
            x: root.rsx
            y: root.rsy
            implicitWidth: root.sw
            implicitHeight: root.sh
        }
    }

    Rectangle {
        id: border

        color: "transparent"
        radius: root.realRounding > 0 ? root.realRounding + root.realBorderWidth : 0
        border.width: root.realBorderWidth
        border.color: Colours.palette.m3primary

        x: selectionRect.x - root.realBorderWidth
        y: selectionRect.y - root.realBorderWidth
        implicitWidth: selectionRect.implicitWidth + root.realBorderWidth * 2
        implicitHeight: selectionRect.implicitHeight + root.realBorderWidth * 2

        Behavior on border.color {
            CAnim {}
        }
    }

    // Its corners and edges for the finger
    Repeater {
        model: ["tl", "t", "tr", "l", "r", "bl", "b", "br"]

        Rectangle {
            id: knob

            required property string modelData

            visible: root.adjusting && overlay.visible && (modelData.length === 2 || (modelData === "l" || modelData === "r" ? root.sh : root.sw) > 90)
            x: (modelData.includes("l") ? root.rsx : modelData.includes("r") ? root.rsx + root.sw : root.rsx + root.sw / 2) - width / 2
            y: (modelData.includes("t") ? root.rsy : modelData.includes("b") ? root.rsy + root.sh : root.rsy + root.sh / 2) - height / 2
            width: root.grip === modelData ? 22 : 16
            height: width
            radius: width / 2
            color: Colours.palette.m3primary
            border.width: 2
            border.color: Colours.palette.m3onPrimary

            Behavior on width {
                Anim {
                    type: Anim.FastSpatial
                }
            }
        }
    }

    // With a finger there is no Esc: the whole screen, or out
    Row {
        id: touchBar

        property bool shown: true

        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: Tokens.padding.extraLarge * 2
        spacing: Tokens.spacing.small
        visible: shown && ShellState.touchMode && !(root.pressed && root.dragged)

        IconTextButton {
            visible: root.adjusting
            icon: "photo_camera"
            text: Tr.tr("Take it")
            onClicked: root.take()
        }

        IconTextButton {
            type: root.adjusting ? ButtonBase.Tonal : ButtonBase.Filled
            icon: "fullscreen"
            text: Tr.tr("Whole screen")
            onClicked: {
                root.wholeScreen();
                root.take();
            }
        }

        IconTextButton {
            icon: "close"
            text: Tr.tr("Cancel")
            type: ButtonBase.Tonal
            onClicked: closeAnim.start()
        }
    }

    Behavior on opacity {
        Anim {
            type: Anim.StandardLarge
        }
    }

    Behavior on rsx {
        enabled: !root.pressed

        Anim {}
    }

    Behavior on rsy {
        enabled: !root.pressed

        Anim {}
    }

    Behavior on sw {
        enabled: !root.pressed

        Anim {}
    }

    Behavior on sh {
        enabled: !root.pressed

        Anim {}
    }
}
