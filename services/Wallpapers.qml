pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia.Config
import Caelestia.Models
import qs.services
import qs.utils

Searcher {
    id: root

    readonly property string currentNamePath: `${Paths.state}/wallpaper/path.txt`
    readonly property list<string> smartArg: GlobalConfig.services.smartScheme ? [] : ["--no-smart"]
    readonly property string fallback: Quickshell.shellPath("assets/wallpaper.webp")

    property bool showPreview: false
    readonly property string current: showPreview ? previewPath : actualCurrent
    property string previewPath
    property string actualCurrent
    property bool previewColourLock
    property bool pendingPreviewClear
    // Defer the recursive wallpaper folder scan past Frame 0 unless searched earlier
    property bool scanReady: false

    function ensureScanned(): void {
        if (!scanReady)
            Qt.callLater(() => {
                scanReady = true;
            });
    }

    function transformSearch(search: string): string {
        ensureScanned();
        return search;
    }

    function getCategoryFor(w: FileSystemEntry): string {
        let category = w.parentDir.slice(Paths.wallsdir.length + 1);
        if (category.includes("/"))
            category = category.slice(0, category.indexOf("/"));
        return category;
    }

    // Picking a normal wallpaper turns a live one off (and shows Caelestia's again)
    function setRandom(): void {
        LiveWallpaper.useStatic();
        Quickshell.execDetached(["caelestia", "wallpaper", "-r", ...smartArg]);
    }

    function setWallpaper(path: string): void {
        LiveWallpaper.useStatic();
        actualCurrent = path;
        Quickshell.execDetached(["caelestia", "wallpaper", "-f", path, ...smartArg]);
    }

    function preview(path: string): void {
        previewPath = path;
        showPreview = true;

        if (Colours.scheme === "dynamic" && !getPreviewColoursProc.running)
            getPreviewColoursProc.start();
    }

    function stopPreview(): void {
        showPreview = false;
        if (previewColourLock)
            pendingPreviewClear = true;
        else
            Colours.showPreview = false;
    }

    onPreviewColourLockChanged: {
        if (!previewColourLock && pendingPreviewClear)
            Colours.showPreview = false;
    }

    list: wallpapers.entries
    key: "relativePath"
    useFuzzy: GlobalConfig.launcher.useFuzzy.wallpapers
    extraOpts: useFuzzy ? ({}) : ({
            forward: false
        })

    IpcHandler {
        function get(): string {
            return root.actualCurrent;
        }

        function set(path: string): void {
            root.setWallpaper(path);
        }

        function list(): string {
            root.ensureScanned();
            return root.list.map(w => w.path).join("\n");
        }

        target: "wallpaper"
    }

    // The file is emptied for a moment while the CLI writes a new choice: only what is still missing after
    // another look is replaced by the built-in wallpaper
    Timer {
        id: lookAgain

        property bool looked

        interval: 300
        onTriggered: currentFile.reload()
    }

    function noWallpaper(): void {
        if (!lookAgain.looked) {
            lookAgain.looked = true;
            lookAgain.start();
            return;
        }
        root.actualCurrent = root.fallback;
        root.previewColourLock = false;
        Quickshell.execDetached(["caelestia", "wallpaper", "-f", root.fallback, ...root.smartArg]);
    }

    FileView {
        id: currentFile

        path: root.currentNamePath
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: {
            const wall = text().trim();
            if (!wall) {
                root.noWallpaper();
                return;
            }
            lookAgain.looked = false;
            lookAgain.stop();
            root.actualCurrent = wall;
            root.previewColourLock = false;
        }
        onLoadFailed: root.noWallpaper()
    }

    FileSystemModel {
        id: wallpapers

        recursive: true
        path: root.scanReady ? Paths.wallsdir : ""
        filter: FileSystemModel.Images | FileSystemModel.Videos
    }

    Process {
        id: getPreviewColoursProc

        property string asked

        function start(): void {
            asked = root.previewPath;
            command = ["caelestia", "wallpaper", "-p", asked, ...root.smartArg];
            running = true;
        }

        stdout: StdioCollector {
            onStreamFinished: {
                // (looked at another one meanwhile, or left the picker)
                if (!root.showPreview || getPreviewColoursProc.asked !== root.previewPath)
                    return;
                Colours.load(text, true);
                Colours.showPreview = true;
            }
        }
        onExited: {
            if (root.showPreview && asked !== root.previewPath)
                Qt.callLater(start);
        }
    }
}
