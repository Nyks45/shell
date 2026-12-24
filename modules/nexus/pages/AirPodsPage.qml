pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell.Bluetooth
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus
import qs.modules.nexus.common

// AirPods, like their page in iOS Settings: shown at the top of the settings while they're
// connected. Everything here goes straight to the AirPods (librepodsd, LibrePods' protocol
// code) and is kept by them, so it holds on the phone and every other device too.
PageBase {
    id: root

    // Connected, else the ones heard nearby (battery only)
    readonly property var dev: AirPods.device ?? AirPods.near
    readonly property var ids: AirPods.ids
    readonly property bool live: !!AirPods.device
    readonly property var btDevice: Bluetooth.devices.values.find(d => d.address.toUpperCase() === (dev?.address ?? "").toUpperCase()) ?? null
    readonly property int mode: AirPods.value(dev, ids.listeningMode, 0)
    readonly property bool offAllowed: AirPods.flag(dev, ids.allowOff)
    readonly property var eq: dev?.eq ?? ({
            custom: false,
            low: 50,
            mid: 50,
            high: 50
        })

    function battery(part: string): string {
        const b = dev?.battery?.[part];
        if (!b)
            return "—";
        return b.charging ? Tr.tr("%1% · charging").arg(b.level) : `${b.level}%`;
    }

    // Primary bud first, as the AirPods report it
    function earText(): string {
        const e = dev?.ear ?? [];
        if (!e.length)
            return "";
        if (e.every(s => s === "in-ear"))
            return Tr.tr("In your ears");
        if (e.some(s => s === "in-ear"))
            return Tr.tr("One in your ear");
        if (e.every(s => s === "case"))
            return Tr.tr("In the case");
        return Tr.tr("Out of your ears");
    }

    function canRemoveCycleBit(bit: int): bool {
        // Only count modes offered by the current settings. Off can remain
        // in the stored mask after the user disables it.
        const remaining = AirPods.value(dev, ids.listeningModeCycle, 0x0E) & (offAllowed ? 0x0F : 0x0E) & ~bit;
        return (remaining & (remaining - 1)) !== 0;
    }

    function setCycleBit(bit: int, on: bool): void {
        if (!on && !canRemoveCycleBit(bit))
            return;
        const cur = AirPods.value(dev, ids.listeningModeCycle, 0x0E);
        AirPods.set(dev, ids.listeningModeCycle, [on ? (cur | bit) : (cur & ~bit)]);
    }

    title: dev ? (dev.info?.name ?? dev.name ?? "AirPods") : "AirPods"

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        // --- At a glance ------------------------------------------------------
        StyledRect {
            Layout.fillWidth: true
            Layout.bottomMargin: Tokens.spacing.medium
            implicitHeight: head.implicitHeight + Tokens.padding.large * 2
            radius: Tokens.rounding.large
            color: Colours.tPalette.m3primaryContainer

            ColumnLayout {
                id: head

                anchors.fill: parent
                anchors.margins: Tokens.padding.large
                spacing: Tokens.spacing.medium

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Tokens.spacing.large

                    MaterialIcon {
                        text: "earbuds"
                        color: Colours.palette.m3onPrimaryContainer
                        fontStyle: Tokens.font.icon.extraLarge
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: Tokens.spacing.extraSmall

                        StyledText {
                            Layout.fillWidth: true
                            text: root.title
                            color: Colours.palette.m3onPrimaryContainer
                            font: Tokens.font.title.large
                            elide: Text.ElideRight
                        }

                        StyledText {
                            Layout.fillWidth: true
                            text: root.live ? [AirPods.modelName(root.dev), root.earText()].filter(s => s).join(" · ") : root.dev ? [AirPods.modelName(root.dev), root.dev.inUse ? Tr.tr("In use on another device") : Tr.tr("Nearby, not connected")].join(" · ") : Tr.tr("Not connected. Open the case near this laptop, or connect them in Bluetooth.")
                            color: Colours.palette.m3onPrimaryContainer
                            font: Tokens.font.body.small
                            wrapMode: Text.WordWrap
                        }
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    visible: !!root.dev
                    spacing: Tokens.spacing.small

                    Repeater {
                        model: [
                            {
                                part: "left",
                                name: Tr.tr("Left"),
                                icon: "hearing"
                            },
                            {
                                part: "right",
                                name: Tr.tr("Right"),
                                icon: "hearing"
                            },
                            {
                                part: "case",
                                name: Tr.tr("Case"),
                                icon: "inventory_2"
                            }
                        ]

                        StyledRect {
                            id: cell

                            required property var modelData
                            readonly property var b: root.dev?.battery?.[modelData.part] ?? null

                            Layout.fillWidth: true
                            implicitHeight: cellCol.implicitHeight + Tokens.padding.medium * 2
                            radius: Tokens.rounding.medium
                            color: Colours.tPalette.m3surfaceContainerHigh

                            ColumnLayout {
                                id: cellCol

                                anchors.fill: parent
                                anchors.margins: Tokens.padding.medium
                                spacing: Tokens.spacing.extraSmall

                                RowLayout {
                                    spacing: Tokens.spacing.small

                                    MaterialIcon {
                                        text: cell.b?.charging ? "battery_charging_full" : cell.modelData.icon
                                        color: (cell.b?.level ?? 100) <= 10 && !cell.b?.charging ? Colours.palette.m3error : Colours.palette.m3onSurfaceVariant
                                        fontStyle: Tokens.font.icon.small
                                    }

                                    StyledText {
                                        text: cell.modelData.name
                                        font: Tokens.font.label.large
                                        color: Colours.palette.m3onSurfaceVariant
                                    }
                                }

                                StyledText {
                                    text: root.battery(cell.modelData.part)
                                    font: Tokens.font.title.small
                                    color: Colours.palette.m3onSurface
                                }
                            }
                        }
                    }
                }
            }
        }

        RowButton {
            visible: !!root.dev && !root.live && !!root.btDevice
            icon: "bluetooth_connected"
            text: Tr.tr("Connect")
            subtext: root.btDevice?.state === BluetoothDeviceState.Connecting ? Tr.tr("Connecting…") : ""
            onClicked: BluetoothAgent.connectTo(root.btDevice)
        }

        ToggleRow {
            visible: !!root.dev
            text: Tr.tr("Connect to this laptop automatically")
            subtext: Tr.tr("When you open the case nearby and nothing else is using them")
            checked: root.dev?.autoConnect ?? true
            onToggled: AirPods.setAutoConnect(root.dev, checked)
        }

        // What only the connected AirPods can answer
        ColumnLayout {
            Layout.fillWidth: true
            visible: root.live
            spacing: Tokens.spacing.extraSmall / 2

            // --- Listening mode -----------------------------------------------------
            SectionHeader {
                text: Tr.tr("Listening mode")
            }

            ConnectedRect {
                Layout.fillWidth: true
                implicitHeight: modes.implicitHeight + Tokens.padding.medium * 2

                GridLayout {
                    id: modes

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Tokens.padding.medium
                    columns: width > 560 ? 4 : 2
                    rowSpacing: Tokens.spacing.small
                    columnSpacing: Tokens.spacing.small

                    Repeater {
                        model: [
                            {
                                v: 1,
                                icon: "hearing_disabled",
                                name: Tr.tr("Off"),
                                what: Tr.tr("No processing")
                            },
                            {
                                v: 3,
                                icon: "hearing",
                                name: Tr.tr("Transparency"),
                                what: Tr.tr("Hear what's around you")
                            },
                            {
                                v: 4,
                                icon: "auto_awesome",
                                name: Tr.tr("Adaptive"),
                                what: Tr.tr("Blocks loud sounds, lets voices through")
                            },
                            {
                                v: 2,
                                icon: "noise_control_off",
                                name: Tr.tr("Noise Cancellation"),
                                what: Tr.tr("Blocks what's around you")
                            }
                        ].filter(m => m.v !== 1 || root.offAllowed)

                        StyledRect {
                            id: modeCard

                            required property var modelData
                            readonly property bool chosen: root.mode === modelData.v

                            Layout.fillWidth: true
                            Layout.fillHeight: true
                            Layout.preferredWidth: 1
                            implicitHeight: modeCol.implicitHeight + Tokens.padding.medium * 2
                            radius: Tokens.rounding.medium
                            color: chosen ? Colours.palette.m3secondaryContainer : Colours.tPalette.m3surfaceContainerHigh

                            StateLayer {
                                onClicked: AirPods.set(root.dev, root.ids.listeningMode, [modeCard.modelData.v])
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
                                    Layout.fillWidth: true
                                    text: modeCard.modelData.name
                                    font: Tokens.font.title.small
                                    color: modeCard.chosen ? Colours.palette.m3onSecondaryContainer : Colours.palette.m3onSurface
                                    elide: Text.ElideRight
                                }

                                StyledText {
                                    Layout.fillWidth: true
                                    text: modeCard.modelData.what
                                    font: Tokens.font.body.small
                                    wrapMode: Text.WordWrap
                                    color: Colours.palette.m3onSurfaceVariant
                                }

                                Item {
                                    Layout.fillHeight: true
                                }
                            }
                        }
                    }
                }
            }

            SliderRow {
                visible: root.mode === 4 && AirPods.has(root.dev, root.ids.adaptiveStrength)
                icon: "tune"
                label: Tr.tr("Adaptive Audio")
                subtext: Tr.tr("Toward less noise or toward hearing more of what's around you")
                // The AirPods store it the other way round: 0 = most noise reduction
                readonly property int strength: 100 - AirPods.value(root.dev, root.ids.adaptiveStrength, 50)
                valueLabel: strength < 34 ? Tr.tr("Less noise") : strength > 66 ? Tr.tr("More awareness") : Tr.tr("Default")
                value: strength / 100
                onMoved: v => AirPods.set(root.dev, root.ids.adaptiveStrength, [100 - Math.round(v * 2) * 50])
            }

            ToggleRow {
                text: Tr.tr("Off listening mode")
                subtext: Tr.tr("Offer Off among the listening modes")
                checked: root.offAllowed
                onToggled: AirPods.setFlag(root.dev, root.ids.allowOff, checked)
            }

            // --- Audio ----------------------------------------------------------------
            SectionHeader {
                text: Tr.tr("Audio")
            }

            ToggleRow {
                visible: AirPods.has(root.dev, root.ids.conversationAwareness)
                text: Tr.tr("Conversation Awareness")
                subtext: Tr.tr("Lowers media and reduces noise when you start speaking")
                checked: AirPods.flag(root.dev, root.ids.conversationAwareness)
                onToggled: AirPods.setFlag(root.dev, root.ids.conversationAwareness, checked)
            }

            ToggleRow {
                visible: AirPods.has(root.dev, root.ids.adaptiveVolume)
                text: Tr.tr("Personalized Volume")
                subtext: Tr.tr("Adjusts media volume to your surroundings")
                checked: AirPods.flag(root.dev, root.ids.adaptiveVolume)
                onToggled: AirPods.setFlag(root.dev, root.ids.adaptiveVolume, checked)
            }

            ToggleRow {
                text: Tr.tr("Custom equalizer")
                subtext: Tr.tr("Off: Apple's tuning for these AirPods")
                checked: root.eq.custom
                onToggled: AirPods.setEq(root.dev, checked, root.eq.low, root.eq.mid, root.eq.high)
            }

            Repeater {
                model: [
                    {
                        key: "low",
                        name: Tr.tr("Bass")
                    },
                    {
                        key: "mid",
                        name: Tr.tr("Mids")
                    },
                    {
                        key: "high",
                        name: Tr.tr("Treble")
                    }
                ]

                SliderRow {
                    required property var modelData
                    readonly property int level: root.eq[modelData.key] ?? 50

                    visible: root.eq.custom
                    icon: "equalizer"
                    label: modelData.name
                    valueLabel: level === 50 ? Tr.tr("Flat") : (level > 50 ? "+" : "−") + Math.abs(level - 50)
                    value: level / 100
                    onMoved: v => {
                        const e = Object.assign({}, root.eq);
                        e[modelData.key] = Math.round(v * 100);
                        AirPods.setEq(root.dev, true, e.low, e.mid, e.high);
                    }
                }
            }

            // --- Press and hold ------------------------------------------------------
            SectionHeader {
                text: Tr.tr("Press and hold")
                subtext: Tr.tr("Modes a press and hold of the stem switches between (two at least)")
            }

            Repeater {
                model: [
                    {
                        bit: 0x01,
                        name: Tr.tr("Off")
                    },
                    {
                        bit: 0x04,
                        name: Tr.tr("Transparency")
                    },
                    {
                        bit: 0x08,
                        name: Tr.tr("Adaptive")
                    },
                    {
                        bit: 0x02,
                        name: Tr.tr("Noise Cancellation")
                    }
                ].filter(m => m.bit !== 0x01 || root.offAllowed)

                ToggleRow {
                    required property var modelData

                    text: modelData.name
                    checked: (AirPods.value(root.dev, root.ids.listeningModeCycle, 0x0E) & modelData.bit) !== 0
                    disabled: checked && !root.canRemoveCycleBit(modelData.bit)
                    onToggled: root.setCycleBit(modelData.bit, checked)
                }
            }

            SelectRow {
                label: Tr.tr("Press speed")
                subtext: Tr.tr("How quickly to press twice or three times")
                menuItems: [speed0, speed1, speed2]
                active: [speed0, speed1, speed2][AirPods.value(root.dev, root.ids.pressSpeed, 0)] ?? speed0
                onSelected: item => AirPods.set(root.dev, root.ids.pressSpeed, [item.value])

                MenuItem {
                    id: speed0

                    text: Tr.tr("Default")
                    value: 0
                }
                MenuItem {
                    id: speed1

                    text: Tr.tr("Slower")
                    value: 1
                }
                MenuItem {
                    id: speed2

                    text: Tr.tr("Slowest")
                    value: 2
                }
            }

            SelectRow {
                label: Tr.tr("Press and hold duration")
                menuItems: [hold0, hold1, hold2]
                active: [hold0, hold1, hold2][AirPods.value(root.dev, root.ids.holdDuration, 0)] ?? hold0
                onSelected: item => AirPods.set(root.dev, root.ids.holdDuration, [item.value])

                MenuItem {
                    id: hold0

                    text: Tr.tr("Default")
                    value: 0
                }
                MenuItem {
                    id: hold1

                    text: Tr.tr("Shorter")
                    value: 1
                }
                MenuItem {
                    id: hold2

                    text: Tr.tr("Shortest")
                    value: 2
                }
            }

            // --- Volume swipe ----------------------------------------------------------
            ToggleRow {
                visible: AirPods.has(root.dev, root.ids.swipeVolume)
                text: Tr.tr("Volume control")
                subtext: Tr.tr("Swipe up or down on the stem to change the volume")
                checked: AirPods.flag(root.dev, root.ids.swipeVolume)
                onToggled: AirPods.setFlag(root.dev, root.ids.swipeVolume, checked)
            }

            SelectRow {
                visible: AirPods.has(root.dev, root.ids.swipeVolume) && AirPods.flag(root.dev, root.ids.swipeVolume)
                label: Tr.tr("Volume swipe length")
                menuItems: [swipe0, swipe1, swipe2]
                active: [swipe0, swipe1, swipe2][AirPods.value(root.dev, root.ids.swipeSpeed, 0)] ?? swipe0
                onSelected: item => AirPods.set(root.dev, root.ids.swipeSpeed, [item.value])

                MenuItem {
                    id: swipe0

                    text: Tr.tr("Default")
                    value: 0
                }
                MenuItem {
                    id: swipe1

                    text: Tr.tr("Longer")
                    value: 1
                }
                MenuItem {
                    id: swipe2

                    text: Tr.tr("Longest")
                    value: 2
                }
            }

            // --- Calls and microphone -----------------------------------------------
            SectionHeader {
                text: Tr.tr("Calls")
            }

            SelectRow {
                label: Tr.tr("Mute and unmute")
                subtext: Tr.tr("Hang up is the other one")
                menuItems: [callOnce, callTwice]
                // [0, 3]: mute on one press, hang up on two; [0, 2]: the other way round
                active: (AirPods.control(root.dev, root.ids.callControls)?.[1] ?? 3) === 2 ? callTwice : callOnce
                onSelected: item => AirPods.set(root.dev, root.ids.callControls, [0, item.value])

                MenuItem {
                    id: callOnce

                    text: Tr.tr("Press once")
                    value: 3
                }
                MenuItem {
                    id: callTwice

                    text: Tr.tr("Press twice")
                    value: 2
                }
            }

            SelectRow {
                label: Tr.tr("Microphone")
                menuItems: [micAuto, micRight, micLeft]
                active: [micAuto, micRight, micLeft][AirPods.value(root.dev, root.ids.micMode, 0)] ?? micAuto
                onSelected: item => AirPods.set(root.dev, root.ids.micMode, [item.value])

                MenuItem {
                    id: micAuto

                    text: Tr.tr("Automatic")
                    value: 0
                }
                MenuItem {
                    id: micRight

                    text: Tr.tr("Always right")
                    value: 1
                }
                MenuItem {
                    id: micLeft

                    text: Tr.tr("Always left")
                    value: 2
                }
            }

            // --- General ---------------------------------------------------------------
            SectionHeader {
                text: Tr.tr("General")
            }

            ToggleRow {
                text: Tr.tr("Automatic ear detection")
                subtext: Tr.tr("Plays when you put them in, pauses when you take one out")
                checked: AirPods.value(root.dev, root.ids.earDetection, 1) === 1
                onToggled: AirPods.setFlag(root.dev, root.ids.earDetection, checked)
            }

            ToggleRow {
                visible: AirPods.has(root.dev, root.ids.sleepDetection)
                text: Tr.tr("Pause media when falling asleep")
                checked: AirPods.flag(root.dev, root.ids.sleepDetection)
                onToggled: AirPods.setFlag(root.dev, root.ids.sleepDetection, checked)
            }

            ToggleRow {
                visible: AirPods.has(root.dev, root.ids.oneBudAnc)
                text: Tr.tr("Noise Cancellation with one AirPod")
                checked: AirPods.flag(root.dev, root.ids.oneBudAnc)
                onToggled: AirPods.setFlag(root.dev, root.ids.oneBudAnc, checked)
            }

            SliderRow {
                visible: AirPods.has(root.dev, root.ids.toneVolume)
                icon: "volume_up"
                label: Tr.tr("Tone volume")
                subtext: Tr.tr("The chimes when you switch modes or connect")
                readonly property int level: AirPods.value(root.dev, root.ids.toneVolume, 75)
                valueLabel: `${level}%`
                value: level / 100
                onMoved: v => AirPods.set(root.dev, root.ids.toneVolume, [Math.round(v * 100), 0x50])
            }

            ToggleRow {
                visible: AirPods.has(root.dev, root.ids.hearingProtection)
                text: Tr.tr("Hearing protection")
                subtext: Tr.tr("EN 352 protection for loud workplaces")
                checked: AirPods.flag(root.dev, root.ids.hearingProtection)
                onToggled: AirPods.setFlag(root.dev, root.ids.hearingProtection, checked)
            }

            ToggleRow {
                visible: AirPods.has(root.dev, root.ids.chargeLimit)
                text: Tr.tr("Optimized charge limit")
                subtext: Tr.tr("Holds the charge at 80% when they'd sit full for long")
                checked: AirPods.flag(root.dev, root.ids.chargeLimit)
                onToggled: AirPods.setFlag(root.dev, root.ids.chargeLimit, checked)
            }

            TextFieldRow {
                label: Tr.tr("Name")
                value: root.dev?.info?.name ?? ""
                maximumLength: 32
                onEditingFinished: v => {
                    if (v.trim() && v !== (root.dev?.info?.name ?? ""))
                        AirPods.rename(root.dev, v.trim());
                }
            }

            // --- About ------------------------------------------------------------------
            SectionHeader {
                text: Tr.tr("About")
            }

            InfoRow {
                label: Tr.tr("Model")
                value: root.dev?.info ? `${AirPods.modelName(root.dev)} (${root.dev.info.model})` : "—"
            }

            InfoRow {
                label: Tr.tr("Firmware")
                value: root.dev?.info?.firmware ?? "—"
            }

            InfoRow {
                label: Tr.tr("Serial number")
                value: root.dev?.info?.serial ?? "—"
            }
        }
    }
}
