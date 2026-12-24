import QtQuick
import QtQuick.Shapes
import Caelestia
import Caelestia.Config
import qs.services

MouseArea {
    id: root

    property bool disabled
    property bool showHoverBackground: true
    property bool manualPressOverride
    property bool manualHoverOverride
    readonly property alias rect: base

    // A finger held still: what a right-click does (a finger has no second button). Only where
    // right-clicks are taken; elsewhere a long press stays a slow click.
    signal held(x: real, y: real)
    // The press under way, or the last one, is a finger's
    property bool byTouch
    // Small controls take a finger a little beyond their edges too (their looks don't change)
    readonly property real slopX: ShellState.touchMode ? Math.max(0, Math.min(6, (44 - width) / 2)) : 0
    readonly property real slopY: ShellState.touchMode ? Math.max(0, Math.min(6, (44 - height) / 2)) : 0

    property bool shapeMorph
    property real stateOpacity: containsMouse || manualHoverOverride ? 0.08 : 0

    property real pressX: width / 2
    property real pressY: height / 2
    property real circleRadius
    // Most of these are never pressed: the ripple is made at the first press
    property real rippleOpacity: 0
    property bool rippled

    property alias color: base.color
    property alias radius: base.radius
    property alias topLeftRadius: base.topLeftRadius
    property alias topRightRadius: base.topRightRadius
    property alias bottomLeftRadius: base.bottomLeftRadius
    property alias bottomRightRadius: base.bottomRightRadius

    readonly property real endRadius: {
        const d1 = distSq(0, 0);
        const d2 = distSq(width, 0);
        const d3 = distSq(0, height);
        const d4 = distSq(width, height);
        return (Math.sqrt(Math.max(d1, d2, d3, d4)) + (shapeMorph ? 24 : 0)) * 1.3;
    }
    property real endRadiusAtPress

    function distSq(x: real, y: real): real {
        return (pressX - x) ** 2 + (pressY - y) ** 2;
    }

    function clamp(r: real): real {
        return Math.max(0, Math.min(r, width / 2, height / 2));
    }

    function press(x: real, y: real): void {
        rippled = true;
        pressX = x;
        pressY = y;
        fadeAnim.complete();
        circleRadius = 0;
        rippleOpacity = 0.1;
        rippleAnim.restart();
        endRadiusAtPress = endRadius;
    }

    anchors.fill: parent
    enabled: !disabled
    cursorShape: disabled ? undefined : Qt.PointingHandCursor
    hoverEnabled: true
    pressAndHoldInterval: 450
    containmentMask: slopX > 0 || slopY > 0 ? reach : null

    onPressed: e => {
        byTouch = e.source !== Qt.MouseEventNotSynthesized;
        press(e.x, e.y);
    }
    onPressAndHold: e => {
        if (byTouch && (acceptedButtons & Qt.RightButton))
            held(e.x, e.y);
        else
            e.accepted = false; // (then the click still comes)
    }
    onExited: byTouch = false

    QtObject {
        id: reach

        function contains(p: point): bool {
            return p.x >= -root.slopX && p.x <= root.width + root.slopX && p.y >= -root.slopY && p.y <= root.height + root.slopY;
        }
    }

    onPressedChanged: {
        if (!(pressed || manualPressOverride) && !rippleAnim.running && rippleOpacity > 0)
            fadeAnim.start();
    }

    onManualPressOverrideChanged: {
        if (!(pressed || manualPressOverride) && circleRadius > endRadiusAtPress * 0.99 && !fadeAnim.running)
            fadeAnim.start();
    }

    onCircleRadiusChanged: {
        if (!(pressed || manualPressOverride) && circleRadius > endRadiusAtPress * 0.99 && !fadeAnim.running)
            fadeAnim.start();
    }

    Anim {
        id: rippleAnim

        alwaysRunToEnd: true
        target: root
        property: "circleRadius"
        to: root.endRadius
        easing: Tokens.anim.standard
        duration: Tokens.anim.durations.expressiveSlowEffects * 2
    }

    Anim {
        id: fadeAnim

        target: root
        property: "rippleOpacity"
        to: 0
        type: Anim.SlowEffects
    }

    StyledRect {
        id: base

        anchors.fill: parent
        opacity: root.stateOpacity
        color: Colours.palette.m3onSurface
        // Pick up radius from parent if it has one (parent can be anything with radius props)
        // qmllint disable missing-property
        radius: root.parent?.radius ?? 0
        topLeftRadius: root.parent?.topLeftRadius ?? radius ?? 0
        topRightRadius: root.parent?.topRightRadius ?? radius ?? 0
        bottomLeftRadius: root.parent?.bottomLeftRadius ?? radius ?? 0
        bottomRightRadius: root.parent?.bottomRightRadius ?? radius ?? 0
        // qmllint enable missing-property
    }

    Loader {
        anchors.fill: parent
        active: root.rippled

        sourceComponent: Shape {
            opacity: root.rippleOpacity
            visible: opacity > 0
            preferredRendererType: Shape.CurveRenderer

            ShapePath {
                strokeWidth: 0
                strokeColor: "transparent"
                fillColor: base.color
                fillGradient: RadialGradient {
                    centerX: root.pressX
                    centerY: root.pressY
                    centerRadius: root.circleRadius
                    focalX: centerX
                    focalY: centerY

                    GradientStop {
                        position: 0
                        color: Qt.alpha(base.color, 1)
                    }
                    GradientStop {
                        position: CUtils.clamp(1 - 0.2 * root.endRadius / root.circleRadius, 0.01, 0.99)
                        color: Qt.alpha(base.color, 1)
                    }
                    GradientStop {
                        position: 1
                        color: Qt.alpha(base.color, CUtils.clamp((root.circleRadius / root.endRadius - 0.9) / 0.1, 0, 1))
                    }
                }

                startX: root.clamp(base.topLeftRadius)
                startY: 0

                PathLine {
                    x: root.width - root.clamp(base.topRightRadius)
                    y: 0
                }
                PathArc {
                    relativeX: root.clamp(base.topRightRadius)
                    relativeY: root.clamp(base.topRightRadius)
                    radiusX: root.clamp(base.topRightRadius)
                    radiusY: root.clamp(base.topRightRadius)
                }
                PathLine {
                    x: root.width
                    y: root.height - root.clamp(base.bottomRightRadius)
                }
                PathArc {
                    relativeX: -root.clamp(base.bottomRightRadius)
                    relativeY: root.clamp(base.bottomRightRadius)
                    radiusX: root.clamp(base.bottomRightRadius)
                    radiusY: root.clamp(base.bottomRightRadius)
                }
                PathLine {
                    x: root.clamp(base.bottomLeftRadius)
                    y: root.height
                }
                PathArc {
                    relativeX: -root.clamp(base.bottomLeftRadius)
                    relativeY: -root.clamp(base.bottomLeftRadius)
                    radiusX: root.clamp(base.bottomLeftRadius)
                    radiusY: root.clamp(base.bottomLeftRadius)
                }
                PathLine {
                    x: 0
                    y: root.clamp(base.topLeftRadius)
                }
                PathArc {
                    x: root.clamp(base.topLeftRadius)
                    y: 0
                    radiusX: root.clamp(base.topLeftRadius)
                    radiusY: root.clamp(base.topLeftRadius)
                }
            }
        }
    }

    Behavior on stateOpacity {
        Anim {
            type: Anim.DefaultEffects
        }
    }
}
