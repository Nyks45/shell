pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Widgets
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.components.effects
import qs.services
import qs.modules.nexus
import qs.modules.nexus.common

// Touchscreen controls (hyprflow): automatic/on/off touch mode, multi-finger
// gestures, three-finger edit menu, screen edge swipes, palm rejection, and
// per-app touch overrides.
PageBase {
    id: root

    readonly property bool hyprflowLoaded: HyprSettings.values["plugin:hyprflow:bar_enabled"] !== undefined
    readonly property string defaultEditMenu: "Undo=keys ctrl z,Redo=keys ctrl+shift z,-,Cut=keys ctrl x,Copy=keys ctrl c,Paste=keys ctrl v,-,Select all=keys ctrl a"
    property string savedEditMenu: defaultEditMenu
    property string openApp: ""
    property var pendingApps: []

    readonly property string editMenuValue: String(HyprSettings.value("plugin:hyprflow:touch_edit_menu", HyprSettings.saved?.hyprflow?.touch_edit_menu ?? defaultEditMenu))
    readonly property string touchModePref: String(HyprSettings.value("plugin:hyprflow:touch_mode", HyprSettings.saved?.hyprflow?.touch_mode ?? "auto"))
    readonly property int palmRejectMs: Number(HyprSettings.value("plugin:hyprflow:touch_palm_reject_ms", HyprSettings.saved?.hyprflow?.touch_palm_reject_ms ?? 300))
    readonly property real topWidthFrac: Number(HyprSettings.value("plugin:hyprflow:touch_top_width", HyprSettings.saved?.hyprflow?.touch_top_width ?? 0.4))

    // "left:shell, top:shell, right:shell, bottom:overview" -> { left: "shell", ... }
    readonly property var edges: {
        const out = {};
        const raw = String(HyprSettings.value("plugin:hyprflow:touch_edges", HyprSettings.saved?.hyprflow?.touch_edges ?? "left:shell, top:shell, right:shell, bottom:overview"));
        for (const part of raw.split(",")) {
            const i = part.indexOf(":");
            if (i > 0)
                out[part.slice(0, i).trim()] = part.slice(i + 1).trim();
        }
        return out;
    }

    readonly property var appList: {
        const set = new Set();
        for (const a of parseCsv("touch_window_edges", "zen,firefox,librewolf"))
            set.add(a);
        for (const a of parseCsv("touch_emulate", ""))
            set.add(a);
        for (const a of parseCsv("touch_own_gestures", "zen"))
            set.add(a);
        for (const a of parseCsv("touch_disable_gestures", ""))
            set.add(a);
        for (const a of parseCsv("touch_terminals", "foot,kitty,alacritty,wezterm,ghostty,konsole,gnome-terminal"))
            set.add(a);
        for (const a of pendingApps)
            set.add(a);
        return Array.from(set).sort();
    }

    function setEdge(edge: string, action: string): void {
        const next = Object.assign({}, edges);
        next[edge] = action;
        const order = ["left", "top", "right", "bottom"];
        HyprSettings.setHyprflow("touch_edges", order.filter(k => next[k]).map(k => `${k}:${next[k]}`).join(", "));
    }

    function parseCsv(optionName: string, fallback: string): var {
        const key = `plugin:hyprflow:${optionName}`;
        const raw = String(HyprSettings.value(key, HyprSettings.saved?.hyprflow?.[optionName] ?? fallback));
        return raw.split(",").map(s => s.trim().toLowerCase()).filter(s => s.length > 0);
    }

    function hasAppFlag(appClass: string, optionName: string, fallback: string): bool {
        return parseCsv(optionName, fallback).includes(appClass.toLowerCase());
    }

    function toggleAppFlag(appClass: string, optionName: string, fallback: string, enabled: bool): void {
        const lower = appClass.toLowerCase();
        const list = parseCsv(optionName, fallback).filter(s => s !== lower);
        if (enabled)
            list.push(lower);
        HyprSettings.setHyprflow(optionName, list.join(","));
    }

    function removeApp(appClass: string): void {
        const lower = appClass.toLowerCase();
        if (hasAppFlag(lower, "touch_window_edges", "zen,firefox,librewolf"))
            toggleAppFlag(lower, "touch_window_edges", "zen,firefox,librewolf", false);
        if (hasAppFlag(lower, "touch_emulate", ""))
            toggleAppFlag(lower, "touch_emulate", "", false);
        if (hasAppFlag(lower, "touch_own_gestures", "zen"))
            toggleAppFlag(lower, "touch_own_gestures", "zen", false);
        if (hasAppFlag(lower, "touch_disable_gestures", ""))
            toggleAppFlag(lower, "touch_disable_gestures", "", false);
        if (hasAppFlag(lower, "touch_terminals", "foot,kitty,alacritty,wezterm,ghostty,konsole,gnome-terminal"))
            toggleAppFlag(lower, "touch_terminals", "foot,kitty,alacritty,wezterm,ghostty,konsole,gnome-terminal", false);
        pendingApps = pendingApps.filter(a => a !== lower);
        if (openApp === lower)
            openApp = "";
    }

    function addApp(item: var): void {
        const raw = String(item.wmClass || item.id || "").trim().toLowerCase();
        if (!raw)
            return;
        if (!appList.includes(raw))
            pendingApps = [...pendingApps, raw];
        openApp = raw;
    }

    onEditMenuValueChanged: {
        if (editMenuValue.length > 0)
            savedEditMenu = editMenuValue;
    }

    title: Tr.tr("Touch")

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Touch mode & controls")
        }

        RequirementRow {
            visible: !root.hyprflowLoaded
            text: Tr.tr("Needs the hyprflow plugin")
            subtext: Tr.tr("Touch gestures, edge swipes and per-app touch rules come from hyprflow. It isn't loaded right now.")
            actionText: Tr.tr("Plugins")
            onAction: root.nState.goTo({
                page: PageRegistry.find("plugins"),
                path: [],
                tab: "plugins"
            })
        }

        SelectRow {
            label: Tr.tr("Touch mode")
            subtext: ShellState.touchMode
                ? Tr.tr("Active now: controls and menus are sized for touch")
                : Tr.tr("Automatically enlarges controls on touch and shrinks back when using the mouse or touchpad")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Automatic")
                    value: "auto"
                },
                MenuItem {
                    text: Tr.tr("Always on")
                    value: "on"
                },
                MenuItem {
                    text: Tr.tr("Off")
                    value: "off"
                }
            ]
            active: menuItems.find(i => i.value === root.touchModePref) ?? menuItems[0]
            onSelected: item => HyprSettings.setHyprflow("touch_mode", item.value)
        }

        ToggleRow {
            disabled: !root.hyprflowLoaded
            text: Tr.tr("Show title bars in touch mode")
            subtext: Tr.tr("Keep every window's title bar visible while in touch mode")
            checked: HyprSettings.value("plugin:hyprflow:touch_show_bars", HyprSettings.saved?.hyprflow?.touch_show_bars ?? true)
            onToggled: HyprSettings.setHyprflow("touch_show_bars", checked)
        }

        ToggleRow {
            disabled: !root.hyprflowLoaded
            text: Tr.tr("Title bars & borders respond to touch")
            subtext: Tr.tr("Drag, flick, resize and tap window buttons with a finger")
            checked: HyprSettings.value("plugin:hyprflow:touch_bars", HyprSettings.saved?.hyprflow?.touch_bars ?? true)
            onToggled: HyprSettings.setHyprflow("touch_bars", checked)
        }

        SectionHeader {
            text: Tr.tr("Touchscreen gestures")
        }

        ToggleRow {
            disabled: !root.hyprflowLoaded
            text: Tr.tr("Multi-finger & title-bar gestures")
            subtext: Tr.tr("2-finger back/forward, 3-finger workspace swipe, pinch for the overview or hold to move a window, title bar flicks and long-press")
            checked: HyprSettings.value("plugin:hyprflow:touch_gestures", HyprSettings.saved?.hyprflow?.touch_gestures ?? true)
            onToggled: HyprSettings.setHyprflow("touch_gestures", checked)
        }

        ToggleRow {
            disabled: !root.hyprflowLoaded
            text: Tr.tr("Three-finger tap edit menu")
            subtext: Tr.tr("Opens Undo, Redo, Cut, Copy, Paste and Select all at your fingers (uses Ctrl+Shift in terminals)")
            checked: root.editMenuValue.length > 0
            onToggled: HyprSettings.setHyprflow("touch_edit_menu", checked ? (root.savedEditMenu || root.defaultEditMenu) : "")
        }

        ToggleRow {
            disabled: !root.hyprflowLoaded
            text: Tr.tr("Four-finger pinch & spread")
            subtext: Tr.tr("Pinch in for the app launcher, spread out to show the desktop; swipe up for the overview or down to minimize")
            checked: HyprSettings.value("plugin:hyprflow:touch_four_pinch", HyprSettings.saved?.hyprflow?.touch_four_pinch ?? true)
            onToggled: HyprSettings.setHyprflow("touch_four_pinch", checked)
        }

        SliderRow {
            enabled: root.hyprflowLoaded
            icon: "pan_tool"
            label: Tr.tr("Palm rejection while typing")
            subtext: Tr.tr("Ignore accidental touches near the bottom edge right after pressing a key")
            valueLabel: root.palmRejectMs <= 0 ? Tr.tr("Off") : Tr.tr("%1 ms").arg(root.palmRejectMs)
            value: Math.max(0, Math.min(1, root.palmRejectMs / 600))
            onMoved: v => HyprSettings.setHyprflow("touch_palm_reject_ms", Math.round(v * 12) * 50)
        }

        SectionHeader {
            text: Tr.tr("Your own touchscreen gestures")
        }

        Repeater {
            model: Gestures.touch

            GestureRow {
                screen: true
            }
        }

        SectionHeader {
            text: Tr.tr("Your own touchpad gestures")
        }

        InfoRow {
            icon: "swipe"
            label: Tr.tr("Four fingers sideways")
            subtext: Tr.tr("Goes through the workspaces under your fingers")
        }

        Repeater {
            model: Gestures.pad

            GestureRow {}
        }

        SectionHeader {
            text: Tr.tr("Screen edge swipes")
        }

        EdgeRow {
            edge: "left"
            label: Tr.tr("Left edge")
        }

        EdgeRow {
            edge: "top"
            label: Tr.tr("Top edge")
        }

        EdgeRow {
            edge: "right"
            label: Tr.tr("Right edge")
        }

        EdgeRow {
            edge: "bottom"
            label: Tr.tr("Bottom edge")
            subtext: Tr.tr("The overview follows your finger; swipe up again in it for the app launcher")
        }

        SliderRow {
            enabled: root.hyprflowLoaded
            icon: "width"
            label: Tr.tr("Top-edge swipe zone width")
            subtext: Tr.tr("Middle share of the top edge that pulls down the island; the sides go to window title bars")
            valueLabel: `${Math.round(root.topWidthFrac * 100)}%`
            value: Math.max(0, Math.min(1, (root.topWidthFrac - 0.1) / 0.9))
            onMoved: v => HyprSettings.setHyprflow("touch_top_width", Math.round((0.1 + v * 0.9) * 20) / 20)
        }

        SectionHeader {
            text: Tr.tr("Per-app touch settings")
            subtext: Tr.tr("Override how specific apps handle touch (matched by window class).")
        }

        Repeater {
            model: ScriptModel {
                values: root.appList
            }

            AppTouchRow {}
        }

        RowButton {
            icon: "add"
            text: Tr.tr("Add an app")
            subtext: Tr.tr("Pick any installed or open app")
            onClicked: appPicker.openPicker({
                header: Tr.tr("Add per-app touch settings"),
                includeRunning: true,
                allowCustom: true,
                onPicked: item => root.addApp(item)
            })
        }

        SectionHeader {
            text: Tr.tr("Touchpad")
        }

        RowButton {
            icon: "touchpad_mouse"
            text: Tr.tr("Touchpad & edge slides")
            subtext: Tr.tr("Tap-to-click, natural scroll, disable while typing and ASUS Smart Gesture edges")
            trailingIcon: "chevron_right"
            onClicked: root.nState.goTo({
                page: PageRegistry.find("input"),
                path: [],
                tab: "input"
            })
        }

        ConfirmDialog {
            id: confirmDialog

            hostFlickable: root.flickable
        }

        AppPickerDialog {
            id: appPicker

            hostFlickable: root.flickable
        }
    }

    // What a gesture does: as usual, nothing, one of the actions, or an app
    component GestureRow: SelectRow {
        id: gestureRow

        required property var modelData
        property bool screen
        readonly property string choice: Gestures.choice(screen ? `touch-${modelData.key}` : modelData.key)
        readonly property string app: choice.startsWith("app:") ? choice.slice(4) : ""

        function choose(value: string): void {
            if (screen)
                Gestures.setTouch(modelData.key, value);
            else
                Gestures.setPad(modelData.key, value);
        }

        enabled: !screen || root.hyprflowLoaded
        opacity: enabled ? 1 : 0.38
        segmentedAllowed: false
        label: modelData.name
        subtext: choice ? Tr.tr("Usually: %1").arg(modelData.usual) : ""
        menuItems: gestureItems.instances
        active: menuItems.find(i => i.value === (app ? "app" : choice)) ?? menuItems[0] ?? null
        onSelected: item => {
            if (item.value === "app")
                appPicker.openPicker({
                    header: Tr.tr("Open an app with this gesture"),
                    includeRunning: false,
                    allowCustom: false,
                    onPicked: a => gestureRow.choose(`app:${String(a.id ?? "").replace(/\.desktop$/, "")}`)
                });
            else
                choose(item.value);
        }

        Variants {
            id: gestureItems

            model: [
                {
                    value: "",
                    text: gestureRow.modelData.usual,
                    icon: "check_circle"
                },
                {
                    value: "none",
                    text: Tr.tr("Nothing"),
                    icon: "block"
                },
                ...Gestures.actions.map(a => ({
                            value: a.id,
                            text: a.name,
                            icon: a.icon
                        })),
                {
                    value: "app",
                    text: gestureRow.app ? (DesktopEntries.byId(gestureRow.app)?.name ?? gestureRow.app) : Tr.tr("Open an app…"),
                    icon: "open_in_new"
                }
            ].filter((m, i) => i !== 1 || gestureRow.modelData.usual !== Tr.tr("Nothing"))

            MenuItem {
                required property var modelData

                text: modelData.text
                icon: modelData.icon
                value: modelData.value
            }
        }
    }

    component EdgeRow: SelectRow {
        required property string edge

        enabled: root.hyprflowLoaded
        opacity: root.hyprflowLoaded ? 1 : 0.38
        segmentedAllowed: false
        menuItems: [
            MenuItem {
                text: Tr.tr("Shell panel (follow finger)")
                value: "shell"
            },
            MenuItem {
                text: Tr.tr("App launcher")
                value: "global caelestia:touchBottom"
            },
            MenuItem {
                text: Tr.tr("Window overview")
                value: "overview"
            },
            MenuItem {
                text: Tr.tr("Off")
                value: "none"
            }
        ]
        active: menuItems.find(i => i.value === (root.edges[edge] ?? "none")) ?? menuItems[menuItems.length - 1]
        onSelected: item => root.setEdge(edge, item.value)
    }

    component AppTouchRow: ConnectedRect {
        id: row

        required property string modelData
        readonly property bool open: root.openApp === modelData
        readonly property DesktopEntry desktopEntry: DesktopEntries.heuristicLookup(modelData) ?? DesktopEntries.byId(modelData)
        readonly property string displayName: desktopEntry ? desktopEntry.name : modelData
        readonly property bool hasEdgeHover: root.hasAppFlag(modelData, "touch_window_edges", "zen,firefox,librewolf")
        readonly property bool hasEmulate: root.hasAppFlag(modelData, "touch_emulate", "")
        readonly property bool hasOwnGestures: root.hasAppFlag(modelData, "touch_own_gestures", "zen")
        readonly property bool hasDisableGestures: root.hasAppFlag(modelData, "touch_disable_gestures", "")
        readonly property bool hasTerminal: root.hasAppFlag(modelData, "touch_terminals", "foot,kitty,alacritty,wezterm,ghostty,konsole,gnome-terminal")

        Layout.fillWidth: true
        implicitHeight: rowLayout.implicitHeight + Tokens.padding.medium * 2

        Behavior on implicitHeight {
            Anim {
                type: Anim.DefaultSpatial
            }
        }

        Item {
            anchors.fill: parent
            clip: true

            StateLayer {
                anchors.fill: parent
                topLeftRadius: row.topLeftRadius
                topRightRadius: row.topRightRadius
                bottomLeftRadius: row.bottomLeftRadius
                bottomRightRadius: row.bottomRightRadius
                disabled: row.open
                onClicked: root.openApp = row.modelData
            }

            ColumnLayout {
                id: rowLayout

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Tokens.padding.medium
                anchors.leftMargin: Tokens.padding.largeIncreased
                anchors.rightMargin: Tokens.padding.largeIncreased
                spacing: Tokens.spacing.small

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Tokens.spacing.medium

                    Item {
                        implicitWidth: 28
                        implicitHeight: 28

                        ThemedIcon {
                            anchors.fill: parent
                            asynchronous: true
                            monochrome: true
                            visible: !!(row.desktopEntry?.icon)
                            source: row.desktopEntry?.icon ? Quickshell.iconPath(row.desktopEntry.icon, "application-x-executable") : ""
                        }

                        MaterialIcon {
                            anchors.centerIn: parent
                            visible: !(row.desktopEntry?.icon)
                            text: "apps"
                            color: Colours.palette.m3onSurfaceVariant
                            fontStyle: Tokens.font.icon.medium
                        }
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0

                        StyledText {
                            Layout.fillWidth: true
                            text: row.displayName
                            font: Tokens.font.body.small
                            elide: Text.ElideRight
                        }

                        StyledText {
                            Layout.fillWidth: true
                            text: {
                                const parts = [];
                                if (row.hasEdgeHover)
                                    parts.push(Tr.tr("edge-swipe bars"));
                                if (row.hasEmulate)
                                    parts.push(Tr.tr("mouse emulation"));
                                if (row.hasOwnGestures)
                                    parts.push(Tr.tr("own back/forward"));
                                if (row.hasDisableGestures)
                                    parts.push(Tr.tr("gestures off"));
                                if (row.hasTerminal)
                                    parts.push(Tr.tr("terminal Ctrl+Shift"));
                                return parts.join(", ") || Tr.tr("Default touch behaviour");
                            }
                            color: Colours.palette.m3outline
                            font: Tokens.font.label.small
                            elide: Text.ElideRight
                        }
                    }

                    IconButton {
                        icon: row.open ? "expand_less" : "expand_more"
                        type: IconButton.Text
                        onClicked: root.openApp = row.open ? "" : row.modelData
                    }

                    IconButton {
                        icon: "delete"
                        type: IconButton.Text
                        onClicked: confirmDialog.ask({
                            header: Tr.tr("Remove touch rules for %1?").arg(row.displayName),
                            body: Tr.tr("Resets this app back to the default touch behaviour."),
                            confirmLabel: Tr.trCtx("Remove", "button"),
                            onConfirm: () => root.removeApp(row.modelData)
                        })
                    }
                }

                GridLayout {
                    Layout.fillWidth: true
                    visible: row.open
                    columns: 2
                    columnSpacing: Tokens.spacing.medium
                    rowSpacing: Tokens.spacing.small

                    AppFlagSwitch {
                        text: Tr.tr("Swipe edges for hidden bars")
                        checked: row.hasEdgeHover
                        onToggled: checked => root.toggleAppFlag(row.modelData, "touch_window_edges", "zen,firefox,librewolf", checked)
                    }

                    AppFlagSwitch {
                        text: Tr.tr("Emulate mouse clicks & scroll")
                        checked: row.hasEmulate
                        onToggled: checked => root.toggleAppFlag(row.modelData, "touch_emulate", "", checked)
                    }

                    AppFlagSwitch {
                        text: Tr.tr("Has its own back/forward & side pulls")
                        checked: row.hasOwnGestures
                        onToggled: checked => root.toggleAppFlag(row.modelData, "touch_own_gestures", "zen", checked)
                    }

                    AppFlagSwitch {
                        text: Tr.tr("Disable system touch gestures")
                        checked: row.hasDisableGestures
                        onToggled: checked => root.toggleAppFlag(row.modelData, "touch_disable_gestures", "", checked)
                    }

                    AppFlagSwitch {
                        text: Tr.tr("Terminal copy/paste (Ctrl+Shift)")
                        checked: row.hasTerminal
                        onToggled: checked => root.toggleAppFlag(row.modelData, "touch_terminals", "foot,kitty,alacritty,wezterm,ghostty,konsole,gnome-terminal", checked)
                    }
                }
            }
        }
    }

    component AppFlagSwitch: Item {
        id: sw

        property string text
        property bool checked
        property bool disabled: !root.hyprflowLoaded

        signal toggled(checked: bool)

        Layout.fillWidth: true
        implicitHeight: Math.max((36 + (44 - 36) * ShellState.touch), swRow.implicitHeight + Tokens.padding.small * 2)

        StateLayer {
            disabled: sw.disabled
            radius: Tokens.rounding.small
            onClicked: sw.toggled(!sw.checked)
        }

        RowLayout {
            id: swRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Tokens.padding.extraSmall
            anchors.rightMargin: Tokens.padding.extraSmall
            spacing: Tokens.spacing.small

            StyledText {
                Layout.fillWidth: true
                text: sw.text
                font: Tokens.font.label.medium
                opacity: sw.disabled ? 0.38 : 1
                elide: Text.ElideRight
            }

            StyledSwitch {
                cLayer: 3
                checked: sw.checked
                disabled: sw.disabled
                onToggled: sw.toggled(checked)
            }
        }
    }
}
