pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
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

    // This screen's own pixels: a picture of another size is stretched or gets bars
    readonly property string ownW: String(Hypr.focusedMonitor?.width || 1920)
    readonly property string ownH: String(Hypr.focusedMonitor?.height || 1080)

    readonly property var screens: Hypr.monitors.values.filter(m => m.width > 0).map(m => `${m.width}x${m.height}`)

    // Smaller pictures of the output's own shape: two thirds and half of it are scaled evenly, then the usual
    // heights. Even numbers: some games and encoders want them
    readonly property var renderSizes: {
        const w = Number(parsed.outW || ownW), h = Number(parsed.outH || ownH);
        const even = n => Math.round(n / 2) * 2;
        const out = [2 / 3, 0.5].map(f => [even(w * f), even(h * f)]);
        for (const height of [1080, 900, 720])
            if (height < h && !out.some(s => Math.abs(s[1] - height) < 40))
                out.push([even(height * w / h), height]);
        return out.sort((a, b) => b[1] - a[1]).map(s => `${s[0]}x${s[1]}`);
    }

    // Words as a shell reads them: "a b" and 'a b' are one
    function shellWords(text: string): var {
        return (text.match(/(?:[^\s"'\\]|\\.|"(?:[^"\\]|\\.)*"|'[^']*')+/g) ?? []).map(w => w.replace(/"((?:[^"\\]|\\.)*)"|'([^']*)'|\\(.)/g, (m, d, s, c) => d !== undefined ? d.replace(/\\(["\\$`])/g, "$1") : s !== undefined ? s : c));
    }

    function shellQuote(word: string): string {
        return /^[A-Za-z0-9_.,=:\/@%+-]+$/.test(word) ? word : `'${word.replace(/'/g, `'"'"'`)}'`;
    }

    function parseWrappers(rawList: var, launcher: string): var {
        const words = shellWords(Array.from(rawList ?? []).join(" "));
        const gsIdx = words.indexOf("gamescope");
        if (gsIdx < 0)
            return {
                enabled: false,
                outW: root.ownW,
                outH: root.ownH,
                inW: "",
                inH: "",
                scale: "none",
                sharpness: 5,
                winMode: "fullscreen",
                fps: "",
                hdr: false,
                grab: false,
                extra: [],
                other: words
            };

        // Slice up to "--" (or end if no "--") as gamescope's token range
        const dashIdx = words.indexOf("--", gsIdx + 1);
        const endIdx = dashIdx >= 0 ? dashIdx + 1 : words.length;
        const gsWords = words.slice(gsIdx + 1, dashIdx >= 0 ? dashIdx : words.length);
        const other = [...words.slice(0, gsIdx), ...words.slice(endIdx)];

        const extra = [];
        let outW = "", outH = "", inW = "", inH = "", scale = "none", sharpness = 5, winMode = "fullscreen", fps = "", hdr = false, grab = false;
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
            } else {
                // One this card doesn't know: kept, with its value
                extra.push(w);
                if (w.startsWith("-") && !w.includes("=") && next && !next.startsWith("-")) {
                    extra.push(next);
                    i++;
                }
            }
        }
        if (filter === "fsr" || filter === "nis")
            scale = filter;
        else if (filter)
            extra.push("-F", filter);
        if (scale === "none" && (scaler === "integer" || scaler === "pixel"))
            scale = scaler;
        else if (scaler)
            extra.push("-S", scaler);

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
            extra,
            other
        };
    }

    function buildTokens(cfg: var): var {
        if (!cfg.enabled)
            return [];
        const t = ["gamescope"];
        if (cfg.outW && cfg.outH)
            t.push("-W", cfg.outW, "-H", cfg.outH);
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
        t.push(...(cfg.extra ?? []), "--");
        return t.map(shellQuote);
    }

    function applyConfig(patch: var): void {
        if (!root.game)
            return;
        const cfg = Object.assign({}, root.parsed, patch);
        const gsTokens = buildTokens(cfg);
        const other = (cfg.other ?? []).map(shellQuote);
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
        menuItems: outSizes.instances
        active: outSizes.instances.find(i => i.value === `${root.parsed.outW}x${root.parsed.outH}`) ?? null
        fallbackText: root.parsed.outW && root.parsed.outH ? `${root.parsed.outW}×${root.parsed.outH}` : Tr.tr("Gamescope's own")

        Variants {
            id: outSizes

            // (every connected screen's own, then the usual ones)
            model: [...new Set([`${root.ownW}x${root.ownH}`, ...root.screens, "2560x1440", "1920x1080", "3840x2160"])]

            MenuItem {
                required property string modelData

                text: modelData.replace("x", "×") + (modelData === `${root.ownW}x${root.ownH}` ? " · " + Tr.tr("this screen") : "")
                value: modelData
            }
        }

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
        menuItems: [matchOutput, ...inSizes.instances]

        MenuItem {
            id: matchOutput

            text: Tr.tr("Match output")
            value: "match"
        }

        Variants {
            id: inSizes

            model: root.renderSizes

            MenuItem {
                required property string modelData

                text: modelData.replace("x", "×")
                value: modelData
            }
        }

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
                text: "NIS"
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
