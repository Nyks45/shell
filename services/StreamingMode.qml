pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import Caelestia.State
import qs.utils
import qs.services

Singleton {
    id: root

    readonly property bool active: RuntimeState.streamingMode
    property bool busy: false
    property bool hasChargeThresholds: false
    property bool _wasWallpaperPlaying: false
    readonly property string helper: `${Paths.libdir}/caelestia-streaming-mode`

    function enable(): void {
        if (busy)
            return;
        const cfg = GlobalConfig.general.streamingMode;
        const chargeLimit = String(cfg.chargeLimit);
        const disableBt = cfg.disableBluetooth ? "1" : "0";

        if (cfg.stopDesktop) {
            busy = true;
            Admin.run("streaming-mode", ["headless-on", chargeLimit, disableBt, String(cfg.autoSleepMinutes)], Tr.tr("Start headless streaming mode"), ok => {
                busy = false;
            });
            return;
        }

        busy = true;
        _wasWallpaperPlaying = PersistentState.wallpaperPlaying;
        Admin.run("streaming-mode", ["soft-on", chargeLimit, disableBt], Tr.tr("Enable streaming mode"), ok => {
            busy = false;
            if (ok) {
                if (_wasWallpaperPlaying)
                    PersistentState.wallpaperPlaying = false;
                RuntimeState.streamingMode = true;
                Toaster.toast(Tr.tr("Streaming mode enabled"), Tr.tr("Power Saver active, lid sleep inhibited, HolyArrs ready"), "cast");
            } else {
                _wasWallpaperPlaying = false;
            }
        });
    }

    function disable(): void {
        if (busy)
            return;
        busy = true;
        Admin.run("streaming-mode", ["off"], Tr.tr("Disable streaming mode"), ok => {
            busy = false;
            if (ok) {
                RuntimeState.streamingMode = false;
                if (_wasWallpaperPlaying) {
                    PersistentState.wallpaperPlaying = true;
                    _wasWallpaperPlaying = false;
                }
                Toaster.toast(Tr.tr("Streaming mode disabled"), Tr.tr("Normal power and device settings restored"), "cast");
            }
        });
    }

    function toggle(): void {
        if (active)
            disable();
        else
            enable();
    }

    Process {
        id: statusProc

        running: true
        command: [root.helper, "status"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const parsed = JSON.parse(text.trim());
                    RuntimeState.streamingMode = Boolean(parsed.active);
                } catch (e) {}
            }
        }
    }

    Process {
        id: chargeCheckProc

        running: true
        command: ["test", "-e", "/sys/devices/platform/huawei-wmi/charge_control_thresholds"]
        onExited: code => {
            root.hasChargeThresholds = (code === 0);
        }
    }

    IpcHandler {
        function isEnabled(): bool {
            return root.active;
        }

        function toggle(): void {
            root.toggle();
        }

        function enable(): void {
            root.enable();
        }

        function disable(): void {
            root.disable();
        }

        target: "streamingMode"
    }
}
