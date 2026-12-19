import QtQuick
import QtQuick.Controls
import Quickshell
import Caelestia.Config
import qs.components
import qs.components.controls
import qs.services
import qs.modules.bar as Bar
import qs.modules.bar.popouts as BarPopouts

CustomMouseArea {
    id: root

    required property ShellScreen screen
    required property BarPopouts.Wrapper popouts
    required property ScreenState screenState
    required property Panels panels
    required property Bar.BarWrapper bar
    required property real borderThickness
    required property bool fullscreen

    property point dragStart
    // A finger pulling the dashboard down from the top edge (hyprflow hands it over once it pulls):
    // the island follows it, and settles at the nearer size when it lets go
    property bool soundPull
    property bool barPull
    property bool topPull
    property real pullLastY
    property double pullLastT
    property real pullVel // px/ms, down
    property bool dashboardShortcutActive
    property bool osdShortcutActive

    function withinPanelHeight(panel: Item, x: real, y: real): bool {
        const panelY = root.borderThickness + panel.y;
        return y >= panelY - Config.border.rounding && y <= panelY + panel.height + Config.border.rounding;
    }

    function withinPanelWidth(panel: Item, x: real, y: real): bool {
        const panelX = bar.implicitWidth + panel.x;
        return x >= panelX - Config.border.rounding && x <= panelX + panel.width + Config.border.rounding;
    }

    function inLeftPanel(panel: Item, x: real, y: real): bool {
        return x < bar.implicitWidth + panel.x + panel.width && withinPanelHeight(panel, x, y);
    }

    function inRightPanel(panel: Item, x: real, y: real): bool {
        return x > Math.min(width - Config.border.minThickness, bar.implicitWidth + panel.x) && withinPanelHeight(panel, x, y);
    }

    // On the dashboard's pill (its shape while it peeks out of the top edge)
    function onDashboardPill(x: real, y: real): bool {
        const panel = panels.dashboard;
        const centre = bar.implicitWidth + panel.x + panel.width / 2;
        return panel.width > 0 && Math.abs(x - centre) <= panel.width / 2 && y < Config.border.thickness + panel.floatGap + panel.height;
    }

    function inTopPanel(panel: Item, x: real, y: real): bool {
        // A panel can give its own hover strip (the dashboard: its full width, centred, while
        // its shape is small or closed), else its shape's
        const hoverWidth = panel.hoverWidth; // qmllint disable missing-property
        if (hoverWidth !== undefined) {
            const centre = bar.implicitWidth + panel.x + panel.width / 2;
            const inWidth = Math.abs(x - centre) <= hoverWidth / 2 + Config.border.rounding;
            return inWidth && y < Math.max(Config.border.minThickness, Config.border.thickness + (panel.floatGap ?? 0) + (panel.hoverHeight ?? panel.height)); // qmllint disable missing-property
        }
        const panelHeight = panel.height * (1 - (panel.offsetScale ?? 0)); // qmllint disable missing-property
        return y < Math.max(Config.border.minThickness, Config.border.thickness + panelHeight) && withinPanelWidth(panel, x, y);
    }

    function inBottomPanel(panel: Item, x: real, y: real, isCorner = false): bool {
        const panelHeight = panel.height * (1 - (panel.offsetScale ?? 0)); // qmllint disable missing-property
        return y > height - Math.max(Config.border.minThickness, Config.border.thickness + panelHeight) - (isCorner ? Config.border.rounding : 0) && withinPanelWidth(panel, x, y);
    }

    function onWheel(event: WheelEvent): void {
        if (fullscreen)
            return;
        if (event.x < bar.implicitWidth) {
            bar.handleWheel(event.y, event.angleDelta);
        }
    }

    anchors.fill: parent
    acceptedButtons: fullscreen ? Qt.NoButton : Qt.AllButtons
    hoverEnabled: true

    onPressed: event => {
        dragStart = Qt.point(event.x, event.y);
        topPull = false;
        soundPull = false;
        barPull = false;
        // A compositor can put the edge press and first motion in one frame.
        // Qt then reports the first motion's coordinates as the press.
        const edgeTouch = event.source !== Qt.MouseEventNotSynthesized && !fullscreen;
        if (edgeTouch && Config.osd.enabled && event.x >= width - Math.max(48, Config.border.clampedThickness)) {
            soundPull = true;
            dragStart = Qt.point(width, event.y);
            panels.osd.beginPull();
            return;
        }
        // The left edge: the pill follows the finger out (hyprflow hands the edge's swipe here)
        if (edgeTouch && !Config.bar.persistent && !bar.disabled && !screenState.bar && event.x <= Math.max(48, Config.border.clampedThickness)) {
            barPull = true;
            dragStart = Qt.point(0, event.y);
            pullLastY = 0;
            pullLastT = Date.now();
            pullVel = 0;
            bar.beginPull();
            bar.pullBy(event.x);
            return;
        }
        const topReach = panels.dashboard.visible ? Config.border.clampedThickness + 4 : Math.max(32, Config.border.clampedThickness);
        // Only the middle of the top edge (hyprflow's touch_top_width, 0.4): to either side the
        // touch is for the title bars there
        const topMiddle = Math.abs(event.x - width / 2) <= width * 0.2;
        if (edgeTouch && Config.dashboard.enabled && event.y <= topReach && topMiddle) {
            topPull = true;
            dragStart = Qt.point(event.x, 0);
            pullLastY = event.y;
            pullLastT = Date.now();
            pullVel = 0;
            panels.dashboard.beginPull();
            return;
        }
        // The hover strip is wider than the pill. Taps in that strip
        // reach this window, so they don't clear the compositor grab.
        if (event.source !== Qt.MouseEventNotSynthesized && screenState.touchPeek && !onDashboardPill(event.x, event.y)) {
            panels.dashboard.peeking = false;
            screenState.touchPeek = false;
        }
        // A finger on the bar: its menus open on a tap, as they do on hover for the pointer, and
        // stay until a tap outside (ScreenState.touchOpened)
        if (event.source !== Qt.MouseEventNotSynthesized && !fullscreen && event.x < bar.implicitWidth) {
            bar.checkPopout(event.y);
            if (popouts.hasCurrent)
                screenState.touchOpened = true;
        }
    }
    onContainsMouseChanged: {
        // What touch brought out doesn't go when a finger lifts (which is a leave)
        if (!containsMouse && !screenState.touchOpened) {
            // Only hide if not activated by shortcut
            if (!osdShortcutActive && !screenState.osdExpanded) {
                screenState.osd = false;
                root.panels.osd.hovered = false;
            }

            if (!dashboardShortcutActive && !screenState.dashboardSticky)
                screenState.dashboard = false;
            panels.dashboard.peeking = false;

            if (!popouts.currentName.startsWith("traymenu") || ((popouts.current as StackView)?.depth ?? 0) <= 1) {
                popouts.hasCurrent = false;
                bar.closeTray();
            }

            if (Config.bar.showOnHover)
                bar.isHovered = false;
        }
    }

    // A window being dragged (hyprflow): the screen edges are for snapping it,
    // so nothing hidden there opens meanwhile, and what was open from hovering
    // closes.
    Connections {
        function onWindowDraggingChanged(): void {
            if (!Hypr.windowDragging)
                return;
            if (!root.dashboardShortcutActive && !root.screenState.dashboardSticky)
                root.screenState.dashboard = false;
            root.panels.dashboard.peeking = false;
            if (!root.osdShortcutActive && !root.screenState.osdExpanded) {
                root.screenState.osd = false;
                root.panels.osd.hovered = false;
            }
            if (root.Config.launcher.showOnHover)
                root.screenState.launcher = false;
            if (root.Config.bar.showOnHover)
                root.bar.isHovered = false;
            root.popouts.hasCurrent = false;
        }

        target: Hypr
    }

    onReleased: {
        if (barPull) {
            barPull = false;
            bar.endPull(Date.now() - pullLastT > 80 ? 0 : pullVel);
        }
        if (soundPull) {
            soundPull = false;
            panels.osd.endPull();
        }
        if (topPull) {
            topPull = false;
            // A pause before release should settle at the finger, without a flick.
            panels.dashboard.endPull(Date.now() - pullLastT > 80 ? 0 : pullVel);
        }
    }
    onCanceled: {
        if (barPull) {
            barPull = false;
            bar.endPull(0);
        }
        if (soundPull) {
            soundPull = false;
            panels.osd.cancelPull();
        }
        if (topPull) {
            topPull = false;
            panels.dashboard.endPull(0);
        }
    }

    onPositionChanged: event => {
        if (barPull) {
            const now = Date.now();
            pullVel = 0.5 * pullVel + 0.5 * (event.x - pullLastY) / Math.max(1, now - pullLastT);
            pullLastY = event.x; // (the x here: the left edge pulls sideways)
            pullLastT = now;
            bar.pullBy(event.x - dragStart.x);
            return;
        }
        if (soundPull) {
            panels.osd.pullBy(dragStart.x - event.x);
            return;
        }
        if (topPull) {
            const now = Date.now();
            const dt = Math.max(1, now - pullLastT);
            pullVel = 0.5 * pullVel + 0.5 * (event.y - pullLastY) / dt;
            pullLastY = event.y;
            pullLastT = now;
            panels.dashboard.pullBy(event.y - dragStart.y);
            return;
        }
        if (Hypr.windowDragging)
            return;

        if (event.source === Qt.MouseEventNotSynthesized && !pressed && !screenState.touchOpened)
            ShellState.setAutoTouchMode(false);

        const x = event.x;
        const y = event.y;
        const dragX = x - dragStart.x;
        const dragY = y - dragStart.y;

        if (fullscreen) {
            root.panels.osd.hovered = inRightPanel(panels.osdWrapper, x, y);
            return;
        }

        // The pill (centred) comes out from the middle part of the left edge (its corners are
        // for other things) ...
        if (!screenState.bar && Config.bar.showOnHover && x < bar.clampedWidth && (bar.isHovered || (y > height * 0.15 && y < height * 0.85)))
            bar.isHovered = true;
        // ... and goes once the pointer leaves both that part and the pill itself along the edge
        // (towards a corner), unless one of its menus is open
        if (bar.isHovered && !screenState.bar && x < bar.clampedWidth && !popouts.hasCurrent && (y < height * 0.15 || y > height * 0.85) && (y < bar.pillTop - Tokens.padding.large || y > bar.pillBottom + Tokens.padding.large))
            bar.isHovered = false;

        // Show/hide bar on drag
        if (pressed && dragStart.x < bar.clampedWidth) {
            if (dragX > Config.bar.dragThreshold) {
                if (!screenState.bar)
                    screenState.barOverlay = true;
                screenState.bar = true;
            } else if (dragX < -Config.bar.dragThreshold)
                screenState.bar = false;
        }

        // The volume and brightness island: shown while the pointer is on its part of the right
        // edge (or on it)
        const showOsd = inRightPanel(panels.osdWrapper, x, y);
        if (panels.osd.touchPinned || (screenState.touchOpened && screenState.osd)) {
            // A touch panel stays until dismissed, including while moving between sliders.
            root.panels.osd.hovered = false;
        } else if (!osdShortcutActive && !screenState.osdExpanded) {
            screenState.osd = showOsd;
            root.panels.osd.hovered = showOsd;
        } else if (showOsd) {
            // If hovering over OSD area while in shortcut mode, transition to hover control
            osdShortcutActive = false;
            root.panels.osd.hovered = true;
        }

        // Show launcher on hover, or show/hide on drag if hover is disabled
        if (Config.launcher.showOnHover) {
            if (!screenState.launcher && inBottomPanel(panels.launcher, x, y))
                screenState.launcher = true;
        } else if (pressed && inBottomPanel(panels.launcher, dragStart.x, dragStart.y) && withinPanelWidth(panels.launcher, x, y)) {
            if (dragY < -Config.launcher.dragThreshold)
                screenState.launcher = true;
            else if (dragY > Config.launcher.dragThreshold)
                screenState.launcher = false;
        }

        // The dashboard on hover: the top edge brings out its pill (the time); resting on the
        // pill opens it (dashboard/Wrapper.qml); leaving the area hides both
        const showDashboard = Config.dashboard.showOnHover && inTopPanel(panels.dashboard, x, y);
        panels.dashboard.peeking = showDashboard && event.source === Qt.MouseEventNotSynthesized && !screenState.touchOpened;

        if (screenState.touchOpened) {
            // Brought out by touch: it stays (a tap outside puts it away)
        } else if (!dashboardShortcutActive) {
            if (!showDashboard && !screenState.dashboardSticky)
                screenState.dashboard = false;
        } else if (showDashboard) {
            // If hovering over dashboard area while in shortcut mode, transition to hover control
            dashboardShortcutActive = false;
        }

        // Show/hide dashboard on drag (for touchscreen devices)
        if (pressed && inTopPanel(panels.dashboard, dragStart.x, dragStart.y) && Math.abs(x - (bar.implicitWidth + panels.dashboard.x + panels.dashboard.width / 2)) <= panels.dashboard.hoverWidth / 2 + Config.border.rounding) {
            if (dragY > Config.dashboard.dragThreshold)
                screenState.dashboard = true;
            else if (dragY < -Config.dashboard.dragThreshold)
                screenState.dashboard = false;
        }

        // Show popouts on hover (not while a window is dragged over the bar)
        if (x < bar.implicitWidth && !Hypr.windowDragging) {
            bar.checkPopout(y);
        } else if (screenState.touchOpened) {
            // A menu opened by a tap stays while the finger works in it, or elsewhere
        } else if ((!popouts.currentName.startsWith("traymenu") || ((popouts.current as StackView)?.depth ?? 0) <= 1) && !inLeftPanel(panels.popoutsWrapper, x, y)) {
            popouts.hasCurrent = false;
            bar.closeTray();
        }
    }

    // A window dragged over the bar: no hover popouts (and close an open one).
    Connections {
        function onWindowDraggingChanged(): void {
            if (Hypr.windowDragging)
                root.popouts.hasCurrent = false;
        }

        target: Hypr
    }

    // Monitor individual visibility changes
    Connections {
        function onLauncherChanged() {
            // If launcher is hidden, clear shortcut flags for dashboard and OSD
            if (!root.screenState.launcher) {
                root.dashboardShortcutActive = false;
                root.osdShortcutActive = false;

                // Also hide dashboard and OSD if they're not being hovered
                const inDashboardArea = root.inTopPanel(root.panels.dashboard, root.mouseX, root.mouseY);
                const inOsdArea = root.inRightPanel(root.panels.osdWrapper, root.mouseX, root.mouseY);

                if (!inDashboardArea) {
                    root.screenState.dashboard = false;
                }
                if (!inOsdArea && !root.screenState.osdExpanded) {
                    root.screenState.osd = false;
                    root.panels.osd.hovered = false;
                }
            }
        }

        function onDashboardChanged() {
            if (root.screenState.dashboard) {
                // Dashboard became visible, immediately check if this should be shortcut mode
                const inDashboardArea = root.inTopPanel(root.panels.dashboard, root.mouseX, root.mouseY);
                if (!inDashboardArea) {
                    root.dashboardShortcutActive = true;
                }
            } else {
                // Dashboard hidden, clear shortcut flag
                root.dashboardShortcutActive = false;
            }
        }

        function onOsdChanged() {
            if (root.screenState.osd) {
                // OSD became visible, immediately check if this should be shortcut mode
                const inOsdArea = root.inRightPanel(root.panels.osdWrapper, root.mouseX, root.mouseY);
                if (!inOsdArea) {
                    root.osdShortcutActive = true;
                }
            } else {
                // OSD hidden, clear shortcut flag
                root.osdShortcutActive = false;
            }
        }

        target: root.screenState
    }
}
