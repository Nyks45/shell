pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Caelestia.Images
import qs.components
import qs.services

// A music card's backdrop in the song's own colours (like Android's media notifications): the
// cover, blurred and darkened, fills the card; `accent` is the cover's main colour, brightened
// to read on it. With no cover: the card's usual colour.
// Kept in a background ClipRect separate from foreground children so PlayingBars/control
// animations never force MultiEffect (blurMax: 48) to re-render.
StyledRect {
    id: root

    property string source
    property bool needsReanalyse: false
    default property alias contentData: contentItem.data
    readonly property bool hasArt: art.status === Image.Ready
    readonly property color accent: {
        const c = analyser.dominantColour;
        if (!hasArt || c.a === 0)
            return Colours.palette.m3primary;
        // (bright and saturated enough to stand out on the dark cover)
        return Qt.hsla(c.hslHue < 0 ? 0 : c.hslHue, Math.max(0.45, c.hslSaturation), Math.max(0.68, c.hslLightness), 1);
    }
    readonly property color accentText: "#101014"

    color: Qt.alpha(Colours.palette.m3surfaceContainerHigh, 0.45)

    onVisibleChanged: {
        if (visible) {
            if (hasArt && (needsReanalyse || analyser.dominantColour.a === 0)) {
                needsReanalyse = false;
                reanalyse.restart();
            }
        } else {
            reanalyse.stop();
        }
    }

    ClipRect {
        anchors.fill: parent
        radius: root.radius
        color: "transparent"
        opacity: root.hasArt ? 1 : 0
        visible: opacity > 0

        Behavior on opacity {
            Anim {
                type: Anim.DefaultEffects
            }
        }

        Image {
            id: art

            anchors.fill: parent
            source: root.source
            fillMode: Image.PreserveAspectCrop
            asynchronous: true
            sourceSize.width: 160
            visible: false
            onStatusChanged: if (status === Image.Ready) {
                if (root.visible)
                    reanalyse.restart();
                else
                    root.needsReanalyse = true;
            }
            onSourceChanged: if (status === Image.Ready) {
                if (root.visible)
                    reanalyse.restart();
                else
                    root.needsReanalyse = true;
            }
        }

        MultiEffect {
            id: blurred

            anchors.fill: parent
            source: art
            visible: root.visible && root.hasArt
            blurEnabled: true
            blur: 1
            blurMax: 48
            saturation: 0.25
            layer.enabled: root.visible && root.hasArt
        }

        // Darkened, more at the bottom where the controls are
        Rectangle {
            anchors.fill: parent
            visible: root.hasArt
            gradient: Gradient {
                GradientStop {
                    position: 0
                    color: Qt.rgba(0, 0, 0, 0.38)
                }
                GradientStop {
                    position: 1
                    color: Qt.rgba(0, 0, 0, 0.62)
                }
            }
        }
    }

    Item {
        id: contentItem

        anchors.fill: parent
    }

    // Grab after at least one rendered frame so MultiEffect reflects the new cover
    // (ImageAnalyser.source uses QImage(path), which skips https:// / file:// URLs).
    Timer {
        id: reanalyse

        interval: 60
        onTriggered: if (root.visible && root.hasArt) analyser.requestUpdate()
    }

    ImageAnalyser {
        id: analyser

        sourceItem: root.visible && root.hasArt ? blurred : null
        rescaleSize: 64
    }
}
