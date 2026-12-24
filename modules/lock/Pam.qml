pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Services.Pam
import Caelestia.Config
import Caelestia.Services
import qs.services

Scope {
    id: root

    enum PamState {
        None,
        Error,
        MaxTries,
        Failed
    }

    required property WlSessionLock lock

    readonly property alias passwd: passwd
    readonly property alias fprint: fprint
    readonly property alias howdy: howdy

    property string lockMessage
    property int state
    property string buffer
    property string typedAhead

    // Face unlock would be on, but the camera is switched off (F10)
    readonly property bool cameraOff: GlobalConfig.lock.enableHowdy && howdy.available && Laptop.cameraPresent && !Laptop.cameraEnabled

    signal flashMsg

    function handleKey(event: KeyEvent): void {
        // F10 works here too: it turns the camera on, and face unlock starts
        if (event.key === Qt.Key_WebCam) {
            Laptop.toggleCamera();
            return;
        }

        // Typed while the last one is being checked: kept for the next try
        if (passwd.active) {
            if (event.key === Qt.Key_Backspace)
                typedAhead = event.modifiers & Qt.ControlModifier ? "" : typedAhead.slice(0, -1);
            else if (/^[^\x00-\x1F\x7F-\x9F]+$/.test(event.text))
                typedAhead += event.text;
            return;
        }

        // Enter with nothing typed: the camera looks (again), never an empty password. That counted as
        // a wrong one, and three of those lock the account for 10 minutes
        if ((event.key === Qt.Key_Enter || event.key === Qt.Key_Return) && buffer.length === 0) {
            if (howdy.canAttempt && !howdy.active)
                howdy.start();
            return;
        }

        if (state === Pam.MaxTries)
            return;

        // Abort howdy on pwd input
        // (also between two of its tries)
        howdy.abort();

        if (event.key === Qt.Key_Enter || event.key === Qt.Key_Return) {
            passwd.start();
        } else if (event.key === Qt.Key_Backspace) {
            if (event.modifiers & Qt.ControlModifier) {
                buffer = "";
            } else {
                buffer = buffer.slice(0, -1);
            }
        } else if (/^[^\x00-\x1F\x7F-\x9F]+$/.test(event.text)) {
            // Allow anything except control characters
            buffer += event.text;
        }
    }

    function restartFprint(): void {
        fprint.reset();
        if (fprint.canAttempt)
            fprint.start();
        else
            fprint.abort();
    }

    function clearTransientState(): void {
        for (const obj of [root, fprint, howdy])
            if (obj.state !== Pam.MaxTries)
                obj.state = Pam.None;
    }

    PamContext {
        id: passwd

        config: "passwd"
        configDirectory: Quickshell.shellPath("assets/pam.d")

        onMessageChanged: {
            if (message.startsWith("The account is locked"))
                root.lockMessage = message;
            else if (root.lockMessage && message.endsWith(" left to unlock)"))
                root.lockMessage += "\n" + message;
            const left = root.lockMessage.match(/(\d+) minutes? left/);
            if (left)
                lockedFor.interval = Number(left[1]) * 60000 + 30000;
            if (root.lockMessage)
                lockedFor.restart();
        }

        onResponseRequiredChanged: {
            if (!responseRequired)
                return;

            respond(root.buffer);
            root.buffer = "";
        }

        onCompleted: res => {
            if (res === PamResult.Success)
                return root.lock.unlock();

            root.clearTransientState();
            root.buffer = root.typedAhead;
            root.typedAhead = "";

            if (res === PamResult.Error)
                root.state = Pam.Error;
            else if (res === PamResult.MaxTries)
                root.state = Pam.MaxTries;
            else if (res === PamResult.Failed)
                root.state = Pam.Failed;

            root.flashMsg();
            pwdStateReset.restart();
        }
    }

    // The account is open again: so is the message
    Timer {
        id: lockedFor

        interval: 630000
        onTriggered: root.lockMessage = ""
    }

    Timer {
        id: pwdStateReset

        interval: 4000
        onTriggered: {
            if (root.state !== Pam.MaxTries)
                root.state = Pam.None;
        }
    }

    ManualPamContext {
        id: fprint

        config: "fprint"
        availCommand: ["sh", "-c", "fprintd-list $USER"]
        retryOnFail: true
        enabled: GlobalConfig.lock.enableFprint
        maxTries: GlobalConfig.lock.maxFprintTries
        onAvailProcExited: root.restartFprint()
    }

    ManualPamContext {
        id: howdy

        config: "howdy"
        availCommand: ["sh", "-c", "command -v howdy >/dev/null"]
        // (right after waking up the camera may not be there yet)
        retryOnFail: true
        rounds: true
        enabled: GlobalConfig.lock.enableHowdy && (!Laptop.cameraPresent || Laptop.cameraEnabled)
        maxTries: GlobalConfig.lock.maxHowdyTries
    }

    Connections {
        function onResumed(): void {
            if (GlobalConfig.lock.triggerHowdyOnWake)
                howdy.requestStart();
        }

        target: SessionManager
    }

    Connections {
        function onSecureChanged(): void {
            if (root.lock.secure) {
                Laptop.refresh();
                Hypr.extras.refreshDevices(); // (Caps Lock)
                fprint.checkAvailable();
                howdy.checkAvailable();
                fprint.reset();
                howdy.reset();
                root.buffer = "";
                root.typedAhead = "";
                root.state = Pam.None;
                root.lockMessage = "";
            }
        }

        function onUnlock(): void {
            fprint.abort();
            howdy.abort();
            passwd.abort();
        }

        target: root.lock
    }

    Connections {
        function onEnableFprintChanged(): void {
            root.restartFprint();
        }

        function onEnableHowdyChanged(): void {
            if (!GlobalConfig.lock.enableHowdy && howdy.active)
                howdy.abort();
        }

        target: GlobalConfig.lock
    }

    component ManualPamContext: Scope {
        id: ctx

        required property bool enabled
        required property int maxTries
        property alias config: pam.config
        property alias availCommand: availProc.command
        property bool retryOnFail
        property bool retryOnError: true
        // maxTries in one go, quietly, and every wake (or Enter, or a tap) is a new go: nobody
        // in front of the camera and a wrong face look the same here, so a bumped laptop would
        // use the tries up
        property bool rounds
        property bool pendingStart: false

        property bool available
        property int tries
        property int errorTries
        property int state
        readonly property bool canAttempt: available && enabled && root.lock.secure && tries < maxTries

        readonly property alias active: pam.active
        readonly property alias message: pam.message

        signal availProcExited(code: int)

        onEnabledChanged: {
            if (!enabled && active)
                abort();
            else if (enabled && rounds)
                Qt.callLater(requestStart); // (canAttempt follows a moment later)
        }

        function checkAvailable(): void {
            availProc.running = true;
        }

        function requestStart(): void {
            if (canAttempt && !active) {
                pendingStart = false;
                if (rounds)
                    tries = errorTries = 0;
                start();
            } else if (availProc.running && enabled && root.lock.secure && tries < maxTries) {
                pendingStart = true;
            }
        }

        function start(): void {
            pam.start();
        }

        function abort(): void {
            pendingStart = false;
            errorRetry.stop();
            pam.abort();
        }

        function reset(): void {
            pendingStart = false;
            errorRetry.stop();
            tries = 0;
            errorTries = 0;
            state = Pam.None;
        }

        PamContext {
            id: pam

            configDirectory: Quickshell.shellPath("assets/pam.d")

            onCompleted: res => {
                if (!ctx.available)
                    return;

                if (res === PamResult.Success)
                    return root.lock.unlock();

                root.clearTransientState();

                if (res === PamResult.Error) {
                    ctx.errorTries++;
                    abort();
                    if (ctx.retryOnError && ctx.errorTries < 5) {
                        errorRetry.restart();
                        if (ctx.rounds)
                            return;
                    }
                    ctx.state = Pam.Error;
                } else if (res === PamResult.MaxTries || res === PamResult.Failed) {
                    ctx.tries++;
                    if (ctx.rounds) {
                        if (ctx.tries < ctx.maxTries)
                            return start();
                        ctx.tries = 0;
                        ctx.state = Pam.Failed;
                    } else if (ctx.tries < ctx.maxTries) {
                        ctx.state = Pam.Failed;
                        if (ctx.retryOnFail)
                            start();
                    } else {
                        ctx.state = Pam.MaxTries;
                        abort();
                    }
                }

                root.flashMsg();
                stateReset.restart();
            }
        }

        Timer {
            id: errorRetry

            interval: 800
            onTriggered: pam.start()
        }

        Timer {
            id: stateReset

            interval: 4000
            onTriggered: {
                if (ctx.state !== Pam.MaxTries)
                    ctx.state = Pam.None;
                ctx.errorTries = 0;
            }
        }

        Process {
            id: availProc

            onExited: code => {
                ctx.available = code === 0;
                const wantStart = ctx.pendingStart;
                ctx.pendingStart = false;
                ctx.availProcExited(code);
                if (wantStart && ctx.canAttempt && !ctx.active)
                    ctx.start();
            }
        }
    }
}
