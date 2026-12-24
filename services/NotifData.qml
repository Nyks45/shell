pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Services.Notifications
import Caelestia
import Caelestia.Config
import Caelestia.I18n
import qs.services
import qs.utils

QtObject {
    id: notif

    property bool popup
    property bool closed
    property var locks: new Set()

    property date time: new Date()
    property int ageMins: 0
    readonly property string timeStr: {
        if (ageMins < 1)
            return Tr.tr("now");

        const h = Math.floor(ageMins / 60);
        const d = Math.floor(h / 24);

        if (d > 0)
            return Tr.trCtx("%1d", "abbreviated notification age, days").arg(d);
        if (h > 0)
            return Tr.trCtx("%1h", "abbreviated notification age, hours").arg(h);
        return Tr.trCtx("%1m", "abbreviated notification age, minutes").arg(ageMins);
    }

    readonly property Connections timeConn: Connections {
        function onMinuteDateChanged(): void {
            notif.updateTimeStr();
        }

        enabled: !notif.closed
        target: Time
    }

    property Notification notification
    property string notificationId
    property string summary
    property string body
    property string appIcon
    property string appName
    property string image
    property string caelestiaIcon: ""
    property var hints // Hints are not persisted across restarts
    readonly property string materialIcon: caelestiaIcon || String(hints?.["x-caelestia-icon"] ?? "") || Icons.getNotifIcon(summary, urgency)
    property real expireTimeout: GlobalConfig.notifs.defaultExpireTimeout
    property int urgency: NotificationUrgency.Normal
    property bool resident
    property bool hasActionIcons
    property list<var> actions

    function isFullscreen(): bool {
        const monitor = Hypr.focusedMonitor;
        const specialName = monitor?.lastIpcObject.specialWorkspace?.name;
        if (specialName) {
            const specialWs = Hypr.workspaces.values.find(ws => ws.name === specialName);
            return specialWs?.toplevels.values.some(t => t.lastIpcObject.fullscreen > 1) ?? false;
        }
        return monitor?.activeWorkspace?.toplevels.values.some(t => t.lastIpcObject.fullscreen > 1) ?? false;
    }

    // How long the popup stays: as the app asked, else the setting. Critical ones a minute, so they aren't
    // missed (the notification spec keeps them until dismissed; on an OLED panel nothing stays that long).
    function shownMs(): real {
        if (expireTimeout > 0)
            return expireTimeout;
        if (urgency === NotificationUrgency.Critical)
            return 60000;
        return isFullscreen() ? GlobalConfig.notifs.fullscreenExpireTimeout : GlobalConfig.notifs.defaultExpireTimeout;
    }

    readonly property Timer timer: Timer {
        running: notif.popup
        interval: notif.shownMs()
        onTriggered: {
            // Always expire if the active workspace has a fullscreen window
            if (GlobalConfig.notifs.expire || notif.isFullscreen())
                notif.popup = false;
        }
    }

    onPopupChanged: {
        if (popup) {
            timer.interval = shownMs();
            timer.restart();
        }
    }

    readonly property Connections conn: Connections {
        function onClosed(): void {
            notif.close();
        }

        function onSummaryChanged(): void {
            notif.summary = notif.notification.summary;
            Qt.callLater(notif.renew);
        }

        function onBodyChanged(): void {
            notif.body = notif.notification.body;
            Qt.callLater(notif.renew);
        }

        function onAppIconChanged(): void {
            notif.appIcon = notif.notification.appIcon;
        }

        function onAppNameChanged(): void {
            notif.appName = notif.notification.appName;
        }

        function onImageChanged(): void {
            // (what an update leaves out stays: the kept copy of the picture too)
            if (notif.notification.image || !notif.image.startsWith(Paths.notifimagecache))
                notif.image = notif.notification.image;
            notif.keepImage();
        }

        function onExpireTimeoutChanged(): void {
            notif.expireTimeout = notif.notification.expireTimeout;
            Qt.callLater(notif.restartTimer);
        }

        function onUrgencyChanged(): void {
            notif.urgency = notif.notification.urgency;
            Qt.callLater(notif.restartTimer);
        }

        function onResidentChanged(): void {
            notif.resident = notif.notification.resident;
        }

        function onHasActionIconsChanged(): void {
            notif.hasActionIcons = notif.notification.hasActionIcons;
        }

        function onActionsChanged(): void {
            notif.actions = (notif.notification.actions as Array).map(a => ({
                        identifier: a.identifier,
                        text: a.text,
                        invoke: () => a.invoke()
                    }));
        }

        function onHintsChanged(): void {
            notif.hints = notif.notification.hints;
            notif.caelestiaIcon = String(notif.notification.hints?.["x-caelestia-icon"] ?? "") || notif.caelestiaIcon;
        }

        target: notif.notification
    }

    // The app put a new text in place of the old one (a chat's next message): news like any other
    signal renewed

    function renew(): void {
        // (a progress bar's text changes all the time)
        if (closed || !notification || notification.hints?.value !== undefined)
            return;
        time = new Date();
        updateTimeStr();
        renewed();
    }

    function updateTimeStr(): void {
        const diff = Date.now() - time.getTime();
        ageMins = Math.floor(diff / 60000);
    }

    // The app's picture is only there as long as the app keeps it: a small copy of our own instead
    function keepImage(): void {
        const from = image;
        // (a file comes as an icon with a path, and is often a passing one)
        const file = from.startsWith("image://icon//") ? from.slice("image://icon/".length) : from.startsWith("/") ? from : "";
        if (!from || (!file && from.startsWith("image://icon/")) || from.startsWith(Paths.notifimagecache))
            return;
        const source = file ? "file://" + file.split("/").map(encodeURIComponent).join("/") : from;
        CUtils.keepPicture(source, TokenConfig.sizes.notifs.image * 2, Paths.notifimagecache, path => {
            // (another picture, or gone, meanwhile)
            if (!path || !notif || notif.closed || notif.image !== from) {
                if (path && !Notifs.list.some(n => n.image === path))
                    CUtils.deleteFile(Qt.resolvedUrl(path));
                return;
            }
            if (!CUtils.fileExists(path)) {
                notif.keepImage(); // (thrown away with another message that had the same one)
                return;
            }
            notif.dropPicture(path); // (an earlier one, when the app sent a new picture)
            notif.image = path;
        });
    }

    // Its time counts anew when the app changed how long it stays (not while a pointer holds it)
    function restartTimer(): void {
        if (closed || !popup || !timer.running)
            return;
        timer.interval = shownMs();
        timer.restart();
    }

    property string keptPicture

    // Faces and covers from messages don't stay on the disk after them
    function dropPicture(next: string): void {
        const old = keptPicture || (image.startsWith(Paths.notifimagecache) ? image : "");
        keptPicture = next;
        if (old && old !== next && !Notifs.list.some(n => n !== this && n.image === old))
            CUtils.deleteFile(Qt.resolvedUrl(old));
    }

    function lock(item: Item): void {
        locks.add(item);
    }

    function unlock(item: Item): void {
        locks.delete(item);
        if (closed)
            close();
    }

    function close(): void {
        closed = true;
        if (locks.size === 0 && Notifs.list.includes(this)) {
            Notifs.list = Notifs.list.filter(n => n !== this);
            dropPicture("");
            notification?.dismiss();
            destroy();
        }
    }

    Component.onCompleted: {
        updateTimeStr();
        if (!notification)
            return;

        notificationId = notification.id;
        summary = notification.summary;
        body = notification.body;
        appIcon = notification.appIcon;
        appName = notification.appName;
        image = notification.image;
        keepImage();
        expireTimeout = notification.expireTimeout;
        hints = notification.hints;
        caelestiaIcon = String(notification.hints?.["x-caelestia-icon"] ?? "") || caelestiaIcon;
        urgency = notification.urgency;
        // (the popup was set before what the app asked for was known)
        if (popup) {
            timer.interval = shownMs();
            timer.restart();
        }
        resident = notification.resident;
        hasActionIcons = notification.hasActionIcons;

        actions = (notification.actions as Array).map(a => ({
                    identifier: a.identifier,
                    text: a.text,
                    invoke: () => a.invoke()
                }));
    }
}
