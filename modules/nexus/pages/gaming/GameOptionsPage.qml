pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus.common

// Options for every game (Proton, DXVK and Mesa read them when a game starts):
// kept in the environment.d gaming file (caelestia-gaming env), read at login.
// Each says what it does, its catch and what it needs (Mesa's environment
// variables, proton-cachyos README, CachyOS wiki).
PageBase {
    id: root

    property var env: null
    readonly property var values: env?.values ?? {}
    property bool changed

    // [key, title, what it does / catch, "on" value, default-on (the key turns it off)]
    readonly property var mesaOptions: [["mesa_glthread", Tr.tr("Threaded OpenGL"), Tr.tr("Mesa runs OpenGL work on a second thread: higher frame rates in many OpenGL and older games; a few misbehave"), "true"]]
    readonly property var protonOptions: [["DXVK_HDR", Tr.tr("HDR"), Tr.tr("HDR in games that support it (an HDR monitor with HDR turned on)"), "1"], ["PROTON_NO_NTSYNC", Tr.tr("NTSync"), Tr.tr("Faster thread syncing (the kernel's ntsync); turn off if a game misbehaves"), "1", true], ["PROTON_USE_PIPEWIRE", Tr.tr("PipeWire audio"), Tr.tr("Games talk to PipeWire directly; off: through PulseAudio"), "0", true], ["PROTON_ENABLE_WAYLAND", Tr.tr("Native Wayland (experimental)"), Tr.tr("Games run as Wayland windows instead of through XWayland; some launchers show a white window"), "1"], ["PROTON_LOCAL_SHADER_CACHE", Tr.tr("Shader cache per game"), Tr.tr("Keeps each game's compiled shaders, also with Steam's pre-caching off"), "1"], ["PROTON_PREFER_SDL", Tr.tr("SDL for controllers"), Tr.tr("Try this when a controller isn't detected or misbehaves"), "1"], ["PROTON_DXVK_LOWLATENCY", Tr.tr("Low-latency DXVK"), Tr.tr("A DXVK build with better frame pacing (DX9-11 games)"), "1"], ["PROTON_LOG", Tr.tr("Proton logs"), Tr.tr("Writes a log per game (~/steam-<id>.log) for troubleshooting; off normally"), "1"]]
    readonly property var cacheSizes: [["", Tr.tr("Mesa default (1 GB)")], ["4G", "4 GB"], ["12G", "12 GB"], ["20G", "20 GB"]]

    function load(): void {
        if (!proc.running)
            proc.running = true;
        Games.check();
    }

    function setVar(key: string, value: string): void {
        changed = true;
        Admin.exec([`${Paths.libdir}/caelestia-gaming`, "env-set", key, value], Tr.tr("Change a game option"), () => root.load());
    }

    function isOn(o: var): bool {
        const v = values[o[0]];
        return o[4] ? v === undefined || v !== o[3] : v === o[3];
    }

    title: Tr.tr("Game options")

    Component.onCompleted: load()

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Game options")
            // Honest about where a change reaches before the next login: apps the
            // shell starts carry the shell's own (older) environment
            subtext: root.changed ? Tr.tr("Saved to %1. Apps started with a keyboard shortcut use it right away; apps started from the launcher or taskbar, and launchers already open, after the next login.").arg(Paths.shortenHome(root.env?.file ?? "")) : Tr.tr("Written to %1 and used by everything from the next login on (apps started with a keyboard shortcut get a change right away).").arg(Paths.shortenHome(root.env?.file ?? ""))
            subtextColour: root.changed ? Colours.palette.m3primary : Colours.palette.m3outline
        }

        SectionHeader {
            text: Tr.tr("Graphics driver (Mesa)")
        }

        Repeater {
            model: root.env ? root.mesaOptions : []

            ToggleRow {
                required property var modelData

                text: modelData[1]
                subtext: modelData[2]
                checked: root.isOn(modelData)
                onToggled: root.setVar(modelData[0], checked === !modelData[4] ? modelData[3] : "--unset")
            }
        }

        SectionHeader {
            text: Tr.tr("Shader cache")
            subtext: Tr.tr("Compiled shaders kept between runs: less stutter")
        }

        Flow {
            Layout.fillWidth: true
            Layout.topMargin: Tokens.spacing.extraSmall
            Layout.bottomMargin: Tokens.spacing.small
            spacing: Tokens.spacing.small

            Repeater {
                model: root.cacheSizes

                TextButton {
                    required property var modelData

                    text: modelData[1]
                    isToggle: true
                    followChecked: true
                    checked: (root.values.MESA_SHADER_CACHE_MAX_SIZE ?? "") === modelData[0]
                    type: TextButton.Tonal
                    onClicked: root.setVar("MESA_SHADER_CACHE_MAX_SIZE", modelData[0] || "--unset")
                }
            }
        }

        SectionHeader {
            text: "Proton"
        }

        Repeater {
            model: root.env ? root.protonOptions : []

            ToggleRow {
                required property var modelData

                text: modelData[1]
                subtext: modelData[2]
                checked: root.isOn(modelData)
                onToggled: root.setVar(modelData[0], checked === !modelData[4] ? modelData[3] : "--unset")
            }
        }

        Process {
            id: proc

            command: [`${Paths.libdir}/caelestia-gaming`, "env"]
            stdout: StdioCollector {
                onStreamFinished: {
                    try {
                        root.env = JSON.parse(text);
                    } catch (e) {}
                }
            }
        }
    }
}
