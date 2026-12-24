pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Services.UPower
import Caelestia.Services
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus
import qs.modules.nexus.common

// The laptop's own control centre (what MyASUS does on Windows): performance
// mode with fans and temperature, battery health and care, the keyboard
// backlight, the OLED panel's refresh, brightness and care, the camera,
// sensors, presence sensing and firmware. Readings from the Laptop service while the page is shown.
PageBase {
    id: root

    // The keyboard backlight's idle timeout: an idle action that saves the level
    // and turns it off, restored on input (brightnessctl -s / -r)
    readonly property list<string> kbdOff: ["brightnessctl", "-q", "-d", "asus::kbd_backlight", "-s", "set", "0"]
    readonly property list<string> kbdRestore: ["brightnessctl", "-q", "-d", "asus::kbd_backlight", "-r"]
    readonly property list<int> kbdTimeouts: [0, 10, 30, 60, 120, 300]
    property bool chargeLimitPending
    property bool cameraPending

    function kbdTimeoutEntry(): var {
        const list = GlobalConfig.general.idle.timeouts;
        for (let i = 0; i < list.count; i++) {
            const a = list.at(i).idleAction;
            if (String(typeof a === "string" ? a : a?.join(" ") ?? "").includes("kbd_backlight"))
                return {
                    index: i,
                    entry: list.at(i)
                };
        }
        return null;
    }

    function setKbdTimeout(secs: int): void {
        const list = GlobalConfig.general.idle.timeouts;
        const found = kbdTimeoutEntry();
        if (secs === 0) {
            if (found)
                list.remove(found.index);
            return;
        }
        if (found) {
            found.entry.timeout = secs;
            return;
        }
        list.insert({
            timeout: secs,
            idleAction: root.kbdOff,
            returnAction: root.kbdRestore,
            inhibitWhenAudio: false,
            respectInhibitors: false
        });
    }

    function secsLabel(s: int): string {
        if (s === 0)
            return Tr.tr("Never");
        if (s === 1)
            return Tr.tr("1 second");
        if (s < 60)
            return Tr.tr("%1 seconds").arg(s);
        return s === 60 ? Tr.tr("1 minute") : Tr.tr("%1 minutes").arg(s / 60);
    }

    function setChargeLimit(pct: int): void {
        chargeLimitPending = true;
        Admin.run("battery-limit", [String(pct)], Tr.tr("Set battery charge limit"), () => {
            chargeLimitPending = false;
            Laptop.refresh();
        });
    }

    function hours(h: real): string {
        if (!Number.isFinite(h) || h <= 0)
            return "";
        const m = Math.round(h * 60);
        return m >= 60 ? Tr.tr("%1 h %2 min").arg(Math.floor(m / 60)).arg(m % 60) : Tr.tr("%1 min").arg(m);
    }

    readonly property string batteryLine: {
        const pct = Math.round(UPower.displayDevice.percentage * 100);
        const st = Laptop.batteryStatus;
        if (st === "Charging") {
            const left = Laptop.powerNow > 0 ? (Laptop.energyFull * Math.min(Laptop.chargeLimit || 100, 100) / 100 - Laptop.energyNow) / Laptop.powerNow : 0;
            return Tr.tr("%1% · charging at %2 W%3").arg(pct).arg(Laptop.powerNow.toFixed(1)).arg(left > 0.02 ? " · " + Tr.tr("full in %1").arg(hours(left)) : "");
        }
        if (st === "Discharging")
            return Tr.tr("%1% · using %2 W · %3 left").arg(pct).arg(Laptop.powerNow.toFixed(1)).arg(hours(Laptop.powerNow > 0 ? Laptop.energyNow / Laptop.powerNow : 0));
        if (st === "Not charging")
            return Tr.tr("%1% · plugged in, held at the charge limit").arg(pct);
        return Tr.tr("%1% · %2").arg(pct).arg(st === "Full" ? Tr.tr("full") : st);
    }

    title: Tr.tr("Zenbook")

    property bool using

    function useLaptop(on: bool): void {
        if (on === using)
            return;
        using = on;
        if (on)
            Laptop.use();
        else
            Laptop.release();
    }

    Component.onCompleted: useLaptop(seen)
    Component.onDestruction: useLaptop(false)
    onSeenChanged: useLaptop(seen)

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        // The machine at a glance
        StyledRect {
            Layout.fillWidth: true
            Layout.bottomMargin: Tokens.spacing.medium
            implicitHeight: head.implicitHeight + Tokens.padding.large * 2
            radius: Tokens.rounding.large
            color: Colours.tPalette.m3primaryContainer

            RowLayout {
                id: head

                anchors.fill: parent
                anchors.margins: Tokens.padding.large
                spacing: Tokens.spacing.large

                MaterialIcon {
                    text: "laptop_chromebook"
                    color: Colours.palette.m3onPrimaryContainer
                    fontStyle: Tokens.font.icon.extraLarge
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Tokens.spacing.extraSmall

                    StyledText {
                        Layout.fillWidth: true
                        text: Laptop.model || Tr.tr("This laptop")
                        color: Colours.palette.m3onPrimaryContainer
                        font: Tokens.font.title.large
                        elide: Text.ElideRight
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: [Laptop.cpu, Gpu.name, Tr.tr("BIOS %1").arg(Laptop.bios)].filter(s => s && !s.endsWith(" ")).join(" · ")
                        color: Colours.palette.m3onPrimaryContainer
                        font: Tokens.font.body.small
                        wrapMode: Text.WordWrap
                    }

                    StyledText {
                        Layout.fillWidth: true
                        visible: UPower.displayDevice.isLaptopBattery
                        text: root.batteryLine
                        color: Colours.palette.m3onPrimaryContainer
                        font: Tokens.font.body.medium
                    }
                }
            }
        }

        // --- Performance -----------------------------------------------------
        SectionHeader {
            text: Tr.tr("Performance mode")
        }

        ConnectedRect {
            Layout.fillWidth: true
            implicitHeight: modes.implicitHeight + Tokens.padding.medium * 2

            RowLayout {
                id: modes

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Tokens.padding.medium
                spacing: Tokens.spacing.small

                Repeater {
                    model: [
                        {
                            p: PowerProfile.PowerSaver,
                            icon: "eco",
                            name: Tr.tr("Whisper"),
                            what: Tr.tr("Quiet fans, longest battery")
                        },
                        {
                            p: PowerProfile.Balanced,
                            icon: "balance",
                            name: Tr.tr("Standard"),
                            what: Tr.tr("Balanced speed and noise")
                        },
                        {
                            p: PowerProfile.Performance,
                            icon: "rocket_launch",
                            name: Tr.tr("Performance"),
                            what: Tr.tr("Full speed, fans spin up")
                        }
                    ].filter(m => m.p !== PowerProfile.Performance || PowerProfiles.hasPerformanceProfile)

                    StyledRect {
                        id: modeCard

                        required property var modelData
                        readonly property bool chosen: PowerProfiles.profile === modelData.p

                        Layout.fillWidth: true
                        implicitHeight: modeCol.implicitHeight + Tokens.padding.medium * 2
                        radius: Tokens.rounding.medium
                        color: chosen ? Colours.palette.m3secondaryContainer : Colours.tPalette.m3surfaceContainerHigh

                        StateLayer {
                            onClicked: PowerProfiles.profile = modeCard.modelData.p
                        }

                        ColumnLayout {
                            id: modeCol

                            anchors.fill: parent
                            anchors.margins: Tokens.padding.medium
                            spacing: Tokens.spacing.extraSmall

                            MaterialIcon {
                                text: modeCard.modelData.icon
                                fill: modeCard.chosen ? 1 : 0
                                color: modeCard.chosen ? Colours.palette.m3onSecondaryContainer : Colours.palette.m3onSurfaceVariant
                                fontStyle: Tokens.font.icon.large
                            }

                            StyledText {
                                text: modeCard.modelData.name
                                font: Tokens.font.title.small
                                color: modeCard.chosen ? Colours.palette.m3onSecondaryContainer : Colours.palette.m3onSurface
                            }

                            StyledText {
                                Layout.fillWidth: true
                                text: modeCard.modelData.what
                                font: Tokens.font.body.small
                                wrapMode: Text.WordWrap
                                color: Colours.palette.m3onSurfaceVariant
                            }
                        }
                    }
                }
            }
        }

        ToggleRow {
            text: Tr.tr("Whisper mode on battery")
            subtext: Tr.tr("Switches to Whisper when you unplug and back to Standard on the charger")
            checked: GlobalConfig.general.battery.powerSaverOnBattery
            onToggled: GlobalConfig.general.battery.powerSaverOnBattery = checked
        }

        InfoRow {
            icon: "thermostat"
            label: Tr.tr("Processor temperature")
            value: Laptop.cpuTemp > 0 ? `${Math.round(Laptop.cpuTemp)} °C` : "—"
            subtext: Laptop.cpuTemp >= 90 ? Tr.tr("Hot: the processor is slowing itself down") : Laptop.cpuTemp >= 75 ? Tr.tr("Warm") : Tr.tr("Normal")
        }

        InfoRow {
            visible: Laptop.gpuTemp > 0
            icon: "developer_board"
            label: Tr.tr("Graphics temperature")
            value: `${Math.round(Laptop.gpuTemp)} °C`
            subtext: Laptop.npuTemp > 0 ? Tr.tr("Arc 140V · the NPU (AI engine) %1 °C").arg(Math.round(Laptop.npuTemp)) : Tr.tr("Arc 140V")
        }

        Repeater {
            model: Laptop.fans

            InfoRow {
                required property var modelData

                icon: "mode_fan"
                label: modelData.label === "cpu_fan" ? Tr.tr("Processor fan") : modelData.label === "gpu_fan" ? Tr.tr("Second fan") : modelData.label
                value: modelData.rpm > 0 ? Tr.tr("%1 RPM").arg(modelData.rpm) : Tr.tr("Off")
                subtext: modelData.rpm > 0 ? "" : Tr.tr("Silent: passive cooling is enough right now")
            }
        }

        // --- Battery ---------------------------------------------------------
        SectionHeader {
            visible: Laptop.energyDesign > 0
            text: Tr.tr("Battery")
        }

        InfoRow {
            visible: Laptop.energyDesign > 0
            icon: Laptop.health >= 0.8 ? "battery_full" : "battery_alert"
            label: Tr.tr("Battery health")
            value: `${Math.round(Laptop.health * 100)} %`
            subtext: Tr.tr("Holds %1 Wh of its original %2 Wh%3").arg(Laptop.energyFull.toFixed(1)).arg(Laptop.energyDesign.toFixed(1)).arg(Laptop.cycles >= 0 ? " · " + (Laptop.cycles === 1 ? Tr.tr("1 charge cycle") : Tr.tr("%1 charge cycles").arg(Laptop.cycles)) : "")
        }

        InfoRow {
            visible: Laptop.acOnline
            icon: "power"
            label: Tr.tr("Charger")
            value: Laptop.chargerWatts > 0 ? `${Math.round(Laptop.chargerWatts)} W` : ""
            subtext: Laptop.chargerWatts > 0 ? Tr.tr("USB-C Power Delivery: what the charger supplies right now") : Tr.tr("Plugged in")
        }

        SelectRow {
            visible: Laptop.chargeLimit > 0
            label: Tr.tr("Battery Care: stop charging at")
            subtext: root.chargeLimitPending ? Tr.tr("Applying…") : Tr.tr("Kept below full, the battery ages much more slowly. Use 100% before a trip")
            menuItems: [
                MenuItem {
                    text: Tr.tr("60% · Maximum lifespan")
                    icon: "battery_charging_60"
                    value: 60
                },
                MenuItem {
                    text: Tr.tr("80% · Balanced (recommended)")
                    icon: "battery_charging_80"
                    value: 80
                },
                MenuItem {
                    text: Tr.tr("100% · Full capacity")
                    icon: "battery_charging_full"
                    value: 100
                }
            ]
            active: menuItems.find(i => i.value === Laptop.chargeLimit) ?? null
            fallbackText: `${Laptop.chargeLimit}%`
            onSelected: item => root.setChargeLimit(item.value)
        }

        RowButton {
            visible: Laptop.chargeLimit > 0 && Laptop.chargeLimit < 100
            icon: "bolt"
            text: Tr.tr("Charge to 100% once")
            subtext: Tr.tr("For travel: your saved limit comes back once the battery is full")
            disabled: root.chargeLimitPending
            onClicked: {
                root.chargeLimitPending = true;
                Admin.run("battery-oneshot", [], Tr.tr("Charge battery to 100% once"), () => {
                    root.chargeLimitPending = false;
                    Laptop.refresh();
                });
            }
        }

        ToggleRow {
            visible: Laptop.chargeLimit > 0
            text: Tr.tr("Full just before you leave")
            subtext: {
                if (ChargeRoutine.limitBefore > 0)
                    return Tr.tr("Charging to 100% now; back to %1% afterwards").arg(ChargeRoutine.limitBefore);
                const next = ChargeRoutine.enabled ? ChargeRoutine.nextFull() : 0;
                if (next > 0)
                    return Tr.tr("Stays at the limit, then charges to 100% by %1").arg(Qt.formatDateTime(new Date(next), "ddd HH:mm"));
                return Tr.tr("Stays at the limit and charges to 100% only just before you usually unplug. It learns when that is over a few days");
            }
            checked: ChargeRoutine.enabled
            onToggled: Laptop.set("chargeRoutine", checked)
        }

        SelectRow {
            visible: Laptop.chargeLimit > 0 && ChargeRoutine.enabled
            label: Tr.tr("Full by")
            segmentedAllowed: false
            menuItems: [learnt, ...leaveTimes.instances]
            active: ChargeRoutine.setTime ? leaveTimes.instances.find(i => i.value === ChargeRoutine.setTime) ?? null : learnt
            fallbackText: ChargeRoutine.setTime
            onSelected: item => Laptop.set("chargeRoutineTime", item.value)

            MenuItem {
                id: learnt

                text: Tr.tr("Learnt")
                value: ""
            }

            Variants {
                id: leaveTimes

                model: Array.from({
                    length: 34
                }, (_, i) => `${String(5 + Math.floor(i / 2)).padStart(2, "0")}:${i % 2 ? "30" : "00"}`)

                MenuItem {
                    required property string modelData

                    text: modelData
                    value: modelData
                }
            }
        }

        // --- Keyboard --------------------------------------------------------
        SectionHeader {
            visible: Laptop.kbdMax > 0
            text: Tr.tr("Keyboard backlight")
        }

        ConnectedRect {
            Layout.fillWidth: true
            visible: Laptop.kbdMax > 0
            implicitHeight: kbdRow.implicitHeight + Tokens.padding.medium * 2

            RowLayout {
                id: kbdRow

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: Tokens.padding.largeIncreased
                anchors.rightMargin: Tokens.padding.largeIncreased
                spacing: Tokens.spacing.small

                StyledText {
                    Layout.fillWidth: true
                    text: Tr.tr("Brightness")
                    font: Tokens.font.body.large
                }

                Repeater {
                    model: [Tr.tr("Off"), Tr.tr("Low"), Tr.tr("Medium"), Tr.tr("High")].slice(0, Laptop.kbdMax + 1)

                    TextButton {
                        required property string modelData
                        required property int index

                        text: modelData
                        isToggle: true
                        followChecked: true
                        checked: Laptop.kbdLevel === index
                        type: TextButton.Tonal
                        onClicked: Laptop.setKbd(index)
                    }
                }
            }
        }

        SelectRow {
            visible: Laptop.kbdMax > 0
            label: Tr.tr("Turn off when idle")
            subtext: Tr.tr("The backlight goes out after this long without typing and comes back with the next key")
            menuItems: kbdItems.instances
            active: kbdItems.instances.find(i => i.value === (root.kbdTimeoutEntry()?.entry.timeout ?? 0)) ?? null
            fallbackText: root.secsLabel(root.kbdTimeoutEntry()?.entry.timeout ?? 0)
            onSelected: item => root.setKbdTimeout(item.value)
        }

        // --- Display ---------------------------------------------------------
        SectionHeader {
            text: Tr.tr("OLED display")
        }

        ToggleRow {
            text: Tr.tr("Dynamic refresh rate")
            subtext: Tr.tr("120 Hz on the charger, 60 Hz on battery: a noticeably longer battery life with little difference in everyday use")
            checked: Laptop.dynamicRefresh
            onToggled: Laptop.set("dynamicRefresh", checked)
        }

        ToggleRow {
            text: Tr.tr("Auto-hide the taskbar")
            subtext: Tr.tr("OLED care: no static bar burning into the panel; it shows when the pointer touches the top edge")
            checked: GlobalConfig.bar.showOnHover && !GlobalConfig.bar.persistent
            onToggled: {
                GlobalConfig.bar.persistent = !checked;
                if (checked)
                    GlobalConfig.bar.showOnHover = true;
            }
        }

        ToggleRow {
            text: Tr.tr("Rest static elements")
            subtext: Tr.tr("OLED care: while you don't type, point or touch, the bar, title bars and desktop widgets slowly dim a little, and everything on screen sits a pixel or two elsewhere each time. While a video plays, what stays still and bright around it dims slowly too: still windows evenly, and inside the video only fixed logos, icons and text (after 45 seconds). A page you're reading is never dimmed. Any input brings everything back at once. Nothing is recorded or leaves the compositor")
            checked: Laptop.oledStaticDim
            onToggled: Laptop.set("oledStaticDim", checked)
        }

        SelectRow {
            visible: Laptop.oledStaticDim
            label: Tr.tr("How much they dim")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Subtle (25%)")
                    value: 0.25
                },
                MenuItem {
                    text: Tr.tr("Balanced (40%)")
                    value: 0.40
                },
                MenuItem {
                    text: Tr.tr("Strong (55%)")
                    value: 0.55
                }
            ]
            active: menuItems.find(i => Math.abs(i.value - Laptop.oledStaticStrength) < 0.01) ?? null
            fallbackText: Tr.tr("%1%").arg(Math.round(Laptop.oledStaticStrength * 100))
            onSelected: item => Laptop.set("oledStaticStrength", item.value)
        }

        SelectRow {
            visible: Laptop.oledStaticDim
            label: Tr.tr("Rest after")
            subtext: Tr.tr("Without input for this long, a video playing included")
            menuItems: [
                MenuItem {
                    text: root.secsLabel(15)
                    value: 15
                },
                MenuItem {
                    text: root.secsLabel(30)
                    value: 30
                },
                MenuItem {
                    text: root.secsLabel(60)
                    value: 60
                },
                MenuItem {
                    text: root.secsLabel(120)
                    value: 120
                }
            ]
            active: menuItems.find(i => i.value === Laptop.oledStaticDelay) ?? null
            fallbackText: root.secsLabel(Laptop.oledStaticDelay)
            onSelected: item => Laptop.set("oledStaticDelay", item.value)
        }

        ToggleRow {
            visible: Laptop.alsPath !== ""
            text: Tr.tr("Adjust brightness to the light")
            subtext: Tr.tr("Follows the ambient light sensor%1. Change the brightness yourself and it learns how bright you like it").arg(Laptop.lux >= 0 ? " " + Tr.tr("(%1 lx now)").arg(Math.round(Laptop.lux)) : "")
            checked: Laptop.autoBrightness
            onToggled: Laptop.set("autoBrightness", checked)
        }

        RowButton {
            visible: Laptop.autoBrightness && Math.abs(Laptop.autoBrightnessOffset) >= 0.01
            icon: "restart_alt"
            text: Tr.tr("Forget what it learnt")
            subtext: Laptop.autoBrightnessOffset > 0 ? Tr.tr("You like it %1% brighter than the default curve").arg(Math.round(Laptop.autoBrightnessOffset * 100)) : Tr.tr("You like it %1% darker than the default curve").arg(Math.round(-Laptop.autoBrightnessOffset * 100))
            onClicked: Laptop.set("autoBrightnessOffset", 0)
        }

        ToggleRow {
            visible: Laptop.oledStaticDim
            text: Tr.tr("Dim the wallpaper too")
            subtext: Tr.tr("OLED care: while a video plays and the rest of the screen dims, the wallpaper around the windows dims with it")
            checked: Laptop.saved.oledWallpaper ?? true
            onToggled: Laptop.set("oledWallpaper", checked)
        }

        ToggleRow {
            visible: Laptop.oledStaticDim
            text: Tr.tr("Widgets and icons wander")
            subtext: Tr.tr("OLED care: desktop widgets and icons drift a few millimetres around their place over days, too slowly to notice, so their edges don't wear in. They move only while you're away from the keys")
            checked: Laptop.saved.oledDrift ?? true
            onToggled: Laptop.set("oledDrift", checked)
        }

        ToggleRow {
            text: Tr.tr("Lock screen rests")
            subtext: Tr.tr("After half a minute the lock screen's background goes black and the clock dims and stands still, gliding to a new place once a minute. Easier on the panel and the battery; any input brings it all back")
            checked: Laptop.saved.lockRest ?? true
            onToggled: Laptop.set("lockRest", checked)
        }

        ToggleRow {
            text: Tr.tr("True black")
            subtext: Colours.light ? Tr.tr("Settings and other windows on pure black, where an OLED panel's pixels are off, and panels as dark glass. For the dark mode: the light mode is on now") : Tr.tr("Settings and other windows on pure black, where an OLED panel's pixels are off. Panels on the desktop turn into dark glass, and text and large coloured areas get a little calmer")
            checked: Colours.trueBlack
            onToggled: Laptop.set("trueBlack", checked)
        }

        ToggleRow {
            visible: PanelHours.available
            text: Tr.tr("Panel rests while you're away")
            subtext: Tr.tr("After four hours of light, the panel is turned off once you've been away for five minutes, music or not, so it can even out its pixels. Never while a video plays, and any input brings it back")
            checked: PanelHours.autoRest
            onToggled: Laptop.set("oledAutoRest", checked)
        }

        InfoRow {
            visible: PanelHours.available
            label: Tr.tr("Panel hours")
            subtext: PanelHours.hours < 0.1 ? Tr.tr("Counting from now") : Tr.tr("%1 h since %2 (%3 h at full brightness), %4 h since its last rest").arg(PanelHours.hours.toFixed(PanelHours.hours < 10 ? 1 : 0)).arg(Qt.formatDate(new Date(PanelHours.since), "d MMM yyyy")).arg(PanelHours.weighed.toFixed(PanelHours.weighed < 10 ? 1 : 0)).arg(PanelHours.sinceRest.toFixed(1))
        }

        WearMapRow {
            visible: PanelHours.available
        }

        RowButton {
            icon: "auto_awesome"
            text: Tr.tr("Pixel refresh now")
            subtext: Tr.tr("Turns the panel off after a moment so it can even out its pixels (it also does this by itself in standby). Any key or touch brings it back")
            onClicked: refreshDelay.restart()

            // A moment to let go: the pointer still moving would wake the panel right away
            Timer {
                id: refreshDelay

                interval: 1500
                onTriggered: {
                    ShellState.dpmsOff = true;
                    Hypr.dispatch(Hypr.usingLua ? `hl.dsp.dpms({ action = "disable" })` : "dpms off");
                }
            }
        }

        NavRow {
            icon: "monitor"
            text: Tr.tr("Display settings")
            subtext: Tr.tr("Resolution, scale, brightness, night light, colour profile")
            onClicked: root.nState.goTo({
                page: PageRegistry.find("display"),
                path: []
            })
        }

        // --- Camera & sensors ------------------------------------------------
        SectionHeader {
            text: Tr.tr("Camera & sensors")
        }

        ToggleRow {
            visible: Laptop.cameraPresent || root.cameraPending
            text: Tr.tr("Camera")
            subtext: root.cameraPending ? Tr.tr("Applying…") : Laptop.cameraEnabled ? Tr.tr("The webcam and IR camera are available to apps") : Tr.tr("Off: no app can use the webcam or the IR camera, even after a restart")
            checked: Laptop.cameraEnabled
            onToggled: {
                const want = checked;
                checked = Qt.binding(() => Laptop.cameraEnabled);
                root.cameraPending = true;
                Admin.camera([want ? "on" : "off"], want ? Tr.tr("Turn the camera on") : Tr.tr("Turn the camera off"), () => {
                    root.cameraPending = false;
                    Laptop.refresh();
                });
            }
        }

        NavRow {
            icon: "face"
            text: Tr.tr("Face unlock")
            subtext: Tr.tr("Unlock with the IR camera, like Windows Hello: add your face")
            onClicked: root.nState.goTo({
                page: PageRegistry.find("wallpaper"),
                tab: "lockscreen",
                path: [],
                text: Tr.tr("Your faces")
            })
        }

        ToggleRow {
            text: Tr.tr("Studio Effects (NPU)")
            subtext: {
                if (!Laptop.studioEffects)
                    return Tr.tr("Virtual camera with Intel NPU background blur, automatic framing and eye contact");
                if (Laptop.studioEffectsError)
                    return Laptop.studioEffectsError;
                const dev = Laptop.studioEffectsDevice || "NPU";
                if (Laptop.studioEffectsStreaming)
                    return Tr.tr("Streaming on %1 (%2 fps)").arg(dev).arg(Laptop.studioEffectsFps.toFixed(0));
                if (Laptop.cameraPresent && !Laptop.cameraEnabled)
                    return Tr.tr("Paused while the camera is turned off");
                return Tr.tr("Ready on %1 (0% idle power) — select \"Studio Effects\" as your camera in apps").arg(dev);
            }
            checked: Laptop.studioEffects
            onToggled: Laptop.set("studioEffects", checked)
        }

        SelectRow {
            visible: Laptop.studioEffects
            label: Tr.tr("Background blur")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Off")
                    value: "off"
                },
                MenuItem {
                    text: Tr.tr("Portrait")
                    value: "portrait"
                },
                MenuItem {
                    text: Tr.tr("Standard")
                    value: "standard"
                }
            ]
            active: menuItems.find(i => i.value === Laptop.studioBlur) ?? menuItems[2]
            onSelected: item => Laptop.set("studioBlur", item.value)
        }

        ToggleRow {
            visible: Laptop.studioEffects
            text: Tr.tr("Automatic framing")
            subtext: Tr.tr("Smoothly zooms and pans to keep you centred in the frame")
            checked: Laptop.studioAutoFrame
            onToggled: Laptop.set("studioAutoFrame", checked)
        }

        ToggleRow {
            visible: Laptop.studioEffects
            text: Tr.tr("Eye contact")
            subtext: Tr.tr("Gently adjusts gaze toward the camera while looking at the screen")
            checked: Laptop.studioEyeContact
            onToggled: Laptop.set("studioEyeContact", checked)
        }

        InfoRow {
            icon: Laptop.hasAls ? "light_mode" : "sensors_off"
            label: Tr.tr("Ambient light sensor")
            value: Laptop.hasAls && Laptop.lux >= 0 ? `${Math.round(Laptop.lux)} lx` : ""
            subtext: Laptop.hasAls ? Tr.tr("Working") : Tr.tr("Not available: the sensor hub needs ASUS's signed firmware (intel/ish/ish_lnlm_ef534c00_fb3b8d86.bin)")
        }

        // --- Presence sensing ------------------------------------------------
        SectionHeader {
            visible: Laptop.presenceAvailable
            text: Tr.tr("Presence sensing")
        }

        InfoRow {
            visible: Laptop.presenceAvailable
            icon: !Laptop.presenceAccess ? "sensors_off" : Laptop.present ? (Laptop.attention ? "visibility" : "visibility_off") : "person_off"
            label: Tr.tr("Presence sensor")
            value: Laptop.presenceRunning && Laptop.present && Laptop.distance > 0 ? Tr.tr("%1 cm").arg(Math.round(Laptop.distance / 10)) : ""
            subtext: {
                if (!Laptop.presenceAccess)
                    return Tr.tr("No access: the shell package's udev rule (70-caelestia-presence.rules) gives it to you; reinstall the package, then sign in again");
                if (Laptop.presenceError)
                    return Laptop.presenceError;
                if (!Laptop.presenceRunning)
                    return Tr.tr("Off");
                if (!Laptop.present)
                    return Tr.tr("Nobody in front of the laptop");
                return Laptop.attention ? Tr.tr("You're here, facing the screen") : Tr.tr("You're here, looking away");
            }
        }

        ToggleRow {
            visible: Laptop.presenceAvailable
            enabled: Laptop.presenceAccess
            text: Tr.tr("Lock when I leave")
            subtext: Tr.tr("Locks and turns the screen off once you've been away a while (never while you type, or while a video keeps the screen on)")
            checked: Laptop.presenceLock
            onToggled: Laptop.set("presenceLock", checked)
        }

        ToggleRow {
            visible: Laptop.presenceAvailable && !Laptop.presenceLock
            enabled: Laptop.presenceAccess
            text: Tr.tr("Turn the screen off when I leave")
            subtext: Tr.tr("Without locking; it comes back on when you return, or with any key or the mouse")
            checked: Laptop.presenceAwayOff
            onToggled: Laptop.set("presenceAwayOff", checked)
        }

        SelectRow {
            visible: Laptop.presenceAvailable && (Laptop.presenceLock || Laptop.presenceAwayOff)
            label: Laptop.presenceLock ? Tr.tr("Lock after I've been away for") : Tr.tr("Screen off after I've been away for")
            menuItems: [
                MenuItem {
                    text: root.secsLabel(10)
                    value: 10
                },
                MenuItem {
                    text: root.secsLabel(15)
                    value: 15
                },
                MenuItem {
                    text: root.secsLabel(30)
                    value: 30
                },
                MenuItem {
                    text: root.secsLabel(60)
                    value: 60
                },
                MenuItem {
                    text: root.secsLabel(120)
                    value: 120
                },
                MenuItem {
                    text: root.secsLabel(300)
                    value: 300
                }
            ]
            active: menuItems.find(i => i.value === Laptop.presenceLockDelay) ?? null
            fallbackText: root.secsLabel(Laptop.presenceLockDelay)
            onSelected: item => Laptop.set("presenceLockDelay", item.value)
        }

        ToggleRow {
            visible: Laptop.presenceAvailable
            enabled: Laptop.presenceAccess
            text: Tr.tr("Wake when I come back")
            subtext: Tr.tr("Turns the screen on as you sit down, ready for face unlock")
            checked: Laptop.presenceWake
            onToggled: Laptop.set("presenceWake", checked)
        }

        SelectRow {
            visible: Laptop.presenceAvailable && (Laptop.presenceLock || Laptop.presenceAwayOff || Laptop.presenceWake)
            label: Tr.tr("Count me as gone after")
            menuItems: [
                MenuItem {
                    text: root.secsLabel(1)
                    value: 1
                },
                MenuItem {
                    text: root.secsLabel(3)
                    value: 3
                },
                MenuItem {
                    text: root.secsLabel(5)
                    value: 5
                },
                MenuItem {
                    text: root.secsLabel(10)
                    value: 10
                }
            ]
            active: menuItems.find(i => i.value === Laptop.presenceGoneDelay) ?? null
            fallbackText: root.secsLabel(Laptop.presenceGoneDelay)
            onSelected: item => Laptop.set("presenceGoneDelay", item.value)
        }

        ToggleRow {
            visible: Laptop.presenceAvailable
            enabled: Laptop.presenceAccess
            text: Tr.tr("Dim when I look away")
            subtext: Tr.tr("While you look elsewhere; back as you look at it again, or with any key or the mouse. Saves battery and OLED wear. Not while media plays")
            checked: Laptop.presenceDim
            onToggled: Laptop.set("presenceDim", checked)
        }

        SelectRow {
            visible: Laptop.presenceAvailable && Laptop.presenceDim
            label: Tr.tr("When I look away")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Dim by half")
                    value: 0.5
                },
                MenuItem {
                    text: Tr.tr("Dim by two thirds")
                    value: 0.65
                },
                MenuItem {
                    text: Tr.tr("Dim by 85%")
                    value: 0.85
                },
                MenuItem {
                    text: Tr.tr("Turn the screen off")
                    value: 1
                }
            ]
            active: menuItems.find(i => Math.abs(i.value - Laptop.presenceDimAmount) < 0.001) ?? null
            fallbackText: Tr.tr("Dim by %1%").arg(Math.round(Laptop.presenceDimAmount * 100))
            onSelected: item => Laptop.set("presenceDimAmount", item.value)
        }

        SelectRow {
            visible: Laptop.presenceAvailable && Laptop.presenceDim
            label: Tr.tr("Dim after looking away for")
            menuItems: [
                MenuItem {
                    text: root.secsLabel(2)
                    value: 2
                },
                MenuItem {
                    text: root.secsLabel(5)
                    value: 5
                },
                MenuItem {
                    text: root.secsLabel(10)
                    value: 10
                },
                MenuItem {
                    text: root.secsLabel(20)
                    value: 20
                },
                MenuItem {
                    text: root.secsLabel(30)
                    value: 30
                }
            ]
            active: menuItems.find(i => i.value === Laptop.presenceDimDelay) ?? null
            fallbackText: root.secsLabel(Laptop.presenceDimDelay)
            onSelected: item => Laptop.set("presenceDimDelay", item.value)
        }

        // --- Firmware --------------------------------------------------------
        SectionHeader {
            text: Tr.tr("Firmware")
        }

        NavRow {
            icon: "memory"
            text: Tr.tr("BIOS and firmware updates")
            subtext: Tr.tr("BIOS %1 · webcam, Secure Boot keys and more through fwupd").arg(Laptop.bios)
            onClicked: root.nState.goTo({
                page: PageRegistry.find("recovery"),
                path: []
            })
        }

        // (non-visual)
        ServiceRef {
            service: root.seen ? Gpu : null
        }

        Variants {
            id: kbdItems

            model: root.kbdTimeouts

            MenuItem {
                required property int modelData

                text: root.secsLabel(modelData)
                value: modelData
            }
        }
    }
}
