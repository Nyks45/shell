pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import qs.utils

// Hyprland settings made in the settings app.
//
// What the app changed is kept in hypr-settings.json (its own record) and
// written out as hypr-settings.lua, which the Hyprland config applies:
// hypr-vars.lua merges its `vars` (apps, cursor, window opacity) into the
// Caelestia variables, and hypr-user.lua calls its `apply()` last, so options
// set here win over the config files. Options never changed here keep coming
// from the config files.
//
// Pages read what Hyprland actually uses (getoption), not this record.
Singleton {
    id: root

    // Option name -> value Hyprland reports for it
    property var values: ({})
    // What the app set: config (option -> value), vars, hyprflow (option ->
    // value), monitors (name -> settings), nightLight, autostart
    property var saved: ({})
    property bool loaded
    // Persistent display safety-net countdown (survives page/window/shell close)
    property var displayUndo: null
    property int displayCountdown: 0
    property var _pendingUndoFromDisk: null

    // Bumped when the generated Lua changes in a way old files need rewriting for
    readonly property int generator: 6
    readonly property string jsonPath: `${Paths.config}/hypr-settings.json`
    readonly property string luaPath: `${Paths.config}/hypr-settings.lua`
    readonly property string displayUndoPath: `${Paths.state}/display-undo.json`
    // Where the Startup apps page keeps them (the XDG autostart folder)
    readonly property string autostartDir: `${Quickshell.env("XDG_CONFIG_HOME") || `${Quickshell.env("HOME")}/.config`}/autostart`

    signal displayReverted(name: string)

    onLoadedChanged: {
        applyEarly();
        resumePendingDisplayUndo();
    }

    // Options pages show (read on start and after every reload)
    readonly property list<string> watched: [
        // Windows
        "general:gaps_in", "general:gaps_out", "general:border_size", "decoration:rounding", "decoration:dim_inactive", "decoration:dim_strength", "decoration:blur:enabled", "decoration:blur:size", "decoration:blur:passes", "decoration:shadow:enabled", "decoration:shadow:range", "animations:enabled", "general:resize_on_border", "general:extend_border_grab_area", "general:snap:enabled", "general:snap:window_gap", "general:col.active_border", "general:col.inactive_border", "decoration:shadow:color", "decoration:glow:enabled", "decoration:glow:range", "decoration:glow:color", "decoration:blur:vibrancy", "decoration:blur:noise", "decoration:blur:xray", "decoration:blur:popups", "misc:enable_anr_dialog", "misc:enable_swallow", "misc:close_special_on_empty",
        // Keyboard & mouse
        "input:kb_layout", "input:kb_variant", "input:kb_options", "input:repeat_rate", "input:repeat_delay", "input:numlock_by_default", "input:sensitivity", "input:accel_profile", "input:natural_scroll", "input:scroll_factor", "input:left_handed", "input:touchpad:natural_scroll", "input:touchpad:disable_while_typing", "input:touchpad:tap-to-click", "cursor:inactive_timeout", "misc:middle_click_paste", "cursor:hide_on_key_press", "cursor:hide_on_touch", "binds:disable_keybind_grabbing", "misc:mouse_move_enables_dpms", "misc:key_press_enables_dpms",
        // Desktop mode
        "plugin:hyprflow:bar_enabled", "plugin:hyprflow:bar_autohide", "plugin:hyprflow:bar_height", "plugin:hyprflow:bar_text_align", "plugin:hyprflow:bar_buttons_align", "plugin:hyprflow:bar_button_icons_on_hover", "plugin:hyprflow:bar_icon", "plugin:hyprflow:bar_double_click", "plugin:hyprflow:bar_middle_click", "plugin:hyprflow:hot_corners", "plugin:hyprflow:bar_font", "plugin:hyprflow:bar_text_size", "plugin:hyprflow:keep_alive", "plugin:hyprflow:snap_enabled", "plugin:hyprflow:snap_assist", "plugin:hyprflow:snap_layouts", "plugin:hyprflow:snap_groups", "plugin:hyprflow:minimize_animation", "plugin:hyprflow:bar_buttons", "plugin:hyprflow:bar_menu", "plugin:hyprflow:bar_color_from_window", "plugin:hyprflow:bar_blur", "plugin:hyprflow:bar_csd", "plugin:hyprflow:bar_autohide_position", "plugin:hyprflow:bar_autohide_delay_ms", "plugin:hyprflow:bar_button_size", "plugin:hyprflow:bar_icon_size", "plugin:hyprflow:bar_text_weight", "plugin:hyprflow:bar_color", "plugin:hyprflow:bar_color_inactive", "plugin:hyprflow:bar_text_color", "plugin:hyprflow:bar_padding", "plugin:hyprflow:bar_button_spacing", "plugin:hyprflow:bar_autohide_zone", "plugin:hyprflow:snap_color",
        // Touch (hyprflow)
        "plugin:hyprflow:touch_mode", "plugin:hyprflow:touch_own_actions", "plugin:hyprflow:touch_bars", "plugin:hyprflow:touch_edges", "plugin:hyprflow:touch_gestures", "plugin:hyprflow:touch_window_edges", "plugin:hyprflow:touch_own_gestures", "plugin:hyprflow:touch_show_bars", "plugin:hyprflow:touch_edit_menu", "plugin:hyprflow:touch_top_width", "plugin:hyprflow:touch_disable_gestures", "plugin:hyprflow:touch_emulate", "plugin:hyprflow:touch_terminals", "plugin:hyprflow:touch_palm_reject_ms", "plugin:hyprflow:touch_four_pinch",
        // Workspaces & focus
        "input:follow_mouse", "input:float_switch_override_focus", "binds:workspace_back_and_forth", "binds:allow_workspace_cycles", "misc:focus_on_activate", "cursor:no_warps", "misc:new_window_takes_over_fullscreen", "misc:initial_workspace_tracking",
        // Scrolling layout (hyprscroller)
        "plugin:hyprscrolling:column_width", "plugin:hyprscrolling:new_window_placement", "plugin:hyprscrolling:stack_after_columns", "plugin:hyprscrolling:focus_fit_method", "plugin:hyprscrolling:center_active_column", "plugin:hyprscrolling:follow_hover", "plugin:hyprscrolling:hover_delay_ms", "plugin:hyprscrolling:peek_width", "plugin:hyprscrolling:stretch_to_fill", "plugin:hyprscrolling:fullscreen_on_one_column", "plugin:hyprscrolling:column_scroll", "plugin:hyprscrolling:focus_wrap", "plugin:hyprscrolling:explicit_column_widths", "plugin:hyprscrolling:column_widths", "plugin:hyprscrolling:overview_zoom", "plugin:hyprscrolling:overview_titles", "plugin:hyprscrolling:overview_animate", "plugin:hyprscrolling:fullscreen_screen_sized",
        // Gaming, accessibility
        "general:allow_tearing", "render:direct_scanout", "cursor:no_hardware_cursors", "misc:render_unfocused_fps", "misc:vrr", "cursor:zoom_factor", "misc:animate_manual_resizes", "decoration:screen_shader", "render:panel_color", "render:shadow_detail", "render:sdr_white", "render:hdr_light",
        // Privacy
        "ecosystem:enforce_permissions"]

    function value(name: string, fallback: var): var {
        return values[name] ?? fallback;
    }

    // An option set here (applied after the config files).
    function setOption(name: string, val: var): void {
        setValues({
            [name]: val
        });
        const config = Object.assign({}, saved.config ?? {});
        config[name] = val;
        update({
            config
        });
    }

    // An option only for now: not saved, gone with the next config reload
    function setLive(name: string, val: var): void {
        Hypr.extras.message(`eval hl.config(${luaValue(nest({
            [name]: val
        }), "").replace(/\n\s*/g, " ")})`);
    }

    // --- HDR -------------------------------------------------------------------
    // The running Hyprland can leave HDR again and set how bright normal content is in it (the shell's
    // own build; there after the login that follows its update)
    readonly property bool hdrSupported: values["render:sdr_white"] !== undefined
    // Output -> nits of normal content's white in HDR (the built-in screen's from its brightness)
    property var sdrWhites: ({})

    // Outputs a fullscreen HDR film or game switched to HDR (or back), as Hyprland tells it: name -> bool
    property var hdrNow: ({})
    // It can, and how bright such a picture is can be set (the shell's own build)
    readonly property bool hdrFilmsSupported: values["render:hdr_light"] !== undefined

    // In HDR right now, not only set to be
    function inHdr(name: string): bool {
        const m = Hypr.monitors?.values.find(m => m.name === name)?.lastIpcObject;
        return m?.colorManagementPreset === "hdr" || (hdrNow[name] ?? m?.hdrActive ?? false);
    }

    // The same by a fullscreen app, with HDR itself turned off
    function inHdrFilm(name: string): bool {
        return hdrFilmsSupported && !saved.monitors?.[name]?.hdr && inHdr(name);
    }

    // The picture's light in an HDR film, a share of the panel's (0: no film), and normal content's white
    function setFilmLight(name: string, light: real, white: real): void {
        setLive("render:hdr_light", light > 0 ? `${name} ${Math.max(0.002, Math.min(1, light)).toFixed(4)}` : "");
        filmWhite = light > 0 ? `${name} ${Math.round(white)}` : "";
    }

    property string filmWhite
    onFilmWhiteChanged: setLive("render:sdr_white", [sdrWhite(saved), filmWhite].filter(s => s).join(";"))

    // How much brighter or darker than that normal content should be (the slider on the Display page)
    function sdrScale(name: string): real {
        return Math.max(0.5, Math.min(2, saved.monitors?.[name]?.sdrbrightness || 1));
    }

    function sdrWhite(s: var): string {
        return Object.entries(s.monitors ?? {}).filter(([, m]) => m.hdr).map(([name, m]) => `${name} ${Math.round(Math.max(2, Math.min(1000, (sdrWhites[name] ?? 203) * Math.max(0.5, Math.min(2, m.sdrbrightness || 1)))))}`).join(";");
    }

    function setSdrWhite(name: string, nits: real): void {
        if (sdrWhites[name] === nits)
            return;
        sdrWhites = Object.assign({}, sdrWhites, {
            [name]: nits
        });
        sendSdrWhite();
    }

    function sendSdrWhite(): void {
        if (hdrSupported && (sdrWhite(saved) || filmWhite))
            setLive("render:sdr_white", [sdrWhite(saved), filmWhite].filter(s => s).join(";"));
    }

    // Back to what the config files say for an option
    function unsetOption(name: string): void {
        const config = Object.assign({}, saved.config ?? {});
        delete config[name];
        update({
            config
        });
    }

    // A Caelestia variable (variables.lua), e.g. browser, cursorSize.
    function setVar(name: string, val: var): void {
        const vars = Object.assign({}, saved.vars ?? {});
        // (undefined: back to variables.lua's)
        if (val === undefined)
            delete vars[name];
        else
            vars[name] = val;
        update({
            vars
        });
    }

    // An option for one mode only: "desktop" (hyprflow's desktop mode) or
    // "tiling" (the scrolling layout); applied after the always-on ones
    function setModeOption(mode: string, name: string, val: var): void {
        const key = mode === "desktop" ? "desktopConfig" : "tilingConfig";
        const config = Object.assign({}, saved[key] ?? {});
        if (val === null || val === undefined)
            delete config[name];
        else
            config[name] = val;
        update({
            [key]: config
        });
    }

    function modeValue(mode: string, name: string, fallback: var): var {
        return saved[mode === "desktop" ? "desktopConfig" : "tilingConfig"]?.[name] ?? fallback;
    }

    // Back to what the config files say for a variable
    function unsetVar(name: string): void {
        const vars = Object.assign({}, saved.vars ?? {});
        delete vars[name];
        update({
            vars
        });
    }

    // Shortcuts set in the config with hl.bind, moved to other keys ("" turns
    // one off): the hook S.early() installs catches the config's binds
    function setBindRemap(from: string, to: var): void {
        const remap = Object.assign({}, saved.remap ?? {});
        if (to === null || to === undefined)
            delete remap[from];
        else
            remap[from] = to;
        update({
            remap
        });
    }

    // [{ key, command }]: shortcuts of the user's own that run a command
    function setCustomBinds(list: var): void {
        update({
            customBinds: list
        });
    }

    // "menu": the power button opens the shell's power menu (logind ignores it)
    function setPowerKey(value: string): void {
        update({
            powerKey: value
        });
    }

    // The speed animations had before they were turned off (Accessibility)
    function setAnimationSpeed(scale: real): void {
        update({
            animationSpeed: scale
        });
    }

    // Fullscreen apps (games, videos) keep the screen awake
    function setFullscreenInhibit(on: bool): void {
        update({
            fullscreenInhibit: on
        });
    }

    // [{ class, float, center, opacity, workspace, size, idleInhibit, immediate, pin }]
    function setWindowRules(list: var): void {
        update({
            windowRules: list
        });
    }

    function varValue(name: string, fallback: var): var {
        return saved.vars?.[name] ?? fallback;
    }

    // A hyprflow option: hyprflow.lua builds its style from these too, so they
    // go in its own table (it only sets what the loaded plugin knows).
    function setHyprflow(name: string, val: var): void {
        setValues({
            [`plugin:hyprflow:${name}`]: val
        });
        const hyprflow = Object.assign({}, saved.hyprflow ?? {});
        hyprflow[name] = val;
        update({
            hyprflow
        });
    }

    function unsetHyprflow(name: string): void {
        const hyprflow = Object.assign({}, saved.hyprflow ?? {});
        delete hyprflow[name];
        update({
            hyprflow
        });
    }

    function setMonitor(name: string, settings: var): void {
        const monitors = Object.assign({}, saved.monitors ?? {});
        // From mirroring one monitor straight to another: end the first one now, before the
        // reload. Hyprland 0.57 otherwise keeps it listed there and crashes once both are gone
        const before = monitors[name]?.mirror;
        if (before && settings.mirror && settings.mirror !== before)
            Hypr.dispatch(`function() hl.monitor({ output = ${luaValue(monitorRule(name, monitors[name]).output, "")}, mirror = "" }) end`);
        monitors[name] = settings;
        update({
            monitors
        });
    }

    // Back to what the config files say for it
    function forgetMonitor(name: string): void {
        const monitors = Object.assign({}, saved.monitors ?? {});
        delete monitors[name];
        update({
            monitors
        });
    }

    // Each monitor changed while the countdown runs keeps its own "before" in
    // displayUndo.monitors (name -> settings, null = from the config files), so
    // a revert puts every one of them back, not only the first
    // running: the monitor's settings as they are on screen now. Reverting goes back to those,
    // not to the saved entry, which can be stale (e.g. scale 1 saved while the default config's
    // 1.6 was in use: reverting a scale change then gave 1)
    function changeMonitorWithRevert(name: string, nextSettings: var, running: var): void {
        const prev = running ? JSON.parse(JSON.stringify(running)) : saved.monitors?.[name] ? JSON.parse(JSON.stringify(saved.monitors[name])) : null;
        if (!displayUndo) {
            displayUndo = {
                name,
                settings: prev,
                monitors: {
                    [name]: prev
                },
                deadline: Date.now() + 15000
            };
        } else {
            const monitors = Object.assign({}, undoMonitors(displayUndo));
            if (!(name in monitors))
                monitors[name] = prev;
            displayUndo = Object.assign({}, displayUndo, {
                monitors,
                deadline: Date.now() + 15000
            });
        }
        displayUndoFile.setText(JSON.stringify(displayUndo));
        setMonitor(name, nextSettings);
        displayCountdown = 15;
        displayUndoTimer.restart();
    }

    function keepDisplayChange(): void {
        displayUndo = null;
        displayCountdown = 0;
        displayUndoTimer.stop();
        displayUndoFile.setText("");
    }

    function revertDisplayChange(): void {
        if (!displayUndo)
            return;
        const u = displayUndo;
        displayUndo = null;
        displayCountdown = 0;
        displayUndoTimer.stop();
        displayUndoFile.setText("");
        const before = undoMonitors(u);
        const monitors = Object.assign({}, saved.monitors ?? {});
        for (const [name, settings] of Object.entries(before)) {
            if (settings)
                monitors[name] = settings;
            else
                delete monitors[name];
        }
        update({
            monitors
        });
        for (const name of Object.keys(before))
            displayReverted(name);
    }

    // The monitors an undo puts back (an undo saved before it had .monitors: its one)
    function undoMonitors(u: var): var {
        return u.monitors ?? {
            [u.name]: u.settings ?? null
        };
    }

    function resumePendingDisplayUndo(): void {
        if (!loaded || !_pendingUndoFromDisk)
            return;
        const data = _pendingUndoFromDisk;
        _pendingUndoFromDisk = null;
        const rem = Math.ceil((data.deadline - Date.now()) / 1000);
        displayUndo = data;
        if (rem <= 0) {
            revertDisplayChange();
        } else {
            displayCountdown = rem;
            displayUndoTimer.restart();
        }
    }

    function setNightLight(settings: var): void {
        update({
            nightLight: Object.assign({}, saved.nightLight ?? {}, settings)
        });
    }

    // "HH:MM" in this computer's local timezone (what the night light in
    // ScreenTone compares its clock against). Uses the UTC timestamp from Open-Meteo's utc_offset_seconds when
    // available so a different weather timezone still converts to local clock time;
    // falls back to extracting HH:MM from the raw string otherwise.
    function sunTime(raw: var, fallback: string, utcMs = NaN): string {
        const ms = Number(utcMs);
        if (Number.isFinite(ms)) {
            const d = new Date(ms);
            return `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
        }
        const m = String(raw ?? "").trim().match(/(\d{1,2}:\d{2})(?::\d{2})?$/);
        return m ? m[1].padStart(5, "0") : fallback;
    }

    function setAutostart(on: bool): void {
        update({
            autostart: on
        });
    }

    // Alt+Tab window switcher style ("overview" | "cycle") and quick-cycle scope ("all" | "tiled" | "floating")
    function setAltTab(settings: var): void {
        update({
            altTab: Object.assign({}, saved.altTab ?? {}, settings)
        });
    }

    // Global Magnifier zoom shortcuts (default on)
    function setMagnifierShortcuts(on: bool): void {
        update({
            magnifierShortcuts: on
        });
    }


    // Changes from before the file was read: on top of it, not in its place
    property var early: null

    function applyEarly(): void {
        const changes = early;
        early = null;
        if (loaded && changes)
            Qt.callLater(() => update(changes));
    }

    function update(changes: var): void {
        if (!loaded) {
            early = Object.assign(early ?? {}, changes);
            return;
        }
        saved = Object.assign({}, saved, changes);
        jsonFile.setText(JSON.stringify(saved, null, 4) + "\n");
        luaFile.setText(toLua(saved));
        reloadTimer.restart();
    }

    // Re-read the Hyprland config (it also reads shell.json, e.g. the screen
    // corners for maximized windows)
    function reloadSoon(): void {
        reloadTimer.restart();
    }

    function setValues(changes: var): void {
        values = Object.assign({}, values, changes);
    }

    function refresh(): void {
        reader.running = false;
        reader.running = true;
    }

    // Lua source for a JS value
    function luaValue(v: var, indent: string): string {
        if (typeof v === "boolean" || typeof v === "number")
            return String(v);
        if (typeof v === "string")
            return JSON.stringify(v); // a JSON string is a valid Lua string
        if (Array.isArray(v))
            return `{ ${v.map(x => luaValue(x, indent)).join(", ")} }`;
        if (v && typeof v === "object") {
            const inner = indent + "    ";
            const keys = Object.keys(v).filter(k => v[k] !== undefined && v[k] !== null);
            if (keys.length === 0)
                return "{}";
            return `{\n${keys.map(k => `${inner}${/^[A-Za-z_][A-Za-z0-9_]*$/.test(k) ? k : `[${JSON.stringify(k)}]`} = ${luaValue(v[k], inner)},`).join("\n")}\n${indent}}`;
        }
        return "nil";
    }

    // "a:b:c" options (and "general:col.active_border") -> { a = { b = { c = v } } }, as
    // hl.config takes them
    function nest(options: var): var {
        const out = {};
        for (const [name, val] of Object.entries(options ?? {})) {
            const parts = name.split(/[:.]/);
            let node = out;
            for (const p of parts.slice(0, -1))
                node = node[p] = node[p] ?? {};
            node[parts[parts.length - 1]] = val;
        }
        return out;
    }

    // The monitor another one mirrors, "" for none (hyprctl gives its id, a rule wants its name)
    function mirrorSource(mon: var, all: var): string {
        const v = String(mon?.mirrorOf ?? "none");
        return v === "none" || v === "" ? "" : (all.find(m => String(m.id) === v || m.name === v)?.name ?? "");
    }

    // A monitor's rule (hl.monitor's table) from its saved settings
    function monitorRule(name: string, m: var): var {
        const rule = {
            output: m.description ? `desc:${m.description}` : name,
            mode: m.mode,
            position: m.position,
            scale: m.scale,
            vrr: m.vrr,
            transform: m.transform,
            // Always said: Hyprland keeps what an earlier rule for this output set and a later one
            // leaves out, so a monitor turned off or mirroring would stay that way
            disabled: !!m.disabled,
            mirror: m.mirror || ""
        };
        if (m.hdr) {
            rule.cm = "hdr";
            rule.bitdepth = 10;
            // (said, or what the SDR rule set stays)
            rule.supports_hdr = 0;
            // Normal content's black: Hyprland's own 0.2 nits is a visible grey on an OLED. Its white:
            // render:sdr_white. sdrbrightness multiplies the encoded signal, a small step is a huge one
            rule.sdr_min_luminance = 0.005;
            rule.sdrbrightness = 1;
        } else {
            // HDR off: tell Hyprland the monitor has none. For an HDR-capable monitor it
            // otherwise "clears" the HDR metadata on its first frame (an all-zero block
            // where there was none), which the NVIDIA driver takes as an HDR signalling
            // change and re-initialises the output: the screen blinked when Hyprland took
            // over from the boot animation (kernel: "Infoframe changed ... hdr=1").
            // With HDR for fullscreen films it's needed: Hyprland switches by itself then.
            rule.supports_hdr = m.hdrFilms ? 0 : -1;
            // Ten bits a colour: finer steps in dark gradients (the colours stay the desktop's own,
            // or "auto" would switch the screen to BT.2020). Said when turned off too, see above.
            if (m.tenBit !== undefined) {
                rule.cm = "srgb";
                rule.bitdepth = m.tenBit ? 10 : 8;
            }
        }
        if (m.icc)
            rule.icc = m.icc;
        return rule;
    }

    // A rule for a monitor as hyprctl reports it (MON), only CHANGES different from its saved
    // settings
    function liveMonitorRule(mon: var, changes: var): string {
        const saved = root.saved.monitors?.[mon.name];
        const rule = saved ? monitorRule(mon.name, saved) : {
            output: mon.name,
            scale: mon.scale || 1,
            transform: mon.transform
        };
        if (!saved && mon.colorManagementPreset === "hdr") {
            rule.cm = "hdr";
            rule.bitdepth = 10;
        }
        return luaValue(Object.assign(rule, changes), "").replace(/\n\s*/g, " ");
    }

    function toLua(s: var): string {
        const monitors = Object.entries(s.monitors ?? {}).map(([name, m]) => monitorRule(name, m));
        // In HDR a screen's colours are converted already: its colour mode waits until it's off again
        const options = Object.assign({}, s.config ?? {}, {
            "render:sdr_white": sdrWhite(s)
        });
        if (options["render:panel_color"])
            options["render:panel_color"] = options["render:panel_color"].split(";").filter(p => !s.monitors?.[p.trim().split(" ")[0]]?.hdr).join(";");
        // The built-in screen's rule, by the output it's saved under
        const builtIn = Object.keys(s.monitors ?? {}).find(name => /^(eDP|LVDS|DSI)/.test(name));
        const builtInOutput = builtIn ? luaValue(monitorRule(builtIn, s.monitors[builtIn]).output, "") : "nil";
        const altTab = s.altTab ?? {};
        const altTabScope = altTab.scope ?? "all";
        const nextOpts = altTabScope === "tiled" ? "{ tiled = true }" : altTabScope === "floating" ? "{ floating = true }" : "{}";
        const prevOpts = altTabScope === "tiled" ? "{ next = false, tiled = true }" : altTabScope === "floating" ? "{ next = false, floating = true }" : "{ next = false }";
        const altTabLua = (altTab.style ?? "overview") !== "cycle" ? "" : `if unbind then pcall(unbind, "ALT + TAB"); pcall(unbind, "SHIFT + ALT + TAB") end\n    bind("ALT + TAB", hl.dsp.window.cycle_next(${nextOpts}), { repeating = true, description = "Cycle windows" })\n    bind("SHIFT + ALT + TAB", hl.dsp.window.cycle_next(${prevOpts}), { repeating = true, description = "Cycle windows backward" })`;
        const magnifierLua = s.magnifierShortcuts === false ? "" : `do
        local function stepZoom(delta)
            local cur = tonumber(hl.get_config("cursor:zoom_factor")) or 1
            local nxt = math.max(1, math.min(4, math.floor((cur + delta) * 10 + 0.5) / 10))
            hl.config({ cursor = { zoom_factor = nxt } })
        end
        if unbind then
            for _, k in ipairs({ "SUPER + ALT + Equal", "SUPER + KP_Add", "SUPER + ALT + Minus", "SUPER + KP_Subtract", "SUPER + Escape" }) do
                pcall(unbind, k)
            end
        end
        bind("SUPER + ALT + Equal", function() stepZoom(0.5) end, { repeating = true, description = "Magnifier zoom in" })
        bind("SUPER + KP_Add", function() stepZoom(0.5) end, { repeating = true, description = "Magnifier zoom in" })
        bind("SUPER + ALT + Minus", function() stepZoom(-0.5) end, { repeating = true, description = "Magnifier zoom out" })
        bind("SUPER + KP_Subtract", function() stepZoom(-0.5) end, { repeating = true, description = "Magnifier zoom out" })
        bind("SUPER + Escape", function() hl.config({ cursor = { zoom_factor = 1 } }) end, { description = "Reset magnifier zoom" })
    end`;

        const rules = (s.windowRules ?? []).filter(r => r.class).map(r => {
            const rule = {
                match: {
                    class: r.class
                }
            };
            if (r.float)
                rule.float = true;
            if (r.center)
                rule.center = true;
            if (r.pin)
                rule.pin = true;
            if (r.opacity && r.opacity < 1)
                rule.opacity = `${r.opacity} override`;
            if (r.workspace)
                rule.workspace = String(r.workspace);
            if (r.size)
                rule.size = r.size;
            if (r.idleInhibit)
                rule.idle_inhibit = r.idleInhibit;
            if (r.immediate)
                rule.immediate = true;
            return rule;
        });

        return `-- Written by Caelestia's settings app from hypr-settings.json: changes here are overwritten.
-- hypr-vars.lua merges S.vars and calls S.early(); hypr-user.lua calls S.apply() last.
local S = {}

S.vars = ${luaValue(s.vars ?? {}, "")}

-- Shortcuts moved to other keys ("" = turned off), by the keys the config binds
S.remap = ${luaValue(s.remap ?? {}, "")}

-- "SUPER + SHIFT + d" -> "SHIFT+SUPER+D": modifiers in one order, upper case
local function norm(keys)
    local parts = {}
    for p in tostring(keys):gmatch("[^+]+") do
        parts[#parts + 1] = p:gsub("^%s+", ""):gsub("%s+$", ""):upper()
    end
    local key = table.remove(parts)
    table.sort(parts)
    parts[#parts + 1] = key
    return table.concat(parts, "+")
end

-- Early in the config, before its binds: hl.bind/unbind go through S.remap.
-- Installed once per Lua state; the map is a global, so a reload updates it.
function S.early()
    local map = {}
    for from, to in pairs(S.remap) do map[norm(from)] = to end
    _G.__caelestia_remap = map
    if _G.__caelestia_bind or not (hl and hl.bind) then return end
    local bind, unbind = hl.bind, hl.unbind
    _G.__caelestia_bind = bind
    hl.bind = function(keys, ...)
        local to = _G.__caelestia_remap[norm(keys)]
        if to == "" then return end
        return bind(to or keys, ...)
    end
    if unbind then
        _G.__caelestia_unbind = unbind
        hl.unbind = function(keys, ...)
            local to = _G.__caelestia_remap[norm(keys)]
            if to == "" then return end
            return unbind(to or keys, ...)
        end
    end
end

-- hyprflow options (hyprflow.lua merges them into its style)
S.hyprflow = ${luaValue(s.hyprflow ?? {}, "")}

-- Plugin options only for plugins that are loaded (at the first parse at login
-- hyprpm hasn't loaded them yet; Hyprland re-reads the config after it does),
-- or Hyprland reports unknown options as config errors
local function known(config)
    for plugin, opts in pairs(config.plugin or {}) do
        for k in pairs(opts) do
            if hl.get_config("plugin:" .. plugin .. ":" .. k) == nil then opts[k] = nil end
        end
        if next(opts) == nil then config.plugin[plugin] = nil end
    end
    if config.plugin and next(config.plugin) == nil then config.plugin = nil end
    -- (in the shell's own Hyprland build only)
    for _, k in ipairs({ "panel_color", "shadow_detail", "sdr_white" }) do
        if config.render and config.render[k] and hl.get_config("render:" .. k) == nil then config.render[k] = nil end
    end
    if config.render and next(config.render) == nil then config.render = nil end
    return config
end

function S.apply()
    local config = known(${luaValue(nest(options), "    ")})
    if next(config) then hl.config(config) end
    -- The shell fades the picture's light and tint itself (ScreenTone)
    hl.config({ render = { ctm_animation = 0 } })

    -- Per mode: desktop mode (hyprflow) or the scrolling layout
    local hf = hl.plugin and hl.plugin.hyprflow
    local desktop = hf and hf.desktop_mode and hf.desktop_mode()
    local modeConfig = known(desktop and ${luaValue(nest(s.desktopConfig), "    ")} or ${luaValue(nest(s.tilingConfig), "    ")})
    if next(modeConfig) then hl.config(modeConfig) end

    -- Never without a picture: the built-in screen comes back on when it's the only one left
    -- (turned off here or with Super + P, then the other one was unplugged)
    local builtInOutput = ${builtInOutput}
    local function builtIn(m) return m.name:match("^eDP") or m.name:match("^LVDS") or m.name:match("^DSI") end
    local function another()
        for _, m in ipairs(hl.get_monitors()) do
            if m.enabled and not builtIn(m) and not m.name:match("^HEADLESS") and m.name ~= "FALLBACK" then return true end
        end
    end
    local function keepOne()
        if another() then return end
        for _, m in ipairs(hl.get_monitors({ all = true })) do
            if builtIn(m) and (not m.enabled or m.is_mirror) then
                hl.monitor({ output = builtInOutput or m.name, disabled = false, mirror = "" })
            end
        end
    end
    local function keepOneSoon() hl.timer(keepOne, { timeout = 500, type = "oneshot" }) end
    hl.on("monitor.removed", keepOneSoon)
    hl.on("hyprland.start", keepOneSoon)

    for _, m in ipairs(${luaValue(monitors, "    ")}) do
        -- (a config reload while it's the only one; at the first read no monitor is known yet)
        if m.output == builtInOutput and #hl.get_monitors() > 0 and not another() then
            m.disabled = false
            m.mirror = ""
        end
        hl.monitor(m)
    end

    -- The live wallpapers' compatibility test runs the renderer in a window
    -- (titled "wallpaperengine", no class; real wallpapers never use one): hidden
    hl.window_rule({ match = { title = "^wallpaperengine$", class = "^$" }, float = true, size = "1 1", move = "0 0",
                     opacity = "0 override", no_initial_focus = true, no_focus = true, no_anim = true })

    -- Fullscreen windows keep the screen awake (games, videos)
    if ${s.fullscreenInhibit ? "true" : "false"} then
        hl.window_rule({ match = { class = ".*" }, idle_inhibit = "fullscreen" })
    end

    -- Window rules for apps
    for _, r in ipairs(${luaValue(rules, "    ")}) do
        hl.window_rule(r)
    end

    -- The user's own shortcuts (past the remap hook: their keys are theirs)
    local bind = _G.__caelestia_bind or hl.bind
    local unbind = _G.__caelestia_unbind or hl.unbind

    -- Magnifier zoom keyboard shortcuts (Accessibility > Vision), before the
    -- person's own shortcuts so one of theirs on the same keys wins
    ${magnifierLua}

    for _, b in ipairs(${luaValue((s.customBinds ?? []).filter(b => b.key && b.command), "    ")}) do
        if unbind then pcall(unbind, b.key) end
        -- (a key name Hyprland doesn't know must not stop the rest of this file)
        pcall(bind, b.key, hl.dsp.exec_cmd(b.command))
    end

    -- The screenshot key (Print) goes through the shell like the area picker:
    -- copied, saved and announced as set in Settings > Screenshots
    if ${s.screenshotKey === false ? "false" : "true"} then
        local vars = package.loaded["variables"]
        local key = type(vars) == "table" and vars.kbScreenshot or "Print"
        if unbind then pcall(unbind, key) end
        bind(key, hl.dsp.global("caelestia:screenshotScreen"))
    end

    -- The power button opens the power menu (logind is set to ignore it)
    if ${s.powerKey === "menu" ? "true" : "false"} then
        bind("XF86PowerOff", hl.dsp.exec_cmd("caelestia shell drawers toggle session"))
    end

    -- Alt + Tab window switcher (override hyprflow's overview switcher when set to Quick cycle)
    ${altTabLua}

    -- Apps in ~/.config/autostart (the settings app's Startup apps; deferred until boot unlock if CAELESTIA_BOOT_LOCK=1)
    if ${s.autostart === false ? "false" : "true"} and os.getenv("CAELESTIA_BOOT_LOCK") ~= "1" then
        hl.on("hyprland.start", function()
            local dir = ${JSON.stringify(root.autostartDir)}
            -- Ordinary priority and an own systemd scope for each
            local launch = "/usr/lib/caelestia/caelestia-launch"
            local there = io.open(launch)
            if there then there:close() end
            if not there then launch = nil end
            local list = io.popen("ls -1 '" .. dir .. "' 2>/dev/null")
            if not list then return end
            for name in list:lines() do
                if name:match("%.desktop$") then
                    local f = io.open(dir .. "/" .. name)
                    if f then
                        local text = f:read("a")
                        f:close()
                        local exec = text:match("\\nExec=([^\\n]+)")
                        local hidden = text:match("\\nHidden=true") or text:match("\\nX%-GNOME%-Autostart%-enabled=false")
                        if exec and not hidden then
                            exec = exec:gsub("%%[fFuUdDnNickvm]", "")
                            hl.exec_cmd(launch and launch .. " " .. name:gsub("[^%w._-]", "_") .. " sh -c '" .. exec:gsub("'", "'\\\\''") .. "'" or exec)
                        end
                    end
                end
            end
            list:close()
        end)
    end
end

return S
`;
    }

    Component.onCompleted: refresh()

    Connections {
        function onRawEvent(event: var): void {
            if (event.name === "monitorhdr") {
                const [name, on] = event.data.split(",");
                root.hdrNow = Object.assign({}, root.hdrNow, {
                    [name]: on === "1"
                });
            } else if (event.name === "configreloaded") {
                root.refresh();
                Hyprland.refreshMonitors();
                root.sendSdrWhite();
            }
        }

        target: Hyprland
    }

    Timer {
        id: reloadTimer

        interval: 400
        onTriggered: Hypr.extras.message("reload")
    }

    FileView {
        id: jsonFile

        path: root.jsonPath
        printErrors: false
        onLoaded: {
            try {
                const data = JSON.parse(text());
                if (data && typeof data === "object")
                    root.saved = data;
            } catch (e) {
                // Unreadable (a cut-off write, a slip while editing): the next change writes a new
                // one, so keep this
                console.warn(`hypr-settings.json can't be read (${e.message}): kept as hypr-settings.json.broken`);
                Quickshell.execDetached(["cp", root.jsonPath, `${root.jsonPath}.broken`]);
                root.loaded = true;
                return;
            }
            root.loaded = true;
            // Written by an older version of this file's generator: write the
            // Lua again (new hooks, the plugin guard, Print through the shell)
            if ((root.saved.generator ?? 0) < root.generator)
                root.update({
                    generator: root.generator
                });
        }
        // None yet (a new setup): write one, for the hooks and rules every
        // setup needs (Print through the shell, the renderer test windows...)
        onLoadFailed: err => {
            root.loaded = true;
            // (later: a write from inside the failed load is dropped)
            if (err === FileViewError.FileNotFound)
                Qt.callLater(() => root.update({
                        generator: root.generator
                    }));
        }
    }

    FileView {
        id: luaFile

        path: root.luaPath
        printErrors: false
        blockLoading: false
    }

    FileView {
        id: displayUndoFile

        path: root.displayUndoPath
        printErrors: false
        onLoaded: {
            try {
                const d = JSON.parse(text().trim());
                if (d && d.name && d.deadline) {
                    root._pendingUndoFromDisk = d;
                    root.resumePendingDisplayUndo();
                }
            } catch (e) {}
        }
    }

    Timer {
        id: displayUndoTimer

        interval: 1000
        repeat: true
        onTriggered: {
            if (!root.displayUndo) {
                stop();
                return;
            }
            const rem = Math.ceil((root.displayUndo.deadline - Date.now()) / 1000);
            root.displayCountdown = Math.max(0, rem);
            if (rem <= 0)
                root.revertDisplayChange();
        }
    }

    // hyprctl --batch j/getoption for all watched options in one process; targets
    // the Hyprland this shell runs under (HYPRLAND_INSTANCE_SIGNATURE)
    Process {
        id: reader

        command: ["hyprctl", "--batch", root.watched.map(o => `j/getoption ${o}`).join(";")]
        stdout: StdioCollector {
            onStreamFinished: {
                const found = {};
                for (const chunk of text.split(/\n\s*\n/)) {
                    try {
                        const o = JSON.parse(chunk);
                        const key = Object.keys(o).find(k => k !== "option" && k !== "set");
                        // Hyprland reports an empty string as "[[EMPTY]]"
                        if (o.option && key)
                            found[o.option] = o[key] === "[[EMPTY]]" ? "" : o[key];
                    } catch (e) {}
                }
                root.values = found;
            }
        }
    }
}
