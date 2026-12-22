pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Services.UPower
import Caelestia.Config
import Caelestia.I18n
import Caelestia.State
import qs.components
import qs.components.controls
import qs.components.effects
import qs.services
import qs.modules.nexus
import qs.modules.nexus.common

PageBase {
    id: root

    readonly property bool hasLaptopBattery: UPower.displayDevice.ready && UPower.displayDevice.isLaptopBattery
    property string appQuery

    function resolveApp(appName: string, savedIcon: string): var {
        const lower = (appName ?? "").toLowerCase();
        if (lower === "caelestia") {
            return {
                title: "Caelestia",
                icon: Quickshell.iconPath("preferences-desktop-notification", "preferences-system")
            };
        }
        let entry = DesktopEntries.heuristicLookup(appName);
        if (!entry && lower)
            entry = [...DesktopEntries.applications.values].find(a => a.id.toLowerCase() === lower || a.name.toLowerCase() === lower) ?? null;
        return {
            title: entry?.name || appName,
            icon: Quickshell.iconPath(savedIcon || entry?.icon || "", "application-x-executable")
        };
    }

    // The apps that sent notifications, as a string: it only changes when an
    // app is new (not on every notification), so the list below isn't rebuilt
    readonly property string appsKey: {
        const apps = Object.assign({}, NotifRules.seen);
        for (const n of Notifs.list)
            if (n.appName && !(n.appName in apps))
                apps[n.appName] = n.appIcon ?? "";
        return JSON.stringify(Object.entries(apps).sort((a, b) => a[0].localeCompare(b[0])));
    }
    // Resolved names/icons by app (+ saved icon): looked up once per app. Filled
    // in place, which doesn't notify, so filling it re-runs no bindings
    property var _resolved: ({})

    readonly property var allApps: JSON.parse(appsKey).map(([app, savedIcon]) => {
        const k = `${app}\n${savedIcon}`;
        const info = _resolved[k] ?? (_resolved[k] = resolveApp(app, savedIcon));
        return {
            app,
            title: info.title,
            icon: info.icon
        };
    }).sort((a, b) => a.title.localeCompare(b.title))

    readonly property var filteredApps: {
        const q = appQuery.trim().toLowerCase();
        if (!q)
            return allApps;
        return allApps.filter(a => a.title.toLowerCase().includes(q) || a.app.toLowerCase().includes(q));
    }

    function halfHourSlots(): var {
        const out = [];
        for (let slot = 0; slot < 48; slot++) {
            const hh = String(Math.floor(slot / 2)).padStart(2, "0");
            const mm = slot % 2 === 0 ? "00" : "30";
            out.push(`${hh}:${mm}`);
        }
        return out;
    }

    title: Tr.tr("Notifications")

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Focus timer")
        }

        ToggleRow {
            text: Tr.tr("Focus session")
            subtext: FocusTimer.running ? Tr.tr("%1 min left; popups wait silently until then").arg(FocusTimer.left) : Tr.tr("Silences popups and counts down in the pill, then tells you what came in. Also in the quick settings")
            checked: FocusTimer.running
            onToggled: FocusTimer.toggle()
        }

        SelectRow {
            label: Tr.tr("How long")
            menuItems: [
                MenuItem {
                    text: Tr.tr("%1 min").arg(15)
                    value: 15
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(25)
                    value: 25
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(45)
                    value: 45
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(60)
                    value: 60
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(90)
                    value: 90
                }
            ]
            active: menuItems.find(i => i.value === NotifRules.focusMinutes) ?? null
            fallbackText: Tr.tr("%1 min").arg(NotifRules.focusMinutes)
            onSelected: item => NotifRules.setFocus(item.value, NotifRules.focusSound)
        }

        ToggleRow {
            text: Tr.tr("Sound when it ends")
            checked: NotifRules.focusSound
            onToggled: NotifRules.setFocus(NotifRules.focusMinutes, checked)
        }

        SectionHeader {
            text: Tr.tr("Breaks and your day")
        }

        SelectRow {
            label: Tr.tr("Remind me to take a break")
            subtext: Tr.tr("After this long without five minutes away. Not during a focus session, do not disturb or anything fullscreen")
            menuItems: [
                MenuItem {
                    text: Tr.tr("Never")
                    value: 0
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(30)
                    value: 30
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(45)
                    value: 45
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(60)
                    value: 60
                },
                MenuItem {
                    text: Tr.tr("%1 min").arg(90)
                    value: 90
                }
            ]
            active: menuItems.find(i => i.value === DayUse.breakEvery) ?? null
            fallbackText: Tr.tr("%1 min").arg(DayUse.breakEvery)
            onSelected: item => Laptop.set("breakEvery", item.value)
        }

        InfoRow {
            icon: "today"
            label: Tr.tr("Today")
            value: BatteryUse.duration(DayUse.summary(0).total)
            subtext: DayUse.summaryText(0) || Tr.tr("Which apps were in front, and for how long. Kept on this laptop only")
        }

        InfoRow {
            visible: subtext !== ""
            icon: "history"
            label: Tr.tr("Yesterday")
            value: BatteryUse.duration(DayUse.summary(1).total)
            subtext: DayUse.summaryText(1)
        }

        ToggleRow {
            text: Tr.tr("Sum the day up in the evening")
            subtext: Tr.tr("One notification at 21:00")
            checked: DayUse.eveningNote
            onToggled: Laptop.set("dayNote", checked)
        }

        SectionHeader {
            text: Tr.tr("Do not disturb")
        }

        ToggleRow {
            text: Tr.tr("Do not disturb")
            subtext: Notifs.scheduledDndActive && !PersistentState.doNotDisturb ? Tr.tr("Active right now from your quiet-hours schedule") : (NotifRules.dndWhenGaming && RuntimeState.gameMode && !PersistentState.doNotDisturb) ? Tr.tr("Active right now while Game mode is on") : Tr.tr("Silences popup notifications; they still wait in the notification list")
            checked: PersistentState.doNotDisturb
            onToggled: PersistentState.doNotDisturb = checked
        }

        ToggleRow {
            text: Tr.tr("Turn on automatically on a schedule")
            subtext: NotifRules.dndScheduleEnabled ? Tr.tr("Quiet hours from %1 to %2").arg(NotifRules.dndScheduleFrom).arg(NotifRules.dndScheduleTo) : Tr.tr("Automatically silence popups during chosen hours")
            checked: NotifRules.dndScheduleEnabled
            onToggled: NotifRules.setDndRules({
                dndScheduleEnabled: checked
            })
        }

        SelectRow {
            visible: NotifRules.dndScheduleEnabled
            label: Tr.tr("Starts at")
            segmentedAllowed: false
            menuItems: dndFromItems.instances
            active: dndFromItems.instances.find(i => i.value === NotifRules.dndScheduleFrom) ?? null
            fallbackText: NotifRules.dndScheduleFrom
            onSelected: item => NotifRules.setDndRules({
                    dndScheduleFrom: item.value
                })

            Variants {
                id: dndFromItems

                model: root.halfHourSlots()

                MenuItem {
                    required property string modelData

                    text: modelData
                    value: modelData
                }
            }
        }

        SelectRow {
            visible: NotifRules.dndScheduleEnabled
            label: Tr.tr("Ends at")
            segmentedAllowed: false
            menuItems: dndToItems.instances
            active: dndToItems.instances.find(i => i.value === NotifRules.dndScheduleTo) ?? null
            fallbackText: NotifRules.dndScheduleTo
            onSelected: item => NotifRules.setDndRules({
                    dndScheduleTo: item.value
                })

            Variants {
                id: dndToItems

                model: root.halfHourSlots()

                MenuItem {
                    required property string modelData

                    text: modelData
                    value: modelData
                }
            }
        }

        ToggleRow {
            text: Tr.tr("Turn on automatically in Game mode")
            subtext: Tr.tr("Silences non-urgent popups while Game mode is active")
            checked: NotifRules.dndWhenGaming
            onToggled: NotifRules.setDndRules({
                dndWhenGaming: checked
            })
        }

        ToggleRow {
            text: Tr.tr("Call mode")
            subtext: CallMode.active ? Tr.tr("On now: %1 is in a call").arg(CallMode.app || Tr.tr("an app")) : Tr.tr("During a call (an app using the microphone and playing sound) music pauses, popups wait and the laptop stays awake. Then all is as before")
            checked: CallMode.enabled
            onToggled: Laptop.set("callMode", checked)
        }

        ToggleRow {
            text: Tr.tr("Allow critical notifications")
            subtext: Tr.tr("Urgent alerts such as low battery or system errors still pop up during Do not disturb")
            checked: NotifRules.dndAllowCritical
            onToggled: NotifRules.setDndRules({
                dndAllowCritical: checked
            })
        }

        SelectRow {
            id: fullscreenRow

            label: Tr.tr("Over fullscreen apps")
            subtext: Tr.tr("How notifications appear while a game or video is fullscreen")
            segmentedAllowed: false
            menuItems: [
                MenuItem {
                    text: Tr.tr("Show")
                    icon: "notifications"
                    value: "show"
                },
                MenuItem {
                    text: Tr.tr("Show briefly (2 s)")
                    icon: "notifications_paused"
                    value: "brief"
                },
                MenuItem {
                    text: Tr.tr("Hide")
                    icon: "notifications_off"
                    value: "off"
                }
            ]
            active: {
                const mode = GlobalConfig.notifs.fullscreen === NotifsFullscreen.Off
                    ? "off"
                    : (GlobalConfig.notifs.fullscreenExpireTimeout === 2000 ? "brief" : "show");
                return menuItems.find(i => i.value === mode) ?? null;
            }
            onSelected: item => {
                if (item.value === "off") {
                    GlobalConfig.notifs.fullscreen = NotifsFullscreen.Off;
                } else {
                    GlobalConfig.notifs.fullscreen = NotifsFullscreen.On;
                    GlobalConfig.notifs.fullscreenExpireTimeout = item.value === "brief" ? 2000 : GlobalConfig.notifs.defaultExpireTimeout;
                }
            }
        }

        SectionHeader {
            text: Tr.tr("General")
        }

        SelectRow {
            label: Tr.tr("Dismiss notifications after")
            subtext: Tr.tr("How long popup banners stay on screen")
            menuItems: [
                MenuItem {
                    text: Tr.tr("3 seconds")
                    value: 3000
                },
                MenuItem {
                    text: Tr.tr("5 seconds")
                    value: 5000
                },
                MenuItem {
                    text: Tr.tr("10 seconds")
                    value: 10000
                },
                MenuItem {
                    text: Tr.tr("15 seconds")
                    value: 15000
                },
                MenuItem {
                    text: Tr.tr("30 seconds")
                    value: 30000
                },
                MenuItem {
                    text: Tr.tr("Never")
                    value: 0
                }
            ]
            active: {
                const target = GlobalConfig.notifs.expire ? GlobalConfig.notifs.defaultExpireTimeout : 0;
                return menuItems.find(i => i.value === target) ?? null;
            }
            fallbackText: GlobalConfig.notifs.expire ? Tr.tr("%1 seconds").arg((GlobalConfig.notifs.defaultExpireTimeout / 1000).toFixed(GlobalConfig.notifs.defaultExpireTimeout % 1000 === 0 ? 0 : 1)) : Tr.tr("Never")
            onSelected: item => {
                if (item.value === 0) {
                    GlobalConfig.notifs.expire = false;
                } else {
                    GlobalConfig.notifs.expire = true;
                    GlobalConfig.notifs.defaultExpireTimeout = item.value;
                    if (GlobalConfig.notifs.fullscreenExpireTimeout !== 2000)
                        GlobalConfig.notifs.fullscreenExpireTimeout = item.value;
                }
            }
        }

        ToggleRow {
            text: Tr.tr("Open expanded")
            subtext: Tr.tr("Show notifications expanded by default")
            checked: GlobalConfig.notifs.openExpanded
            onToggled: GlobalConfig.notifs.openExpanded = checked
        }

        ToggleRow {
            text: Tr.tr("Click to open")
            subtext: Tr.tr("Clicking a notification does its main action, e.g. opens the message")
            checked: GlobalConfig.notifs.actionOnClick
            onToggled: GlobalConfig.notifs.actionOnClick = checked
        }

        StepperRow {
            label: Tr.tr("Group preview count")
            subtext: Tr.tr("Notifications shown per group before collapsing")
            value: GlobalConfig.notifs.groupPreviewNum
            from: 1
            to: 10
            stepSize: 1
            onMoved: v => GlobalConfig.notifs.groupPreviewNum = Math.round(v)
        }

        NavRow {
            icon: "music_note"
            text: Tr.tr("Notification sound")
            subtext: NotifRules.sound ? Tr.tr("On · configure on Sound") : Tr.tr("Off · configure on Sound")
            onClicked: root.nState.goTo({
                page: PageRegistry.find("audio"),
                path: [],
                text: Tr.tr("Notification sound"),
                sectionText: Tr.tr("Sounds")
            })
        }

        // Per app (NotifRules): above Shell messages so app controls are easy to find
        SectionHeader {
            text: Tr.tr("Apps")
            subtext: root.allApps.length === 0 ? Tr.tr("Apps show up here once they've sent a notification.") : Tr.tr("Quiet: kept in the notification list, without a popup. Off: not shown at all.")
        }

        SearchBar {
            Layout.fillWidth: true
            Layout.bottomMargin: Tokens.spacing.small
            visible: root.allApps.length > 4
            placeholderText: Tr.tr("Search apps")
            onTextChanged: root.appQuery = text
        }

        Repeater {
            id: appList

            model: root.filteredApps

            ConnectedRect {
                id: appRow

                required property var modelData
                required property int index
                readonly property string mode: NotifRules.mode(modelData.app)

                Layout.fillWidth: true
                implicitHeight: appRowLayout.implicitHeight + Tokens.padding.medium * 2

                RowLayout {
                    id: appRowLayout

                    anchors.fill: parent
                    anchors.margins: Tokens.padding.medium
                    anchors.leftMargin: Tokens.padding.largeIncreased
                    anchors.rightMargin: Tokens.padding.largeIncreased
                    spacing: Tokens.spacing.medium

                    ThemedIcon {
                        Layout.alignment: Qt.AlignVCenter
                        asynchronous: true
                        monochrome: true
                        implicitSize: 22
                        source: appRow.modelData.icon
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0

                        StyledText {
                            Layout.fillWidth: true
                            text: appRow.modelData.title
                            font: Tokens.font.body.small
                            elide: Text.ElideRight
                        }

                        StyledText {
                            Layout.fillWidth: true
                            visible: text.length > 0
                            text: appRow.mode === "off" ? Tr.tr("Off") : appRow.mode === "quiet" ? Tr.tr("Quiet") : ""
                            color: Colours.palette.m3outline
                            font: Tokens.font.label.small
                            elide: Text.ElideRight
                        }
                    }

                    SplitButton {
                        id: appSplit

                        type: SplitButton.Tonal
                        menuOnTop: appRow.index >= Math.max(0, appList.count - 2)
                        stateLayer.onClicked: appSplit.expanded = !appSplit.expanded
                        menuItems: [
                            MenuItem {
                                text: Tr.tr("Show")
                                icon: "notifications"
                                value: "all"
                            },
                            MenuItem {
                                text: Tr.tr("Quiet")
                                icon: "notifications_paused"
                                value: "quiet"
                            },
                            MenuItem {
                                text: Tr.trCtx("Off", "notifications from one app")
                                icon: "notifications_off"
                                value: "off"
                            }
                        ]
                        active: menuItems.find(i => i.value === NotifRules.mode(appRow.modelData.app)) ?? menuItems[0]
                        menu.onItemSelected: item => {
                            NotifRules.setMode(appRow.modelData.app, item.value);
                            appSplit.active = Qt.binding(() => appSplit.menuItems.find(i => i.value === NotifRules.mode(appRow.modelData.app)) ?? appSplit.menuItems[0]);
                        }
                    }

                    IconButton {
                        icon: "close"
                        type: IconButton.Text
                        onClicked: NotifRules.forget(appRow.modelData.app)
                    }
                }
            }
        }

        // Toast events (the shell's own messages)
        SectionHeader {
            text: Tr.tr("Shell messages")
        }

        ToggleRow {
            visible: root.hasLaptopBattery
            text: Tr.tr("Charging changes")
            checked: GlobalConfig.utilities.toasts.chargingChanged
            onToggled: GlobalConfig.utilities.toasts.chargingChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Game mode changes")
            checked: GlobalConfig.utilities.toasts.gameModeChanged
            onToggled: GlobalConfig.utilities.toasts.gameModeChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Do not disturb changes")
            checked: GlobalConfig.utilities.toasts.dndChanged
            onToggled: GlobalConfig.utilities.toasts.dndChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Audio output changes")
            checked: GlobalConfig.utilities.toasts.audioOutputChanged
            onToggled: GlobalConfig.utilities.toasts.audioOutputChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Audio input changes")
            checked: GlobalConfig.utilities.toasts.audioInputChanged
            onToggled: GlobalConfig.utilities.toasts.audioInputChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Caps lock changes")
            checked: GlobalConfig.utilities.toasts.capsLockChanged
            onToggled: GlobalConfig.utilities.toasts.capsLockChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Num lock changes")
            checked: GlobalConfig.utilities.toasts.numLockChanged
            onToggled: GlobalConfig.utilities.toasts.numLockChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Keyboard layout changes")
            checked: GlobalConfig.utilities.toasts.kbLayoutChanged
            onToggled: GlobalConfig.utilities.toasts.kbLayoutChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Keyboard layout limit reached")
            checked: GlobalConfig.utilities.toasts.kbLimit
            onToggled: GlobalConfig.utilities.toasts.kbLimit = checked
        }

        ToggleRow {
            text: Tr.tr("VPN changes")
            checked: GlobalConfig.utilities.toasts.vpnChanged
            onToggled: GlobalConfig.utilities.toasts.vpnChanged = checked
        }

        ToggleRow {
            text: Tr.tr("Now playing")
            checked: GlobalConfig.utilities.toasts.nowPlaying
            onToggled: GlobalConfig.utilities.toasts.nowPlaying = checked
        }
    }
}
