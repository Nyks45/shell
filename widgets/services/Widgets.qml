pragma Singleton

import QtQuick
import Quickshell
import Caelestia.Config
import qs.utils
import Quickshell.Io
import qs.widgets.theme

Singleton {
    id: root

    readonly property var types: ({
        nowplaying: { title: "Now playing", description: "Album art and controls", single: true, icon: "music_note", shape: "Cookie12Sided", size: 280, minSize: 120, maxSize: 480, color: "secondary" },
        image: { title: "Image", description: "Any picture, in a shape", picker: true, icon: "image", shape: "Clover4Leaf", size: 200, minSize: 80, maxSize: 600, color: "secondary" },
        clock: { title: "Clock", description: "An analog clock in a shape", icon: "schedule", shape: "Cookie12Sided", size: 220, minSize: 100, maxSize: 600, color: "primary" },
        calendar: { title: "Calendar", description: "Today, tap to open the month", icon: "calendar_month", shape: "Cookie9Sided", size: 200, minSize: 140, maxSize: 420, color: "tertiary" },
        battery: { title: "Battery", description: "Charge in a ring (your mouse or headset on a desktop)", icon: "battery_full", shape: "Cookie12Sided", size: 200, minSize: 120, maxSize: 480, color: "secondary" },
        weather: { title: "Weather", description: "Today's weather, in its own shape", icon: "partly_cloudy_day", shape: "Cookie9Sided", size: 220, minSize: 140, maxSize: 480, color: "primary" },
        terminal: { title: "Fetch", description: "Your system at a glance, rice style", icon: "terminal", shape: "Square", size: 520, minSize: 240, maxSize: 1000, color: "surface" },
        text: { title: "Text", description: "A note on your desktop", icon: "sticky_note_2", shape: "Sunny", size: 180, minSize: 80, maxSize: 600, color: "tertiary" },
        lyrics: { title: "Lyrics", description: "The song's words, sung along", single: true, icon: "lyrics", shape: "Cookie4Sided", size: 520, minSize: 300, maxSize: 1100, color: "primary", aspect: 0.46, bare: true }
    })

    readonly property var shapes: ["Circle", "Square", "Slanted", "Arch", "Oval", "Pill", "Diamond", "Pentagon", "Gem", "Sunny", "VerySunny", "Cookie4Sided", "Cookie6Sided", "Cookie7Sided", "Cookie9Sided", "Cookie12Sided", "Ghostish", "Clover4Leaf", "Clover8Leaf", "Burst", "SoftBurst", "Boom", "SoftBoom", "Flower", "Puffy", "PuffyDiamond", "PixelCircle", "Bun"]

    property string replacing: ""

    function label(w) {
        if (!w) return "";
        if (w.type === "image") return (w.source ?? "").split("/").pop() || "Image";
        if (w.type === "text") return w.source !== "" ? w.source : "Note";
        return types[w.type]?.title ?? w.type ?? "";
    }

    readonly property var colorRoles: ["primary", "secondary", "tertiary", "surface"]

    function palette(role) {
        switch (role) {
        case "primary": return { fill: Colors.primaryContainer, text: Colors.textOnPrimaryContainer };
        case "tertiary": return { fill: Colors.tertiaryContainer, text: Colors.textOnTertiaryContainer };
        case "surface": return { fill: Colors.surfaceContainerHigh, text: Colors.textOnSurface };
        default: return { fill: Colors.secondaryContainer, text: Colors.textOnSecondaryContainer };
        }
    }

    property string menuId: ""
    property string menuScreen: ""
    property real menuX: 0
    property real menuY: 0
    property real menuW: 0
    property real menuH: 0
    property bool menuExpanded: false

    function openMenu(id, screenName, rect, expanded) {
        closeDesk();
        menuExpanded = expanded === true;
        menuScreen = screenName;
        menuX = rect.x;
        menuY = rect.y;
        menuW = rect.width;
        menuH = rect.height;
        menuId = id;
    }

    function closeMenu() {
        menuId = "";
        menuExpanded = false;
    }

    property bool deskOpen: false
    property string deskScreen: ""
    property real deskX: 0
    property real deskY: 0

    property string deskPage: "main"
    property real deskAlignX: 0
    property real deskAlignY: 0

    function openDesk(screenName, x, y, page = "main", alignX = 0, alignY = 0) {
        closeMenu();
        deskScreen = screenName;
        deskX = x;
        deskY = y;
        deskPage = page;
        deskAlignX = alignX;
        deskAlignY = alignY;
        deskOpen = true;
    }

    property bool editing: false
    property string editScreen: ""

    property string selected: ""
    property bool resizing: false
    property var history: []
    property int historyIndex: -1
    property bool restoring: false
    readonly property bool canUndo: historyIndex > 0
    readonly property bool canRedo: historyIndex < history.length - 1

    function frozen() {
        return JSON.stringify(list.filter(w => !leaving.includes(w.id)).map(w => {
            const copy = Object.assign({}, w);
            delete copy.z;
            return copy;
        }));
    }

    function resetHistory() {
        history = [frozen()];
        historyIndex = 0;
    }

    function commit() {
        const now = frozen();
        if (history[historyIndex] === now) return;
        history = history.slice(0, historyIndex + 1).concat([now]).slice(-50);
        historyIndex = history.length - 1;
    }

    function stepHistory(delta) {
        commit();
        const index = historyIndex + delta;
        if (index < 0 || index >= history.length) return;
        const next = parse(history[index]);
        const fresh = next.filter(w => get(w.id) === null).map(w => w.id);
        historyIndex = index;
        restoring = true;
        gliding();
        save(next);
        restoring = false;
        for (const id of fresh) added(id);
        if (selected !== "" && get(selected) === null) selected = "";
    }

    function undo() {
        stepHistory(-1);
    }

    function redo() {
        stepHistory(1);
    }

    function nudge(dx, dy) {
        const w = get(selected);
        if (!w) return;
        const screen = screenNamed(w.screen ?? "");
        const rect = rectOf(selected);
        update(selected, {
            x: Math.round(Math.max(0, Math.min(rect.x - screen.x + dx, screen.width - rect.width))),
            y: Math.round(Math.max(0, Math.min(rect.y - screen.y + dy, screen.height - rect.height)))
        });
    }

    function removeSelected() {
        if (selected === "") return;
        const id = selected;
        selected = "";
        remove(id);
    }

    Timer {
        id: commitTimer
        interval: 400
        onTriggered: root.commit()
    }

    function startEdit(screenName) {
        closeMenu();
        closeDesk();
        selected = "";
        resetHistory();
        editScreen = screenName;
        editing = true;
    }

    function stopEdit() {
        closeMenu();
        closeDesk();
        selected = "";
        editing = false;
    }

    function toggleEdit(screenName) {
        if (editing) stopEdit();
        else startEdit(screenName);
    }

    IpcHandler {
        target: "desktopWidgets"

        function edit(): void {
            root.toggleEdit(GlobalStates.focusedScreen());
        }
    }

    // The name from before the rename, for binds and scripts that still use it
    IpcHandler {
        target: "nebulaWidgets"

        function edit(): void {
            root.toggleEdit(GlobalStates.focusedScreen());
        }
    }

    function closeDesk() {
        deskOpen = false;
    }

    // A digital clock face is a wide plate (the shell's desktop clock)
    readonly property real digitalClockAspect: 0.3

    function aspectOf(w) {
        if (w?.type === "clock" && w?.face === "digital")
            return digitalClockAspect;
        return types[w?.type]?.aspect ?? 1;
    }

    function rectOf(id) {
        const w = get(id);
        if (!w) return Qt.rect(0, 0, 0, 0);
        const s = screenNamed(w.screen ?? "");
        const size = w.size ?? types[w.type]?.size ?? 200;
        const p = position(w, s);
        const x = p.x < 0 ? Theme.nowPlaying.marginLeft : p.x;
        const tall = size * aspectOf(w);
        const y = p.y < 0 ? s.height - tall - Theme.nowPlaying.margin : p.y;
        return Qt.rect(s.x + x, s.y + y, size, tall);
    }

    function present(name) {
        return Quickshell.screens.some(s => s.name === name);
    }

    function shownOn(w, screenName) {
        if (!w.screen) return true;
        if (present(w.screen)) return w.screen === screenName;
        return Quickshell.screens[0]?.name === screenName;
    }

    function sizeOf(name) {
        const live = Quickshell.screens.find(s => s.name === name);
        if (live) return { width: live.width, height: live.height };
        HyprConfig.ensureLoaded();
        const m = HyprConfig.monitors.find(m => m.name === name);
        if (!m) return null;
        const [width, height] = m.mode.split("@")[0].split("x").map(Number);
        const scale = m.scale || 1;
        return { width: width / scale, height: height / scale };
    }

    // `w`, meant for a screen of size `was`, as it goes on one of size `now`: near an edge the same
    // way from that edge, so a group in a corner stays one; in the middle, from the middle
    function converted(w, was, now) {
        const fine = v => Math.round(v * 1000) / 1000;
        const old = w.size ?? types[w.type]?.size ?? 200;
        const size = fine(old * unit(now) / unit(was));
        const tall = aspectOf(w);
        const out = Object.assign({}, w, { size: size });
        const k = unit(now) / unit(was);
        const along = (mid, a, b) => mid < a / 3 ? mid * k : mid > a * 2 / 3 ? b - (a - mid) * k : b / 2 + (mid - a / 2) * k;
        if ((w.x ?? -1) >= 0) out.x = fine(Math.max(0, along(w.x + old / 2, was.width, now.width) - size / 2));
        if ((w.y ?? -1) >= 0) out.y = fine(Math.max(0, along(w.y + old * tall / 2, was.height, now.height) - size * tall / 2));
        return out;
    }

    function sameSize(a, b) {
        return a.width === b.width && a.height === b.height;
    }

    // The widget as it is on the screen `target`: one for all screens is placed on the first, one of
    // a screen that isn't connected on its own
    function shownAt(w, target) {
        if (!w || !target) return w;
        const from = !w.screen ? Quickshell.screens[0] : present(w.screen) ? null : (basisNow()[w.screen] ?? sizeOf(w.screen));
        if (!from || from.width <= 0 || target.width <= 0 || sameSize(from, target)) return w;
        return converted(w, from, target);
    }

    function position(w, target) {
        const p = shownAt(w, target);
        return { x: p?.x ?? -1, y: p?.y ?? -1 };
    }

    function edit(id) {
        const w = get(id);
        if (!w) return;
        openMenu(id, screenNamed(w.screen ?? "").name, rectOf(id), true);
    }

    property bool picking: false
    property string pickerTarget: ""
    property string pickerScreen: ""
    property string pickerDir: Paths.pictures

    function openPicker(target, screenName) {
        if (picking) return;
        closeMenu();
        closeDesk();
        pickerTarget = target ?? "";
        pickerScreen = screenName || (GlobalStates.screen !== "" ? GlobalStates.screen : Quickshell.screens[0].name);
        picking = true;
        fileDialog.running = true;
    }

    function pickImage(path) {
        pickerDir = path.slice(0, path.lastIndexOf("/"));
        if (pickerTarget !== "" && get(pickerTarget)) update(pickerTarget, { source: path, zoom: 1, panX: 0, panY: 0 });
        else add("image", { source: path, screen: pickerScreen });
    }

    Process {
        id: fileDialog
        command: ["zenity", "--file-selection", "--title=Choose an image", "--filename=" + root.pickerDir + "/",
                  "--file-filter=Images | *.png *.jpg *.jpeg *.webp *.gif"]
        stdout: StdioCollector {
            onStreamFinished: if (text.trim() !== "") root.pickImage(text.trim())
        }
        onExited: root.picking = false
    }

    property string dragId: ""
    property string dragSource: ""
    property real dragX: 0
    property real dragY: 0

    function screenAt(x, y) {
        let best = Quickshell.screens[0];
        let bestDistance = Infinity;
        for (const s of Quickshell.screens) {
            const dx = Math.max(s.x - x, 0, x - (s.x + s.width));
            const dy = Math.max(s.y - y, 0, y - (s.y + s.height));
            const d = dx * dx + dy * dy;
            if (d < bestDistance) {
                bestDistance = d;
                best = s;
            }
        }
        return best;
    }

    function screenNamed(name) {
        return Quickshell.screens.find(s => s.name === name) ?? Quickshell.screens[0];
    }

    function available() {
        return Object.keys(types)
            .filter(key => !types[key].single || first(key) === null)
            .map(key => Object.assign({ key: key }, types[key]));
    }

    // Where a new widget goes: the free spot nearest the screen's centre (the original put each one at
    // the centre nudged 36 px, so new widgets piled up on each other)
    function spawn(size, screenName) {
        const screen = screenNamed(screenName);
        const W = screen.width, H = screen.height, gap = 24, margin = 32;
        const taken = list.filter(w => w.enabled !== false && (!w.screen || !screenName || w.screen === screenName)).map(w => {
            const s = w.size ?? 200;
            return { x: w.x ?? 0, y: w.y ?? 0, w: s, h: s * aspectOf(w) };
        });
        const free = (x, y) => x >= margin && y >= margin && x + size <= W - margin && y + size <= H - margin
            && !taken.some(r => x < r.x + r.w + gap && x + size + gap > r.x && y < r.y + r.h + gap && y + size + gap > r.y);
        const cx = (W - size) / 2, cy = (H - size) / 2, step = Math.max(40, Math.round(size / 3));
        for (let ring = 0; ring < 40; ring++) {
            for (let i = -ring; i <= ring; i++) {
                for (const [dx, dy] of [[i, -ring], [i, ring], [-ring, i], [ring, i]]) {
                    const x = Math.round(cx + dx * step), y = Math.round(cy + dy * step);
                    if (free(x, y))
                        return { x: x, y: y };
                }
            }
        }
        const shift = list.length % 6 * 36;
        return {
            x: Math.max(0, Math.round(cx + shift)),
            y: Math.max(0, Math.round(cy + shift))
        };
    }

    property var list: []
    property var ids: []

    ListModel {
        id: idModel
    }

    readonly property alias idModel: idModel

    function hasRow(id) {
        for (let i = 0; i < idModel.count; i++) if (idModel.get(i).modelData === id) return true;
        return false;
    }

    onListChanged: {
        const next = list.map(w => w.id);
        for (let i = idModel.count - 1; i >= 0; i--) {
            if (!next.includes(idModel.get(i).modelData)) idModel.remove(i);
        }
        for (const id of next) {
            if (!hasRow(id)) idModel.append({ modelData: id });
        }
        if (next.join(",") !== ids.join(",")) ids = next;
    }

    function parse(raw) {
        try {
            const data = JSON.parse(raw);
            return Array.isArray(data) ? data : [];
        } catch (e) {
            return [];
        }
    }

    property bool pending: false
    property double holdUntil: 0

    function save(next) {
        list = next;
        if (!restoring) commitTimer.restart();
        pending = true;
        saveTimer.restart();
    }

    Timer {
        id: saveTimer
        interval: 250
        onTriggered: {
            root.holdUntil = Date.now() + 1000;
            Settings.widgets.items = JSON.stringify(root.list);
            root.pending = false;
        }
    }

    property var presets: []
    property string activePreset: ""
    readonly property bool modified: activePreset !== "" && differs(list.filter(w => !leaving.includes(w.id)), presetNamed(activePreset))

    signal gliding()

    function parsePresets(raw) {
        try {
            const data = JSON.parse(raw);
            return Array.isArray(data) ? data : [];
        } catch (e) {
            return [];
        }
    }

    property bool writingPresets: false

    function savePresets(next, active) {
        presets = next;
        if (active !== undefined) activePreset = active;
        writingPresets = true;
        Settings.widgets.presets = JSON.stringify(next);
        Settings.widgets.preset = activePreset;
        writingPresets = false;
    }

    function syncPresets() {
        if (writingPresets) return;
        presets = parsePresets(Settings.widgets.presets);
        activePreset = Settings.widgets.preset;
    }

    function presetNamed(name) {
        return presets.find(p => p.name === name) ?? null;
    }

    function freeName() {
        let n = presets.length + 1;
        while (presetNamed("Preset " + n)) n++;
        return "Preset " + n;
    }

    // The sizes of the screens the places and sizes in `list` are meant for. Another scale, resolution
    // or orientation converts them once, so the widgets keep their arrangement instead of being
    // squeezed over each other; going back gives what it was.
    readonly property string screensNow: Quickshell.screens.map(s => `${s.name}:${s.width}x${s.height}`).join("|")
    onScreensNowChanged: refitTimer.restart()

    Timer {
        id: refitTimer
        running: true
        interval: 120
        onTriggered: root.refit()
    }

    function basisNow() {
        try {
            return JSON.parse(Settings.widgets.screens) ?? {};
        } catch (e) {
            return {};
        }
    }

    function unit(s) {
        return Math.sqrt(s.width * s.height);
    }

    function refit() {
        if (!Settings.ready) return;
        const basis = basisNow();
        const from = {};
        let fresh = false;
        for (const s of Quickshell.screens) {
            const was = basis[s.name];
            if (s.width <= 0 || s.height <= 0 || (was && sameSize(was, s))) continue;
            if (was) from[s.name] = was;
            basis[s.name] = { width: s.width, height: s.height };
            fresh = true;
        }
        if (!fresh) return;
        const first = Quickshell.screens[0]?.name ?? "";
        let moved = false;
        const next = list.map(w => {
            const name = w.screen || first;
            const was = from[name], now = basis[name];
            if (!was) return w;
            moved = true;
            // (from where it was put by hand, so there and back again changes nothing)
            const home = w.home ?? { x: w.x ?? -1, y: w.y ?? -1, size: w.size, width: was.width, height: was.height };
            const own = Object.assign({}, w, { x: home.x, y: home.y, size: home.size });
            delete own.home;
            return sameSize(home, now) ? own : Object.assign(converted(own, home, now), { home: home });
        });
        Settings.widgets.screens = JSON.stringify(basis);
        if (!moved) return;
        gliding();
        restoring = true;
        save(next);
        restoring = false;
        resetHistory();
    }

    function screenSize(name) {
        return sizeOf(name ?? "") ?? screenNamed(name ?? "");
    }

    function snapshot(w) {
        const s = screenSize(w.screen);
        const half = (w.size ?? types[w.type]?.size ?? 200) / 2;
        const item = Object.assign({}, w);
        delete item.x;
        delete item.y;
        delete item.z;
        delete item.home;
        item.per = unit(s); // (the size belongs to a screen this big)
        item.fx = (w.x ?? -1) < 0 ? -1 : (w.x + half) / s.width;
        item.fy = (w.y ?? -1) < 0 ? -1 : (w.y + half * aspectOf(w)) / s.height;
        return item;
    }

    function restore(item) {
        const s = screenSize(item.screen);
        const w = Object.assign({}, item);
        if (item.per && item.size !== undefined) w.size = Math.round(item.size * unit(s) / item.per * 1000) / 1000;
        const half = (w.size ?? types[item.type]?.size ?? 200) / 2;
        delete w.per;
        delete w.fx;
        delete w.fy;
        w.x = item.fx < 0 ? -1 : Math.max(0, Math.round(item.fx * s.width - half));
        w.y = item.fy < 0 ? -1 : Math.max(0, Math.round(item.fy * s.height - half * aspectOf(item)));
        return w;
    }

    function savePreset(name) {
        const entry = { name: name, items: list.filter(w => !leaving.includes(w.id)).map(snapshot) };
        const exists = presetNamed(name) !== null;
        savePresets(exists ? presets.map(p => p.name === name ? entry : p) : presets.concat([entry]), name);
    }

    function loadPreset(name) {
        const p = presetNamed(name);
        if (!p) return;
        const next = p.items.map(restore);
        const nextIds = next.map(w => w.id);
        const gone = list.filter(w => !nextIds.includes(w.id));
        const fresh = nextIds.filter(id => get(id) === null);
        gliding();
        save(next.concat(gone));
        savePresets(presets, name);
        for (const w of gone) remove(w.id);
        for (const id of fresh) added(id);
    }

    function updatePreset(name) {
        savePreset(name);
    }

    function renamePreset(from, to) {
        const name = to.trim();
        if (name === "" || name === from || presetNamed(name)) return;
        savePresets(presets.map(p => p.name === from ? Object.assign({}, p, { name: name }) : p), activePreset === from ? name : undefined);
    }

    function deletePreset(name) {
        savePresets(presets.filter(p => p.name !== name), activePreset === name ? "" : undefined);
    }

    function differs(current, preset) {
        if (!preset) return false;
        if (current.length !== preset.items.length) return true;
        return current.map(snapshot).some(a => {
            const b = preset.items.find(i => i.id === a.id);
            if (!b) return true;
            const keys = new Set(Object.keys(a).concat(Object.keys(b)));
            for (const key of keys) {
                if (key === "per") continue;
                if (key === "size" && a.size && b.size) {
                    if (Math.abs(a.size / a.per - b.size / (b.per ?? a.per)) * a.per > 0.5) return true;
                } else if (key === "fx" || key === "fy") {
                    if (Math.abs((a[key] ?? -1) - (b[key] ?? -1)) > 0.002) return true;
                } else if (JSON.stringify(a[key]) !== JSON.stringify(b[key])) {
                    return true;
                }
            }
            return false;
        });
    }

    function get(id) {
        return list.find(w => w.id === id) ?? null;
    }

    function first(type) {
        return list.find(w => w.type === type) ?? null;
    }

    function add(type, props) {
        const t = types[type];
        if (!t) return "";
        const id = type + "-" + Date.now().toString(36);
        const screenName = props?.screen ?? (GlobalStates.screen !== "" ? GlobalStates.screen : Quickshell.screens[0].name);
        save(list.concat([Object.assign({
            id: id,
            type: type,
            enabled: true,
            shape: t.shape,
            size: t.size,
            color: t.color,
            opacity: 1,
            textScale: 1,
            screen: screenName,
            source: ""
        }, spawn(t.size, screenName), props ?? {})]));
        added(id);
        return id;
    }

    function duplicate(id) {
        const w = get(id);
        if (!w || types[w.type]?.single) return "";
        const copy = Object.assign({}, w, { x: (w.x ?? 0) + 36, y: (w.y ?? 0) + 36 });
        delete copy.id;
        delete copy.z;
        delete copy.home;
        return add(w.type, copy);
    }

    function update(id, props) {
        save(list.map(w => {
            if (w.id !== id) return w;
            const next = Object.assign({}, w, props);
            if (props.x !== undefined || props.y !== undefined || props.size !== undefined) delete next.home;
            const grows = props.size !== undefined && w.size !== undefined && props.x === undefined && props.y === undefined;
            if (grows && (w.x ?? -1) >= 0 && (w.y ?? -1) >= 0) {
                const shift = (props.size - w.size) / 2;
                next.x = Math.max(0, Math.round(w.x - shift));
                next.y = Math.max(0, Math.round(w.y - shift * aspectOf(w)));
            }
            return next;
        }));
    }

    function raise(id) {
        const mine = get(id)?.z ?? 0;
        const others = Math.max(0, ...list.filter(w => w.id !== id).map(w => w.z ?? 0));
        if (mine > others) return;
        update(id, { z: others + 1 });
    }

    signal added(string id)
    property var leaving: []

    function remove(id) {
        if (leaving.includes(id)) return;
        leaving = leaving.concat([id]);
        removal.createObject(root, { target: id });
    }

    function finishRemove(id) {
        if (selected === id) selected = "";
        leaving = leaving.filter(l => l !== id);
        save(list.filter(w => w.id !== id));
    }

    Component {
        id: removal

        Timer {
            required property string target
            interval: Theme.anim.medium
            running: true
            onTriggered: {
                root.finishRemove(target);
                destroy();
            }
        }
    }

    // First run: a starter layout on the first screen's right side (clock, calendar, weather,
    // now playing), so turning the widgets on shows something (the original started with only a now
    // playing widget, which is a small note icon while nothing plays)
    function migrate() {
        const scr = Quickshell.screens[0];
        const w = scr?.width ?? 1920, h = scr?.height ?? 1080;
        const m = 48, gap = 24, right = w - m;
        const item = (type, size, x, y, extra) => Object.assign({
            id: type + "-1",
            type: type,
            enabled: true,
            shape: types[type].shape,
            size: size,
            color: types[type].color,
            opacity: 1,
            textScale: 1,
            screen: "",
            source: "",
            x: Math.round(x),
            y: Math.round(y),
            z: 0
        }, extra ?? {});
        save([
            item("clock", 240, right - 240, m + 40),
            item("calendar", 200, right - 240 - gap - 200, m + 60),
            item("weather", 200, right - 200, m + 40 + 240 + gap),
            item("nowplaying", 260, right - 200 - gap - 260, m + 40 + 240 + gap - 10)
        ]);
    }

    function sync() {
        if (!Settings.ready) return;
        syncPresets();
        if (Settings.widgets.items === "") migrate();
        else list = parse(Settings.widgets.items);
        adoptShellClock();
    }

    // The shell's own Desktop clock (background.desktopClock) is this widget's digital face now:
    // where it was on, it comes back as a digital clock widget in the same corner, same size
    function adoptShellClock() {
        const old = GlobalConfig.background.desktopClock;
        if (!old.enabled)
            return;
        const scr = Quickshell.screens[0];
        const W = scr?.width ?? 1920, H = scr?.height ?? 1080, m = 48;
        const size = Math.round(540 * (old.scale ?? 1)), h = size * digitalClockAspect;
        const pos = String(old.position ?? "bottom-right");
        const x = pos.endsWith("left") ? m + 72 : pos.endsWith("right") ? W - size - m : (W - size) / 2;
        const y = pos.startsWith("top") ? m : pos.startsWith("bottom") ? H - h - m : (H - h) / 2;
        save(list.concat([{
            id: "clock-desktop",
            type: "clock",
            face: "digital",
            enabled: true,
            shape: types.clock.shape,
            size: size,
            color: "surface",
            opacity: 1,
            textScale: 1,
            screen: "",
            source: "",
            date: true,
            x: Math.round(x),
            y: Math.round(y),
            z: 0
        }]));
        GlobalConfig.background.desktopClock.enabled = false;
    }

    Connections {
        target: Settings
        function onReadyChanged() {
            root.sync();
            refitTimer.restart();
        }
    }

    Connections {
        target: Settings.widgets
        function onItemsChanged() {
            if (root.pending || Date.now() < root.holdUntil) return;
            if (Settings.widgets.items !== JSON.stringify(root.list)) root.sync();
        }
        function onPresetsChanged() { root.syncPresets(); }
        function onPresetChanged() { root.syncPresets(); }
    }

    Component.onCompleted: sync()
}
