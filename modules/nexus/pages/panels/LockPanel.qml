pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell.Io
import Caelestia.Config
import Caelestia.I18n
import qs.modules.nexus.common
import qs.services

PageBase {
    id: root

    property bool hasFprint
    property bool hasHowdy
    property bool checked

    // Face unlock models (Howdy): labels and dates, listed without a password
    property var faces: []
    property bool facesLoaded
    property string faceBusy  // "", "add", "remove"
    readonly property string scanWhat: Tr.tr("Scan your face for face unlock")
    // [what to do, pictures so far, pictures wanted], from "SCAN straight 2 7"
    readonly property var scan: {
        const line = faceBusy === "add" ? Admin.latestLineOf(scanWhat) : "";
        const p = line.startsWith("SCAN ") ? line.split(" ") : [];
        return p.length === 4 ? [p[1], Number(p[2]), Number(p[3])] : [];
    }
    property string faceError
    property string newFaceLabel

    function loadFaces(): void {
        Admin.faceList((ok, output) => {
            const line = (output ?? "").split("\n").find(l => l.startsWith("FACES "));
            try {
                root.faces = line ? JSON.parse(line.slice(6)) : [];
            } catch (e) {
                root.faces = [];
            }
            root.facesLoaded = true;
        });
    }

    function lastLine(output: string): string {
        const lines = (output ?? "").split("\n").map(l => l.trim()).filter(l => l && !l.startsWith("$") && !l.startsWith("SCAN "));
        return lines.length ? lines[lines.length - 1] : Tr.tr("It didn't work");
    }

    function addFace(): void {
        const label = (newFaceLabel.trim() || (faces.length ? Tr.tr("Face %1").arg(faces.length + 1) : Tr.tr("My face"))).slice(0, 24);
        faceBusy = "add";
        faceError = "";
        Admin.run("face", ["scan", label], scanWhat, (ok, output, cancelled) => {
            root.faceBusy = "";
            if (ok) {
                root.newFaceLabel = "";
                // (half of the angles at least, or it is little better than one picture)
                const done = (output ?? "").match(/SCAN done (\d+) (\d+)/);
                if (done && Number(done[1]) < Number(done[2]) * 0.6)
                    root.faceError = Tr.tr("Saved, but only %1 of %2 pictures: scan again and turn your head as it says").arg(done[1]).arg(done[2]);
                // Like Windows Hello: a face set up is a face that unlocks
                GlobalConfig.lock.enableHowdy = true;
            } else if (!cancelled) {
                root.faceError = root.lastLine(output);
            }
            root.loadFaces();
        });
    }

    function removeFace(id: int): void {
        faceBusy = "remove";
        faceError = "";
        Admin.run("face", ["remove", String(id)], Tr.tr("Remove a face from face unlock"), (ok, output, cancelled) => {
            root.faceBusy = "";
            if (!ok && !cancelled)
                root.faceError = root.lastLine(output);
            root.loadFaces();
        });
    }

    onHasHowdyChanged: if (hasHowdy)
        loadFaces()

    // The camera's state (face unlock needs it on), kept live while open
    property bool using

    function useLaptop(on: bool): void {
        if (on === using)
            return;
        using = on;
        if (on)
            Laptop.use();
        else
            Laptop.release();
    }

    Component.onCompleted: useLaptop(seen)
    Component.onDestruction: useLaptop(false)
    onSeenChanged: useLaptop(seen)

    title: Tr.tr("Lock screen")
    isSubPage: false

    ColumnLayout {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: root.cappedWidth
        spacing: Tokens.spacing.extraSmall / 2

        SectionHeader {
            text: Tr.tr("Look")
        }

        ToggleRow {
            text: Tr.tr("Wallpaper as background")
            subtext: Tr.tr("Otherwise a plain colour")
            checked: GlobalConfig.lock.useWallpaper
            onToggled: GlobalConfig.lock.useWallpaper = checked
        }

        ToggleRow {
            text: Tr.tr("Colour the logo")
            subtext: Tr.tr("In the wallpaper's colours")
            checked: GlobalConfig.lock.recolourLogo
            onToggled: GlobalConfig.lock.recolourLogo = checked
        }

        ToggleRow {
            text: Tr.tr("Hide notifications")
            subtext: Tr.tr("Nothing from them shows while locked")
            checked: GlobalConfig.lock.hideNotifs
            onToggled: GlobalConfig.lock.hideNotifs = checked
        }

        ToggleRow {
            text: Tr.tr("Power buttons")
            subtext: Tr.tr("Shut down, restart and sleep from the lock screen")
            checked: GlobalConfig.lock.enableSessionControls
            onToggled: GlobalConfig.lock.enableSessionControls = checked
        }

        SectionHeader {
            text: Tr.tr("Unlocking")
        }

        RequirementRow {
            visible: root.checked && !root.hasFprint && !root.hasHowdy
            neutral: true
            icon: "fingerprint"
            text: Tr.tr("Only the password unlocks this PC")
            subtext: Tr.tr("Fingerprint unlock needs fprintd and a fingerprint reader; face unlock needs Howdy and an infrared camera.")
        }

        ToggleRow {
            visible: root.hasFprint
            text: Tr.tr("Fingerprint")
            checked: GlobalConfig.lock.enableFprint
            onToggled: GlobalConfig.lock.enableFprint = checked
        }

        StepperRow {
            visible: root.hasFprint && GlobalConfig.lock.enableFprint
            label: Tr.tr("Fingerprint attempts")
            subtext: Tr.tr("Then it asks for the password")
            value: GlobalConfig.lock.maxFprintTries
            from: 1
            to: 10
            stepSize: 1
            onMoved: v => GlobalConfig.lock.maxFprintTries = v
        }

        ToggleRow {
            visible: root.hasHowdy
            text: Tr.tr("Face")
            subtext: root.faces.length ? Tr.tr("The IR camera recognises you, like Windows Hello; works in the dark, not with a photo") : Tr.tr("Add your face below first")
            checked: GlobalConfig.lock.enableHowdy
            onToggled: GlobalConfig.lock.enableHowdy = checked
        }

        ToggleRow {
            visible: root.hasHowdy && GlobalConfig.lock.enableHowdy
            text: Tr.tr("Look for a face on wake")
            subtext: Tr.tr("Face unlock starts as soon as the screen comes on")
            checked: GlobalConfig.lock.triggerHowdyOnWake
            onToggled: GlobalConfig.lock.triggerHowdyOnWake = checked
        }

        StepperRow {
            visible: root.hasHowdy && GlobalConfig.lock.enableHowdy
            label: Tr.tr("Face attempts")
            value: GlobalConfig.lock.maxHowdyTries
            from: 1
            to: 10
            stepSize: 1
            onMoved: v => GlobalConfig.lock.maxHowdyTries = v
        }

        // --- Your faces ------------------------------------------------------
        SectionHeader {
            visible: root.hasHowdy
            text: Tr.tr("Your faces")
        }

        FaceScanRow {
            visible: root.scan.length > 0
            pose: root.scan[0] ?? ""
            have: root.scan[1] ?? 0
            want: root.scan[2] ?? 1
        }

        RequirementRow {
            visible: root.hasHowdy && !Laptop.cameraEnabled
            icon: "videocam_off"
            text: Tr.tr("The camera is off")
            subtext: Tr.tr("Face unlock uses the IR camera: turn the camera on (F10, or Settings > Zenbook)")
        }

        Repeater {
            model: root.faces

            RowButton {
                required property var modelData

                icon: "face"
                text: modelData.label || Tr.tr("Face %1").arg(modelData.id)
                subtext: Tr.tr("Added %1 · remove").arg(modelData.time)
                trailingIcon: "delete"
                disabled: root.faceBusy !== ""
                onClicked: confirmDialog.ask({
                    header: Tr.tr("Remove %1?").arg(text),
                    body: Tr.tr("This face no longer unlocks the computer. A new scan takes about 20 seconds."),
                    confirmLabel: Tr.tr("Remove"),
                    icon: "delete",
                    onConfirm: () => root.removeFace(modelData.id)
                })
            }
        }

        InfoRow {
            visible: root.hasHowdy && root.facesLoaded && root.faces.length === 0
            icon: "person_off"
            label: Tr.tr("No face added yet")
            subtext: Tr.tr("A scan takes about 20 seconds and sees you from a few angles. With and without glasses: one scan each")
        }

        TextFieldRow {
            visible: root.hasHowdy
            label: Tr.tr("Name")
            placeholderText: root.faces.length ? Tr.tr("e.g. With glasses") : Tr.tr("My face")
            maximumLength: 24
            value: root.newFaceLabel
            onValueEdited: v => root.newFaceLabel = v
        }

        RowButton {
            visible: root.hasHowdy
            icon: "add_reaction"
            text: root.faceBusy === "add" ? Tr.tr("Scanning your face…") : root.faces.length ? Tr.tr("Scan again or add another face") : Tr.tr("Scan my face")
            subtext: root.faceError !== "" ? root.faceError : Tr.tr("After your password: about 20 seconds, follow what it says. Sit as you usually do")
            showProgress: root.faceBusy === "add"
            disabled: root.faceBusy !== "" || !Laptop.cameraEnabled
            onClicked: root.addFace()
        }

        // Non-visual helpers (the page takes one item: they live in its column)
        Process {
            running: true
            command: ["sh", "-c", "command -v fprintd-verify >/dev/null && echo FPRINT; command -v howdy >/dev/null && echo HOWDY"]
            stdout: StdioCollector {
                onStreamFinished: {
                    root.hasFprint = text.includes("FPRINT");
                    root.hasHowdy = text.includes("HOWDY");
                    root.checked = true;
                }
            }
        }

        ConfirmDialog {
            id: confirmDialog

            hostFlickable: root.flickable
        }
    }
}
