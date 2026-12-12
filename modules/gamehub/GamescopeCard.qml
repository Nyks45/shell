pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.modules.nexus.common

// Per-game Gamescope quick controls: parses any existing `gamescope ... --`
// wrapper inside game.wrappers and writes updates cleanly back via Games.set(),
// preserving all other custom wrappers (like prime-run).
ColumnLayout {
    id: root

    required property var game
    required property var shown
    required property string effLauncher
    required property bool canChange

    readonly property bool available: true
    readonly property var parsed: parseWrappers(shown?.wrappers ?? [], effLauncher)

    function parseWrappers(rawList: var, launcher: string): var {
        const words = (rawList ?? []).join(" ").split(/\s+/).filter(Boolean);
        const gsIdx = words.indexOf("gamescope");
        if (gsIdx < 0)
            return {
                enabled: false,
                outW: "2560",
                outH: "1440",
                inW: "",
                inH: "",
                scale: "none",
                sharpness: 5,
                winMode: "fullscreen",
                fps: "",
                hdr: false,
                grab: false,
                other: words
            };

        // Slice up to "--" (or end if no "--") as gamescope's token range
        const dashIdx = words.indexOf("--", gsIdx + 1);
        const endIdx = dashIdx >= 0 ? dashIdx + 1 : words.length;
        const gsWords = words.slice(gsIdx + 1, dashIdx >= 0 ? dashIdx : words.length);
        const other = [...words.slice(0, gsIdx), ...words.slice(endIdx)];

        let outW = "2560", outH = "1440", inW = "", inH = "", scale = "none", sharpness = 5, winMode = "fullscreen", fps = "", hdr = false, grab = false;
        let filter = "", scaler = "";
        for (let i = 0; i < gsWords.length; i++) {
            const w = gsWords[i];
            const next = gsWords[i + 1] ?? "";
            if ((w === "-W" || w === "--output-width") && next) {
                outW = next;
                i++;
            } else if ((w === "-H" || w === "--output-height") && next) {
                outH = next;
                i++;
            } else if ((w === "-w" || w === "--nested-width") && next) {
                inW = next;
                i++;
            } else if ((w === "-h" || w === "--nested-height") && next) {
                inH = next;
                i++;
            } else if ((w === "-F" || w === "--filter") && next) {
                filter = next.toLowerCase();
                i++;
            } else if ((w === "-S" || w === "--scaler") && next) {
                scaler = next.toLowerCase();
                i++;
            } else if (w === "--sharpness" && next) {
                const n = parseInt(next);
                if (!isNaN(n))
                    sharpness = Math.max(0, Math.min(20, n));
                i++;
            } else if (w === "-f" || w === "--fullscreen") {
                winMode = "fullscreen";
            } else if (w === "-b" || w === "--borderless") {
                winMode = "borderless";
            } else if ((w === "-r" || w === "--nested-refresh") && next) {
                fps = next;
                i++;
            } else if (w === "--hdr-enabled") {
                hdr = true;
            } else if (w === "--force-grab-cursor") {
                grab = true;
            }
        }
        if (filter === "fsr" || filter === "nis")
            scale = filter;
        else if (scaler === "integer" || scaler === "pixel")
            scale = scaler;

        return {
            enabled: true,
            outW,
            outH,
            inW,
            inH,
            scale,
            sharpness,
            winMode,
            fps,
            hdr,
            grab,
            other
        };
    }

    function buildTokens(cfg: var): var {
        if (!cfg.enabled)
            return [];
        const t = ["gamescope", "-W", cfg.outW || "2560", "-H", cfg.outH || "1440"];
        if (cfg.inW && cfg.inH) {
            t.push("-w", cfg.inW, "-h", cfg.inH);
        }
        if (cfg.scale === "fsr" || cfg.scale === "nis") {
            t.push("-F", cfg.scale, "--sharpness", String(cfg.sharpness));
        } else if (cfg.scale === "integer" || cfg.scale === "pixel") {
            t.push("-S", cfg.scale);
        }
        if (cfg.winMode === "borderless")
            t.push("-b");
        else
            t.push("-f");
        if (cfg.fps)
            t.push("-r", cfg.fps);
        if (cfg.hdr)
            t.push("--hdr-enabled");
        if (cfg.grab)
            t.push("--force-grab-cursor");
        t.push("--");
        return t;
    }

    function applyConfig(patch: var): void {
        if (!root.game)
            return;
        const cfg = Object.assign({}, root.parsed, patch);
        const gsTokens = buildTokens(cfg);
        const other = cfg.other ?? [];
        let wrappers;
        if (root.effLauncher === "heroic") {
            wrappers = [];
            if (other.length > 0)
                wrappers.push(other.join(" "));
            if (gsTokens.length > 0)
                wrappers.push(gsTokens.join(" "));
        } else {
            const combined = [...other, ...gsTokens];
            wrappers = combined.length > 0 ? [combined.join(" ")] : [];
        }
        Games.set(root.game.key, {
            wrappers
        }, Tr.tr("Change %1's settings").arg(root.game.title));
    }

    readonly property var outResList: [["2560", "1440", "2560×1440"], ["1920", "1080", "1920×1080"], ["3840", "2160", "3840×2160"]]
    readonly property var inResList: [["", "", Tr.tr("Match output")], ["1920", "1080", "1920×1080"], ["1600", "900", "1600×900"], ["1280", "720", "1280×720"]]
    readonly property var scaleList: [["none", Tr.tr("None")], ["fsr", "FSR"], ["nis", "NIS"], ["integer", Tr.tr("Integer")], ["pixel", Tr.tr("Pixel")]]
    readonly property var winList: [["fullscreen", Tr.tr("Fullscreen")], ["borderless", Tr.tr("Borderless")]]
    readonly property var fpsList: [["", Tr.tr("Unlimited")], ["60", "60"], ["120", "120"], ["144", "144"], ["165", "165"], ["240", "240"]]

    Layout.fillWidth: true
    visible: !!root.game && root.effLauncher !== "lutris"
    spacing: Tokens.spacing.extraSmall / 2

    SectionHeader {
        icon: "aspect_ratio"
        text: Tr.tr("Gamescope")
        subtext: root.parsed.enabled ? root.buildTokens(root.parsed).join(" ") : Tr.tr("Micro-compositor for resolution scaling, FSR/NIS upscaling, frame limits, and HDR")
    }

    ToggleRow {
        disabled: !root.canChange
        text: Tr.tr("Run inside Gamescope")
        subtext: Tr.tr("Wraps the game with gamescope using the options below")
        checked: root.parsed.enabled
        onToggled: root.applyConfig({
            enabled: checked
        })
    }

    SelectRow {
        visible: root.parsed.enabled
        enabled: root.canChange
        label: Tr.tr("Output resolution")
        subtext: Tr.tr("Display resolution presented by Gamescope")
        menuItems: [
            MenuItem {
                text: "2560×1440"
                value: "2560x1440"
            },
            MenuItem {
                text: "1920×1080"
                value: "1920x1080"
            },
            MenuItem {
                text: "3840×2160"
                value: "3840x2160"
            }
        ]
        active: menuItems.find(i => i.value === `${root.parsed.outW}x${root.parsed.outH}`) ?? null
        fallbackText: `${root.parsed.outW}×${root.parsed.outH}`
        onSelected: item => {
            const p = item.value.split("x");
            root.applyConfig({
                outW: p[0],
                outH: p[1]
            });
        }
    }

    SelectRow {
        visible: root.parsed.enabled
        enabled: root.canChange
        label: Tr.tr("Render resolution")
        subtext: Tr.tr("Internal game resolution before upscaling")
        menuItems: [
            MenuItem {
                text: Tr.tr("Match output")
                value: "match"
            },
            MenuItem {
                text: "1920×1080"
                value: "1920x1080"
            },
            MenuItem {
                text: "1600×900"
                value: "1600x900"
            },
            MenuItem {
                text: "1280×720"
                value: "1280x720"
            }
        ]
        active: {
            const cur = root.parsed.inW && root.parsed.inH ? `${root.parsed.inW}x${root.parsed.inH}` : "match";
            return menuItems.find(i => i.value === cur) ?? null;
        }
        fallbackText: root.parsed.inW && root.parsed.inH ? `${root.parsed.inW}×${root.parsed.inH}` : Tr.tr("Match output")
        onSelected: item => {
            if (item.value === "match")
                root.applyConfig({
                    inW: "",
                    inH: ""
                });
            else {
                const p = item.value.split("x");
                root.applyConfig({
                    inW: p[0],
                    inH: p[1]
                });
            }
        }
    }

    SelectRow {
        visible: root.parsed.enabled
        enabled: root.canChange
        label: Tr.tr("Upscaling filter")
        subtext: Tr.tr("Spatial upscaler when render resolution is below output")
        segmentedAllowed: false
        menuItems: [
            MenuItem {
                text: Tr.tr("None")
                value: "none"
            },
            MenuItem {
                text: "AMD FSR 1.0"
                value: "fsr"
            },
            MenuItem {
                text: "NVIDIA NIS"
                value: "nis"
            },
            MenuItem {
                text: Tr.tr("Integer scaling")
                value: "integer"
            },
            MenuItem {
                text: Tr.tr("Nearest (Pixel)")
                value: "pixel"
            }
        ]
        active: menuItems.find(i => i.value === root.parsed.scale) ?? menuItems[0]
        onSelected: item => root.applyConfig({
            scale: item.value
        })
    }

    StepperRow {
        visible: root.parsed.enabled && (root.parsed.scale === "fsr" || root.parsed.scale === "nis")
        enabled: root.canChange
        label: Tr.tr("Upscale sharpness")
        subtext: Tr.tr("0 = sharpest, 20 = softest (default 5)")
        from: 0
        to: 20
        stepSize: 1
        value: root.parsed.sharpness
        onMoved: v => root.applyConfig({
            sharpness: v
        })
    }

    SelectRow {
        visible: root.parsed.enabled
        enabled: root.canChange
        label: Tr.tr("Window mode")
        menuItems: [
            MenuItem {
                text: Tr.tr("Fullscreen")
                value: "fullscreen"
            },
            MenuItem {
                text: Tr.tr("Borderless")
                value: "borderless"
            }
        ]
        active: menuItems.find(i => i.value === root.parsed.winMode) ?? menuItems[0]
        onSelected: item => root.applyConfig({
            winMode: item.value
        })
    }

    SelectRow {
        visible: root.parsed.enabled
        enabled: root.canChange
        label: Tr.tr("Frame rate limit")
        segmentedAllowed: false
        menuItems: [
            MenuItem {
                text: Tr.tr("Unlimited")
                value: ""
            },
            MenuItem {
                text: "60 FPS"
                value: "60"
            },
            MenuItem {
                text: "120 FPS"
                value: "120"
            },
            MenuItem {
                text: "144 FPS"
                value: "144"
            },
            MenuItem {
                text: "165 FPS"
                value: "165"
            },
            MenuItem {
                text: "240 FPS"
                value: "240"
            }
        ]
        active: menuItems.find(i => i.value === root.parsed.fps) ?? null
        fallbackText: root.parsed.fps ? `${root.parsed.fps} FPS` : Tr.tr("Unlimited")
        onSelected: item => root.applyConfig({
            fps: item.value
        })
    }

    ToggleRow {
        visible: root.parsed.enabled
        disabled: !root.canChange
        text: Tr.tr("HDR output")
        subtext: Tr.tr("Exposes HDR to the game inside Gamescope (--hdr-enabled)")
        checked: root.parsed.hdr
        onToggled: root.applyConfig({
            hdr: checked
        })
    }

    ToggleRow {
        visible: root.parsed.enabled
        disabled: !root.canChange
        text: Tr.tr("Force grab cursor")
        subtext: Tr.tr("Keeps the pointer locked inside the game window")
        checked: root.parsed.grab
        onToggled: root.applyConfig({
            grab: checked
        })
    }
}
