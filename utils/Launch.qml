pragma Singleton

import Quickshell
import Caelestia.Config

// Starts apps at ordinary priority and each in its own systemd scope (assets/caelestia-launch)
Singleton {
    id: root

    function app(entry: DesktopEntry): void {
        command(entry.id, entry.runInTerminal ? [...GlobalConfig.general.apps.terminal, `${Quickshell.shellDir}/assets/wrap_term_launch.sh`, ...entry.command] : [...entry.command], entry.workingDirectory);
    }

    function command(name: string, argv: list<string>, workingDirectory: string): void {
        Quickshell.execDetached({
            command: [`${Quickshell.shellDir}/assets/caelestia-launch`, name, ...argv],
            workingDirectory: workingDirectory ?? ""
        });
    }
}
