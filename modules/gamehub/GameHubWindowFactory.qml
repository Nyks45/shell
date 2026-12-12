pragma Singleton

import QtQuick
import Quickshell
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.services
import qs.modules.gamehub

Singleton {
    id: root

    property var activeWindow: null
    property var cachedWindow: null

    readonly property string windowState: {
        const win = activeWindow;
        if (!win || !win.visible)
            return JSON.stringify({
                visible: false
            });
        const st = win.hubItem.hubState;
        return JSON.stringify({
            visible: true,
            section: st.section,
            selectedGame: st.selectedGame,
            viewMode: Games.viewMode,
            filter: st.filter,
            sortBy: st.sortBy,
            searchText: st.searchText,
            addingGame: st.addingGame,
            canGoBack: st.canGoBack,
            canGoForward: st.canGoForward,
            gamesCount: Games.games.length
        });
    }

    function focusExisting(): void {
        if (!activeWindow)
            return;
        activeWindow.visible = true;
        const titleStr = Tr.tr("Game Hub");
        const tl = Hypr.toplevels.values.find(t => (t.lastIpcObject?.title ?? t.title) === titleStr && /quickshell/i.test(t.lastIpcObject?.class ?? ""));
        if (!tl)
            return;
        const sel = `address:0x${tl.address}`;
        if (Hypr.usingLua)
            Hypr.extras.message(`eval local hf = hl.plugin and hl.plugin.hyprflow; if hf and hf.activate then hf.activate("${sel}") else hl.dispatch(hl.dsp.focus({ window = "${sel}" })) end`);
        else
            Hypr.dispatch(`focuswindow ${sel}`);
    }

    function create(section: string, gameKey: string): void {
        const sec = section || "library";
        const key = gameKey || "";
        if (activeWindow && activeWindow.visible) {
            if (key)
                activeWindow.hubItem.hubState.openGame(key);
            else if (section)
                activeWindow.hubItem.hubState.goToSection(sec);
            focusExisting();
            return;
        }
        if (cachedWindow) {
            cachedWindow.visible = false;
            activeWindow = cachedWindow;
            cachedWindow.hubItem.activate(sec, key);
            cachedWindow.visible = true;
            return;
        }
        cachedWindow = hubComp.createObject(dummy, {
            startSection: sec,
            startGame: key
        });
        activeWindow = cachedWindow;
    }

    function openGame(gameKey: string): void {
        create("library", gameKey);
    }

    function close(): void {
        if (activeWindow)
            activeWindow.visible = false;
    }

    function toggle(): void {
        if (activeWindow && activeWindow.visible)
            close();
        else
            create("", "");
    }

    function navigate(action: string, arg: string): void {
        const st = activeWindow?.hubItem?.hubState;
        if (!st)
            return;
        switch (action) {
        case "section":
            st.goToSection(arg);
            break;
        case "game":
            st.openGame(arg);
            break;
        case "back":
            st.back();
            break;
        case "forward":
            st.forward();
            break;
        case "view":
            Games.setViewMode(arg === "list" ? "list" : "grid");
            break;
        case "addGame":
            st.goToSection("library");
            st.addingGame = arg !== "false";
            break;
        case "filter":
            st.filter = arg || "all";
            break;
        case "sort":
            st.sortBy = arg || "recent";
            break;
        }
    }

    QtObject {
        id: dummy
    }

    Component {
        id: hubComp

        FloatingWindow {
            id: win

            property string startSection: "library"
            property string startGame: ""
            readonly property alias hubItem: hub

            color: Colours.tPalette.m3surface
            surfaceFormat.opaque: false

            onClosed: visible = false

            onVisibleChanged: {
                if (!visible) {
                    if (root.activeWindow === win)
                        root.activeWindow = null;
                    hub.deactivate();
                }
            }

            Component.onDestruction: {
                if (root.activeWindow === win)
                    root.activeWindow = null;
                if (root.cachedWindow === win)
                    root.cachedWindow = null;
            }

            implicitWidth: hub.implicitWidth
            implicitHeight: hub.implicitHeight

            minimumSize.width: 960
            minimumSize.height: 640

            contentItem.Config.screen: screen?.name ?? ""
            contentItem.Tokens.screen: screen?.name ?? ""

            title: Tr.tr("Game Hub")

            GameHub {
                id: hub

                anchors.fill: parent
                initialSection: win.startSection
                initialGame: win.startGame
                hubState.screen: win.screen
                onClose: win.visible = false
            }

            Behavior on color {
                CAnim {}
            }
        }
    }
}
