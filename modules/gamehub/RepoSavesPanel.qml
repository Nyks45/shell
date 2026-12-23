pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services
import qs.utils
import qs.modules.nexus.common

// R.E.P.O. save backup & restore UI: supports full ("all saves") snapshots and
// per-save slot backups/restores, with automatic pre-restore safety snapshots.
ColumnLayout {
    id: root

    required property var hostFlickable
    property bool embedded: false
    property var expandedMap: ({})

    readonly property var savesList: Games.repoSaves?.saves ?? []
    readonly property var allBackupsList: Games.repoSaves?.allBackups ?? []
    readonly property bool busy: Admin.jobs.some(j => j.what.includes("R.E.P.O."))
    readonly property bool hasAnySaves: savesList.length > 0 || (Games.repoSaves?.looseFileCount ?? 0) > 0

    function isExpanded(id: string): bool {
        return !!id && !!expandedMap[id];
    }

    function toggleExpanded(id: string): void {
        if (!id)
            return;
        const next = Object.assign({}, expandedMap);
        next[id] = !next[id];
        expandedMap = next;
    }

    function formatEpoch(ts: real): string {
        if (!ts || ts <= 0)
            return "";
        return new Date(ts * 1000).toLocaleString(Qt.locale(), Locale.ShortFormat);
    }

    // The newest backup made on purpose: a restore first makes a safety copy
    // of the state being left, which is newer but the wrong one to go back to
    function latest(backups: var): var {
        return backups.find(b => !b.auto) ?? backups[0];
    }

    // Its date, and whether it's such a safety copy
    function backupName(b: var): string {
        const when = formatEpoch(b.created) || b.id;
        return b.auto ? Tr.tr("%1 (safety copy made before a restore)").arg(when) : when;
    }

    function askRestoreSave(saveItem: var, backupItem: var): void {
        const runningWarn = Games.repoSaves?.gameRunning ? Tr.tr("R.E.P.O. is currently running. Close the game first so it does not overwrite the restored save.") : "";
        confirmDialog.ask({
            header: Tr.tr("Restore R.E.P.O. save?"),
            body: Tr.tr("Restores \"%1\" from backup %2. If this save slot currently exists, a safety backup is created automatically first.").arg(saveItem.displayName || saveItem.id).arg(backupName(backupItem)),
            warning: runningWarn,
            confirmLabel: Tr.tr("Restore"),
            icon: "restore",
            onConfirm: () => Games.repoRestoreSave(saveItem.id, backupItem.id, saveItem.displayName || saveItem.id)
        });
    }

    function askRestoreAll(backupItem: var): void {
        const runningWarn = Games.repoSaves?.gameRunning ? Tr.tr("R.E.P.O. is currently running. Close the game first so it does not overwrite the restored saves.") : "";
        confirmDialog.ask({
            header: Tr.tr("Restore all R.E.P.O. saves?"),
            body: Tr.tr("Replaces the entire R.E.P.O. saves folder with full backup %1 (%2 saves, %3 files). Your current saves are backed up automatically first.").arg(backupName(backupItem)).arg(backupItem.saveCount ?? 0).arg(backupItem.fileCount ?? 0),
            warning: runningWarn,
            confirmLabel: Tr.tr("Restore all"),
            icon: "restore",
            onConfirm: () => Games.repoRestoreAll(backupItem.id)
        });
    }

    function askDeleteSaveBackup(saveItem: var, backupItem: var): void {
        confirmDialog.ask({
            header: Tr.tr("Delete save backup?"),
            body: Tr.tr("Deletes backup %1 for \"%2\". The live save in R.E.P.O. is not touched.").arg(formatEpoch(backupItem.created) || backupItem.id).arg(saveItem.displayName || saveItem.id),
            confirmLabel: Tr.tr("Delete"),
            icon: "delete",
            onConfirm: () => Games.repoDeleteSaveBackup(saveItem.id, backupItem.id)
        });
    }

    function askDeleteAllBackup(backupItem: var): void {
        confirmDialog.ask({
            header: Tr.tr("Delete full backup?"),
            body: Tr.tr("Deletes full backup %1 (%2 saves). Live saves in R.E.P.O. are not touched.").arg(formatEpoch(backupItem.created) || backupItem.id).arg(backupItem.saveCount ?? 0),
            confirmLabel: Tr.tr("Delete"),
            icon: "delete",
            onConfirm: () => Games.repoDeleteAllBackup(backupItem.id)
        });
    }

    Layout.fillWidth: true
    spacing: Tokens.spacing.extraSmall / 2

    SectionHeader {
        icon: "save"
        text: Tr.tr("R.E.P.O. Saves")
        subtext: {
            if (!Games.repoSavesLoaded)
                return Tr.tr("Scanning R.E.P.O. save folders...");
            const parts = [
                Tr.tr("%1 save slot(s)").arg(root.savesList.length),
                Tr.tr("%1 full backup(s)").arg(root.allBackupsList.length),
                Units.formatBytes(Games.repoSaves?.totalSize ?? 0)
            ];
            if ((Games.repoSaves?.looseFileCount ?? 0) > 0)
                parts.push(Tr.tr("%1 root .es3").arg(Games.repoSaves.looseFileCount));
            return parts.join(" · ");
        }
    }

    ConnectedRect {
        visible: !!Games.repoSaves?.gameRunning
        Layout.fillWidth: true
        implicitHeight: Math.ceil(runWarnRow.implicitHeight) + Tokens.padding.medium * 2
        fillColour: Colours.palette.m3errorContainer

        RowLayout {
            id: runWarnRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Tokens.padding.largeIncreased
            spacing: Tokens.spacing.medium

            MaterialIcon {
                text: "warning"
                color: Colours.palette.m3onErrorContainer
                fontStyle: Tokens.font.icon.medium
            }

            StyledText {
                Layout.fillWidth: true
                text: Tr.tr("R.E.P.O. is currently running — close the game before restoring saves so Steam or the game does not overwrite them.")
                color: Colours.palette.m3onErrorContainer
                font: Tokens.font.body.small
                wrapMode: Text.WordWrap
            }
        }
    }

    ConnectedRect {
        Layout.fillWidth: true
        implicitHeight: Math.ceil(toolbarFlow.implicitHeight) + Tokens.padding.medium * 2

        Flow {
            id: toolbarFlow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Tokens.padding.largeIncreased
            spacing: Tokens.spacing.small

            TextButton {
                text: Tr.tr("Backup all saves")
                type: TextButton.Filled
                disabled: root.busy || !root.hasAnySaves
                onClicked: Games.repoBackupAll()
            }

            TextButton {
                visible: root.allBackupsList.length > 0
                text: Tr.tr("Restore latest all")
                type: TextButton.Tonal
                disabled: root.busy
                onClicked: {
                    if (root.allBackupsList.length > 0)
                        root.askRestoreAll(root.latest(root.allBackupsList));
                }
            }

            TextButton {
                visible: !!(Games.repoSaves?.savesDir)
                text: Tr.tr("Open saves folder")
                type: TextButton.Tonal
                onClicked: Games.openFolder(Games.repoSaves.savesDir)
            }

            TextButton {
                visible: !!(Games.repoSaves?.backupsDir)
                text: Tr.tr("Open backups folder")
                type: TextButton.Text
                onClicked: Games.openFolder(Games.repoSaves.backupsDir)
            }

            IconButton {
                icon: "refresh"
                type: IconButton.Tonal
                disabled: root.busy
                onClicked: Games.loadRepoSaves()
            }
        }
    }

    SectionHeader {
        icon: "folder"
        text: Tr.tr("Individual saves")
        subtext: Tr.tr("Back up or restore a single save folder without touching your other saves")
    }

    ConnectedRect {
        visible: root.savesList.length === 0
        Layout.fillWidth: true
        implicitHeight: Math.ceil(emptySaveTxt.implicitHeight) + Tokens.padding.large * 2

        StyledText {
            id: emptySaveTxt

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Tokens.padding.largeIncreased
            text: Games.repoSavesLoaded ? Tr.tr("No R.E.P.O. save folders or individual backups found yet.") : Tr.tr("Loading R.E.P.O. saves...")
            color: Colours.palette.m3onSurfaceVariant
            font: Tokens.font.body.small
            wrapMode: Text.WordWrap
        }
    }

    Repeater {
        model: root.savesList

        delegate: ConnectedRect {
            id: saveRow

            required property var modelData
            readonly property var backups: modelData.backups ?? []
            readonly property bool expanded: root.isExpanded(modelData.id)
            readonly property string statusText: {
                if (!modelData.exists)
                    return Tr.tr("Deleted · restorable");
                if (modelData.hasMainFile)
                    return Tr.tr("Active");
                if ((modelData.fileCount ?? 0) > 0)
                    return Tr.tr("Backups only");
                return Tr.tr("Empty");
            }
            readonly property color badgeBg: {
                if (!modelData.exists)
                    return Colours.palette.m3errorContainer;
                if (modelData.hasMainFile)
                    return Colours.palette.m3primaryContainer;
                if ((modelData.fileCount ?? 0) > 0)
                    return Colours.palette.m3secondaryContainer;
                return Colours.palette.m3surfaceContainerHighest;
            }
            readonly property color badgeFg: {
                if (!modelData.exists)
                    return Colours.palette.m3onErrorContainer;
                if (modelData.hasMainFile)
                    return Colours.palette.m3onPrimaryContainer;
                if ((modelData.fileCount ?? 0) > 0)
                    return Colours.palette.m3onSecondaryContainer;
                return Colours.palette.m3onSurfaceVariant;
            }

            Layout.fillWidth: true
            implicitHeight: Math.ceil(saveCol.implicitHeight) + Tokens.padding.medium * 2

            ColumnLayout {
                id: saveCol

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Tokens.padding.largeIncreased
                spacing: Tokens.spacing.small

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Tokens.spacing.medium

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 2

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: Tokens.spacing.small

                            StyledText {
                                Layout.maximumWidth: 320
                                text: saveRow.modelData.displayName || saveRow.modelData.id
                                font: Tokens.font.body.medium
                                elide: Text.ElideRight
                            }

                            StyledRect {
                                implicitWidth: Math.ceil(statusLbl.implicitWidth) + 14
                                implicitHeight: Math.ceil(statusLbl.implicitHeight) + 6
                                radius: Tokens.rounding.full
                                color: saveRow.badgeBg

                                StyledText {
                                    id: statusLbl

                                    anchors.centerIn: parent
                                    text: saveRow.statusText
                                    color: saveRow.badgeFg
                                    font: Tokens.font.label.small
                                }
                            }
                        }

                        StyledText {
                            Layout.fillWidth: true
                            text: [
                                saveRow.modelData.id,
                                saveRow.modelData.exists ? Tr.tr("%1 files (%2)").arg(saveRow.modelData.fileCount ?? 0).arg(Units.formatBytes(saveRow.modelData.size ?? 0)) : Tr.tr("Missing from saves folder"),
                                Tr.tr("%1 backup(s)").arg(saveRow.backups.length)
                            ].join(" · ")
                            color: Colours.palette.m3onSurfaceVariant
                            font: Tokens.font.label.small
                            elide: Text.ElideMiddle
                        }
                    }

                    RowLayout {
                        Layout.alignment: Qt.AlignVCenter
                        spacing: Tokens.spacing.small

                        TextButton {
                            visible: !!saveRow.modelData.exists
                            text: Tr.tr("Backup")
                            type: TextButton.Tonal
                            disabled: root.busy
                            onClicked: Games.repoBackupSave(saveRow.modelData.id, saveRow.modelData.displayName || saveRow.modelData.id)
                        }

                        TextButton {
                            visible: saveRow.backups.length > 0
                            text: Tr.tr("Restore")
                            type: TextButton.Filled
                            disabled: root.busy
                            onClicked: {
                                if (saveRow.backups.length > 0)
                                    root.askRestoreSave(saveRow.modelData, root.latest(saveRow.backups));
                            }
                        }

                        IconButton {
                            visible: saveRow.backups.length > 0
                            icon: saveRow.expanded ? "expand_less" : "history"
                            type: IconButton.Tonal
                            onClicked: root.toggleExpanded(saveRow.modelData.id)
                        }
                    }
                }

                ColumnLayout {
                    visible: saveRow.expanded && saveRow.backups.length > 0
                    Layout.fillWidth: true
                    Layout.topMargin: Tokens.spacing.extraSmall
                    spacing: Tokens.spacing.small

                    Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: 1
                        color: Qt.alpha(Colours.palette.m3outlineVariant, 0.45)
                    }

                    Repeater {
                        model: saveRow.backups

                        delegate: RowLayout {
                            id: bRow

                            required property var modelData

                            Layout.fillWidth: true
                            spacing: Tokens.spacing.small

                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 1

                                RowLayout {
                                    Layout.fillWidth: true
                                    spacing: Tokens.spacing.small

                                    StyledText {
                                        text: root.formatEpoch(bRow.modelData.created) || bRow.modelData.id
                                        font: Tokens.font.body.small
                                    }

                                    StyledRect {
                                        visible: !!bRow.modelData.auto
                                        implicitWidth: Math.ceil(autoTag.implicitWidth) + 12
                                        implicitHeight: Math.ceil(autoTag.implicitHeight) + 4
                                        radius: Tokens.rounding.full
                                        color: Colours.palette.m3tertiaryContainer

                                        StyledText {
                                            id: autoTag

                                            anchors.centerIn: parent
                                            text: Tr.tr("Auto safety")
                                            color: Colours.palette.m3onTertiaryContainer
                                            font: Tokens.font.label.small
                                        }
                                    }
                                }

                                StyledText {
                                    Layout.fillWidth: true
                                    text: [
                                        Tr.tr("%1 files").arg(bRow.modelData.fileCount ?? 0),
                                        Units.formatBytes(bRow.modelData.size ?? 0),
                                        bRow.modelData.label || ""
                                    ].filter(Boolean).join(" · ")
                                    color: Colours.palette.m3onSurfaceVariant
                                    font: Tokens.font.label.small
                                    elide: Text.ElideRight
                                }
                            }

                            TextButton {
                                text: Tr.tr("Restore")
                                type: TextButton.Tonal
                                disabled: root.busy
                                onClicked: root.askRestoreSave(saveRow.modelData, bRow.modelData)
                            }

                            IconButton {
                                icon: "delete"
                                type: IconButton.Text
                                disabled: root.busy
                                onClicked: root.askDeleteSaveBackup(saveRow.modelData, bRow.modelData)
                            }
                        }
                    }
                }
            }
        }
    }

    SectionHeader {
        icon: "hard_drive"
        text: Tr.tr("Full backups (all saves)")
        subtext: Tr.tr("Snapshots every save folder and root .es3 file in one restore point")
    }

    ConnectedRect {
        visible: root.allBackupsList.length === 0
        Layout.fillWidth: true
        implicitHeight: Math.ceil(emptyAllTxt.implicitHeight) + Tokens.padding.large * 2

        StyledText {
            id: emptyAllTxt

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Tokens.padding.largeIncreased
            text: Tr.tr("No full backups yet. Click \"Backup all saves\" above to create one.")
            color: Colours.palette.m3onSurfaceVariant
            font: Tokens.font.body.small
            wrapMode: Text.WordWrap
        }
    }

    Repeater {
        model: root.allBackupsList

        delegate: ConnectedRect {
            id: allRow

            required property var modelData

            Layout.fillWidth: true
            implicitHeight: Math.ceil(allRowLayout.implicitHeight) + Tokens.padding.medium * 2

            RowLayout {
                id: allRowLayout

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Tokens.padding.largeIncreased
                spacing: Tokens.spacing.medium

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Tokens.spacing.small

                        StyledText {
                            text: root.formatEpoch(allRow.modelData.created) || allRow.modelData.id
                            font: Tokens.font.body.medium
                        }

                        StyledRect {
                            visible: !!allRow.modelData.auto
                            implicitWidth: Math.ceil(allAutoTag.implicitWidth) + 12
                            implicitHeight: Math.ceil(allAutoTag.implicitHeight) + 4
                            radius: Tokens.rounding.full
                            color: Colours.palette.m3tertiaryContainer

                            StyledText {
                                id: allAutoTag

                                anchors.centerIn: parent
                                text: Tr.tr("Auto safety")
                                color: Colours.palette.m3onTertiaryContainer
                                font: Tokens.font.label.small
                            }
                        }
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: [
                            Tr.tr("%1 saves").arg(allRow.modelData.saveCount ?? 0),
                            Tr.tr("%1 files").arg(allRow.modelData.fileCount ?? 0),
                            Units.formatBytes(allRow.modelData.size ?? 0),
                            allRow.modelData.label || ""
                        ].filter(Boolean).join(" · ")
                        color: Colours.palette.m3onSurfaceVariant
                        font: Tokens.font.label.small
                        elide: Text.ElideRight
                    }
                }

                TextButton {
                    text: Tr.tr("Restore all")
                    type: TextButton.Filled
                    disabled: root.busy
                    onClicked: root.askRestoreAll(allRow.modelData)
                }

                IconButton {
                    icon: "delete"
                    type: IconButton.Text
                    disabled: root.busy
                    onClicked: root.askDeleteAllBackup(allRow.modelData)
                }
            }
        }
    }

    ConfirmDialog {
        id: confirmDialog

        hostFlickable: root.hostFlickable
    }
}
