import QtQuick
import Quickshell
import Quickshell.Wayland
import Quickshell.Hyprland
import Caelestia.Config
import qs.services
import qs.widgets.services
import qs.widgets.theme
import qs.widgets.desktop.nowplaying

Variants {
    model: Quickshell.screens

    PanelWindow {
        id: window

        required property ShellScreen modelData
        screen: modelData

        anchors {
            top: true
            bottom: true
            left: true
            right: true
        }
        exclusionMode: ExclusionMode.Ignore
        color: "transparent"
        // With the shell's desktop icons on, only the widgets take clicks (the icons and their menu
        // stay usable between them); otherwise the whole desktop is the widgets' (their right-click menu)
        mask: Widgets.editing || !GlobalConfig.background.desktopIcons ? fullMask : widgetsMask

        property bool dragging: false
        property var hovering: []

        function setHover(id, on) {
            if (hovering.includes(id) === on) return;
            const rest = hovering.filter(h => h !== id);
            hovering = on ? rest.concat([id]) : rest;
        }

        function stackOf(id) {
            return (Widgets.get(id)?.z ?? 0) * 1000 + Widgets.ids.indexOf(id);
        }

        readonly property string topHover: toolbar.hovered || chrome.hovered ? "" : hovering.reduce((best, id) => best === "" || stackOf(id) > stackOf(best) ? id : best, "")

        // The widget at a spot. A finger doesn't hover, so `topHover` knows nothing of it
        function topAt(x: real, y: real): string {
            let best = "";
            for (let i = 0; i < repeater.count; i++) {
                const item = repeater.itemAt(i);
                if (!item || !item.active || item.leaving || item.ghost || x < item.x || y < item.y || x > item.x + item.width || y > item.y + item.height) continue;
                if (best === "" || stackOf(item.modelData) > stackOf(best)) best = item.modelData;
            }
            return best;
        }

        // Something is there already: not for the desktop itself
        function taken(p: point): bool {
            return topHover !== "" || toolbar.hovered || chrome.hovered || topAt(p.x, p.y) !== "" || (toolbar.visible && toolbar.contains(toolbar.mapFromItem(null, p.x, p.y)));
        }

        property int maskRev: 0
        property Region widgetsMask: Region {
            regions: {
                window.maskRev;
                const out = [];
                for (let i = 0; i < repeater.count; i++) {
                    const item = repeater.itemAt(i);
                    if (item && item.active && !item.leaving && !item.ghost)
                        out.push(item.maskRegion);
                }
                return out;
            }
        }
        property Region boundsMask: Region { item: bounds }
        property Region fullMask: Region {
            width: window.width
            height: window.height
        }

        readonly property bool covered: {
            if (Widgets.editing || !modelData)
                return false;
            const mon = Hypr.monitorFor(modelData);
            const specialName = mon?.lastIpcObject?.specialWorkspace?.name;
            if (specialName) {
                const specialWs = Hypr.workspaces.values.find(w => w.name === specialName);
                if (specialWs) {
                    if (specialWs.hasFullscreen)
                        return true;
                    if (specialWs.toplevels.values.some(t => {
                        const ipc = t.lastIpcObject;
                        return ipc?.mapped && !ipc.hidden && ipc.fullscreen >= 1;
                    }))
                        return true;
                }
            }
            const ws = mon?.activeWorkspace;
            if (!ws)
                return false;
            if (ws.hasFullscreen)
                return true;
            return ws.toplevels.values.some(t => {
                const ipc = t.lastIpcObject;
                return ipc?.mapped && !ipc.hidden && ipc.fullscreen >= 1;
            });
        }

        WlrLayershell.layer: Widgets.editing && !Widgets.picking ? WlrLayer.Top : WlrLayer.Bottom
        WlrLayershell.keyboardFocus: Widgets.editing ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.None
        WlrLayershell.namespace: "caelestia-widgets-widgets"

        // The windows on this screen's shown workspace, in its own coordinates. What they cover
        // can't be seen (they are near opaque, and their blur is the wallpaper's), so widgets
        // there pause their animations and the layer blur goes (no redraws at the refresh rate
        // behind a window, e.g. Now Playing's spin while a video plays)
        readonly property var windowRects: {
            if (Widgets.editing || !modelData)
                return [];
            const mon = Hypr.monitorFor(modelData);
            const rects = [];
            const collect = ws => {
                if (!ws)
                    return;
                for (const t of ws.toplevels.values) {
                    const ipc = t.lastIpcObject;
                    if (ipc?.mapped && !ipc.hidden && ipc.at && ipc.size)
                        rects.push(Qt.rect(ipc.at[0] - modelData.x, ipc.at[1] - modelData.y, ipc.size[0], ipc.size[1]));
                }
            };
            collect(mon?.activeWorkspace);
            const specialName = mon?.lastIpcObject?.specialWorkspace?.name;
            if (specialName)
                collect(Hypr.workspaces.values.find(w => w.name === specialName));
            return rects;
        }

        // A rect hidden by the windows (the gaps between them, up to 12 px, count as hidden: a
        // sliver). The 4 outer corners of the bounding box are skipped so circular/cookie shapes
        // covered by windows don't stay live due to transparent corner pixels.
        function rectCovered(x: real, y: real, w: real, h: real): bool {
            if (w <= 0 || h <= 0 || windowRects.length === 0)
                return false;
            const gap = 12;
            for (let i = 0; i <= 6; i++) {
                for (let j = 0; j <= 6; j++) {
                    if ((i === 0 || i === 6) && (j === 0 || j === 6))
                        continue;
                    const px = x + w * i / 6;
                    const py = y + h * j / 6;
                    if (!windowRects.some(r => px >= r.x - gap && px <= r.x + r.width + gap && py >= r.y - gap && py <= r.y + r.height + gap))
                        return false;
                }
            }
            return true;
        }

        property bool hasActiveWidgets: false
        property var activeRects: []
        property bool _boundsQueued: false

        readonly property bool widgetsHidden: covered || !hasActiveWidgets || (maskRev >= 0 && activeRects.every(r => rectCovered(r.x, r.y, r.w, r.h)))
        readonly property bool needsLayerBlur: Widgets.editing || (hasActiveWidgets && !widgetsHidden)

        onNeedsLayerBlurChanged: Colours.setWidgetsBlurActive(modelData?.name ?? "", needsLayerBlur)
        Component.onCompleted: {
            updateBounds();
            Colours.setWidgetsBlurActive(modelData?.name ?? "", needsLayerBlur);
        }
        Component.onDestruction: Colours.setWidgetsBlurActive(modelData?.name ?? "", false)

        function scheduleBounds() {
            if (_boundsQueued)
                return;
            _boundsQueued = true;
            Qt.callLater(() => {
                _boundsQueued = false;
                updateBounds();
            });
        }

        function updateBounds() {
            maskRev++;
            const rects = [];
            let left = Infinity, top = Infinity, right = -Infinity, bottom = -Infinity;
            for (let i = 0; i < repeater.count; i++) {
                const item = repeater.itemAt(i);
                if (!item || !item.active || item.leaving || item.width <= 0 || item.height <= 0) continue;
                const ix = item.x + item.careX, iy = item.y + item.careY;
                rects.push({ x: ix, y: iy, w: item.width, h: item.height });
                left = Math.min(left, ix);
                top = Math.min(top, iy);
                right = Math.max(right, ix + item.width);
                bottom = Math.max(bottom, iy + item.height);
            }
            activeRects = rects;
            hasActiveWidgets = rects.length > 0;
            if (left === Infinity) {
                bounds.x = 0;
                bounds.y = 0;
                bounds.width = 0;
                bounds.height = 0;
                return;
            }
            bounds.x = left;
            bounds.y = top;
            bounds.width = right - left;
            bounds.height = bottom - top;
        }

        readonly property Item selectedSlot: {
            const id = Widgets.selected;
            if (!Widgets.editing || id === "") return null;
            for (let i = 0; i < repeater.count; i++) {
                const item = repeater.itemAt(i);
                if (item && item.modelData === id && item.active && !item.ghost) return item;
            }
            return null;
        }
        readonly property bool keys: Widgets.editing && Widgets.selected !== ""

        function others(id) {
            const out = [];
            for (let i = 0; i < repeater.count; i++) {
                const item = repeater.itemAt(i);
                if (!item || !item.active || item.leaving || item.ghost || item.modelData === id) continue;
                out.push({ x: item.x, y: item.y, w: item.width, h: item.height });
            }
            return out;
        }

        Item {
            id: bounds
        }

        Shortcut {
            sequence: "Escape"
            enabled: Widgets.editing
            onActivated: {
                if (Widgets.selected !== "") Widgets.selected = "";
                else Widgets.stopEdit();
            }
        }

        Shortcut {
            sequence: "Ctrl+Z"
            enabled: Widgets.editing
            onActivated: Widgets.undo()
        }

        Shortcut {
            sequences: ["Ctrl+Shift+Z", "Ctrl+Y"]
            enabled: Widgets.editing
            onActivated: Widgets.redo()
        }

        Shortcut {
            sequence: "Delete"
            enabled: window.keys
            onActivated: Widgets.removeSelected()
        }

        Shortcut {
            sequence: "Left"
            enabled: window.keys
            onActivated: Widgets.nudge(-1, 0)
        }

        Shortcut {
            sequence: "Right"
            enabled: window.keys
            onActivated: Widgets.nudge(1, 0)
        }

        Shortcut {
            sequence: "Up"
            enabled: window.keys
            onActivated: Widgets.nudge(0, -1)
        }

        Shortcut {
            sequence: "Down"
            enabled: window.keys
            onActivated: Widgets.nudge(0, 1)
        }

        Shortcut {
            sequence: "Shift+Left"
            enabled: window.keys
            onActivated: Widgets.nudge(-Theme.snap.cell, 0)
        }

        Shortcut {
            sequence: "Shift+Right"
            enabled: window.keys
            onActivated: Widgets.nudge(Theme.snap.cell, 0)
        }

        Shortcut {
            sequence: "Shift+Up"
            enabled: window.keys
            onActivated: Widgets.nudge(0, -Theme.snap.cell)
        }

        Shortcut {
            sequence: "Shift+Down"
            enabled: window.keys
            onActivated: Widgets.nudge(0, Theme.snap.cell)
        }

        SelectionChrome {
            id: chrome
            z: 150000
            target: window.selectedSlot
            cfg: Widgets.get(Widgets.selected) ?? ({})
        }

        Rectangle {
            anchors.fill: parent
            z: -3
            color: Colors.scrim
            opacity: Widgets.editing ? Theme.edit.dim : 0

            Behavior on opacity {
                NumberAnimation {
                    duration: Theme.anim.medium
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: Theme.anim.standard
                }
            }
        }

        EditToolbar {
            id: toolbar
            z: 200000
            screenName: window.modelData.name
            room: Qt.size(window.width, window.height)
            origin: Qt.point(window.modelData.x, window.modelData.y)
        }

        Item {
            anchors.fill: parent
            z: -2

            TapHandler {
                onTapped: p => {
                    if (window.taken(p.position)) return;
                    Widgets.selected = "";
                }
            }

            // The desktop menu: a right-click, or a finger held still (a touch tap has no button,
            // so a right-button handler alone would open it on every tap)
            TapHandler {
                acceptedButtons: Qt.RightButton
                acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                onTapped: point => {
                    if (window.taken(point.position)) return;
                    Widgets.openDesk(window.modelData.name, window.modelData.x + point.position.x, window.modelData.y + point.position.y);
                }
            }

            TapHandler {
                acceptedDevices: PointerDevice.TouchScreen
                onLongPressed: {
                    if (window.taken(point.position)) return;
                    Widgets.openDesk(window.modelData.name, window.modelData.x + point.position.x, window.modelData.y + point.position.y);
                }
            }
        }

        // (No dotted grid: the grid button still snaps to it, without drawing it; user, 2026-11-16)

        SnapGuides {
            anchors.fill: parent
            z: 100000
            screenName: window.modelData.name
        }

        Component {
            id: nowPlayingWidget

            NowPlaying {
                live: ShellState.desktopSeen && !window.covered && !(parent && window.rectCovered(parent.x, parent.y, parent.width, parent.height))
                shapeName: parent?.cfg?.shape ?? "Cookie12Sided"
                colorRole: parent?.cfg?.color ?? "secondary"
                baseSize: parent?.cfg?.size ?? Theme.nowPlaying.cookieSize
            }
        }

        Component {
            id: imageWidget

            ImageWidget {
                shapeName: parent?.cfg?.shape ?? "Clover4Leaf"
                colorRole: parent?.cfg?.color ?? "secondary"
                baseSize: parent?.cfg?.size ?? 200
                path: parent?.cfg?.source ?? ""
                cropZoom: parent?.cfg?.zoom ?? 1
                cropX: parent?.cfg?.panX ?? 0
                cropY: parent?.cfg?.panY ?? 0
            }
        }

        Component {
            id: lyricsWidget

            LyricsWidget {
                live: ShellState.desktopSeen && !window.covered && !(parent && window.rectCovered(parent.x, parent.y, parent.width, parent.height))
                shapeName: parent?.cfg?.shape ?? "Cookie4Sided"
                colorRole: parent?.cfg?.color ?? "primary"
                baseSize: parent?.cfg?.size ?? 520
                backdrop: parent?.cfg?.backdrop ?? "none"
            }
        }

        Component {
            id: textWidget

            TextWidget {
                shapeName: parent?.cfg?.shape ?? "Sunny"
                colorRole: parent?.cfg?.color ?? "tertiary"
                textScale: parent?.cfg?.textScale ?? 1
                baseSize: parent?.cfg?.size ?? 180
                content: parent?.cfg?.source ?? ""
            }
        }

        Component {
            id: batteryWidget

            BatteryWidget {
                live: ShellState.desktopSeen && !window.covered && !(parent && window.rectCovered(parent.x, parent.y, parent.width, parent.height))
                shapeName: parent?.cfg?.shape ?? "Cookie12Sided"
                colorRole: parent?.cfg?.color ?? "secondary"
                baseSize: parent?.cfg?.size ?? 200
            }
        }

        Component {
            id: calendarWidget

            CalendarWidget {
                shapeName: parent?.cfg?.shape ?? "Cookie9Sided"
                colorRole: parent?.cfg?.color ?? "tertiary"
                baseSize: parent?.cfg?.size ?? 200
                openShapeName: parent?.cfg?.openShape ?? ""
            }
        }

        Component {
            id: weatherWidget

            WeatherWidget {
                shapeName: parent?.cfg?.shape ?? "Cookie9Sided"
                colorRole: parent?.cfg?.color ?? "primary"
                baseSize: parent?.cfg?.size ?? 220
                followWeather: parent?.cfg?.follow ?? true
            }
        }

        Component {
            id: terminalWidget

            TerminalWidget {
                live: ShellState.desktopSeen && !window.covered && !(parent && window.rectCovered(parent.x, parent.y, parent.width, parent.height))
                shapeName: parent?.cfg?.shape ?? "Square"
                colorRole: parent?.cfg?.color ?? "surface"
                baseSize: parent?.cfg?.size ?? 520
                logoMode: parent?.cfg?.logo ?? "fastfetch"
                source: parent?.cfg?.source ?? ""
                args: parent?.cfg?.args ?? ""
                refresh: parent?.cfg?.refresh ?? 60
            }
        }

        Component {
            id: clockWidget

            ClockWidget {
                live: ShellState.desktopSeen && !window.covered && !(parent && window.rectCovered(parent.x, parent.y, parent.width, parent.height))
                shapeName: parent?.cfg?.shape ?? "Cookie12Sided"
                colorRole: parent?.cfg?.color ?? "primary"
                baseSize: parent?.cfg?.size ?? 220
                showSeconds: parent?.cfg?.seconds ?? true
                showDate: parent?.cfg?.date ?? true
                showNumbers: parent?.cfg?.numbers ?? false
                tickStyle: parent?.cfg?.tickStyle ?? "hours"
                clockFace: parent?.cfg?.face ?? "analog"
            }
        }

        Repeater {
            id: repeater
            model: Widgets.idModel
            onItemAdded: window.scheduleBounds()
            onItemRemoved: window.scheduleBounds()

            Loader {
                id: slot

                required property string modelData
                readonly property var stored: Widgets.get(modelData) ?? ({})
                readonly property var cfg: Widgets.shownAt(stored, window.modelData)
                readonly property var pos: ({ x: cfg.x ?? -1, y: cfg.y ?? -1 })

                readonly property real maxX: Math.max(0, window.width - width)
                readonly property real maxY: Math.max(0, window.height - height)
                readonly property bool ghost: !!cfg.screen && Widgets.dragId === modelData && Widgets.dragSource !== window.modelData.name
                readonly property real restX: ghost ? Widgets.dragX - window.modelData.x
                    : pos.x < 0 ? Theme.nowPlaying.marginLeft : Math.min(pos.x, maxX)
                readonly property real restY: ghost ? Widgets.dragY - window.modelData.y
                    : pos.y < 0 ? maxY - Theme.nowPlaying.margin : Math.min(pos.y, maxY)

                // Where screen care has it now, inside the screen (not while it's being placed)
                readonly property real careX: Widgets.editing ? 0 : Math.max(-x, Math.min(window.width - width - x, OledCare.drift.x))
                readonly property real careY: Widgets.editing ? 0 : Math.max(-y, Math.min(window.height - height - y, OledCare.drift.y))
                onCareXChanged: window.scheduleBounds()
                onCareYChanged: window.scheduleBounds()

                readonly property bool isTop: window.topHover === modelData
                // By finger: ready for it, and asks where it is when it comes
                readonly property bool reachable: isTop || ShellState.touchMode || (window.hovering.length === 0 && !toolbar.hovered && !chrome.hovered)

                function under(p: point): bool {
                    return isTop || window.topAt(x + p.x, y + p.y) === modelData;
                }
                readonly property real offX: ghost ? 0 : ((cfg.size ?? width) - width) / 2
                readonly property real offY: ghost || cfg.size === undefined ? 0 : (cfg.size * Widgets.aspectOf(cfg) - height) / 2

                property real shown: 1
                readonly property bool leaving: Widgets.leaving.includes(modelData)
                readonly property Region maskRegion: Region {
                    item: slot
                }

                property real snapX: 0
                property real snapY: 0

                property real glide: 0
                property real fromX: 0
                property real fromY: 0

                Connections {
                    target: Widgets
                    function onAdded(id) {
                        if (id !== slot.modelData) return;
                        slot.shown = 0;
                        popIn.start();
                    }
                    function onGliding() {
                        if (!slot.active || slot.leaving) return;
                        slot.fromX = slot.x;
                        slot.fromY = slot.y;
                        slot.glide = 1;
                        glideAnim.restart();
                    }
                }

                NumberAnimation {
                    id: glideAnim
                    target: slot
                    property: "glide"
                    to: 0
                    duration: Theme.anim.slow
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: Theme.anim.emphasizedDecel
                }

                onLeavingChanged: {
                    window.scheduleBounds();
                    if (!leaving) return;
                    popIn.stop();
                    popOut.start();
                }

                NumberAnimation {
                    id: popIn
                    target: slot
                    property: "shown"
                    to: 1
                    duration: Theme.anim.slow
                    easing.type: Easing.OutBack
                    easing.overshoot: Theme.anim.overshoot
                }

                NumberAnimation {
                    id: popOut
                    target: slot
                    property: "shown"
                    to: 0
                    duration: Theme.anim.medium
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: Theme.anim.emphasizedAccel
                }

                enabled: !leaving
                scale: 0.5 + 0.5 * shown
                z: cfg.z ?? 0
                opacity: (cfg.opacity ?? 1) * Math.min(shown, 1) * (1 - OledCare.level)
                // (OLED care: resting a little dimmer, a pixel or two elsewhere each time)
                transform: Translate {
                    x: slot.careX
                    y: slot.careY
                }
                active: cfg.enabled === true && Widgets.types[cfg.type] !== undefined && (ghost || Widgets.shownOn(cfg, window.modelData.name))
                x: restX + offX + (drag.active ? drag.translation.x + snapX : 0) + glide * (fromX - restX - offX)
                y: restY + offY + (drag.active ? drag.translation.y + snapY : 0) + glide * (fromY - restY - offY)
                width: item?.implicitWidth ?? 0
                height: item?.implicitHeight ?? 0

                onActiveChanged: window.scheduleBounds()
                onXChanged: window.scheduleBounds()
                onYChanged: window.scheduleBounds()
                onWidthChanged: window.scheduleBounds()
                onHeightChanged: window.scheduleBounds()

                sourceComponent: cfg.type === "image" ? imageWidget : cfg.type === "text" ? textWidget : cfg.type === "clock" ? clockWidget : cfg.type === "calendar" ? calendarWidget : cfg.type === "battery" ? batteryWidget : cfg.type === "weather" ? weatherWidget : cfg.type === "terminal" ? terminalWidget : cfg.type === "lyrics" ? lyricsWidget : nowPlayingWidget

                Binding {
                    target: slot.item
                    property: "enabled"
                    value: !Widgets.editing
                    when: slot.item !== null
                }

                HoverHandler {
                    enabled: !slot.ghost
                    blocking: false
                    onHoveredChanged: window.setHover(slot.modelData, hovered)
                }

                TapHandler {
                    enabled: !slot.ghost && slot.reachable
                    gesturePolicy: TapHandler.DragThreshold
                    onPressedChanged: if (pressed && slot.under(point.position)) Widgets.raise(slot.modelData)
                    onTapped: p => {
                        if (Widgets.editing && slot.under(p.position)) Widgets.selected = slot.modelData;
                    }
                }

                TapHandler {
                    enabled: !slot.ghost && slot.isTop
                    acceptedButtons: Qt.RightButton
                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                    onTapped: Widgets.openMenu(slot.modelData, window.modelData.name, Qt.rect(window.modelData.x + slot.x, window.modelData.y + slot.y, slot.width, slot.height))
                }

                TapHandler {
                    enabled: !slot.ghost && slot.reachable
                    acceptedDevices: PointerDevice.TouchScreen
                    onLongPressed: if (slot.under(point.position)) Widgets.openMenu(slot.modelData, window.modelData.name, Qt.rect(window.modelData.x + slot.x, window.modelData.y + slot.y, slot.width, slot.height))
                }

                // Two fingers on it: its size
                PinchHandler {
                    property real startSize

                    target: null
                    enabled: Widgets.editing && !slot.ghost
                    acceptedDevices: PointerDevice.TouchScreen
                    onActiveChanged: {
                        Widgets.resizing = active;
                        if (!active) return;
                        Widgets.selected = slot.modelData;
                        startSize = slot.stored.size ?? slot.width;
                    }
                    onActiveScaleChanged: {
                        if (!active) return;
                        const kind = Widgets.types[slot.cfg.type];
                        const size = Math.max(kind?.minSize ?? 80, Math.min(Math.round(startSize * activeScale / 2) * 2, kind?.maxSize ?? 600));
                        if (size !== slot.stored.size) Widgets.update(slot.modelData, { size: size });
                    }
                }

                DragHandler {
                    id: drag
                    target: null
                    enabled: !slot.ghost && (slot.reachable || drag.active)
                    // (a swipe over the desktop moves nothing: by finger only while arranging)
                    acceptedDevices: Widgets.editing ? PointerDevice.AllDevices : PointerDevice.Mouse | PointerDevice.TouchPad
                    cursorShape: Qt.ClosedHandCursor

                    function publish() {
                        const rawX = slot.restX + slot.offX + translation.x;
                        const rawY = slot.restY + slot.offY + translation.y;
                        const midX = rawX + slot.width / 2;
                        const midY = rawY + slot.height / 2;
                        const free = (centroid.modifiers & Qt.ShiftModifier) || midX < 0 || midY < 0 || midX > window.width || midY > window.height;
                        if (free) WidgetSnap.release();
                        const spot = free ? { x: rawX, y: rawY }
                            : WidgetSnap.snap({ x: rawX, y: rawY, w: slot.width, h: slot.height }, window.others(slot.modelData), { w: window.width, h: window.height }, window.modelData.name);
                        slot.snapX = spot.x - rawX;
                        slot.snapY = spot.y - rawY;
                        WidgetSnap.focus(spot.x + slot.width / 2, spot.y + slot.height / 2);
                        Widgets.dragX = window.modelData.x + spot.x;
                        Widgets.dragY = window.modelData.y + spot.y;
                    }

                    onTranslationChanged: if (active) publish()

                    onActiveChanged: {
                        window.dragging = active;
                        if (active) {
                            if (Widgets.editing) Widgets.selected = slot.modelData;
                            Widgets.dragSource = window.modelData.name;
                            publish();
                            WidgetSnap.begin(window.modelData.name);
                            Widgets.dragId = slot.modelData;
                            return;
                        }
                        const roam = !!slot.cfg.screen;
                        const target = roam ? Widgets.screenAt(Widgets.dragX + slot.width / 2, Widgets.dragY + slot.height / 2) : window.modelData;
                        let props = {
                            x: Math.round(Math.max(0, Math.min(Widgets.dragX - target.x, target.width - slot.width)) - slot.offX),
                            y: Math.round(Math.max(0, Math.min(Widgets.dragY - target.y, target.height - slot.height)) - slot.offY)
                        };
                        if (roam) {
                            props.screen = target.name;
                            if (slot.cfg !== slot.stored) props.size = slot.cfg.size;
                        } else if (slot.cfg !== slot.stored) { // for all screens: kept as on the first
                            const at = Widgets.converted(Object.assign({}, slot.cfg, props), target, Quickshell.screens[0]);
                            props = { x: at.x, y: at.y };
                        }
                        Widgets.update(slot.modelData, props);
                        Widgets.dragId = "";
                        slot.snapX = 0;
                        slot.snapY = 0;
                        WidgetSnap.end();
                    }
                }
            }
        }
    }
}
