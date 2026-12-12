import QtQuick
import Quickshell
import qs.modules.nexus

QtObject {
    id: state

    property ShellScreen screen
    property string section: "library" // "library" | "system" | "graphics" | "compat" | "overlay"
    property string selectedGame: ""
    property string spotlightKey: ""
    property string searchText: ""
    property string filter: "all" // "all" | "favorites" | "steam" | "lutris" | "faugus" | "heroic" | "hidden"
    property string sortBy: "recent" // "recent" | "name" | "size" | "custom"
    property bool addingGame: false

    property var history: [{
            section: "library",
            game: ""
        }]
    property int historyIdx: 0
    property bool _navigating: false

    readonly property bool canGoBack: historyIdx > 0 || !!selectedGame
    readonly property bool canGoForward: historyIdx < history.length - 1

    readonly property NexusState nexusState: NexusState {
        id: nxState

        isWindow: true
        screen: state.screen
        selectedGame: state.selectedGame
        externalGoTo: entry => WindowFactory.create(null, {
            startEntry: entry
        })
        onSubPageClosed: Qt.callLater(() => state.back())
    }

    signal close

    function _push(sec: string, game: string): void {
        if (_navigating)
            return;
        const cur = history[historyIdx];
        if (cur && cur.section === sec && cur.game === game)
            return;
        const next = history.slice(0, historyIdx + 1);
        next.push({
            section: sec,
            game: game
        });
        if (next.length > 40)
            next.shift();
        history = next;
        historyIdx = next.length - 1;
    }

    function _apply(entry: var): void {
        _navigating = true;
        section = entry?.section || "library";
        selectedGame = entry?.game || "";
        _navigating = false;
    }

    function goToSection(sec: string): void {
        if (!sec)
            sec = "library";
        addingGame = false;
        section = sec;
        selectedGame = "";
        _push(sec, "");
    }

    function openGame(key: string): void {
        if (!key)
            return;
        addingGame = false;
        section = "library";
        selectedGame = key;
        _push("library", key);
    }

    function back(): void {
        if (historyIdx > 0) {
            historyIdx--;
            _apply(history[historyIdx]);
            return;
        }
        if (selectedGame) {
            selectedGame = "";
            _push(section, "");
        }
    }

    function forward(): void {
        if (historyIdx < history.length - 1) {
            historyIdx++;
            _apply(history[historyIdx]);
        }
    }

    function reset(sec: string, gameKey: string): void {
        _navigating = true;
        addingGame = false;
        searchText = "";
        const targetSec = gameKey ? "library" : (sec || "library");
        const targetGame = gameKey || "";
        section = targetSec;
        selectedGame = targetGame;
        history = [{
            section: targetSec,
            game: targetGame
        }];
        historyIdx = 0;
        _navigating = false;
    }
}
