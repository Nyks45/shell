pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell.Widgets
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.controls
import qs.services

// Eye-candy poster cover card for the Game Hub library grid.
Item {
    id: root

    required property var game
    property bool hovered: cardHover.hovered

    signal clicked
    signal playClicked
    signal favoriteToggled

    readonly property var shown: Games.withPending(game)
    readonly property string coverPath: Games.coverFor(game)
    readonly property bool isFav: Games.isFavorite(game?.key ?? "")
    readonly property bool isHidden: Games.isHidden(game?.key ?? "")
    readonly property bool hasGamescope: (shown?.wrappers ?? []).some(w => /(^|\s)gamescope(\s|$)/.test(w))
    readonly property int customCount: Object.keys(shown?.env ?? {}).length + (shown?.mangohud ? 1 : 0) + (shown?.perf ? 1 : 0) + (hasGamescope ? 1 : 0)

    implicitHeight: Math.round(width * 1.44)

    HoverHandler {
        id: cardHover
    }

    StyledRect {
        id: frame

        anchors.fill: parent
        radius: Tokens.rounding.large
        color: Colours.palette.m3surfaceContainerHigh
        border.width: root.hovered ? 2 : 1
        border.color: root.hovered ? Colours.palette.m3primary : Qt.alpha(Colours.palette.m3outlineVariant, 0.45)
        scale: root.hovered ? 1.015 : 1.0

        Behavior on scale {
            Anim {
                type: Anim.FastSpatial
            }
        }

        Behavior on border.color {
            CAnim {}
        }

        ClippingRectangle {
            anchors.fill: parent
            anchors.margins: 1
            radius: Tokens.rounding.large - 1
            color: Colours.palette.m3surfaceContainerHigh

            // Poster artwork
            Image {
                id: poster

                anchors.fill: parent
                visible: !!root.coverPath
                source: root.coverPath ? `file://${root.coverPath}` : ""
                sourceSize.width: 420
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
            }

            // Stylish fallback artwork when no cover image is present
            Rectangle {
                anchors.fill: parent
                visible: !root.coverPath || poster.status !== Image.Ready
                gradient: Gradient {
                    GradientStop {
                        position: 0.0
                        color: Colours.palette.m3surfaceContainerHighest
                    }
                    GradientStop {
                        position: 1.0
                        color: Colours.palette.m3surfaceContainerLow
                    }
                }

                MaterialIcon {
                    anchors.centerIn: parent
                    anchors.verticalCenterOffset: -46
                    text: "sports_esports"
                    color: Qt.alpha(Colours.palette.m3primary, 0.55)
                    fontStyle: Tokens.font.icon.builders.large.scale(1.4).build()
                }
            }

            // Bottom gradient scrim for legible title & controls
            Rectangle {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                height: Math.round(parent.height * 0.62)
                gradient: Gradient {
                    GradientStop {
                        position: 0.0
                        color: "transparent"
                    }
                    GradientStop {
                        position: 0.45
                        color: Qt.rgba(0.05, 0.05, 0.08, 0.80)
                    }
                    GradientStop {
                        position: 1.0
                        color: Qt.rgba(0.04, 0.04, 0.06, 0.95)
                    }
                }
            }

            // Click target for opening game details (behind top/bottom buttons)
            StateLayer {
                onClicked: root.clicked()
            }

            // Top badges: launcher pill (left) + favorite star (right)
            RowLayout {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Tokens.padding.small
                spacing: Tokens.spacing.extraSmall

                Rectangle {
                    implicitWidth: Math.ceil(lTxt.implicitWidth) + Tokens.padding.small * 2
                    implicitHeight: Math.ceil(lTxt.implicitHeight) + 6
                    radius: Tokens.rounding.full
                    color: Qt.rgba(0.06, 0.06, 0.09, 0.78)
                    border.width: 1
                    border.color: Qt.rgba(1, 1, 1, 0.14)

                    StyledText {
                        id: lTxt

                        anchors.centerIn: parent
                        text: root.game?.viaLauncher ? (Games.launcherNames[root.game.viaLauncher] ?? root.game.viaLauncher) : (Games.launcherNames[root.game?.launcher] ?? "")
                        color: "#f2f4f8"
                        font: Tokens.font.label.small
                    }
                }

                Item {
                    Layout.fillWidth: true
                }

                StyledRect {
                    implicitWidth: 30
                    implicitHeight: 30
                    radius: Tokens.rounding.full
                    color: Qt.rgba(0.06, 0.06, 0.09, 0.75)
                    opacity: root.isFav || root.hovered || ShellState.touchMode ? 1 : 0 // (a finger can't hover)

                    Behavior on opacity {
                        Anim {}
                    }

                    StateLayer {
                        color: "#ffffff"
                        onClicked: root.favoriteToggled()
                    }

                    MaterialIcon {
                        anchors.centerIn: parent
                        text: "star"
                        fill: root.isFav ? 1 : 0
                        color: root.isFav ? "#ffd54f" : "#e2e6ee"
                        fontStyle: Tokens.font.icon.small
                    }
                }
            }

            // Bottom title, metadata badges, and hover quick-play
            ColumnLayout {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                anchors.margins: Tokens.padding.medium
                spacing: Tokens.spacing.extraSmall

                // Active feature badges
                Flow {
                    Layout.fillWidth: true
                    visible: root.shown?.mangohud || root.shown?.perf || root.hasGamescope || root.isHidden || root.game?.state === "updating"
                    spacing: 4

                    Repeater {
                        model: {
                            const tags = [];
                            if (root.game?.state === "updating")
                                tags.push(Tr.tr("Updating"));
                            if (root.isHidden)
                                tags.push(Tr.tr("Hidden"));
                            if (root.hasGamescope)
                                tags.push("GS");
                            if (root.shown?.mangohud)
                                tags.push("HUD");
                            if (root.shown?.perf)
                                tags.push("Perf");
                            return tags;
                        }

                        Rectangle {
                            required property string modelData

                            implicitWidth: Math.ceil(tagTxt.implicitWidth) + 10
                            implicitHeight: Math.ceil(tagTxt.implicitHeight) + 4
                            radius: Tokens.rounding.small
                            color: Qt.alpha(Colours.palette.m3primary, 0.88)

                            StyledText {
                                id: tagTxt

                                anchors.centerIn: parent
                                text: modelData
                                color: Colours.palette.m3onPrimary
                                font: Tokens.font.label.small
                            }
                        }
                    }
                }

                StyledText {
                    Layout.fillWidth: true
                    text: root.game?.title ?? ""
                    color: "#ffffff"
                    font: Tokens.font.title.small
                    maximumLineCount: 2
                    wrapMode: Text.WordWrap
                    elide: Text.ElideRight
                }

                StyledText {
                    Layout.fillWidth: true
                    text: [
                        root.game?.size > 0 ? Units.formatBytes(root.game.size) : "",
                        root.customCount > 0 ? (root.customCount === 1 ? Tr.tr("1 tweak") : Tr.tr("%1 tweaks").arg(root.customCount)) : ""
                    ].filter(Boolean).join(" · ") || Tr.tr("Ready")
                    color: Qt.rgba(1, 1, 1, 0.72)
                    font: Tokens.font.label.small
                    elide: Text.ElideRight
                }

                // Quick Play button revealed smoothly on hover
                RowLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: root.hovered ? Tokens.spacing.extraSmall : 0
                    implicitHeight: root.hovered ? playBtn.implicitHeight : 0
                    opacity: root.hovered ? 1 : 0
                    clip: true
                    spacing: Tokens.spacing.extraSmall

                    Behavior on implicitHeight {
                        Anim {
                            type: Anim.FastSpatial
                        }
                    }

                    Behavior on opacity {
                        Anim {}
                    }

                    TextButton {
                        id: playBtn

                        Layout.fillWidth: true
                        visible: root.game?.state !== "updating"
                        text: Tr.tr("Play")
                        type: TextButton.Filled
                        onClicked: root.playClicked()
                    }

                    IconButton {
                        icon: "tune"
                        type: IconButton.Tonal
                        onClicked: root.clicked()
                    }
                }
            }
        }
    }
}
