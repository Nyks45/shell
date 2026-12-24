pragma ComponentBehavior: Bound

import QtQuick
import Caelestia.Blobs
import Caelestia.Components
import Caelestia.Config
import qs.components
import qs.components.controls
import qs.services
import qs.modules.polkit
import qs.modules.gamehub

Item {
    id: root

    property string initialSection: "library"
    property string initialGame: ""
    property bool _active: false
    property color blobColour: Colours.windowFrame
    readonly property bool windowActive: Window.active

    readonly property GameHubState hubState: GameHubState {
        id: hubState

        onClose: root.close()
    }

    signal close

    function activate(sec: string, gameKey: string): void {
        hubState.reset(sec, gameKey);
        Games.load();
        Games.loadRuntimes();
        if (Games.repoInstalled)
            Games.loadRepoSaves();
        if (!_active) {
            _active = true;
            Polkit.addHost(root);
        }
    }

    Connections {
        function onLoadedChanged(): void {
            if (Games.loaded && !Games.repoInstalled && root.hubState.section === "repo-saves")
                root.hubState.goToSection("library");
        }

        function onGamesChanged(): void {
            if (Games.loaded && !Games.repoInstalled && root.hubState.section === "repo-saves")
                root.hubState.goToSection("library");
        }

        target: Games
    }

    function deactivate(): void {
        if (_active) {
            _active = false;
            Polkit.removeHost(root);
        }
    }

    Component.onCompleted: activate(initialSection, initialGame)
    Component.onDestruction: deactivate()

    implicitWidth: Math.min(1360, Math.round((hubState.screen?.width ?? 1920) * 0.72))
    implicitHeight: Math.min(880, Math.round((hubState.screen?.height ?? 1080) * 0.78))

    Behavior on blobColour {
        CAnim {}
    }

    // Refresh library silently while Game Hub is open
    Timer {
        running: root._active && root.visible && root.Exposure.exposed && ShellState.desktopSeen
        repeat: true
        interval: 10000
        onTriggered: Games.check()
    }

    TapHandler {
        gesturePolicy: TapHandler.DragThreshold
        grabPermissions: PointerHandler.ApprovesTakeOverByAnything
        onTapped: root.focus = true
    }

    TapHandler {
        acceptedButtons: Qt.BackButton
        onTapped: Qt.callLater(() => root.hubState.back())
    }

    TapHandler {
        acceptedButtons: Qt.ForwardButton
        onTapped: Qt.callLater(() => root.hubState.forward())
    }

    Shortcut {
        sequences: [StandardKey.Back, "Alt+Left"]
        context: Qt.WindowShortcut
        onActivated: root.hubState.back()
    }

    Shortcut {
        sequences: [StandardKey.Forward, "Alt+Right"]
        context: Qt.WindowShortcut
        onActivated: root.hubState.forward()
    }

    // Nexus Blob background framing sidebar + curved content surface
    BlobGroup {
        id: blobGroup

        smoothing: root.Tokens.rounding.medium
        color: root.blobColour
    }

    BlobInvertedRect {
        anchors.fill: parent
        group: blobGroup
        opacity: root.blobColour.a
        radius: Tokens.rounding.large

        borderLeft: navPane.width + navPane.anchors.margins * 2
        borderRight: Tokens.padding.medium
        borderTop: Tokens.padding.medium
        borderBottom: Tokens.padding.medium
    }

    // On true black the frame is as black as the page: a line parts the sidebar from it
    Rectangle {
        visible: Colours.black
        x: navPane.x + navPane.width + navPane.anchors.margins
        y: Tokens.padding.large
        width: 1
        height: parent.height - Tokens.padding.large * 2
        color: Qt.alpha(Colours.palette.m3outlineVariant, 0.55)
    }

    GameHubNavPane {
        id: navPane

        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.left: parent.left
        anchors.margins: Tokens.padding.large

        hubState: root.hubState
        width: Math.min(280, Math.max(230, Math.round(root.width * 0.24)))
    }

    // Main content host
    Item {
        id: contentHost

        readonly property string activeViewKey: root.hubState.selectedGame ? "detail" : root.hubState.section

        anchors.left: navPane.right
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.leftMargin: navPane.anchors.margins + anchors.margins
        anchors.margins: Tokens.padding.extraLarge
        clip: true

        Loader {
            anchors.fill: parent
            active: root._active && contentHost.activeViewKey === "library"
            visible: active
            sourceComponent: LibraryView {
                hubState: root.hubState
            }
        }

        Loader {
            anchors.fill: parent
            active: root._active && contentHost.activeViewKey === "repo-saves" && Games.repoInstalled
            visible: active
            sourceComponent: RepoSavesView {
                hubState: root.hubState
            }
        }

        Loader {
            anchors.fill: parent
            active: root._active && contentHost.activeViewKey === "detail"
            visible: active
            sourceComponent: GameDetailView {
                hubState: root.hubState
            }
        }

        Loader {
            anchors.fill: parent
            active: root._active && contentHost.activeViewKey === "system"
            visible: active
            sourceComponent: SystemGamingView {
                hubState: root.hubState
            }
        }

        Loader {
            anchors.fill: parent
            active: root._active && contentHost.activeViewKey === "graphics"
            visible: active
            sourceComponent: GraphicsView {
                hubState: root.hubState
            }
        }

        Loader {
            anchors.fill: parent
            active: root._active && contentHost.activeViewKey === "compat"
            visible: active
            sourceComponent: CompatView {
                hubState: root.hubState
            }
        }

        Loader {
            anchors.fill: parent
            active: root._active && contentHost.activeViewKey === "overlay"
            visible: active
            sourceComponent: OverlayView {
                hubState: root.hubState
            }
        }
    }

    // Polkit password prompt overlay inside Game Hub window
    Item {
        id: polkitHost

        readonly property bool shown: Polkit.active && Polkit.decided && Polkit.host === root

        anchors.fill: parent
        z: 10
        visible: opacity > 0
        opacity: shown ? 1 : 0

        Behavior on opacity {
            Anim {}
        }

        StyledRect {
            anchors.fill: parent
            radius: 0
            color: Qt.alpha(Colours.palette.m3scrim, 0.32)
        }

        MouseArea {
            anchors.fill: parent
            enabled: polkitHost.shown
            hoverEnabled: enabled
            onWheel: event => event.accepted = true
        }

        Loader {
            anchors.centerIn: parent
            active: polkitHost.shown
            sourceComponent: PolkitCard {
                scale: 0.92
                Component.onCompleted: {
                    scale = 1;
                    focusField();
                }

                Behavior on scale {
                    Anim {
                        type: Anim.DefaultSpatial
                    }
                }
            }
        }
    }
}
