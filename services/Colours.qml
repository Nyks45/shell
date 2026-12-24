pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia.Config
import Caelestia.Images
import qs.services
import qs.utils

Singleton {
    id: root

    property bool showPreview
    property string scheme
    property string flavour
    readonly property bool light: showPreview ? previewLight : currentLight
    property bool currentLight
    property bool previewLight
    readonly property M3Palette palette: showPreview ? preview : current
    readonly property M3TPalette tPalette: M3TPalette {}
    readonly property M3Palette current: M3Palette {}
    readonly property M3Palette preview: M3Palette {}
    readonly property Transparency transparency: Transparency {}
    readonly property Glass glass: Glass {}
    readonly property alias wallLuminance: analyser.luminance

    property bool cooldownPending
    property real lastBaseTransparency
    property var _drawersBlurScreens: ({})
    property var _widgetsBlurScreens: ({})
    readonly property bool drawersBlurActive: Object.keys(_drawersBlurScreens).length > 0
    readonly property bool widgetsBlurActive: Object.keys(_widgetsBlurScreens).length > 0
    property bool _lastDrawersBlurSent: false
    property bool _lastWidgetsBlurSent: false
    property bool _rulesRegistered: false

    function getLuminance(c: color): real {
        if (c.r == 0 && c.g == 0 && c.b == 0)
            return 0;
        return Math.sqrt(0.299 * (c.r ** 2) + 0.587 * (c.g ** 2) + 0.114 * (c.b ** 2));
    }

    function alterColour(c: color, a: real, layer: int): color {
        const luminance = getLuminance(c);
        if (luminance <= 0)
            return Qt.rgba(0, 0, 0, a);

        const offset = (black ? 0.3 : 1) * (!light || layer == 1 ? 1 : -layer / 2) * (light ? 0.2 : 0.3) * (1 - transparency.base) * (1 + wallLuminance * (light ? (layer == 1 ? 3 : 1) : 2.5));
        const scale = (luminance + offset) / luminance;
        const r = Math.max(0, Math.min(1, c.r * scale));
        const g = Math.max(0, Math.min(1, c.g * scale));
        const b = Math.max(0, Math.min(1, c.b * scale));

        return Qt.rgba(r, g, b, a);
    }

    function layer(c: color, layer: var): color {
        if (!transparency.enabled)
            return c;

        return layer === 0 ? Qt.alpha(c, transparency.base) : alterColour(c, transparency.layers, layer ?? 1);
    }

    function on(c: color): color {
        if (c.hslLightness < 0.5)
            return Qt.hsla(c.hslHue, c.hslSaturation, 0.9, 1);
        return Qt.hsla(c.hslHue, c.hslSaturation, 0.1, 1);
    }

    // True black (dark mode only), made for an OLED panel in a dark room:
    // - the pages of the shell's own windows are off altogether, their cards stand out clearly
    // - panels on the desktop are smoked glass: solid black there is a hole in the wallpaper, and
    //   saves nothing, they're small and soon gone
    // - text and large coloured areas are a little calmer: full brightness on black glares and halos
    readonly property bool trueBlack: Laptop.saved.trueBlack ?? false
    readonly property bool black: trueBlack && !light
    // The page of a window (see-through like the panels otherwise)
    readonly property color windowSurface: black ? palette.m3surface : tPalette.m3surface
    // What is around the page: the frame with the sidebar (one with the page on black, a line parts them)
    readonly property color windowFrame: black ? palette.m3surface : tPalette.m3surfaceContainerLow
    // How much of a colour stays
    readonly property var blackened: ({
            background: 0,
            surface: 0,
            surfaceDim: 0,
            surfaceContainerLowest: 0.55,
            surfaceContainerLow: 0.8,
            surfaceContainer: 0.88,
            onSurface: 0.93,
            onBackground: 0.93,
            onSurfaceVariant: 0.93
        })
    // Filled areas, only where light text stays readable on them (darker is more contrast then)
    readonly property list<string> calmed: ["primaryContainer", "secondaryContainer", "tertiaryContainer", "errorContainer", "successContainer"]

    function blackShare(name: string, colours: var): real {
        if (calmed.includes(name)) {
            const on = colours[`on${name[0].toUpperCase()}${name.slice(1)}`];
            const own = getLuminance(`#${colours[name]}`);
            return on && getLuminance(`#${on}`) > own + 0.2 ? Math.min(1, Math.max(0.6, 0.3 / own)) : 1;
        }
        return blackened[name] ?? 1;
    }

    property string _loaded

    function blacken(c: color, keep: real): color {
        return Qt.rgba(c.r * keep, c.g * keep, c.b * keep, 1);
    }

    onTrueBlackChanged: {
        if (_loaded)
            load(_loaded, false);
        requestReloadHyprRules();
    }
    onLightChanged: if (trueBlack)
        requestReloadHyprRules()

    function load(data: string, isPreview: bool): void {
        if (!isPreview)
            _loaded = data;
        const colours = isPreview ? preview : current;
        const scheme = JSON.parse(data);

        if (!isPreview) {
            root.scheme = scheme.name;
            flavour = scheme.flavour;
            currentLight = scheme.mode === "light";
        } else {
            previewLight = scheme.mode === "light";
        }

        for (const [name, colour] of Object.entries(scheme.colours)) {
            const propName = name.startsWith("term") ? name : `m3${name}`;
            if (colours.hasOwnProperty(propName))
                colours[propName] = trueBlack && scheme.mode !== "light" ? blacken(`#${colour}`, blackShare(name, scheme.colours)) : `#${colour}`;
        }
    }

    function setMode(mode: string): void {
        Quickshell.execDetached(["caelestia", "scheme", "set", "--notify", "-m", mode]);
    }

    function setDrawersBlurActive(screenName: string, active: bool): void {
        if (!screenName)
            return;
        const wasActive = !!_drawersBlurScreens[screenName];
        if (wasActive === active)
            return;
        const next = Object.assign({}, _drawersBlurScreens);
        if (active)
            next[screenName] = true;
        else
            delete next[screenName];
        _drawersBlurScreens = next;
        if (drawersBlurActive) {
            drawersBlurOffTimer.stop();
            syncDrawersBlur();
        } else {
            drawersBlurOffTimer.restart();
        }
    }

    function setWidgetsBlurActive(screenName: string, active: bool): void {
        if (!screenName)
            return;
        const wasActive = !!_widgetsBlurScreens[screenName];
        if (wasActive === active)
            return;
        const next = Object.assign({}, _widgetsBlurScreens);
        if (active)
            next[screenName] = true;
        else
            delete next[screenName];
        _widgetsBlurScreens = next;
        syncWidgetsBlur();
    }

    function syncDrawersBlur(): void {
        if (Hypr.usingLua && !_rulesRegistered) {
            reloadHyprRules();
            return;
        }
        const want = transparency.enabled && drawersBlurActive;
        if (want === _lastDrawersBlurSent)
            return;
        _lastDrawersBlurSent = want;
        const cmd = Hypr.usingLua ? `eval hl.layer_rule({ name = "caelestia-drawers-blur", enabled = ${want} })` : `keyword layerrule blur ${want ? 1 : 0}, match:namespace caelestia-drawers`;
        Hypr.extras.message(cmd);
    }

    function syncWidgetsBlur(): void {
        if (Hypr.usingLua && !_rulesRegistered) {
            reloadHyprRules();
            return;
        }
        const want = widgetsBlurActive;
        if (want === _lastWidgetsBlurSent)
            return;
        _lastWidgetsBlurSent = want;
        const cmd = Hypr.usingLua ? `eval hl.layer_rule({ name = "caelestia-widgets-blur", enabled = ${want} })` : `keyword layerrule blur ${want ? "on" : "off"}, match:namespace caelestia-widgets-widgets`;
        Hypr.extras.message(cmd);
    }

    function reloadHyprRules(): void {
        const wantDrawersBlur = transparency.enabled && drawersBlurActive;
        const wantWidgetsBlur = widgetsBlurActive;
        _lastDrawersBlurSent = wantDrawersBlur;
        _lastWidgetsBlurSent = wantWidgetsBlur;

        if (Hypr.usingLua) {
            const cmds = [];
            if (!_rulesRegistered) {
                cmds.push(`eval hl.layer_rule({ name = "caelestia-drawers-blur", match = { namespace = "caelestia-drawers" }, blur = true, enabled = ${wantDrawersBlur} })`);
                cmds.push(`eval hl.layer_rule({ name = "caelestia-widgets-blur", match = { namespace = "caelestia-widgets-widgets" }, blur = true, ignore_alpha = 0.1, enabled = ${wantWidgetsBlur} })`);
                // Paint's page is solid (the windows' see-through opacity would show the desktop through it)
                cmds.push(`eval hl.window_rule({ name = "caelestia-paint-solid", match = { class = "^caelestia-paint$" }, opacity = "1 override" })`);
                // (true black: so are the shell's own windows)
                cmds.push(`eval hl.window_rule({ name = "caelestia-true-black", match = { class = "^org.quickshell$" }, opacity = "1 override", enabled = ${black} })`);
                _rulesRegistered = true;
            } else {
                cmds.push(`eval hl.window_rule({ name = "caelestia-true-black", enabled = ${black} })`);
                cmds.push(`eval hl.layer_rule({ name = "caelestia-drawers-blur", enabled = ${wantDrawersBlur} })`);
                cmds.push(`eval hl.layer_rule({ name = "caelestia-widgets-blur", enabled = ${wantWidgetsBlur} })`);
            }
            cmds.push(`eval hl.layer_rule({ name = "caelestia-drawers-alpha", match = { namespace = "caelestia-drawers" }, ignore_alpha = ${Math.max(0, transparency.base - 0.03)} })`);
            Hypr.extras.batchMessage(cmds);

            // Their own blur strength (Wallpaper & style > Blur; 0 = as windows): layer rules of the
            // shell's own Hyprland build. Sent apart, so a Hyprland without them keeps the rules above.
            const b = GlobalConfig.appearance.blur;
            const strength = (ns, size, passes) => {
                const useGlobal = size <= 0 || passes <= 0;
                return `eval hl.layer_rule({ name = "${ns}-strength", match = { namespace = "${ns}" }, blur_size = ${useGlobal ? 0 : size}, blur_passes = ${useGlobal ? 0 : passes} })`;
            };
            Hypr.extras.batchMessage([strength("caelestia-drawers", b.shellSize, b.shellPasses), strength("caelestia-widgets-widgets", b.widgetsSize, b.widgetsPasses)]);
        } else {
            const rule = "keyword layerrule %1 %2, match:namespace caelestia-drawers";
            const neb = `keyword layerrule blur ${wantWidgetsBlur ? "on" : "off"}, match:namespace caelestia-widgets-widgets`;
            Hypr.extras.batchMessage([rule.arg("blur").arg(wantDrawersBlur ? 1 : 0), rule.arg("ignore_alpha").arg(Math.max(0, transparency.base - 0.03)), neb]);
        }
    }

    Connections {
        function onShellSizeChanged(): void {
            root.requestReloadHyprRules();
        }
        function onShellPassesChanged(): void {
            root.requestReloadHyprRules();
        }
        function onWidgetsSizeChanged(): void {
            root.requestReloadHyprRules();
        }
        function onWidgetsPassesChanged(): void {
            root.requestReloadHyprRules();
        }

        target: GlobalConfig.appearance.blur
    }

    function requestReloadHyprRules(): void {
        if (cooldownTimer.running) {
            root.cooldownPending = true;
        } else {
            root.reloadHyprRules();
            cooldownTimer.restart();
        }
    }

    Component.onCompleted: {
        // The scheme before the first frame (text() waits for the file: blockLoading)
        const data = schemeFile.text();
        if (data)
            root.load(data, false);
        root.requestReloadHyprRules();
    }

    Connections {
        function onConfigReloaded(): void {
            root._rulesRegistered = false;
            root.reloadHyprRules();
        }

        target: Hypr
    }

    FileView {
        id: schemeFile

        path: `${Paths.state}/scheme.json`
        watchChanges: true
        // Read before the first frame (see Component.onCompleted): loaded later, the first
        // frames were drawn in the default colours (the lock screen at boot showed them)
        blockLoading: true
        onFileChanged: reload()
        onLoaded: root.load(text(), false)
    }

    ImageAnalyser {
        id: analyser

        source: Wallpapers.current
    }

    Timer {
        id: cooldownTimer

        interval: 30
        onTriggered: {
            if (root.cooldownPending) {
                root.cooldownPending = false;
                root.reloadHyprRules();
                restart();
            }
        }
    }

    Timer {
        id: drawersBlurOffTimer

        interval: 180
        onTriggered: root.syncDrawersBlur()
    }

    Timer {
        id: cAnimCompleteTimer

        interval: Tokens.anim.durations.expressiveSlowEffects
        onTriggered: root.requestReloadHyprRules()
    }

    // Glass cards and shapes (widgets/components: GlassRect, GlassShape): how see-through their
    // tint is and how strong the soft light across their top is. Panels and the bar are not
    // glass cards: they are the plain translucent surface of `transparency`.
    component Glass: QtObject {
        readonly property real tint: Math.max(0.2, Math.min(1, GlobalConfig.appearance.glass.tint))
        readonly property real topLight: Math.max(0, Math.min(0.4, GlobalConfig.appearance.glass.topLight))
    }

    component Transparency: QtObject {
        readonly property bool enabled: Tokens.transparency.enabled
        // (black needs less of itself to be dark)
        readonly property real base: Math.max(0, Math.min(root.black ? 0.78 : 1, Tokens.transparency.base - (root.light ? 0.1 : 0)))
        // (on black a thin card would hardly be there)
        readonly property real layers: Math.max(root.black ? 0.8 : 0, Math.min(1, Tokens.transparency.layers))

        onEnabledChanged: {
            if (enabled)
                root.requestReloadHyprRules();
            else
                cAnimCompleteTimer.start();
        }
        onBaseChanged: {
            if (root.lastBaseTransparency > base)
                root.requestReloadHyprRules();
            else
                cAnimCompleteTimer.start();
            root.lastBaseTransparency = base;
        }
    }

    component M3TPalette: QtObject {
        readonly property color m3primary_paletteKeyColor: root.layer(root.palette.m3primary_paletteKeyColor)
        readonly property color m3secondary_paletteKeyColor: root.layer(root.palette.m3secondary_paletteKeyColor)
        readonly property color m3tertiary_paletteKeyColor: root.layer(root.palette.m3tertiary_paletteKeyColor)
        readonly property color m3neutral_paletteKeyColor: root.layer(root.palette.m3neutral_paletteKeyColor)
        readonly property color m3neutral_variant_paletteKeyColor: root.layer(root.palette.m3neutral_variant_paletteKeyColor)
        readonly property color m3background: root.layer(root.palette.m3background, 0)
        readonly property color m3onBackground: root.layer(root.palette.m3onBackground)
        // (panels: a breath above black, or they'd have no edge in front of a black window)
        readonly property color m3surface: root.layer(root.black ? root.blacken(root.palette.m3surfaceContainer, 0.75) : root.palette.m3surface, 0)
        readonly property color m3surfaceDim: root.layer(root.palette.m3surfaceDim, 0)
        readonly property color m3surfaceBright: root.layer(root.palette.m3surfaceBright, 0)
        readonly property color m3surfaceContainerLowest: root.layer(root.palette.m3surfaceContainerLowest)
        readonly property color m3surfaceContainerLow: root.layer(root.palette.m3surfaceContainerLow)
        readonly property color m3surfaceContainer: root.layer(root.palette.m3surfaceContainer)
        readonly property color m3surfaceContainerHigh: root.layer(root.palette.m3surfaceContainerHigh)
        readonly property color m3surfaceContainerHighest: root.layer(root.palette.m3surfaceContainerHighest)
        readonly property color m3onSurface: root.layer(root.palette.m3onSurface)
        readonly property color m3surfaceVariant: root.layer(root.palette.m3surfaceVariant, 0)
        readonly property color m3onSurfaceVariant: root.layer(root.palette.m3onSurfaceVariant)
        readonly property color m3inverseSurface: root.layer(root.palette.m3inverseSurface, 0)
        readonly property color m3inverseOnSurface: root.layer(root.palette.m3inverseOnSurface)
        readonly property color m3outline: root.layer(root.palette.m3outline)
        readonly property color m3outlineVariant: root.layer(root.palette.m3outlineVariant)
        readonly property color m3shadow: root.layer(root.palette.m3shadow)
        readonly property color m3scrim: root.layer(root.palette.m3scrim)
        readonly property color m3surfaceTint: root.layer(root.palette.m3surfaceTint)
        readonly property color m3primary: root.layer(root.palette.m3primary)
        readonly property color m3onPrimary: root.layer(root.palette.m3onPrimary)
        readonly property color m3primaryContainer: root.layer(root.palette.m3primaryContainer)
        readonly property color m3onPrimaryContainer: root.layer(root.palette.m3onPrimaryContainer)
        readonly property color m3inversePrimary: root.layer(root.palette.m3inversePrimary)
        readonly property color m3secondary: root.layer(root.palette.m3secondary)
        readonly property color m3onSecondary: root.layer(root.palette.m3onSecondary)
        readonly property color m3secondaryContainer: root.layer(root.palette.m3secondaryContainer)
        readonly property color m3onSecondaryContainer: root.layer(root.palette.m3onSecondaryContainer)
        readonly property color m3tertiary: root.layer(root.palette.m3tertiary)
        readonly property color m3onTertiary: root.layer(root.palette.m3onTertiary)
        readonly property color m3tertiaryContainer: root.layer(root.palette.m3tertiaryContainer)
        readonly property color m3onTertiaryContainer: root.layer(root.palette.m3onTertiaryContainer)
        readonly property color m3error: root.layer(root.palette.m3error)
        readonly property color m3onError: root.layer(root.palette.m3onError)
        readonly property color m3errorContainer: root.layer(root.palette.m3errorContainer)
        readonly property color m3onErrorContainer: root.layer(root.palette.m3onErrorContainer)
        readonly property color m3success: root.layer(root.palette.m3success)
        readonly property color m3onSuccess: root.layer(root.palette.m3onSuccess)
        readonly property color m3successContainer: root.layer(root.palette.m3successContainer)
        readonly property color m3onSuccessContainer: root.layer(root.palette.m3onSuccessContainer)
        readonly property color m3primaryFixed: root.layer(root.palette.m3primaryFixed)
        readonly property color m3primaryFixedDim: root.layer(root.palette.m3primaryFixedDim)
        readonly property color m3onPrimaryFixed: root.layer(root.palette.m3onPrimaryFixed)
        readonly property color m3onPrimaryFixedVariant: root.layer(root.palette.m3onPrimaryFixedVariant)
        readonly property color m3secondaryFixed: root.layer(root.palette.m3secondaryFixed)
        readonly property color m3secondaryFixedDim: root.layer(root.palette.m3secondaryFixedDim)
        readonly property color m3onSecondaryFixed: root.layer(root.palette.m3onSecondaryFixed)
        readonly property color m3onSecondaryFixedVariant: root.layer(root.palette.m3onSecondaryFixedVariant)
        readonly property color m3tertiaryFixed: root.layer(root.palette.m3tertiaryFixed)
        readonly property color m3tertiaryFixedDim: root.layer(root.palette.m3tertiaryFixedDim)
        readonly property color m3onTertiaryFixed: root.layer(root.palette.m3onTertiaryFixed)
        readonly property color m3onTertiaryFixedVariant: root.layer(root.palette.m3onTertiaryFixedVariant)
    }

    component M3Palette: QtObject {
        property color m3primary_paletteKeyColor: "#a8627b"
        property color m3secondary_paletteKeyColor: "#8e6f78"
        property color m3tertiary_paletteKeyColor: "#986e4c"
        property color m3neutral_paletteKeyColor: "#807477"
        property color m3neutral_variant_paletteKeyColor: "#837377"
        property color m3background: "#191114"
        property color m3onBackground: "#efdfe2"
        property color m3surface: "#191114"
        property color m3surfaceDim: "#191114"
        property color m3surfaceBright: "#403739"
        property color m3surfaceContainerLowest: "#130c0e"
        property color m3surfaceContainerLow: "#22191c"
        property color m3surfaceContainer: "#261d20"
        property color m3surfaceContainerHigh: "#31282a"
        property color m3surfaceContainerHighest: "#3c3235"
        property color m3onSurface: "#efdfe2"
        property color m3surfaceVariant: "#514347"
        property color m3onSurfaceVariant: "#d5c2c6"
        property color m3inverseSurface: "#efdfe2"
        property color m3inverseOnSurface: "#372e30"
        property color m3outline: "#9e8c91"
        property color m3outlineVariant: "#514347"
        property color m3shadow: "#000000"
        property color m3scrim: "#000000"
        property color m3surfaceTint: "#ffb0ca"
        property color m3primary: "#ffb0ca"
        property color m3onPrimary: "#541d34"
        property color m3primaryContainer: "#6f334a"
        property color m3onPrimaryContainer: "#ffd9e3"
        property color m3inversePrimary: "#8b4a62"
        property color m3secondary: "#e2bdc7"
        property color m3onSecondary: "#422932"
        property color m3secondaryContainer: "#5a3f48"
        property color m3onSecondaryContainer: "#ffd9e3"
        property color m3tertiary: "#f0bc95"
        property color m3onTertiary: "#48290c"
        property color m3tertiaryContainer: "#b58763"
        property color m3onTertiaryContainer: "#000000"
        property color m3error: "#ffb4ab"
        property color m3onError: "#690005"
        property color m3errorContainer: "#93000a"
        property color m3onErrorContainer: "#ffdad6"
        property color m3success: "#B5CCBA"
        property color m3onSuccess: "#213528"
        property color m3successContainer: "#374B3E"
        property color m3onSuccessContainer: "#D1E9D6"
        property color m3primaryFixed: "#ffd9e3"
        property color m3primaryFixedDim: "#ffb0ca"
        property color m3onPrimaryFixed: "#39071f"
        property color m3onPrimaryFixedVariant: "#6f334a"
        property color m3secondaryFixed: "#ffd9e3"
        property color m3secondaryFixedDim: "#e2bdc7"
        property color m3onSecondaryFixed: "#2b151d"
        property color m3onSecondaryFixedVariant: "#5a3f48"
        property color m3tertiaryFixed: "#ffdcc3"
        property color m3tertiaryFixedDim: "#f0bc95"
        property color m3onTertiaryFixed: "#2f1500"
        property color m3onTertiaryFixedVariant: "#623f21"
        property color term0: "#353434"
        property color term1: "#ff4c8a"
        property color term2: "#ffbbb7"
        property color term3: "#ffdedf"
        property color term4: "#b3a2d5"
        property color term5: "#e98fb0"
        property color term6: "#ffba93"
        property color term7: "#eed1d2"
        property color term8: "#b39e9e"
        property color term9: "#ff80a3"
        property color term10: "#ffd3d0"
        property color term11: "#fff1f0"
        property color term12: "#dcbc93"
        property color term13: "#f9a8c2"
        property color term14: "#ffd1c0"
        property color term15: "#ffffff"
    }
}
