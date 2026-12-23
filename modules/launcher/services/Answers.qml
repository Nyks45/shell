pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.I18n
import qs.services
import qs.utils
import qs.modules.nexus
import qs.modules.nexus.navpane

// What the launcher answers besides apps, as you type: sums, units and currencies, open windows,
// settings and files. Nothing runs until something is typed, and each keystroke only restarts a
// short wait.
Singleton {
    id: root

    // The answers for `query`: { kind, icon, title, sub, run }
    readonly property list<var> list: query.length > 1 ? [...sum, ...layouts, ...windows, ...settings, ...files] : []
    property string query

    property var sum: []
    property var layouts: []
    property var windows: []
    property var settings: []
    property var files: []

    property string asked // the expression the calculator was given
    property string copyWhenReady
    property string shown // and how it's written in the answer

    function ask(text: string): void {
        const q = text.trim();
        if (q === query)
            return;
        query = q;
        if (q.length < 2) {
            asked = "";
            sum = layouts = windows = settings = files = [];
            wait.stop();
            find.running = false;
            return;
        }
        const expr = expression(q);
        asked = expr;
        shown = q;
        if (expr)
            Qalculator.answerAsync(expr);
        else
            sum = [];
        wait.restart();
    }

    // The units people type, as the calculator knows them
    readonly property var units: ({
            tl: "TRY",
            lira: "TRY",
            "₺": "TRY",
            euro: "EUR",
            euros: "EUR",
            avro: "EUR",
            "€": "EUR",
            dolar: "USD",
            dollar: "USD",
            dollars: "USD",
            "$": "USD",
            sterlin: "GBP",
            pound: "GBP",
            pounds: "GBP",
            "£": "GBP",
            f: "°F",
            c: "°C",
            fahrenheit: "°F",
            celsius: "°C",
            mil: "mi",
            miles: "mi",
            mile: "mi",
            metre: "m",
            kilo: "kg",
            lb: "lb",
            lbs: "lb",
            inch: "in",
            inches: "in",
            feet: "ft",
            litre: "L",
            l: "L",
            kb: "kB",
            mb: "MB",
            gb: "GB",
            tb: "TB",
            kib: "KiB",
            mib: "MiB",
            gib: "GiB",
            kmh: "km/h",
            mph: "mph",
            dk: "min",
            dakika: "min",
            saat: "h",
            gün: "d"
        })
    readonly property list<string> currencies: ["TRY", "USD", "EUR", "GBP", "CHF", "JPY", "CNY", "CAD", "AUD", "SEK", "NOK", "DKK", "PLN", "RUB", "SAR", "AED", "BGN", "RON", "CZK", "HUF", "KRW", "INR", "BRL", "MXN", "ZAR", "ILS", "KWD", "QAR", "BTC"]

    function unit(raw: string): string {
        const u = raw.trim().toLowerCase();
        const known = units[u];
        if (known)
            return known;
        const upper = u.toUpperCase();
        return currencies.includes(upper) ? upper : raw.trim();
    }

    // What to compute for this text; "" when it isn't a sum
    function expression(q: string): string {
        const number = "[-+]?[\\d.,]*\\d";
        // 20% of 340 · 340'ın %20'si is rare enough to leave out
        let m = q.match(new RegExp(`^(${number})\\s*%\\s*(?:of|x|\\*)\\s*(.+)$`, "i"));
        if (m && expressionLike(m[2]))
            return `(${m[2]}) * ${m[1]}%`;
        // 100 usd to try, 72 f in c, 5 km = mi
        m = q.match(new RegExp(`^(${number})\\s*([^\\d\\s.,+*^()][^\\d]*?)\\s+(?:to|in|into|as|kaç)\\s+(\\S+)$`, "i")) ?? q.match(new RegExp(`^(${number})\\s*([^\\d\\s.,+*^()=]+)\\s*(?:=|->|→)\\s*(\\S+)$`, "i"));
        if (m)
            return `${m[1]} ${unit(m[2])} to ${unit(m[3])}`;
        // 100 usd
        m = q.match(new RegExp(`^(${number})\\s*(\\S{1,8})$`)) ?? null;
        if (m && currencies.includes(unit(m[2])))
            return `${m[1]} ${unit(m[2])}${unit(m[2]) === "TRY" ? " to USD" : " to TRY"}`;
        m = q.match(new RegExp(`^([€$£₺])\\s*(${number})$`));
        if (m)
            return `${m[2]} ${unit(m[1])}${m[1] === "₺" ? " to USD" : " to TRY"}`;
        return expressionLike(q) && !/^[-+]?[\d.,\s]+$/.test(q) ? q.replace(/×/g, "*").replace(/÷/g, "/").replace(/=+\s*$/, "") : "";
    }

    function expressionLike(q: string): bool {
        const plain = q.replace(/\b(sqrt|cbrt|sin|cos|tan|asin|acos|atan|ln|log|log10|abs|exp|pi|round|floor|ceil|mod)\b/gi, "1");
        return /\d/.test(q) && /^[\d\s.,+\-*/^()%×÷=!π√]+$/.test(plain) && !/[-+*/^×÷]\s*$/.test(plain);
    }

    // "note buy milk"
    function findNote(q: string): var {
        const text = q.match(/^(note|not)\s+(\S.*)$/i)?.[2].trim();
        return text ? [
            {
                kind: "note",
                icon: "edit_note",
                title: Tr.tr("Note “%1”").arg(text),
                sub: Tr.tr("Enter keeps it in your notes"),
                run: () => Notes.add(text)
            }
        ] : [];
    }

    // A saved layout by its name, or "layout work"; "save layout work" keeps the present one
    function findLayouts(q: string): var {
        const saving = q.match(/^save layout\s+(\S.*)$/i)?.[1].trim();
        if (saving)
            return [
                {
                    kind: "layout",
                    icon: "save",
                    title: Tr.tr("Save layout “%1”").arg(saving),
                    sub: Tr.tr("The windows open now, where they are"),
                    run: () => WindowLayouts.save(saving)
                }
            ];
        const all = /^layouts?$/i.test(q);
        const want = q.toLowerCase().replace(/^layouts?\s+/, "");
        return WindowLayouts.list.filter(l => all || l.name.toLowerCase().includes(want)).slice(0, all ? 6 : 2).map(l => ({
                    kind: "layout",
                    icon: "dashboard_customize",
                    title: Tr.tr("Layout %1").arg(l.name),
                    sub: WindowLayouts.summary(l),
                    run: () => WindowLayouts.restore(l.name)
                }));
    }

    function findWindows(q: string): var {
        const words = q.toLowerCase().split(/\s+/);
        return Hypr.toplevels.values.filter(t => {
            const hay = `${t.title} ${t.lastIpcObject?.class ?? ""}`.toLowerCase();
            return t.lastIpcObject?.mapped !== false && t.title && words.every(w => hay.includes(w));
        }).sort((a, b) => (a.lastIpcObject?.focusHistoryID ?? 1e9) - (b.lastIpcObject?.focusHistoryID ?? 1e9)).slice(0, 2).map(t => ({
                    kind: "window",
                    icon: "select_window",
                    title: t.title,
                    sub: Tr.tr("Open window, workspace %1").arg(t.workspace?.name ?? ""),
                    run: () => TaskbarApps.hyprflow("activate", t)
                }));
    }

    function findSettings(q: string): var {
        if (q.length < 3)
            return [];
        SearchIndex.ensureLoaded();
        return SearchIndex.search(q.toLowerCase()).filter(r => r.score < 2.5).slice(0, 2).map(r => ({
                    kind: "setting",
                    icon: r.icon || PageRegistry.pages[r.page].icon,
                    title: r.title,
                    sub: Tr.tr("Settings › %1").arg(r.where),
                    run: () => WindowFactory.create(null, {
                            startEntry: r
                        })
                }));
    }

    // Best name first: it starts with the words, then has a word starting so, the shorter the better
    function rankFiles(paths: var, q: string): var {
        const want = q.toLowerCase();
        return paths.map(path => {
            const dir = path.endsWith("/");
            const clean = dir ? path.slice(0, -1) : path;
            const name = clean.slice(clean.lastIndexOf("/") + 1);
            const low = name.toLowerCase();
            const at = low.indexOf(want);
            return {
                path: clean,
                name,
                dir,
                score: (at === 0 ? 0 : at > 0 && /[\s_\-.(]/.test(low[at - 1]) ? 20 : 40) + name.length / 10 + clean.split("/").length
            };
        }).sort((a, b) => a.score - b.score).slice(0, 3).map(f => ({
                    kind: "file",
                    icon: f.dir ? "folder" : /\.(png|jpe?g|webp|gif|svg|avif)$/i.test(f.name) ? "image" : /\.(mp4|mkv|webm|mov)$/i.test(f.name) ? "movie" : /\.(mp3|flac|ogg|m4a|opus|wav)$/i.test(f.name) ? "music_note" : /\.pdf$/i.test(f.name) ? "picture_as_pdf" : "draft",
                    title: f.name,
                    sub: Paths.shortenHome(f.path.slice(0, f.path.length - f.name.length - 1)) || "/",
                    run: () => Quickshell.execDetached(["xdg-open", f.path])
                }));
    }

    onQueryChanged: if (query.length < 3)
        files = []

    Timer {
        id: wait

        interval: 140
        onTriggered: {
            root.layouts = [...root.findNote(root.query), ...root.findLayouts(root.query)];
            root.windows = root.findWindows(root.query);
            root.settings = root.findSettings(root.query);
            find.running = false;
            if (root.query.length >= 3 && !root.asked) {
                find.query = root.query;
                find.running = true;
            } else {
                root.files = [];
            }
        }
    }

    // (the settings index loads on the first search)
    Connections {
        function onEntriesChanged(): void {
            if (root.query)
                root.settings = root.findSettings(root.query);
        }

        target: SearchIndex
    }

    Connections {
        function onAnswered(expr: string, answer: string): void {
            if (root.copyWhenReady && expr === root.copyWhenReady) {
                root.copyWhenReady = "";
                if (answer)
                    Quickshell.execDetached(["wl-copy", "--", answer]);
            }
            if (expr !== root.asked)
                return;
            if (!answer || answer === expr) {
                root.sum = [];
                return;
            }
            const money = root.currencies.some(c => expr.includes(c));
            root.sum = [
                {
                    kind: "sum",
                    icon: money ? "currency_exchange" : "calculate",
                    title: answer,
                    sub: Tr.tr("%1 — Enter copies it").arg(root.shown),
                    // (Enter before the newest sum is worked out: that one is copied when it is)
                    run: () => {
                        if (root.asked && root.asked !== expr)
                            root.copyWhenReady = root.asked;
                        else
                            Quickshell.execDetached(["wl-copy", "--", answer]);
                    }
                }
            ];
            if (money)
                Qalculator.refreshRates();
        }

        function onRatesRefreshed(): void {
            if (root.asked)
                Qalculator.answerAsync(root.asked);
        }

        target: Qalculator
    }

    Process {
        id: find

        property string query

        // Names only, nothing hidden, no build folders; at most a moment
        command: ["timeout", "2", "nice", "fd", "--ignore-case", "--fixed-strings", "--color=never", "--absolute-path", "--max-results=60", "--threads=2", "--exclude=node_modules", "--exclude=build", "--exclude=target", "--exclude=\u200b*", "--", query, Paths.home]
        stdout: StdioCollector {
            onStreamFinished: {
                if (find.query === root.query)
                    root.files = root.rankFiles(text.split("\n").filter(l => l), find.query);
            }
        }
    }
}
