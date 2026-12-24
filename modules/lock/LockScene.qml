pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Caelestia.Config
import Caelestia.Services
import qs.services
import qs.utils
import "Curves.js" as Curves

FocusScope {
    id: root

    required property Pam pam
    required property var screen
    property bool bootLock: false

    signal unlocked()
    signal firstFrameDrawn()
    signal bootLoadingFinished()

    property bool bootLoading: bootLock
    property bool bootMinElapsed: false
    property bool pendingWake: false
    property bool active: false
    property bool closing: false
    property bool unlockEmitted: false
    property bool firstFrameSent: false
    property real openT: 0
    property real closeT: 0
    property real modeT: 0
    property real shakeX: 0
    property real seconds: 0

    // Left alone for a while, the lock screen rests: the backdrop goes black (its video and blur
    // stop with it), everything else dims, and it all stands still but for a glide on once a
    // minute, so no pixel stays lit and nothing is drawn in between. Any input brings it back.
    readonly property bool restful: Laptop.saved.lockRest ?? true
    property bool resting: false
    property real rest: 0
    readonly property bool still: resting && rest === 1

    onRestingChanged: {
        if (resting && active)
            active = false;
        // (set before it starts: a Behavior would wake with the slow going's duration)
        restAnim.stop();
        restAnim.to = resting ? 1 : 0;
        restAnim.duration = resting ? 5000 : 350;
        restAnim.easing.type = resting ? Easing.InOutSine : Easing.OutCubic;
        restAnim.start();
    }

    NumberAnimation {
        id: restAnim

        target: root
        property: "rest"
    }

    Timer {
        id: restTimer

        interval: (Laptop.saved.lockRestAfter ?? 30) * 1000
        running: root.restful && root.visible && !root.resting && !root.bootLoading && !root.closing && root.pam.buffer.length === 0 && !root.pam.passwd.active && !root.pam.howdy.active
        onTriggered: root.resting = true
    }

    NumberAnimation {
        id: glide

        target: root
        property: "seconds"
        duration: 4000
        easing.type: Easing.InOutSine
    }

    Timer {
        interval: 60000
        running: root.still && !ShellState.dpmsOff
        repeat: true
        onTriggered: {
            glide.to = root.seconds + 5;
            glide.restart();
        }
    }

    HoverHandler {
        property point at

        onPointChanged: {
            // (it also fires as things move under a still pointer)
            const p = point.position;
            if (Math.abs(p.x - at.x) + Math.abs(p.y - at.y) <= 3)
                return;
            at = p;
            root.unrest();
        }
    }

    // A finger on a button of this screen counts too (the button takes the press itself)
    PointHandler {
        onActiveChanged: root.unrest()
    }

    // Letters without an Enter (a key leaned on, a thought given up): gone after a while, or they'd
    // spoil the next password and the screen would never rest
    Timer {
        id: strayTimer

        interval: 15000
        running: root.pam.buffer.length > 0 && !root.pam.passwd.active && !root.closing
        onTriggered: root.pam.buffer = ""
    }

    Connections {
        function onBufferChanged(): void {
            if (strayTimer.running)
                strayTimer.restart();
        }

        target: root.pam
    }

    function unrest(): void {
        resting = false;
        if (idleTimer.running)
            idleTimer.restart();
        if (restTimer.running)
            restTimer.restart();
    }

    readonly property real o: openT * LockTheme.lock.openDuration
    readonly property real c: closeT * LockTheme.lock.closeDuration
    readonly property real m: modeT * LockTheme.lock.modeDuration
    readonly property real unit: Math.max(0.65, Math.min(1.5, Math.min(width / 1920, height / 1080)))
    readonly property real cx: width / 2
    readonly property real cy: height * LockTheme.lock.centerHeight
    readonly property real phase: seconds * Math.PI * 2 / LockTheme.lock.orbitPeriod - Math.PI / 2
    readonly property real radiusX: width * LockTheme.lock.orbitX
    readonly property real radiusY: height * LockTheme.lock.orbitY
    readonly property real innerPhase: -seconds * Math.PI * 2 / LockTheme.lock.innerPeriod + Math.PI / 2
    readonly property real innerX: width * LockTheme.lock.innerOrbitX
    readonly property real innerY: height * LockTheme.lock.innerOrbitY

    readonly property var missedList: {
        if (Config.lock.hideNotifs)
            return [];
        const groups = new Map();
        for (const n of Notifs.notClosed) {
            const name = n.appName || "Notification";
            if (!groups.has(name)) {
                const isCaelestia = name.toLowerCase() === "caelestia";
                const hasExplicitGlyph = Boolean(n.caelestiaIcon || n.hints?.["x-caelestia-icon"]);
                const img = n.image || "";
                const photoUrl = (img && !img.startsWith("image://icon/")) ? Qt.resolvedUrl(img).toString() : "";
                let appIconUrl = "";
                if (!photoUrl && !isCaelestia && !hasExplicitGlyph) {
                    if (img && img.startsWith("image://icon/"))
                        appIconUrl = img;
                    else if (n.appIcon)
                        appIconUrl = Quickshell.iconPath(n.appIcon, true);
                    else
                        appIconUrl = Icons.getAppIcon(name, true);
                }
                const glyph = (!photoUrl && !appIconUrl) ? String(n.materialIcon || "") : "";
                groups.set(name, {
                    name: name,
                    count: 1,
                    summary: n.summary || "",
                    photo: photoUrl,
                    appIcon: appIconUrl,
                    glyph: glyph
                });
            } else {
                const g = groups.get(name);
                g.count += 1;
                if (n.summary && !g.summary)
                    g.summary = n.summary;
            }
        }
        return Array.from(groups.values()).slice(0, LockTheme.lock.maxNotifications);
    }

    readonly property var activePlayer: Players.active
    readonly property bool mediaPlaying: activePlayer?.isPlaying ?? false
    readonly property int musicSlots: activePlayer ? 1 : 0
    readonly property int total: 1 + musicSlots + notes.count
    readonly property bool weatherOn: Weather.cc !== null
    readonly property bool batteryOn: true
    readonly property int innerTotal: (weatherOn ? 1 : 0) + 1 + (batteryOn ? 1 : 0)
    readonly property int moonIndex: weatherOn ? 1 : 0

    readonly property real activeClock: LockTheme.lock.activeClockSize * unit
    readonly property real musicX: cx - activeClock / 2 - LockTheme.lock.sideGap * unit - LockTheme.lock.activeMusicWidth * unit / 2
    readonly property real notificationX: cx + activeClock / 2 + LockTheme.lock.sideGap * unit + LockTheme.lock.activeNotificationWidth * unit / 2
    readonly property real rowY: cy - activeClock / 2 - LockTheme.lock.rowOffset * unit
    readonly property real inputY: cy + activeClock / 2 + (LockTheme.lock.inputGap + LockTheme.lock.inputHeight / 2) * unit
    // Login session row (session picker + power) below the stats grid: same 44 + 10 as LockStats
    readonly property real statsFullHeight: LockTheme.lock.statsHeight + (GlobalConfig.lock.enableSessionControls ? 54 : 0)
    readonly property real statsY: inputY + (LockTheme.lock.inputHeight / 2 + LockTheme.lock.statsGap + statsFullHeight / 2) * unit

    readonly property real bass: {
        const v = Audio.cava.values;
        if (!v || v.length === 0)
            return 0;
        const limit = Math.min(8, v.length);
        let sum = 0;
        for (let i = 0; i < limit; i++)
            sum += v[i] ?? 0;
        return Math.min(1, sum / limit * 1.8);
    }
    property real pulse: mediaPlaying && !active && !resting ? bass : 0

    readonly property var bandLevels: {
        if (!mediaPlaying || active || resting)
            return [];
        const v = Audio.cava.values;
        if (!v || v.length < 10)
            return [];
        const per = v.length / 10;
        const out = [];
        for (let b = 0; b < 10; b++) {
            let sum = 0;
            let n = 0;
            for (let i = Math.floor(b * per); i < Math.floor((b + 1) * per) && i < v.length; i++) {
                sum += v[i];
                n++;
            }
            const level = n > 0 ? sum / n : 0;
            out.push(Math.min(1, level * 1.3));
        }
        return out;
    }

    Behavior on pulse {
        NumberAnimation {
            duration: 70
        }
    }

    readonly property real holeBase: (1 + 0.25 * (Curves.outCubic(Curves.phase(m, 0, 260)) - Curves.outCubic(Curves.phase(m, 260, 260))))
        * (1 - Curves.inQuad(Curves.phase(m, 180, 320)))

    readonly property real holeScale: {
        if (closing) {
            const grow = modeT > 0 ? Curves.outBack(Curves.phase(c, 180, 350), LockTheme.lock.centerOvershoot) : 0;
            return Math.max(holeBase, grow) * (1 - Curves.inBack(Curves.phase(c, 1000, 420), LockTheme.lock.foldOvershoot));
        }
        // At boot the hole is there from the first frame: the boot splash under it
        // (extras/boot-splash) shows the same hole in the same place
        if (bootLoading)
            return 1;
        const pop = Curves.outBack(Curves.phase(o, 0, 350), LockTheme.lock.centerOvershoot);
        const bump = bootLock ? 0 : Curves.outCubic(Curves.phase(o, 820, 260)) - Curves.outCubic(Curves.phase(o, 1080, 320));
        return pop * (1 + 0.25 * bump) * holeBase;
    }

    readonly property real holeBoost: {
        if (closing)
            return 0.25 + 1.55 * Curves.inQuad(Curves.phase(c, 0, 500));
        if (bootLoading)
            return 0.45 + 0.4 * Curves.inQuad(Curves.phase(o, 0, 750));
        if (o < 900)
            return Curves.inQuad(Curves.phase(o, 0, 900));
        return 1 - 0.75 * Curves.outQuint(Curves.phase(o, 960, 700));
    }

    readonly property real iconOpacity: closing
        ? (modeT > 0 ? Curves.phase(c, 180, 150) : 1) * (1 - Curves.phase(c, 1000, 250))
        : (bootLoading ? 1 : Curves.phase(o, 0, 200))

    readonly property real contentOpacity: closing
        ? 1 - Curves.inQuad(Curves.phase(c, 0, 100))
        : Curves.outCubic(Curves.phase(o, 1150, 140))

    readonly property real cloudSpread: closing
        ? 1 - Curves.inQuad(Curves.phase(c, 180, 900))
        : Curves.outQuint(Curves.phase(o, 1000, 2400))

    readonly property real inputT: Curves.outBack(Curves.phase(m, 560, 300), LockTheme.lock.wingOvershoot)

    ServiceRef {
        service: root.visible && root.mediaPlaying && !root.active && !root.resting && !ShellState.dpmsOff ? Audio.cava : null
    }

    function wing(openDelay: real, closeDelay: real): real {
        if (closing)
            return 1 - Curves.inQuad(Curves.phase(c, closeDelay, 300));
        return Curves.outBack(Curves.phase(o, 1080 + openDelay, 250), LockTheme.lock.wingOvershoot);
    }

    function settle(delay: real): real {
        return Curves.outBack(Curves.phase(m, 260 + delay, 380), LockTheme.lock.wingOvershoot);
    }

    function openMs(): int {
        return Math.round(LockTheme.lock.openDuration * LockTheme.anim.scale);
    }

    function closeMs(): int {
        return Math.round(LockTheme.lock.closeDuration * LockTheme.anim.scale);
    }

    function finishBootLoading(): void {
        if (!bootLoading)
            return;
        bootLoading = false;
        bootLoadingFinished();
        bootIntroAnim.stop();
        bootMinTimer.stop();
        bootFallbackTimer.stop();
        openAnim.from = openT;
        openAnim.to = 1;
        openAnim.duration = Math.max(400, Math.round(openMs() * Math.max(0.1, 1 - openT)));
        openAnim.restart();
    }

    function wake(): void {
        unrest();
        idleTimer.restart();
        if (closing)
            return;
        if (bootLoading) {
            pendingWake = true;
            finishBootLoading();
            return;
        }
        if (!active && openT > 0.4)
            active = true;
        else if (!active)
            pendingWake = true; // (still opening)
    }

    // Back at the laptop: look for your face without a key or touch first
    Connections {
        function onCameBack(): void {
            if (!GlobalConfig.lock.triggerHowdyOnWake || root.closing)
                return;
            if (!root.active)
                root.wake(); // (starts it)
            else if (root.pam.buffer.length === 0 && !root.pam.passwd.active)
                root.pam.howdy.requestStart();
        }

        target: ShellState
    }

    function startUnlock(): void {
        unrest();
        if (closing)
            return;
        closing = true;
        if (bootLoading) {
            bootLoading = false;
            bootLoadingFinished();
        }
        pendingWake = false;
        unlockEmitted = false;
        bootIntroAnim.stop();
        openAnim.stop();
        bootMinTimer.stop();
        bootFallbackTimer.stop();
        root.openT = 1;
        pam.clearTransientState();
        pam.buffer = "";
        closeAnim.restart();
    }

    function emitUnlocked(): void {
        if (unlockEmitted)
            return;
        unlockEmitted = true;
        unlocked();
    }

    function handleKey(event: KeyEvent): void {
        if (event.isAutoRepeat && event.key !== Qt.Key_Backspace)
            return;
        // Enter, Esc or Super: straight to the desktop. (Not letters: the face may have been quicker than
        // the rest of a password being typed, and that would go to the window there)
        if (closing) {
            if ([Qt.Key_Return, Qt.Key_Enter, Qt.Key_Escape, Qt.Key_Meta, Qt.Key_Super_L, Qt.Key_Super_R].includes(event.key))
                emitUnlocked();
            return;
        }

        const isPrintable = /^[^\x00-\x20\x7F-\x9F]+$/.test(event.text);

        if (bootLoading || !active) {
            wake();
            // (F10 too: the camera)
            if (isPrintable || event.key === Qt.Key_WebCam) {
                pam.handleKey(event);
            } else if (event.key === Qt.Key_Space || event.key === Qt.Key_Return || event.key === Qt.Key_Enter || event.key === Qt.Key_Escape) {
                event.accepted = true;
            }
            return;
        }

        idleTimer.restart();
        unrest();
        if (event.key === Qt.Key_Escape) {
            if (pam.buffer.length > 0)
                pam.buffer = "";
            else
                active = false;
            event.accepted = true;
            return;
        }
        pam.handleKey(event);
    }

    function syncNotes(): void {
        const want = missedList;
        for (let i = notes.count - 1; i >= 0; i--) {
            const name = notes.get(i).name;
            if (!want.some(a => a.name === name))
                notes.remove(i);
        }
        want.forEach((a, i) => {
            let at = -1;
            for (let j = 0; j < notes.count; j++) {
                if (notes.get(j).name === a.name)
                    at = j;
            }
            if (at < 0) {
                notes.insert(Math.min(i, notes.count), a);
            } else {
                notes.set(at, a);
                if (at !== i)
                    notes.move(at, i, 1);
            }
        });
    }

    focus: true

    Keys.onPressed: event => handleKey(event)

    onMissedListChanged: syncNotes()

    onOpenTChanged: {
        if (pendingWake && !bootLoading && openT > 0.4) {
            pendingWake = false;
            wake();
        }
    }

    onCloseTChanged: {
        if (closing && !unlockEmitted && closeT >= 0.95 && holeScale <= 0.02)
            emitUnlocked();
    }

    onActiveChanged: {
        modeAnim.stop();
        modeAnim.to = active ? 1 : 0;
        modeAnim.duration = Math.max(1, Math.round(LockTheme.lock.modeDuration * LockTheme.anim.scale * Math.abs(modeAnim.to - modeT)));
        modeAnim.start();
        if (active && GlobalConfig.lock.triggerHowdyOnWake)
            pam.howdy.requestStart();
    }

    Component.onCompleted: {
        if (!Weather.cc)
            Weather.reload();
        syncNotes();
        forceActiveFocus();
        if (bootLock) {
            bootLoading = true;
            bootMinTimer.start();
            bootFallbackTimer.start();
        } else {
            openAnim.start();
        }
    }

    ListModel {
        id: notes
    }

    FrameAnimation {
        running: root.visible && !ShellState.dpmsOff && !root.still
        onTriggered: root.seconds += frameTime
    }

    FrameAnimation {
        running: root.bootLock && !root.firstFrameSent
        onTriggered: {
            // The intro starts with the first frame on screen, not while the scene still loads
            // (its clock then ran ahead and the first frames jumped)
            root.firstFrameSent = true;
            if (root.bootLoading)
                bootIntroAnim.start();
            root.firstFrameDrawn();
        }
    }

    Timer {
        id: bootMinTimer

        interval: LockTheme.lock.bootLoadingMinMs
        onTriggered: {
            root.bootMinElapsed = true;
            if (LiveStartFrame.ready || !LiveStartFrame.showing)
                root.finishBootLoading();
        }
    }

    Timer {
        id: bootFallbackTimer

        interval: 2200
        onTriggered: root.finishBootLoading()
    }

    Connections {
        target: LiveStartFrame
        function onReadyChanged(): void {
            if (LiveStartFrame.ready && root.bootLoading && root.bootMinElapsed)
                root.finishBootLoading();
        }
    }

    Timer {
        id: idleTimer

        interval: LockTheme.lock.idleTimeout
        running: root.active && root.pam.buffer.length === 0 && !root.pam.passwd.active && !root.pam.howdy.active && !root.closing
        onTriggered: {
            if (root.pam.buffer.length === 0 && !root.pam.passwd.active && !root.pam.howdy.active && !root.closing)
                root.active = false;
        }
    }

    NumberAnimation {
        id: bootIntroAnim

        target: root
        property: "openT"
        from: 0
        to: 0.28
        duration: Math.round(0.28 * root.openMs())
        easing.type: Easing.Linear
    }

    NumberAnimation {
        id: openAnim

        target: root
        property: "openT"
        from: 0
        to: 1
        duration: root.openMs()
        easing.type: Easing.Linear
    }

    NumberAnimation {
        id: modeAnim

        target: root
        property: "modeT"
        easing.type: Easing.Linear
    }

    NumberAnimation {
        id: closeAnim

        target: root
        property: "closeT"
        from: 0
        to: 1
        duration: root.closeMs()
        easing.type: Easing.Linear
        onFinished: root.emitUnlocked()
    }

    SequentialAnimation {
        id: shakeAnim

        NumberAnimation { target: root; property: "shakeX"; to: -10; duration: 55 }
        NumberAnimation { target: root; property: "shakeX"; to: 9; duration: 70 }
        NumberAnimation { target: root; property: "shakeX"; to: -6; duration: 70 }
        NumberAnimation { target: root; property: "shakeX"; to: 3; duration: 70 }
        NumberAnimation { target: root; property: "shakeX"; to: 0; duration: 60 }
    }

    Connections {
        target: root.pam

        function onFlashMsg(): void {
            shakeAnim.restart();
            centralClock.triggerErrorFlash();
            if (!root.active && !root.closing)
                root.wake();
        }
    }

    Rectangle {
        anchors.fill: parent
        color: "black"
        visible: root.rest > 0
    }

    LockBackdrop {
        anchors.fill: parent
        opacity: 1 - root.rest
        visible: opacity > 0
        screen: root.screen
        openT: root.openT
        closeT: root.closeT
        modeT: root.modeT
        closing: root.closing
        bootLock: root.bootLock
    }

    LockStars {
        anchors.fill: parent
        visible: root.rest < 1
        opacity: (1 - root.rest) * (root.closing
            ? 1 - Curves.inQuad(Curves.phase(root.c, 250, 750))
            : (root.bootLock ? 1 : Math.min(1, root.openT * 2.5)))
    }

    LockClouds {
        anchors.fill: parent
        opacity: 1 - root.rest
        visible: root.rest < 1
        spread: root.cloudSpread
    }

    BlackHole {
        x: root.cx - width / 2
        y: root.cy - height / 2
        width: LockTheme.lock.holeSize * root.unit
        height: width
        scale: Math.max(0, root.holeScale) * (1 + LockTheme.lock.holePulse * root.pulse)
        boost: root.holeBoost
        pulse: root.pulse
        bootLoading: root.bootLoading
        levels: root.bandLevels
        iconOpacity: root.iconOpacity
        opacity: 1 - root.rest
        visible: root.holeScale > 0.002 && root.rest < 1
    }

    OrbitSlot {
        centerX: root.cx
        centerY: root.cy
        radiusX: root.radiusX
        radiusY: root.radiusY
        phase: root.phase
        seconds: root.seconds
        slotIndex: 0
        total: root.total
        reveal: root.wing(0, 0)
        settle: root.settle(0)
        idleWidth: LockTheme.lock.clockSize * root.unit
        idleHeight: idleWidth
        layoutWidth: root.activeClock
        layoutHeight: layoutWidth
        layoutX: root.cx + root.shakeX * 0.6
        layoutY: root.cy

        LockClock {
            id: centralClock

            anchors.fill: parent
            still: root.still
        }
    }

    OrbitSlot {
        centerX: root.cx
        centerY: root.cy
        radiusX: root.radiusX
        radiusY: root.radiusY
        phase: root.phase
        seconds: root.seconds
        slotIndex: 1
        total: root.total
        reveal: root.activePlayer ? root.wing(60, 40) : 0
        settle: root.settle(60)
        idleWidth: LockTheme.lock.musicWidth * root.unit
        idleHeight: LockTheme.lock.musicHeight * root.unit
        layoutWidth: LockTheme.lock.activeMusicWidth * root.unit
        layoutHeight: LockTheme.lock.activeMusicHeight * root.unit
        layoutX: root.musicX
        layoutY: root.cy

        LockMusic {
            anchors.fill: parent
            still: root.still
            morph: root.settle(60)
        }
    }

    Repeater {
        model: notes

        OrbitSlot {
            id: note

            required property int index
            required property string name
            required property int count
            required property string summary
            required property string photo
            required property string appIcon
            required property string glyph

            centerX: root.cx
            centerY: root.cy
            radiusX: root.radiusX
            radiusY: root.radiusY
            phase: root.phase
            seconds: root.seconds
            slotIndex: 1 + root.musicSlots + index
            total: root.total
            reveal: root.wing(120 + index * 60, 80 + index * 40)
            settle: root.settle(120 + index * 60)
            idleWidth: LockTheme.lock.notificationWidth * root.unit
            idleHeight: LockTheme.lock.notificationHeight * root.unit
            layoutWidth: LockTheme.lock.activeNotificationWidth * root.unit
            layoutHeight: LockTheme.lock.activeNotificationHeight * root.unit
            layoutX: root.notificationX
            layoutY: root.cy + (index - (notes.count - 1) / 2) * (LockTheme.lock.activeNotificationHeight + LockTheme.lock.notificationGap) * root.unit

            Component.onCompleted: {
                if (root.openT > 0.7 && !root.closing)
                    arriveNow();
            }

            LockNotification {
                anchors.fill: parent
                name: note.name
                count: note.count
                summary: note.summary
                photo: note.photo
                appIcon: note.appIcon
                glyph: note.glyph
                unit: root.unit
                morph: root.settle(120 + note.index * 60)
            }
        }
    }

    OrbitSlot {
        centerX: root.cx
        centerY: root.cy
        radiusX: root.innerX
        radiusY: root.innerY
        phase: root.innerPhase
        seconds: root.seconds
        slotIndex: 0
        total: root.innerTotal
        reveal: root.weatherOn ? root.wing(180, 120) : 0
        settle: root.settle(200)
        idleWidth: LockTheme.lock.planetSize * root.unit
        idleHeight: idleWidth
        layoutWidth: 92 * root.unit
        layoutHeight: layoutWidth
        layoutX: root.cx + (0 - (root.innerTotal - 1) / 2) * LockTheme.lock.rowSpacing * root.unit
        layoutY: root.rowY

        LockWeather {
            anchors.fill: parent
            still: root.still
        }
    }

    OrbitSlot {
        centerX: root.cx
        centerY: root.cy
        radiusX: root.innerX
        radiusY: root.innerY
        phase: root.innerPhase
        seconds: root.seconds
        slotIndex: root.moonIndex
        total: root.innerTotal
        reveal: root.wing(240, 160)
        settle: root.settle(240)
        idleWidth: LockTheme.lock.moonSize * root.unit
        idleHeight: idleWidth + 24
        layoutWidth: 80 * root.unit
        layoutHeight: layoutWidth + 24
        layoutX: root.cx + (root.moonIndex - (root.innerTotal - 1) / 2) * LockTheme.lock.rowSpacing * root.unit
        layoutY: root.rowY + 12

        LockMoon {
            anchors.fill: parent
        }
    }

    OrbitSlot {
        centerX: root.cx
        centerY: root.cy
        radiusX: root.innerX
        radiusY: root.innerY
        phase: root.innerPhase
        seconds: root.seconds
        slotIndex: root.moonIndex + 1
        total: root.innerTotal
        reveal: root.batteryOn ? root.wing(300, 200) : 0
        settle: root.settle(280)
        idleWidth: LockTheme.lock.batterySize * root.unit
        idleHeight: idleWidth
        layoutWidth: 80 * root.unit
        layoutHeight: layoutWidth
        layoutX: root.cx + (root.moonIndex + 1 - (root.innerTotal - 1) / 2) * LockTheme.lock.rowSpacing * root.unit
        layoutY: root.rowY

        LockBattery {
            anchors.fill: parent
        }
    }

    SpiralSlot {
        originX: root.cx
        originY: root.cy
        targetX: root.cx + root.shakeX
        targetY: root.inputY
        reveal: Math.min(root.inputT, root.closing ? 1 - Curves.inQuad(Curves.phase(root.c, 0, 300)) : 1)
        width: LockTheme.lock.inputWidth * root.unit
        height: LockTheme.lock.inputHeight * root.unit

        LockInput {
            anchors.fill: parent
            pam: root.pam
            unlocking: root.closing
        }
    }

    Item {
        readonly property real shownT: Math.min(
            Curves.outCubic(Curves.phase(root.m, 660, 420)),
            root.closing ? 1 - Curves.inQuad(Curves.phase(root.c, 60, 300)) : 1
        )

        x: root.cx - width / 2
        y: root.statsY - height / 2 + (1 - shownT) * 28 * root.unit
        width: LockTheme.lock.statsWidth * root.unit
        height: root.statsFullHeight * root.unit
        opacity: shownT
        visible: opacity > 0

        LockStats {
            anchors.fill: parent
        }
    }

    // (over everything: the resting dimness)
    Rectangle {
        anchors.fill: parent
        z: 100
        color: "black"
        opacity: 0.5 * root.rest
        visible: opacity > 0
    }

    MouseArea {
        anchors.fill: parent
        z: root.closing ? 101 : -1
        onPressed: {
            // (a click or tap while it opens: the desktop at once)
            if (root.closing) {
                root.emitUnlocked();
                return;
            }
            root.forceActiveFocus();
            // (awake already: a tap looks for your face again)
            if (root.active && !root.closing && root.pam.buffer.length === 0 && !root.pam.passwd.active)
                root.pam.howdy.requestStart();
            root.wake();
        }
    }
}
