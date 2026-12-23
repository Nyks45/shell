pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.components.filedialog
import qs.services
import qs.modules.nexus.common

// Monitors (resolution, refresh rate, scale, rotation, VRR, HDR) and night
// light. A display change has to be kept within 15 seconds or it's undone, in
// case the screen went black.
PageBase {
    id: root

    property var monitors: []
    property string selectedName
    readonly property var monitor: monitors.find(m => m.name === selectedName) ?? monitors.find(m => m.focused) ?? monitors.find(m => !m.disabled) ?? monitors[0] ?? null

    // "2560x1440" -> [rates], from the monitor's modes
    readonly property var modes: {
        const out = {};
        for (const m of monitor?.availableModes ?? []) {
            const match = m.match(/^(\d+)x(\d+)@([\d.]+)Hz$/);
            if (!match)
                continue;
            const res = `${match[1]}x${match[2]}`;
            (out[res] = out[res] ?? []).push(parseFloat(match[3]));
        }
        return out;
    }
    readonly property list<string> resolutions: Object.keys(modes).sort((a, b) => {
        const [aw, ah] = a.split("x").map(Number), [bw, bh] = b.split("x").map(Number);
        return bw * bh - aw * ah;
    })
    readonly property string resolution: monitor ? `${monitor.width}x${monitor.height}` : ""

    // Scales Hyprland takes for this resolution: the screen divided into
    // whole pixels (1.5 on 2560 x 1440 isn't one; 1.6 is). The current one too.
    readonly property list<real> scales: {
        if (!monitor)
            return [1];
        const whole = x => Math.abs(x - Math.round(x)) < 0.01;
        const valid = [1, 1.25, 4 / 3, 1.5, 1.6, 5 / 3, 1.75, 2, 2.5, 3].filter(s => whole(monitor.width / s) && whole(monitor.height / s));
        if (!valid.some(s => Math.abs(s - monitor.scale) < 0.01))
            valid.push(monitor.scale);
        return valid.sort((a, b) => a - b);
    }

    // Debounced slider state so moving SDR / Warmth sliders doesn't restart or reload per step
    property real pendingSdr: -1
    property int pendingTemp: -1

    readonly property var night: HyprSettings.saved.nightLight ?? {}
    readonly property string nightSchedule: night.schedule ?? (night.always ? "always" : "custom")
    // A laptop-style backlight (brightnessctl); external monitors go over DDC
    property bool hasBacklight
    readonly property bool internal: isInternal(monitor)
    // Colours can change while an app fills this screen
    readonly property bool appColours: PanelColours.supported && !!PanelColours.primaries[monitor?.name ?? ""] && monitor?.colorManagementPreset !== "hdr" && !HyprSettings.saved.monitors?.[monitor?.name ?? ""]?.icc
    // The ones showing a picture of their own (a mirror has no place of its own)
    readonly property var inUse: monitors.filter(m => !m.disabled)
    property bool hasDdcutil: true
    property bool hasI2cDev: true

    function isInternal(m: var): bool {
        return /^(eDP|LVDS|DSI)/.test(m?.name ?? "");
    }

    function monitorTitle(m: var): string {
        if (!m)
            return "";
        if (isInternal(m))
            return Tr.tr("Built-in screen");
        const name = m.model || m.make;
        return name ? `${name} (${m.name})` : m.name;
    }

    function select(name: string): void {
        if (name === selectedName)
            return;
        if (sdrDebounce.running) {
            sdrDebounce.stop();
            applySdr();
        }
        pendingSdr = -1;
        selectedName = name;
        rebind();
    }

    // A monitor's settings now, as hypr-settings keeps them
    function currentSettings(m = monitor): var {
        const known = HyprSettings.saved.monitors?.[m.name];
        // Turned off it has no mode or place, as a mirror no place: the saved ones, else its own
        const off = !!m.disabled || !(m.width > 0);
        const placed = !off && !HyprSettings.mirrorSource(m, monitors);
        return {
            description: m.description,
            mode: off ? known?.mode ?? "preferred" : `${m.width}x${m.height}@${m.refreshRate.toFixed(2)}`,
            position: placed ? `${m.x}x${m.y}` : known?.position ?? "auto",
            scale: off ? known?.scale ?? "auto" : m.scale,
            vrr: HyprSettings.saved.monitors?.[m.name]?.vrr ?? (m.vrr ? 1 : 0),
            transform: m.transform,
            hdr: m.colorManagementPreset === "hdr",
            disabled: !!m.disabled,
            mirror: HyprSettings.mirrorSource(m, monitors),
            icc: HyprSettings.saved.monitors?.[m.name]?.icc ?? "",
            sdrbrightness: HyprSettings.sdrScale(m.name),
            tenBit: HyprSettings.saved.monitors?.[m.name]?.tenBit,
            hdrFilms: HyprSettings.saved.monitors?.[m.name]?.hdrFilms
        };
    }

    function change(changes: var): void {
        if (!monitor)
            return;
        const running = currentSettings();
        HyprSettings.changeMonitorWithRevert(monitor.name, Object.assign({}, running, changes), running);
        refreshTimer.restart();
    }

    // Several monitors' new places at once: { name: { x, y } }, kept or undone together
    function place(places: var): void {
        for (const [name, p] of Object.entries(places)) {
            const m = monitors.find(x => x.name === name);
            if (!m || (m.x === p.x && m.y === p.y))
                continue;
            const running = currentSettings(m);
            HyprSettings.changeMonitorWithRevert(name, Object.assign({}, running, {
                position: `${p.x}x${p.y}`
            }), running);
        }
        refreshTimer.restart();
    }

    function keep(): void {
        HyprSettings.keepDisplayChange();
    }

    function revert(): void {
        HyprSettings.revertDisplayChange();
    }

    function applySdr(): void {
        if (pendingSdr < 0 || !monitor)
            return;
        HyprSettings.setMonitor(monitor.name, Object.assign(currentSettings(), {
            sdrbrightness: pendingSdr
        }));
        refreshTimer.restart();
    }

    // Picking from a menu or flipping a switch replaces the row's binding with
    // the picked value: after going back, follow the monitor again.
    function rebind(): void {
        resRow.active = Qt.binding(() => resItems.instances.find(i => i.value === root.resolution) ?? null);
        rateRow.active = Qt.binding(() => rateItems.instances.find(i => Math.abs(i.value - (root.monitor?.refreshRate ?? 0)) < 0.05) ?? null);
        scaleRow.active = Qt.binding(() => scaleItems.instances.find(i => Math.abs(i.value - (root.monitor?.scale ?? 1)) < 0.01) ?? null);
        orientationRow.active = Qt.binding(() => orientationRow.menuItems.find(i => i.value === (root.monitor?.transform ?? 0)) ?? null);
        vrrRow.active = Qt.binding(() => vrrRow.menuItems.find(i => i.value === (HyprSettings.saved.monitors?.[root.monitor?.name]?.vrr ?? (root.monitor?.vrr ? 1 : 0))) ?? null);
        hdrRow.checked = Qt.binding(() => root.monitor?.colorManagementPreset === "hdr");
        monitorRow.active = Qt.binding(() => monitorItems.instances.find(i => i.value === root.monitor?.name) ?? null);
        useRow.checked = Qt.binding(() => !root.monitor?.disabled);
        mirrorRow.active = Qt.binding(() => {
            const source = HyprSettings.mirrorSource(root.monitor, root.monitors);
            return source ? mirrorItems.instances.find(i => i.value === source) ?? null : noMirror;
        });
    }

    function refresh(): void {
        monitorsProc.running = false;
        monitorsProc.running = true;
    }

    function halfHourSlots(startHour: int, endHour: int): var {
        const out = [];
        for (let slot = startHour * 2; slot <= endHour * 2 + 1; slot++) {
            const hh = String(Math.floor(slot / 2)).padStart(2, "0");
            const mm = slot % 2 === 0 ? "00" : "30";
            out.push(`${hh}:${mm}`);
        }
        return out;
    }

    function displayInfoLabel(): string {
        if (!monitor)
            return Tr.tr("No monitor");
        const parts = [monitor.make, monitor.model].filter(s => s && !/^fallback$/i.test(s));
        return parts.join(" ") || monitor.model || monitor.name;
    }

    function displayInfoSubtext(): string {
        if (!monitor)
            return "";
        const rate = Math.abs(monitor.refreshRate - Math.round(monitor.refreshRate)) < 0.05 ? Math.round(monitor.refreshRate) : monitor.refreshRate.toFixed(1);
        const parts = [
            monitor.name,
            `${monitor.width} × ${monitor.height}`,
            Tr.tr("%1 Hz").arg(rate),
            `${Math.round((monitor.scale ?? 1) * 100)}%`
        ];
        if ((monitor.physicalWidth ?? 0) > 0 && (monitor.physicalHeight ?? 0) > 0)
            parts.push(`${(Math.hypot(monitor.physicalWidth, monitor.physicalHeight) / 25.4).toFixed(1)}"`);
        parts.push(monitor.colorManagementPreset === "hdr" ? Tr.tr("HDR") : Tr.tr("SDR"));
        return parts.join(" · ");
    }

    function sunTime(raw: var, fallback: string, utcMs = NaN): string {
        return HyprSettings.sunTime(raw, fallback, utcMs);
    }

    function setNight(changes: var): void {
        const nextChanges = Object.assign({}, changes);
        if ("schedule" in nextChanges)
            nextChanges.always = nextChanges.schedule === "always";
        HyprSettings.setNightLight(nextChanges); // ScreenTone follows
    }

    title: Tr.tr("Display")

    Component.onCompleted: {
        refresh();
        if (!Weather.cc)
            Weather.reload();
    }
    Component.onDestruction: {
        if (sdrDebounce.running) {
            sdrDebounce.stop();
            applySdr();
        }
        if (nightDebounce.running) {
            nightDebounce.stop();
            const t = pendingTemp;
            pendingTemp = -1;
            if (t >= 0)
                HyprSettings.setNightLight({
                    temperature: t
                });
        }
    }

    // Keep these settings? (not in the scrolling part: the row that was changed is often far down)
    pinnedShown: HyprSettings.displayUndo !== null
    pinned: Component {
        ConnectedRect {
            standalone: true
            implicitHeight: Math.ceil(keepLayout.implicitHeight) + Tokens.padding.large * 2
            fillColour: Colours.palette.m3secondaryContainer

            RowLayout {
                id: keepLayout

                anchors.fill: parent
                anchors.margins: Tokens.padding.large
                anchors.leftMargin: Tokens.padding.largeIncreased
                spacing: Tokens.spacing.medium

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0

                    StyledText {
                        text: Tr.tr("Keep these display settings?")
                        font: Tokens.font.body.medium
                        color: Colours.palette.m3onSecondaryContainer
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: Tr.tr("Going back to the previous ones in %1 s").arg(HyprSettings.displayCountdown)
                        font: Tokens.font.label.medium
                        color: Colours.palette.m3onSecondaryContainer
                        elide: Text.ElideRight
                    }
                }

                TextButton {
                    text: Tr.tr("Revert")
                    type: TextButton.Text
                    onClicked: root.revert()
                }

                TextButton {
                    text: Tr.tr("Keep")
                    onClicked: root.keep()
                }
            }
        }
    }

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        // Several monitors: where they are to each other, which one the rest of the page is
        // about, on/off, mirroring
        SectionHeader {
            visible: root.monitors.length > 1
            text: Tr.tr("Monitors")
        }

        ArrangementView {
            visible: root.monitors.length > 1
        }

        SelectRow {
            id: monitorRow

            visible: root.monitors.length > 1
            label: Tr.tr("Settings for")
            subtext: Tr.tr("Everything below is about this monitor. Super + P switches between extending, duplicating and one screen only")
            segmentedAllowed: false
            menuItems: monitorItems.instances
            active: monitorItems.instances.find(i => i.value === root.monitor?.name) ?? null
            onSelected: item => root.select(item.value)

            Variants {
                id: monitorItems

                model: root.monitors

                MenuItem {
                    required property var modelData

                    text: root.monitorTitle(modelData)
                    value: modelData.name
                }
            }
        }

        ToggleRow {
            id: useRow

            readonly property bool last: root.inUse.length <= 1 && !root.monitor?.disabled

            visible: root.monitors.length > 1
            text: Tr.tr("Use this monitor")
            subtext: last ? Tr.tr("The last monitor in use can't be turned off") : ""
            disabled: last
            checked: !root.monitor?.disabled
            onToggled: root.change({
                disabled: !checked
            })
        }

        SelectRow {
            id: mirrorRow

            visible: root.monitors.length > 1 && !root.monitor?.disabled
            label: Tr.tr("Mirror")
            subtext: Tr.tr("Show the same picture as another monitor")
            segmentedAllowed: false
            menuItems: [noMirror, ...mirrorItems.instances]
            active: {
                const source = HyprSettings.mirrorSource(root.monitor, root.monitors);
                return source ? mirrorItems.instances.find(i => i.value === source) ?? null : noMirror;
            }
            onSelected: item => root.change({
                    mirror: item.value
                })

            MenuItem {
                id: noMirror

                text: Tr.tr("Don't mirror")
                value: ""
            }

            Variants {
                id: mirrorItems

                // (not one that's off or is a mirror itself)
                model: root.inUse.filter(m => m.name !== root.monitor?.name && !HyprSettings.mirrorSource(m, root.monitors))

                MenuItem {
                    required property var modelData

                    text: root.monitorTitle(modelData)
                    value: modelData.name
                }
            }
        }

        SectionHeader {
            text: Tr.tr("Brightness & colour")
        }

        // Brightness: the screen's backlight, or over DDC/CI for external
        // monitors (ddcutil; slow, so the service sends at most two a second)
        SliderRow {
            readonly property var bm: root.monitor ? Brightness.getMonitor(root.monitor.name) : null

            visible: !!bm && (bm.isDdc || bm.isAppleDisplay || (root.internal && root.hasBacklight))
            icon: "brightness_6"
            label: Tr.tr("Brightness")
            valueLabel: `${Math.round((bm?.brightness ?? 0) * 100)}%`
            value: bm?.brightness ?? 0
            onMoved: v => bm?.setBrightness(v)
        }

        StepperRow {
            label: Tr.tr("Brightness step")
            subtext: Tr.tr("Amount the brightness changes per scroll or key press (%)")
            value: Math.round(GlobalConfig.services.brightnessIncrement * 100)
            from: 1
            to: 50
            stepSize: 1
            onMoved: v => GlobalConfig.services.brightnessIncrement = v / 100
        }

        // How a wide-gamut screen shows ordinary (sRGB) colours: converted by the display hardware
        SelectRow {
            visible: !!PanelColours.primaries[root.monitor?.name ?? ""] && root.monitor?.colorManagementPreset !== "hdr" && !iccRow.iccPath
            label: Tr.tr("Colours")
            subtext: PanelColours.supported ? Tr.tr("This screen can show more than apps ask for. Natural: skin, photos and web colours as they were made. Vivid: everything more saturated. No effect on battery life") : Tr.tr("Can be changed after the next login (it needs the updated Hyprland)")
            enabled: PanelColours.supported
            opacity: enabled ? 1 : 0.6
            menuItems: [
                MenuItem {
                    text: Tr.tr("Vivid")
                    value: "vivid"
                },
                MenuItem {
                    text: Tr.tr("Balanced")
                    value: "balanced"
                },
                MenuItem {
                    text: Tr.tr("Natural")
                    value: "natural"
                }
            ]
            active: menuItems.find(i => i.value === PanelColours.mode(root.monitor?.name ?? "")) ?? null
            onSelected: item => PanelColours.setMode(root.monitor.name, item.value)
        }

        // The same while an app fills the screen, by what it shows or per app
        SelectRow {
            visible: root.appColours
            label: Tr.tr("Games in fullscreen")
            subtext: Tr.tr("Only while a game fills the screen; the desktop keeps its own colours")
            menuItems: gameModes.instances
            active: gameModes.instances.find(i => i.value === PictureModes.kindModes.game) ?? null
            onSelected: item => PictureModes.setKind("game", item.value)

            ColourModes {
                id: gameModes
            }
        }

        SelectRow {
            visible: root.appColours
            label: Tr.tr("Films and videos in fullscreen")
            menuItems: videoModes.instances
            active: videoModes.instances.find(i => i.value === PictureModes.kindModes.video) ?? null
            onSelected: item => PictureModes.setKind("video", item.value)

            ColourModes {
                id: videoModes
            }
        }

        SelectRow {
            visible: root.appColours
            label: Tr.tr("Photos in fullscreen")
            menuItems: photoModes.instances
            active: photoModes.instances.find(i => i.value === PictureModes.kindModes.photo) ?? null
            onSelected: item => PictureModes.setKind("photo", item.value)

            ColourModes {
                id: photoModes
            }
        }

        Repeater {
            model: root.appColours ? PictureModes.apps : []

            SelectRow {
                id: appRow

                required property var modelData

                label: Tr.tr("%1 in fullscreen").arg(modelData.name)
                menuItems: appModes.instances
                active: appModes.instances.find(i => i.value === (PictureModes.appModes[modelData.cls] ?? "")) ?? null
                onSelected: item => PictureModes.setApp(modelData.cls, item.value)

                ColourModes {
                    id: appModes

                    none: ({
                            game: Tr.tr("Like games"),
                            video: Tr.tr("Like videos"),
                            photo: Tr.tr("Like photos")
                        })[appRow.modelData.kind] ?? Tr.tr("Like the desktop")
                }
            }
        }

        SliderRow {
            readonly property real shadows: PictureModes.preview ? PictureModes.previewShadows : PictureModes.shadows

            visible: PictureModes.supported && root.monitor?.colorManagementPreset !== "hdr"
            icon: "movie"
            label: Tr.tr("Shadow detail in films")
            subtext: Tr.tr("Opens up dark scenes while a film or video fills the screen; black stays black. Shown on the whole screen while you set it")
            valueLabel: shadows > 0 ? `${Math.round(shadows * 200)}%` : Tr.tr("Off")
            value: shadows * 2
            onMoved: v => PictureModes.setShadows(root.monitor.name, Math.round(v * 20) / 40)
        }

        ToggleRow {
            visible: root.monitor?.colorManagementPreset !== "hdr"
            text: Tr.tr("Smoother gradients (10-bit)")
            subtext: Tr.tr("Four times finer steps between shades: less banding in dark scenes, shadows and blur, most visible on an OLED at low brightness")
            checked: /101010/.test(root.monitor?.currentFormat ?? "")
            onToggled: root.change({
                tenBit: checked
            })
        }

        ToggleRow {
            visible: root.internal && root.hasBacklight && root.monitor?.colorManagementPreset !== "hdr"
            text: Tr.tr("Flicker-free dimming")
            subtext: Tr.tr("At low brightness the picture gets darker instead of the panel, which would flicker there. Best together with 10-bit. Screenshots aren't darker")
            checked: ScreenTone.flickerFree
            onToggled: Laptop.set("flickerFree", checked)
        }

        SliderRow {
            visible: root.internal && root.hasBacklight && ScreenTone.flickerFree
            icon: "flare"
            label: Tr.tr("Keep the panel at least at")
            subtext: Tr.tr("Higher if you still notice flicker, lower for finer dark shades")
            valueLabel: `${Math.round(ScreenTone.flickerFloor * 100)}%`
            value: (ScreenTone.flickerFloor - 0.1) / 0.5
            onMoved: v => Laptop.set("flickerFloor", Math.round((0.1 + v * 0.5) * 20) / 20)
        }

        ToggleRow {
            visible: root.internal && Laptop.hasColourSensor
            text: Tr.tr("White follows the room's light")
            subtext: checked && ScreenTone.roomTemp > 0 ? Tr.tr("White looks like paper would here (the room's light is about %1 K)").arg(Math.round(ScreenTone.roomTemp / 100) * 100) : Tr.tr("A little warmer in warm light, cooler in daylight, like paper would look")
            checked: ScreenTone.roomWhite
            onToggled: Laptop.set("roomWhite", checked)
        }

        ToggleRow {
            text: Tr.tr("Reading mode")
            subtext: Tr.tr("Softer white and calmer colours for long texts. Also in the quick settings")
            checked: ScreenTone.reading
            onToggled: ScreenTone.setReading(checked)
        }

        ToggleRow {
            text: Tr.tr("Night light")
            subtext: Tr.tr("Warmer colours in the evening, easier on the eyes")
            checked: root.night.enabled ?? false
            onToggled: root.setNight({
                enabled: checked
            })
        }

        SliderRow {
            readonly property int effectiveTemp: root.pendingTemp >= 0 ? root.pendingTemp : (root.night.temperature ?? 4000)

            enabled: root.night.enabled ?? false
            icon: "thermostat"
            label: Tr.tr("Strength")
            subtext: Tr.tr("0% neutral · 100% warmest")
            valueLabel: `${Math.round((6500 - effectiveTemp) / 40)}%`
            // 6500 K (0%) .. 2500 K (100%)
            value: (6500 - effectiveTemp) / 4000
            onMoved: v => {
                root.pendingTemp = Math.round((6500 - v * 4000) / 100) * 100;
                nightDebounce.restart();
            }
        }

        SelectRow {
            label: Tr.tr("Schedule")
            subtext: root.nightSchedule === "sun" ? Tr.tr("Sunset (%1) to sunrise (%2)").arg(root.sunTime(Weather.cc?.sunset, "20:00", Weather.cc?.sunsetUtcMs)).arg(root.sunTime(Weather.cc?.sunrise, "07:00", Weather.cc?.sunriseUtcMs)) : root.nightSchedule === "always" ? Tr.tr("Active all day") : Tr.tr("Turn on and off at chosen hours")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Sunset to sunrise")
                    value: "sun"
                },
                MenuItem {
                    text: Tr.tr("Custom hours")
                    value: "custom"
                },
                MenuItem {
                    text: Tr.tr("All day")
                    value: "always"
                }
            ]
            active: menuItems.find(i => i.value === root.nightSchedule) ?? null
            onSelected: item => root.setNight({
                    schedule: item.value
                })
        }

        SelectRow {
            visible: root.nightSchedule === "custom"
            label: Tr.tr("Turns on at")
            segmentedAllowed: false
            menuItems: fromItems.instances
            active: fromItems.instances.find(i => i.value === (root.night.from ?? "20:00")) ?? null
            fallbackText: root.night.from ?? "20:00"
            onSelected: item => root.setNight({
                    from: item.value
                })

            Variants {
                id: fromItems

                model: root.halfHourSlots(0, 23)

                MenuItem {
                    required property string modelData

                    text: modelData
                    value: modelData
                }
            }
        }

        SelectRow {
            visible: root.nightSchedule === "custom"
            label: Tr.tr("Turns off at")
            segmentedAllowed: false
            menuItems: toItems.instances
            active: toItems.instances.find(i => i.value === (root.night.to ?? "07:00")) ?? null
            fallbackText: root.night.to ?? "07:00"
            onSelected: item => root.setNight({
                    to: item.value
                })

            Variants {
                id: toItems

                model: root.halfHourSlots(0, 23)

                MenuItem {
                    required property string modelData

                    text: modelData
                    value: modelData
                }
            }
        }

        SelectRow {
            visible: root.nightSchedule !== "always"
            enabled: root.night.enabled ?? false
            opacity: enabled ? 1 : 0.6
            label: Tr.tr("Comes on slowly")
            subtext: Tr.tr("So slowly that it isn't seen changing; in the morning it goes the same way")
            menuItems: [
                MenuItem {
                    text: Tr.tr("At once")
                    value: 0
                },
                MenuItem {
                    text: Tr.tr("30 min")
                    value: 30
                },
                MenuItem {
                    text: Tr.tr("1 hour")
                    value: 60
                },
                MenuItem {
                    text: Tr.tr("2 hours")
                    value: 120
                }
            ]
            active: menuItems.find(i => i.value === ScreenTone.nightFade) ?? null
            fallbackText: Tr.tr("%1 min").arg(ScreenTone.nightFade)
            onSelected: item => root.setNight({
                    fade: item.value
                })
        }

        // No way to set this screen's brightness: say why
        RequirementRow {
            readonly property var bm: root.monitor ? Brightness.getMonitor(root.monitor.name) : null
            readonly property string what: Tr.tr("Install ddcutil for monitor brightness")
            property bool installing
            property bool installed

            visible: !!root.monitor && !root.monitor.disabled && !(root.internal && root.hasBacklight) && !(bm?.isDdc || bm?.isAppleDisplay)
            neutral: root.hasDdcutil && root.hasI2cDev
            icon: "brightness_6"
            text: !root.hasDdcutil ? Tr.tr("Brightness of external monitors needs ddcutil") : !root.hasI2cDev ? Tr.tr("Brightness: i2c-dev kernel module isn't loaded") : Tr.tr("Brightness: this monitor doesn't answer over DDC/CI")
            subtext: installing ? Tr.tr("Installing…") : installed ? Tr.tr("Installed. Log out and back in once so it may use the monitor's cable.") : !root.hasDdcutil ? Tr.tr("It sets the brightness over the display cable (DDC/CI). Installing it asks for your password.") : !root.hasI2cDev ? Tr.tr("ddcutil needs /dev/i2c-* devices from the i2c-dev kernel module to control external monitor brightness.") : Tr.tr("Turn DDC/CI on in the monitor's own menu, then open this page again. Some monitors and docks don't support it.")
            actionText: root.hasDdcutil || installing ? "" : Tr.tr("Install")
            // ddcutil talks to the monitor through /dev/i2c-*: the i2c group
            onAction: {
                installing = true;
                Admin.run("install", ["ddcutil"], what, ok => {
                    if (!ok) {
                        installing = false;
                        return;
                    }
                    Admin.run("join-group", ["i2c"], what, ok2 => {
                        installing = false;
                        installed = ok2;
                    });
                });
            }
        }

        SectionHeader {
            text: Tr.tr("Screen")
        }

        SelectRow {
            id: resRow

            label: Tr.tr("Resolution")
            subtext: Tr.tr("The first one is the screen's own")
            menuItems: resItems.instances
            active: resItems.instances.find(i => i.value === root.resolution) ?? null
            fallbackText: root.resolution.replace("x", " × ")
            onSelected: item => {
                // Keep the refresh rate if this resolution has it, else its fastest
                const rates = root.modes[item.value] ?? [];
                const rate = rates.find(r => Math.abs(r - root.monitor.refreshRate) < 0.5) ?? Math.max(...rates);
                root.change({
                    mode: `${item.value}@${rate.toFixed(2)}`
                });
            }

            Variants {
                id: resItems

                model: root.resolutions

                MenuItem {
                    required property string modelData

                    // Variants gives no index: the first resolution is the screen's own
                    text: root.resolutions.indexOf(modelData) === 0 ? Tr.tr("%1 (recommended)").arg(modelData.replace("x", " × ")) : modelData.replace("x", " × ")
                    value: modelData
                }
            }
        }

        SelectRow {
            id: rateRow

            label: Tr.tr("Refresh rate")
            subtext: Tr.tr("How many times a second the picture updates")
            segmentedAllowed: false
            menuItems: rateItems.instances
            active: rateItems.instances.find(i => Math.abs(i.value - (root.monitor?.refreshRate ?? 0)) < 0.05) ?? null
            fallbackText: Tr.tr("%1 Hz").arg(Math.round(root.monitor?.refreshRate ?? 0))
            onSelected: item => root.change({
                    mode: `${root.resolution}@${item.value.toFixed(2)}`
                })

            Variants {
                id: rateItems

                model: [...new Set((root.modes[root.resolution] ?? []).map(r => r.toFixed(2)))].map(Number).sort((a, b) => b - a)

                MenuItem {
                    required property real modelData

                    text: Tr.tr("%1 Hz").arg(Math.abs(modelData - Math.round(modelData)) < 0.05 ? Math.round(modelData) : modelData.toFixed(2))
                    value: modelData
                }
            }
        }

        SelectRow {
            id: scaleRow

            label: Tr.tr("Scale")
            subtext: Tr.tr("Size of text, apps and the shell")
            segmentedAllowed: false
            menuItems: scaleItems.instances
            active: scaleItems.instances.find(i => Math.abs(i.value - (root.monitor?.scale ?? 1)) < 0.01) ?? null
            fallbackText: `${Math.round((root.monitor?.scale ?? 1) * 100)}%`
            onSelected: item => root.change({
                    scale: item.value
                })

            Variants {
                id: scaleItems

                model: root.scales

                MenuItem {
                    required property real modelData

                    text: `${Math.round(modelData * 100)}%`
                    value: modelData
                }
            }
        }

        SelectRow {
            id: orientationRow

            label: Tr.tr("Orientation")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Landscape")
                    value: 0
                },
                MenuItem {
                    text: Tr.tr("Portrait")
                    value: 1
                },
                MenuItem {
                    text: Tr.tr("Landscape (flipped)")
                    value: 2
                },
                MenuItem {
                    text: Tr.tr("Portrait (flipped)")
                    value: 3
                }
            ]
            active: menuItems.find(i => i.value === (root.monitor?.transform ?? 0)) ?? null
            onSelected: item => root.change({
                    transform: item.value
                })
        }

        SectionHeader {
            text: Tr.tr("Advanced")
        }

        SelectRow {
            id: vrrRow

            label: Tr.tr("Variable refresh rate")
            subtext: Tr.tr("Matches the refresh rate to games to avoid tearing; some screens flicker with it")
            menuOnTop: true
            menuItems: [
                MenuItem {
                    text: Tr.tr("Off")
                    value: 0
                },
                MenuItem {
                    text: Tr.tr("On")
                    value: 1
                },
                MenuItem {
                    text: Tr.tr("Fullscreen apps only")
                    value: 2
                }
            ]
            active: menuItems.find(i => i.value === (HyprSettings.saved.monitors?.[root.monitor?.name]?.vrr ?? (root.monitor?.vrr ? 1 : 0))) ?? null
            onSelected: item => root.change({
                    vrr: item.value
                })
        }

        ToggleRow {
            id: hdrRow

            text: Tr.tr("HDR")
            readonly property bool usable: HyprSettings.hdrSupported || root.monitor?.colorManagementPreset === "hdr"
            subtext: usable ? Tr.tr("Brighter highlights and wider colours in HDR films and games. Everything else shows its own colours, less vivid than usual") : Tr.tr("Can be changed after the next login (it needs the updated Hyprland)")
            enabled: usable
            opacity: enabled ? 1 : 0.6
            checked: root.monitor?.colorManagementPreset === "hdr"
            onToggled: root.change({
                hdr: checked
            })
        }

        ToggleRow {
            visible: root.monitor?.colorManagementPreset !== "hdr"
            text: Tr.tr("HDR only for fullscreen films")
            subtext: HyprSettings.hdrFilmsSupported ? Tr.tr("When an HDR film in Arcadia (or an HDR game) fills the screen, the screen switches to HDR and back afterwards. The desktop stays as it is") : Tr.tr("Can be changed after the next login (it needs the updated Hyprland)")
            enabled: HyprSettings.hdrFilmsSupported
            opacity: enabled ? 1 : 0.6
            checked: HyprSettings.saved.monitors?.[root.monitor?.name ?? ""]?.hdrFilms ?? false
            onToggled: root.change({
                hdrFilms: checked
            })
        }

        SliderRow {
            visible: root.monitor?.colorManagementPreset === "hdr"
            icon: "brightness_high"
            label: Tr.tr("Brightness of normal content in HDR")
            valueLabel: `${Math.round((root.pendingSdr >= 0 ? root.pendingSdr : HyprSettings.sdrScale(root.monitor?.name ?? "")) * 100)}%`
            // 50% .. 200%
            value: ((root.pendingSdr >= 0 ? root.pendingSdr : HyprSettings.sdrScale(root.monitor?.name ?? "")) - 0.5) / 1.5
            onMoved: v => {
                root.pendingSdr = Math.round((0.5 + v * 1.5) * 20) / 20;
                sdrDebounce.restart();
            }
        }

        ConnectedRect {
            id: iccRow

            readonly property string iccPath: HyprSettings.saved.monitors?.[root.monitor?.name]?.icc ?? ""

            Layout.fillWidth: true
            implicitHeight: iccRowLayout.implicitHeight + Tokens.padding.medium * 2

            StateLayer {
                onClicked: iccPicker.open()
            }

            RowLayout {
                id: iccRowLayout

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Tokens.padding.largeIncreased
                spacing: Tokens.spacing.medium

                MaterialIcon {
                    text: "palette"
                    color: Colours.palette.m3onSurfaceVariant
                    fontStyle: Tokens.font.icon.medium
                    fill: 1
                }

                Column {
                    Layout.fillWidth: true
                    spacing: 0

                    StyledText {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        text: Tr.tr("Colour profile")
                        font: Tokens.font.body.small
                        elide: Text.ElideRight
                    }

                    StyledText {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        visible: text.length > 0
                        text: iccRow.iccPath ? iccRow.iccPath.split("/").pop() : Tr.tr("None: an ICC file from the screen's maker or a calibration")
                        color: Colours.palette.m3outline
                        font: Tokens.font.label.small
                        wrapMode: Text.WordWrap
                    }
                }

                TextButton {
                    visible: !!iccRow.iccPath
                    text: Tr.tr("Remove")
                    type: TextButton.Text
                    isRound: true
                    onClicked: confirmDialog.ask({
                        header: Tr.tr("Remove colour profile?"),
                        body: Tr.tr("Clears %1 from this monitor.").arg(iccRow.iccPath.split("/").pop()),
                        confirmLabel: Tr.tr("Remove"),
                        onConfirm: () => root.change({
                            icc: ""
                        })
                    })
                }

                TextButton {
                    text: iccRow.iccPath ? Tr.tr("Change…") : Tr.tr("Choose…")
                    type: TextButton.Tonal
                    isRound: true
                    onClicked: iccPicker.open()
                }
            }
        }

        SectionHeader {
            text: Tr.tr("Display information")
        }

        InfoRow {
            icon: "monitor"
            label: root.displayInfoLabel()
            subtext: root.displayInfoSubtext()
        }

        FileDialog {
            id: iccPicker

            title: Tr.tr("Select a colour profile")
            filterLabel: Tr.tr("ICC profiles")
            filters: ["icc", "icm"]
            onAccepted: path => {
                // (a profile converts by itself)
                if (PanelColours.mode(root.monitor.name) !== "vivid")
                    PanelColours.setMode(root.monitor.name, "vivid");
                root.change({
                    icc: path
                });
            }
        }

        // Non-visual helpers (the page takes one item: they live in its column)
        Connections {
            function onRawEvent(event: var): void {
                if (["monitoradded", "monitorremoved", "configreloaded"].includes(event.name))
                    refreshTimer.restart();
            }

            target: Hyprland
        }

        Connections {
            function onDisplayReverted(): void {
                refreshTimer.restart();
                root.rebind();
            }

            target: HyprSettings
        }

        Timer {
            id: refreshTimer

            interval: 600
            onTriggered: root.refresh()
        }

        Timer {
            id: sdrDebounce

            interval: 300
            onTriggered: root.applySdr()
        }

        Timer {
            id: nightDebounce

            interval: 300
            onTriggered: {
                const t = root.pendingTemp;
                root.pendingTemp = -1;
                if (t >= 0)
                    root.setNight({
                        temperature: t
                    });
            }
        }

        Process {
            running: true
            command: ["sh", "-c", "ls /sys/class/backlight 2>/dev/null | head -1; command -v ddcutil >/dev/null && echo @ddcutil; ls /dev/i2c-* >/dev/null 2>&1 && echo @i2cdev"]
            stdout: StdioCollector {
                onStreamFinished: {
                    root.hasDdcutil = text.includes("@ddcutil");
                    root.hasI2cDev = text.includes("@i2cdev");
                    root.hasBacklight = text.replace("@ddcutil", "").replace("@i2cdev", "").trim().length > 0;
                }
            }
        }

        Process {
            id: monitorsProc

            command: ["hyprctl", "-j", "monitors", "all"]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        root.monitors = JSON.parse(text).filter(m => !m.name.startsWith("HEADLESS") || Quickshell.env("CAELESTIA_NEXUS_HEADLESS"));
                    } catch (e) {}
                    if (!sdrDebounce.running)
                        root.pendingSdr = -1;
                }
            }
        }

        ConfirmDialog {
            id: confirmDialog

            hostFlickable: root.flickable
        }
    }

    // The monitors as boxes, to scale; drag one to move it. When dropped it snaps against the
    // nearest free side of another, so there are no gaps and no overlaps.
    component ColourModes: Variants {
        id: modes

        property string none: Tr.tr("Like the desktop")

        model: [["", none], ["vivid", Tr.tr("Vivid")], ["balanced", Tr.tr("Balanced")], ["natural", Tr.tr("Natural")]]

        MenuItem {
            required property var modelData

            text: modelData[1]
            value: modelData[0]
        }
    }

    component ArrangementView: ConnectedRect {
        id: arrangement

        readonly property var boxes: root.inUse.filter(m => m.width > 0 && !HyprSettings.mirrorSource(m, root.monitors)).map(m => {
            const rotated = m.transform % 2 === 1;
            return {
                name: m.name,
                title: root.monitorTitle(m),
                x: m.x,
                y: m.y,
                w: Math.round((rotated ? m.height : m.width) / m.scale),
                h: Math.round((rotated ? m.width : m.height) / m.scale)
            };
        })
        readonly property real minX: Math.min(...boxes.map(b => b.x))
        readonly property real minY: Math.min(...boxes.map(b => b.y))
        readonly property real spanW: Math.max(...boxes.map(b => b.x + b.w)) - minX
        readonly property real spanH: Math.max(...boxes.map(b => b.y + b.h)) - minY
        readonly property real k: boxes.length ? Math.min((width - 48) / spanW, (height - 48) / spanH, 0.09) : 1
        readonly property real originX: (width - spanW * k) / 2
        readonly property real originY: (height - spanH * k) / 2

        // The free place closest to (x, y) beside another monitor
        function snap(me: var, x: real, y: real): var {
            const others = boxes.filter(b => b.name !== me.name);
            const near = (v, a, b) => Math.max(a, Math.min(v, b));
            let best = null;
            for (const o of others) {
                // Each side of the other monitor: edges or middles lined up, or where it was let go
                const ys = [o.y, o.y + o.h - me.h, o.y + (o.h - me.h) / 2, near(y, o.y - me.h + 1, o.y + o.h - 1)];
                const xs = [o.x, o.x + o.w - me.w, o.x + (o.w - me.w) / 2, near(x, o.x - me.w + 1, o.x + o.w - 1)];
                const cands = [];
                ys.forEach((yy, i) => cands.push([o.x - me.w, yy, i], [o.x + o.w, yy, i]));
                xs.forEach((xx, i) => cands.push([xx, o.y - me.h, i], [xx, o.y + o.h, i]));
                for (const [cx, cy, i] of cands) {
                    if (others.some(b => cx < b.x + b.w && cx + me.w > b.x && cy < b.y + b.h && cy + me.h > b.y))
                        continue;
                    // (lined up wins unless it's clearly further away)
                    const d = Math.hypot(cx - x, cy - y) + (i === 3 ? 12 / k : 0);
                    if (!best || d < best.d)
                        best = {
                            x: Math.round(cx),
                            y: Math.round(cy),
                            d
                        };
                }
            }
            return best;
        }

        // Where everything goes with ME at p; nothing left of or above 0 (X11 apps get lost there)
        function placesWith(me: var, p: var): var {
            const all = boxes.map(b => b.name === me.name ? {
                name: b.name,
                x: p.x,
                y: p.y
            } : b);
            const dx = Math.min(...all.map(b => b.x)), dy = Math.min(...all.map(b => b.y));
            const out = {};
            for (const b of all)
                out[b.name] = {
                    x: b.x - dx,
                    y: b.y - dy
                };
            return out;
        }

        Layout.fillWidth: true
        implicitHeight: 220

        Repeater {
            model: arrangement.boxes

            StyledRect {
                id: box

                required property var modelData
                readonly property bool selected: modelData.name === root.monitor?.name

                x: arrangement.originX + (modelData.x - arrangement.minX) * arrangement.k
                y: arrangement.originY + (modelData.y - arrangement.minY) * arrangement.k
                width: modelData.w * arrangement.k - 2
                height: modelData.h * arrangement.k - 2
                radius: Tokens.rounding.small
                color: selected ? Colours.palette.m3primaryContainer : Colours.tPalette.m3surfaceContainerHighest
                border.width: selected ? 2 : 1
                border.color: selected ? Colours.palette.m3primary : Colours.palette.m3outlineVariant
                z: drag.active ? 2 : selected ? 1 : 0

                StyledText {
                    anchors.centerIn: parent
                    width: parent.width - Tokens.padding.small * 2
                    horizontalAlignment: Text.AlignHCenter
                    text: box.modelData.title
                    color: box.selected ? Colours.palette.m3onPrimaryContainer : Colours.palette.m3onSurface
                    font: Tokens.font.label.medium
                    wrapMode: Text.WordWrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                }

                DragHandler {
                    id: drag

                    enabled: arrangement.boxes.length > 1
                    // (the page doesn't scroll instead)
                    grabPermissions: PointerHandler.TakeOverForbidden
                    onActiveChanged: {
                        if (active) {
                            root.select(box.modelData.name);
                            return;
                        }
                        const p = arrangement.snap(box.modelData, (box.x - arrangement.originX) / arrangement.k + arrangement.minX, (box.y - arrangement.originY) / arrangement.k + arrangement.minY);
                        if (!p)
                            return;
                        // It stays there until the monitors are read again, which makes the boxes anew
                        box.x = arrangement.originX + (p.x - arrangement.minX) * arrangement.k;
                        box.y = arrangement.originY + (p.y - arrangement.minY) * arrangement.k;
                        root.place(arrangement.placesWith(box.modelData, p));
                    }
                }

                TapHandler {
                    onTapped: root.select(box.modelData.name)
                }
            }
        }
    }
}
