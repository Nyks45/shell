pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import qs.services
import qs.utils

// The login keyring (saved passwords) after an unlock by face: no password was typed that
// could open it, so apps asked for it. Its password can be kept, sealed by the security chip
// and readable for root only (assets/caelestia-keyring); modules/lock/Lock.qml opens it with that.
Singleton {
    id: root

    readonly property string helper: `${Paths.libdir}/caelestia-keyring`
    property bool possible
    property bool kept
    // Kept, but it didn't open the keyring the last time
    property bool stale

    function reload(): void {
        status.running = true;
    }

    // done(ok, output, cancelled)
    function remember(password: string, what: string, done: var): void {
        Admin.exec(["pkexec", helper, "remember"], what, (ok, output, cancelled) => {
            root.reload();
            done?.(ok, output, cancelled);
        }, password);
    }

    function forget(what: string): void {
        Admin.exec(["pkexec", helper, "forget"], what, () => root.reload());
    }

    Component.onCompleted: reload()

    Process {
        id: status

        command: [root.helper, "status"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const s = JSON.parse(text);
                    root.possible = s.possible;
                    root.kept = s.kept;
                    root.stale = s.stale;
                } catch (e) {
                    root.possible = false;
                }
            }
        }
    }
}
