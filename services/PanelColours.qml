pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import qs.services

// Colours on a wide-gamut screen (an OLED laptop panel). Apps mean sRGB; a panel that shows more
// saturated primaries makes everything too vivid. "natural" converts to what was meant, "balanced"
// goes half way, "vivid" leaves the panel as it is. The display hardware converts (the shell's own
// Hyprland build: render:panel_color), so it costs no GPU time and night light works with it.
Singleton {
    id: root

    // The Hyprland running now can do it (it's there after the login that follows its update)
    readonly property bool supported: HyprSettings.values["render:panel_color"] !== undefined
    // Output name -> its primaries from the EDID ([[x, y] red, green, blue, white]), null: not wide
    property var primaries: ({})
    // The encoding the hardware works in: closer to light (2.2) is more exact, but its output table
    // has too few steps for dark shades then
    readonly property real gamma: 1.4

    function mode(output: string): string {
        return HyprSettings.saved.colourModes?.[output] ?? "vivid";
    }

    // Output -> mode while an app fills it (PictureModes), not saved
    property var overrides: ({})
    readonly property string wanted: supported && Object.keys(primaries).length ? option(Object.assign({}, HyprSettings.saved.colourModes ?? {}, overrides), true) : ""
    // What's on now, if it isn't what the config files say
    property bool overriding

    onWantedChanged: send()

    function send(): void {
        const own = option(HyprSettings.saved.colourModes ?? {}, true);
        if (!supported || (wanted === own && !overriding))
            return;
        overriding = wanted !== own;
        HyprSettings.setLive("render:panel_color", wanted);
    }

    Connections {
        function onConfigReloaded(): void {
            root.overriding = false;
            root.send();
        }

        target: Hypr
    }

    // Working one out takes a fifth of a second: once per screen, then remembered
    property var matrices: ({})

    function matrixOf(output: string): var {
        const key = JSON.stringify([1, gamma, primaries[output]]);
        const known = matrices[key] ?? Laptop.saved.panelMatrices?.[key];
        if (known)
            return known;
        matrices[key] = matrix(primaries[output]);
        Qt.callLater(keep);
        return matrices[key];
    }

    function keep(): void {
        if (Laptop.loaded)
            Laptop.set("panelMatrices", Object.assign({}, Laptop.saved.panelMatrices ?? {}, matrices));
    }

    // Before an app needs it
    Timer {
        interval: 9000
        running: root.supported && Laptop.loaded && Object.values(root.primaries).some(p => p)
        onTriggered: {
            for (const [output, p] of Object.entries(root.primaries))
                if (p)
                    root.matrixOf(output);
        }
    }

    // The option's value for these modes; live: not for an output in HDR, its colours are converted already
    function option(modes: var, live: bool): string {
        const parts = [];
        for (const [name, m] of Object.entries(modes)) {
            if (m === "vivid" || !primaries[name])
                continue;
            const amount = m === "balanced" ? 0.5 : 1;
            if (live && (HyprSettings.saved.monitors?.[name]?.hdr || HyprSettings.inHdr(name)))
                continue;
            const a = matrixOf(name);
            parts.push(`${name} ${gamma} ${a.map((row, r) => row.map((v, c) => ((r === c ? 1 - amount : 0) + v * amount).toFixed(5)).join(" ")).join(" ")}`);
        }
        return parts.join(";");
    }

    function setMode(output: string, mode: string): void {
        const modes = Object.assign({}, HyprSettings.saved.colourModes ?? {});
        modes[output] = mode;
        HyprSettings.update({
            colourModes: modes
        });
        HyprSettings.setOption("render:panel_color", option(modes, false));
    }

    // --- the matrix ------------------------------------------------------------
    // RGB -> XYZ for primaries and a white point
    function toXyz(p: var, w: var): var {
        const x = p.map(([a, b]) => [a / b, 1, (1 - a - b) / b]);
        const m = [0, 1, 2].map(r => x.map(col => col[r]));
        const s = apply(invert(m), [w[0] / w[1], 1, (1 - w[0] - w[1]) / w[1]]);
        return m.map(row => row.map((v, i) => v * s[i]));
    }

    function apply(m: var, v: var): var {
        return m.map(r => r[0] * v[0] + r[1] * v[1] + r[2] * v[2]);
    }

    function invert(m: var): var {
        const [[a, b, c], [d, e, f], [g, h, i]] = m;
        const k = 1 / (a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g));
        return [[(e * i - f * h) * k, (c * h - b * i) * k, (b * f - c * e) * k], [(f * g - d * i) * k, (a * i - c * g) * k, (c * d - a * f) * k], [(d * h - e * g) * k, (b * g - a * h) * k, (a * e - b * d) * k]];
    }

    function lab(xyz: var): var {
        const f = t => t > 0.008856 ? Math.cbrt(t) : 7.787 * t + 16 / 116;
        const [x, y, z] = [f(xyz[0] / 0.9505), f(xyz[1]), f(xyz[2] / 1.089)];
        return [116 * y - 16, 500 * (x - y), 200 * (y - z)];
    }

    // The 3x3 that comes closest to sRGB on this panel, white kept white: least squares over a grid
    // of colours, everyday (less saturated) ones counting more
    function matrix(p: var): var {
        const white = [0.3127, 0.329];
        const srgb = toXyz([[0.64, 0.33], [0.3, 0.6], [0.15, 0.06]], white);
        const panel = toXyz(p.slice(0, 3), white);
        const build = x => [[1 - x[0] - x[1], x[0], x[1]], [x[2], 1 - x[2] - x[3], x[3]], [x[4], x[5], 1 - x[4] - x[5]]];
        const colours = [];
        const steps = [0.05, 0.25, 0.45, 0.65, 0.85, 1];
        for (const r of steps)
            for (const g of steps)
                for (const b of steps) {
                    const v = [r, g, b];
                    const want = lab(apply(srgb, v.map(c => c ** 2.2)));
                    const chroma = Math.hypot(want[1], want[2]);
                    colours.push({
                        enc: v.map(c => c ** gamma),
                        want,
                        w: Math.sqrt(1 / (0.25 + Math.max(...v) - Math.min(...v))),
                        s: 1 / (1 + 0.045 * chroma)
                    });
                }
        const errors = x => {
            const m = build(x);
            const out = [];
            for (const c of colours) {
                const got = lab(apply(panel, apply(m, c.enc).map(v => Math.max(0, Math.min(1, v)) ** (2.2 / gamma))));
                out.push((got[0] - c.want[0]) * c.w, (got[1] - c.want[1]) * c.w * c.s, (got[2] - c.want[2]) * c.w * c.s);
            }
            return out;
        };
        const sum = e => e.reduce((t, v) => t + v * v, 0);
        const l = invert(panel).map(row => [0, 1, 2].map(c => row[0] * srgb[0][c] + row[1] * srgb[1][c] + row[2] * srgb[2][c]));
        let x = [l[0][1], l[0][2], l[1][0], l[1][2], l[2][0], l[2][1]];
        for (let n = 0; n < 8; n++) {
            const e = errors(x);
            const j = x.map((v, i) => {
                const y = x.slice();
                y[i] += 1e-4;
                return errors(y).map((v2, k) => (v2 - e[k]) * 1e4);
            });
            // Normal equations, solved by elimination
            const a = j.map((ji, r) => [...j.map((jk, c) => ji.reduce((t, v, k) => t + v * jk[k], 0) + (r === c ? 1e-3 : 0)), -ji.reduce((t, v, k) => t + v * e[k], 0)]);
            for (let i = 0; i < 6; i++)
                for (let r = 0; r < 6; r++)
                    if (r !== i) {
                        const f = a[r][i] / a[i][i];
                        a[r] = a[r].map((v, c) => v - f * a[i][c]);
                    }
            const step = a.map((row, i) => row[6] / row[i]);
            let t = 1;
            while (t > 1e-3 && sum(errors(x.map((v, i) => v + t * step[i]))) >= sum(e))
                t /= 2;
            if (t <= 1e-3)
                break;
            x = x.map((v, i) => v + t * step[i]);
        }
        return build(x);
    }

    // --- the EDIDs -------------------------------------------------------------
    function refresh(): void {
        if (!edidProc.running)
            edidProc.running = true;
    }

    // Bytes 25-34: ten-bit x and y of red, green, blue and white
    function parseEdid(hex: string): var {
        const b = hex.trim().split(/\s+/).map(h => parseInt(h, 16));
        if (b.length < 35 || b[0] !== 0 || b[1] !== 255)
            return null;
        const at = (hi, lo, shift) => ((b[hi] << 2) | ((b[lo] >> shift) & 3)) / 1024;
        const p = [[at(27, 25, 6), at(28, 25, 4)], [at(29, 25, 2), at(30, 25, 0)], [at(31, 26, 6), at(32, 26, 4)], [at(33, 26, 2), at(34, 26, 0)]];
        if (p.some(([x, y]) => !(x > 0) || !(y > 0)))
            return null;
        const area = ([r, g, bl]) => Math.abs((g[0] - r[0]) * (bl[1] - r[1]) - (bl[0] - r[0]) * (g[1] - r[1])) / 2;
        return area(p) > 0.112 * 1.1 ? p : null; // 0.112: sRGB
    }

    Component.onCompleted: refresh()

    // A screen plugged in later (its EDID can be a moment behind)
    Connections {
        function onScreensChanged(): void {
            lookLater.restart();
        }

        target: Quickshell
    }

    Timer {
        id: lookLater

        interval: 1500
        onTriggered: root.refresh()
    }

    Process {
        id: edidProc

        command: ["sh", "-c", "for e in /sys/class/drm/card*-*/edid; do n=${e%/edid}; n=${n##*/}; h=$(od -An -v -tx1 -N128 \"$e\" 2>/dev/null | tr -d '\\n'); [ -n \"$h\" ] && echo \"${n#card*-}=$h\"; done"]
        stdout: StdioCollector {
            onStreamFinished: {
                const out = {};
                for (const line of text.split("\n")) {
                    const i = line.indexOf("=");
                    if (i > 0)
                        out[line.slice(0, i)] = root.parseEdid(line.slice(i + 1));
                }
                root.primaries = out;
            }
        }
    }
}
