pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.services
import qs.modules.nexus
import qs.modules.nexus.common

// How windows look (Hyprland: gaps, borders, corners, blur, shadows,
// animations) and the screen's own frame (the shell's border).
PageBase {
    id: root

    // "5 5 5 5" (css gaps) -> 5
    function firstNumber(v: var, fallback: real): real {
        const n = parseFloat(String(v ?? "").split(/\s+/)[0]);
        return isNaN(n) ? fallback : n;
    }

    title: Tr.tr("Windows")

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Spacing")
        }

        StepperRow {
            label: Tr.tr("Gap between windows")
            subtext: Tr.tr("In pixels")
            value: root.firstNumber(HyprSettings.value("general:gaps_in", 5), 5)
            from: 0
            to: 40
            stepSize: 1
            onMoved: v => HyprSettings.setOption("general:gaps_in", v)
        }

        StepperRow {
            label: Tr.tr("Gap to the screen edges")
            subtext: Tr.tr("In pixels")
            value: root.firstNumber(HyprSettings.value("general:gaps_out", 10), 10)
            from: 0
            to: 80
            stepSize: 1
            onMoved: v => HyprSettings.setOption("general:gaps_out", v)
        }

        SectionHeader {
            icon: "open_with"
            text: Tr.tr("Moving & resizing")
        }

        ToggleRow {
            text: Tr.tr("Resize from window edges")
            subtext: Tr.tr("Drag an edge or a corner, or the gap between two windows")
            checked: HyprSettings.value("general:resize_on_border", false)
            onToggled: HyprSettings.setOption("general:resize_on_border", checked)
        }

        StepperRow {
            visible: HyprSettings.value("general:resize_on_border", false)
            label: Tr.tr("Reach of the edges")
            subtext: Tr.tr("How far outside a window its edge can still be grabbed, in pixels")
            value: HyprSettings.value("general:extend_border_grab_area", 15)
            from: 0
            to: 40
            stepSize: 1
            onMoved: v => HyprSettings.setOption("general:extend_border_grab_area", v)
        }

        ToggleRow {
            text: Tr.tr("Magnetic floating windows")
            subtext: Tr.tr("A floating window sticks to the screen's edges and to other windows as it comes near")
            checked: HyprSettings.value("general:snap:enabled", false)
            onToggled: HyprSettings.setOption("general:snap:enabled", checked)
        }

        StepperRow {
            visible: HyprSettings.value("general:snap:enabled", false)
            label: Tr.tr("Magnet distance")
            subtext: Tr.tr("In pixels")
            value: HyprSettings.value("general:snap:window_gap", 10)
            from: 2
            to: 50
            stepSize: 2
            onMoved: v => {
                HyprSettings.setOption("general:snap:window_gap", v);
                HyprSettings.setOption("general:snap:monitor_gap", v);
            }
        }

        SectionHeader {
            icon: "select_window"
            text: Tr.tr("Borders & opacity")
        }

        StepperRow {
            label: Tr.tr("Border thickness")
            subtext: Tr.tr("The coloured line around windows; 0 for none")
            value: HyprSettings.value("general:border_size", 1)
            from: 0
            to: 10
            stepSize: 1
            onMoved: v => HyprSettings.setOption("general:border_size", v)
        }

        ColourRow {
            visible: HyprSettings.value("general:border_size", 1) > 0
            picker: colourPicker
            label: Tr.tr("Border colour")
            subtext: Tr.tr("The window in use")
            raw: HyprSettings.value("general:col.active_border", "")
            custom: HyprSettings.saved.config?.["general:col.active_border"] !== undefined
            onPicked: hex => HyprSettings.setOption("general:col.active_border", `rgba(${hex}ff)`)
            onReset: HyprSettings.unsetOption("general:col.active_border")
        }

        ColourRow {
            visible: HyprSettings.value("general:border_size", 1) > 0
            picker: colourPicker
            label: Tr.tr("Border colour of other windows")
            raw: HyprSettings.value("general:col.inactive_border", "")
            custom: HyprSettings.saved.config?.["general:col.inactive_border"] !== undefined
            onPicked: hex => HyprSettings.setOption("general:col.inactive_border", `rgba(${hex}ff)`)
            onReset: HyprSettings.unsetOption("general:col.inactive_border")
        }

        SliderRow {
            icon: "opacity"
            label: Tr.tr("Window opacity")
            subtext: Tr.tr("Applies to all non-fullscreen windows (use App rules to keep specific apps at 100%)")
            valueLabel: `${Math.round(HyprSettings.varValue("windowOpacity", 0.95) * 100)}%`
            // 50% .. 100%
            value: (HyprSettings.varValue("windowOpacity", 0.95) - 0.5) / 0.5
            onMoved: v => HyprSettings.setVar("windowOpacity", Math.round((0.5 + v * 0.5) * 100) / 100)
        }

        SliderRow {
            readonly property real current: HyprSettings.varValue("inactiveWindowOpacity", HyprSettings.varValue("windowOpacity", 0.95))

            icon: "opacity"
            label: Tr.tr("Opacity of windows you're not using")
            valueLabel: HyprSettings.saved.vars?.inactiveWindowOpacity === undefined ? Tr.tr("Same") : `${Math.round(current * 100)}%`
            // 50% .. 100%
            value: (current - 0.5) / 0.5
            // (as the window in use: follows that one again)
            onMoved: v => {
                const o = Math.round((0.5 + v * 0.5) * 100) / 100;
                HyprSettings.setVar("inactiveWindowOpacity", o === HyprSettings.varValue("windowOpacity", 0.95) ? undefined : o);
            }
        }

        SectionHeader {
            icon: "rounded_corner"
            text: Tr.tr("Corners")
        }

        StepperRow {
            label: Tr.tr("Window corners")
            subtext: Tr.tr("Radius of window corners; 0 for square")
            value: HyprSettings.value("decoration:rounding", 0)
            from: 0
            to: 40
            stepSize: 1
            onMoved: v => HyprSettings.setOption("decoration:rounding", v)
        }

        StepperRow {
            label: Tr.tr("Screen corners")
            subtext: Tr.tr("Rounding of the screen frame (maximized windows follow it)")
            value: Config.border.rounding
            from: 0
            to: 60
            stepSize: 1
            onMoved: v => {
                GlobalConfig.border.rounding = v;
                HyprSettings.reloadSoon();
            }
        }

        StepperRow {
            label: Tr.tr("Screen frame")
            subtext: Tr.tr("Thickness of the shell's frame around the screen; 0 for none")
            value: Config.border.thickness
            from: 0
            to: 30
            stepSize: 1
            onMoved: v => GlobalConfig.border.thickness = v
        }

        SliderRow {
            icon: "rounded_corner"
            label: Tr.tr("Shell roundness")
            subtext: Tr.tr("Panels, cards, buttons and menus")
            valueLabel: `${Math.round(Config.appearance.rounding.scale * 100)}%`
            // 0% (square) .. 200%
            value: Config.appearance.rounding.scale / 2
            onMoved: v => GlobalConfig.appearance.rounding.scale = Math.round(v * 40) / 20
        }

        SliderRow {
            icon: "density_medium"
            label: Tr.tr("Shell density")
            subtext: Tr.tr("Room around and between things in panels and menus: less fits more on the screen, more is easier to touch")
            valueLabel: `${Math.round(Config.appearance.padding.scale * 100)}%`
            // 70% .. 130%
            value: Math.max(0, Math.min(1, (Config.appearance.padding.scale - 0.7) / 0.6))
            onMoved: v => {
                const scale = Math.round((0.7 + v * 0.6) * 20) / 20;
                GlobalConfig.appearance.padding.scale = scale;
                GlobalConfig.appearance.spacing.scale = scale;
            }
        }

        SectionHeader {
            text: Tr.tr("Effects")
        }

        NavRow {
            Layout.fillWidth: true
            icon: "blur_on"
            text: Tr.tr("Blur")
            subtext: Tr.tr("All blur settings (windows, panels, widgets) are in Wallpaper & style › Effects")
            onClicked: root.nState.goTo({
                page: PageRegistry.find("effects"),
                tab: "effects",
                path: [],
                text: Tr.tr("Blur")
            })
        }

        ToggleRow {
            text: Tr.tr("Shadows")
            checked: HyprSettings.value("decoration:shadow:enabled", true)
            onToggled: HyprSettings.setOption("decoration:shadow:enabled", checked)
        }

        StepperRow {
            visible: HyprSettings.value("decoration:shadow:enabled", true)
            label: Tr.tr("Shadow size")
            value: HyprSettings.value("decoration:shadow:range", 15)
            from: 2
            to: 60
            stepSize: 2
            onMoved: v => HyprSettings.setOption("decoration:shadow:range", v)
        }

        ColourRow {
            visible: HyprSettings.value("decoration:shadow:enabled", true)
            picker: colourPicker
            label: Tr.tr("Shadow colour")
            raw: HyprSettings.value("decoration:shadow:color", "")
            custom: HyprSettings.saved.config?.["decoration:shadow:color"] !== undefined
            onPicked: hex => HyprSettings.setOption("decoration:shadow:color", `rgba(${hex}66)`)
            onReset: HyprSettings.unsetOption("decoration:shadow:color")
        }

        ToggleRow {
            text: Tr.tr("Glow")
            subtext: Tr.tr("A soft light around windows")
            checked: HyprSettings.value("decoration:glow:enabled", false)
            onToggled: HyprSettings.setOption("decoration:glow:enabled", checked)
        }

        StepperRow {
            visible: HyprSettings.value("decoration:glow:enabled", false)
            label: Tr.tr("Glow size")
            value: HyprSettings.value("decoration:glow:range", 10)
            from: 2
            to: 60
            stepSize: 2
            onMoved: v => HyprSettings.setOption("decoration:glow:range", v)
        }

        ColourRow {
            visible: HyprSettings.value("decoration:glow:enabled", false)
            picker: colourPicker
            label: Tr.tr("Glow colour")
            raw: HyprSettings.value("decoration:glow:color", "")
            custom: HyprSettings.saved.config?.["decoration:glow:color"] !== undefined
            onPicked: hex => HyprSettings.setOption("decoration:glow:color", `rgba(${hex}cc)`)
            onReset: HyprSettings.unsetOption("decoration:glow:color")
        }

        ToggleRow {
            text: Tr.tr("Dim inactive windows")
            subtext: Tr.tr("Windows you're not using are slightly darker")
            checked: HyprSettings.value("decoration:dim_inactive", false)
            onToggled: HyprSettings.setOption("decoration:dim_inactive", checked)
        }

        ToggleRow {
            text: Tr.tr("Animations")
            subtext: Tr.tr("Windows and workspaces move instead of appearing at once")
            checked: HyprSettings.value("animations:enabled", true)
            onToggled: HyprSettings.setOption("animations:enabled", checked)
        }

        SectionHeader {
            icon: "web_asset"
            text: Tr.tr("Behaviour")
        }

        ToggleRow {
            text: Tr.tr("Ask when an app stops responding")
            subtext: Tr.tr("Offers to close it or wait")
            checked: HyprSettings.value("misc:enable_anr_dialog", true)
            onToggled: HyprSettings.setOption("misc:enable_anr_dialog", checked)
        }

        ToggleRow {
            text: Tr.tr("Apps take their terminal's place")
            subtext: Tr.tr("An app started from a terminal hides that terminal until it closes")
            checked: HyprSettings.value("misc:enable_swallow", false)
            onToggled: {
                // (saved first: a setting that changes puts the switch back to what's saved)
                const on = checked;
                HyprSettings.setOption("misc:enable_swallow", on);
                if (on)
                    HyprSettings.setOption("misc:swallow_regex", "^(foot|footclient|kitty|Alacritty)$");
            }
        }

        ToggleRow {
            text: Tr.tr("Close an empty special workspace")
            subtext: Tr.tr("It goes away with its last window")
            checked: HyprSettings.value("misc:close_special_on_empty", true)
            onToggled: HyprSettings.setOption("misc:close_special_on_empty", checked)
        }

        ColourPickerDialog {
            id: colourPicker

            hostFlickable: root.flickable
        }
    }
}
