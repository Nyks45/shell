pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Caelestia.Config
import Caelestia.I18n
import Caelestia.State
import qs.components
import qs.services
import qs.modules.nexus
import qs.modules.nexus.common
import qs.modules.gamehub

// Gaming: Caelestia's game mode, screen tearing (lower latency), keeping the
// screen awake in fullscreen, and links to VRR and notifications in fullscreen.
PageBase {
    id: root

    title: Tr.tr("Gaming")

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Game mode")
        }

        RowButton {
            Layout.fillWidth: true
            icon: "sports_esports"
            text: Tr.tr("Open Game Hub")
            subtext: Tr.tr("Standalone cover-art launcher with Gamescope, Proton, telemetry, and overlay controls")
            onClicked: GameHubWindowFactory.create("", "")
        }

        ToggleRow {
            text: Tr.tr("Game mode")
            subtext: Tr.tr("Turns off animations, blur, shadows, gaps and rounding, and allows tearing, until it's turned off")
            checked: RuntimeState.gameMode
            onToggled: RuntimeState.gameMode = checked
        }

        SectionHeader {
            text: Tr.tr("Performance")
        }

        ToggleRow {
            text: Tr.tr("Allow screen tearing")
            subtext: Tr.tr("Lower input lag for games that ask for it; per app under Windows › App rules")
            checked: HyprSettings.value("general:allow_tearing", false)
            onToggled: HyprSettings.setOption("general:allow_tearing", checked)
        }

        ToggleRow {
            disabled: HyprSettings.values["plugin:hyprscrolling:fullscreen_screen_sized"] === undefined
            text: Tr.tr("Games open fullscreen")
            subtext: HyprSettings.values["plugin:hyprscrolling:fullscreen_screen_sized"] === undefined ? Tr.tr("Needs the hyprscroller plugin (the scrolling layout)") : Tr.tr("Older games that open at the screen's size go fullscreen instead of into a column")
            checked: HyprSettings.value("plugin:hyprscrolling:fullscreen_screen_sized", false)
            onToggled: HyprSettings.setOption("plugin:hyprscrolling:fullscreen_screen_sized", checked ? 1 : 0)
        }

        ToggleRow {
            text: Tr.tr("Fullscreen straight to the screen")
            subtext: Tr.tr("A fullscreen game or video skips the desktop's drawing: less delay and power. Turn off if fullscreen flickers")
            checked: HyprSettings.value("render:direct_scanout", 0) > 0
            onToggled: HyprSettings.setOption("render:direct_scanout", checked ? 1 : 0)
        }

        ToggleRow {
            text: Tr.tr("Cursor drawn by the screen hardware")
            subtext: Tr.tr("Moves without redrawing the desktop. Turn off if the cursor flickers or disappears in a game")
            checked: HyprSettings.value("cursor:no_hardware_cursors", 2) !== 1
            onToggled: HyprSettings.setOption("cursor:no_hardware_cursors", checked ? 2 : 1)
        }

        StepperRow {
            label: Tr.tr("Frame rate out of view")
            subtext: Tr.tr("For apps with \"keep drawing\" set that are on another workspace; lower saves power")
            value: HyprSettings.value("misc:render_unfocused_fps", 15)
            from: 1
            to: 60
            stepSize: 1
            onMoved: v => HyprSettings.setOption("misc:render_unfocused_fps", v)
        }

        NavRow {
            icon: "visibility"
            text: Tr.tr("Keep the screen awake in fullscreen")
            subtext: (HyprSettings.saved.fullscreenInhibit ? Tr.tr("On") : Tr.tr("Off")) + " · " + Tr.tr("On Power & sleep")
            onClicked: root.nState.goTo({
                page: PageRegistry.find("power"),
                path: [],
                text: Tr.tr("Stay awake in fullscreen apps"),
                sectionText: Tr.tr("Keep awake")
            })
        }

        NavRow {
            icon: "monitor"
            text: Tr.tr("Variable refresh rate")
            subtext: Tr.tr("FreeSync / G-Sync, on Display")
            onClicked: root.nState.goTo({
                page: PageRegistry.find("display"),
                path: [],
                text: Tr.tr("Variable refresh rate")
            })
        }

        NavRow {
            icon: "notifications"
            text: Tr.tr("Notifications over fullscreen apps")
            subtext: Tr.tr("On Notifications")
            onClicked: root.nState.goTo({
                page: PageRegistry.find("notifications"),
                path: [],
                text: Tr.tr("Show in fullscreen")
            })
        }
    }
}
