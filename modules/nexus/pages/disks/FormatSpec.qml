import QtQuick

// The choices of FormatOptions, kept by the dialog that shows them.
QtObject {
    property string fstype: "ext4"
    property string label
    property bool encrypt
    property string passphrase
    property string repeat
    property bool erase

    readonly property bool encrypting: encrypt && fstype !== "swap" && fstype !== "empty"
    // The filesystems' own limits (bytes for most; caelestia-disks checks again)
    readonly property int labelMax: ({
            ext4: 16,
            xfs: 12,
            exfat: 11,
            vfat: 11,
            swap: 15
        })[fstype] ?? 32
    readonly property bool labelFits: (fstype === "exfat" || fstype === "ntfs" ? label.length : unescape(encodeURIComponent(label)).length) <= (fstype === "btrfs" || fstype === "f2fs" ? 255 : labelMax)
    readonly property bool valid: labelFits && (!encrypting || (passphrase.length > 0 && passphrase === repeat))

    // Arguments for caelestia-disks after the type and label
    readonly property list<string> flags: [...(encrypting ? ["--encrypt"] : []), ...(erase ? ["--erase"] : [])]

    function reset(type: string): void {
        fstype = type || "ext4";
        label = "";
        encrypt = false;
        passphrase = "";
        repeat = "";
        erase = false;
    }
}
