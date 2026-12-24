import QtQuick
import Quickshell
import M3Shapes
import qs.widgets.components
import qs.widgets.services
import qs.widgets.theme
import QtQuick.Layouts
import Caelestia.Config
import qs.services as Shell

Item {
    id: root

    property string shapeName: "Cookie12Sided"
    property real baseSize: 220
    property string colorRole: "primary"
    property bool showSeconds: true
    property bool showDate: true
    property bool showNumbers: false
    property string tickStyle: "hours"
    // "analog" (the widget's own) or "digital" (the shell's desktop clock, in a glass plate): the shell's
    // separate Desktop clock is this widget now
    property string clockFace: "analog"
    readonly property bool digital: clockFace === "digital"
    readonly property bool showTicks: tickStyle !== "off"
    property bool live: true
    readonly property var colors: Widgets.palette(colorRole)

    property real size: baseSize

    Behavior on size {
        enabled: !Widgets.resizing
        NumberAnimation {
            duration: Theme.anim.island
            easing.type: Easing.OutBack
            easing.overshoot: Theme.anim.overshoot
        }
    }

    implicitWidth: size
    implicitHeight: digital ? size * Widgets.digitalClockAspect : size

    readonly property date now: clock.date
    readonly property real ticks: Math.floor((now.getTime() - now.getTimezoneOffset() * 60000) / 1000)
    readonly property real minuteTicks: Math.floor(ticks / 60)

    property real shownSecond: ticks * 6
    property real shownMinute: minuteTicks * 6
    property real shownHour: minuteTicks * 0.5

    readonly property date dayDate: root.digital ? Shell.Time.minuteDate : clock.date
    readonly property int dayKey: dayDate.getFullYear() * 10000 + dayDate.getMonth() * 100 + dayDate.getDate()
    readonly property string analogDateStr: (dayKey, dayDate.toLocaleString(Qt.locale("en_US"), "ddd d"))
    readonly property string digitalMonthStr: (dayKey, Qt.formatDate(dayDate, "MMMM").toUpperCase())
    readonly property string digitalDayStr: (dayKey, Qt.formatDate(dayDate, "dd"))
    readonly property string digitalWeekdayStr: (dayKey, Qt.formatDate(dayDate, "dddd"))

    Behavior on shownSecond {
        enabled: root.showSeconds && !root.digital && root.live
        NumberAnimation {
            duration: Theme.anim.medium
            easing.type: Easing.BezierSpline
            easing.bezierCurve: Theme.anim.standard
        }
    }

    Behavior on shownMinute {
        enabled: !root.digital && root.live
        NumberAnimation {
            duration: Theme.anim.slow
            easing.type: Easing.OutBack
            easing.overshoot: Theme.anim.overshoot
        }
    }

    Behavior on shownHour {
        enabled: !root.digital && root.live
        NumberAnimation {
            duration: Theme.anim.slow
            easing.type: Easing.OutBack
            easing.overshoot: Theme.anim.overshoot
        }
    }

    // (in steps of one pixel at its edge: smaller ones cost a frame each and show nothing)
    readonly property real secondStep: 57.3 / Math.max(50, size)
    readonly property real secondAngle: (Math.round(shownSecond / secondStep) * secondStep) % 360
    readonly property real minuteAngle: shownMinute % 360
    readonly property real hourAngle: shownHour % 360

    property int version: 0
    property bool ready: false
    property real innerTarget: 0.4
    property real innerRatio: innerTarget
    readonly property real inner: innerRatio * size

    Behavior on innerRatio {
        enabled: root.ready
        NumberAnimation {
            duration: Theme.anim.slow
            easing.type: Easing.BezierSpline
            easing.bezierCurve: Theme.anim.emphasizedDecel
        }
    }

    function remeasure() {
        if (ref.width <= 0) return;
        let least = ref.width / 2;
        for (let a = 0; a < 360; a += 4) least = Math.min(least, ref.distanceAtAngle(a));
        innerTarget = Math.max(0.2, least / ref.width);
        version++;
        ready = true;
    }

    function edgeFrame(angle) {
        if (!ready) {
            const a = angle * Math.PI / 180;
            return { x: size / 2 + 0.4 * size * Math.sin(a), y: size / 2 - 0.4 * size * Math.cos(a), nx: Math.sin(a), ny: -Math.cos(a) };
        }
        const k = size / ref.width;
        const before = ref.pointAtAngle(angle - 1.5);
        const after = ref.pointAtAngle(angle + 1.5);
        const edge = ref.pointAtAngle(angle);
        const tx = after.x - before.x;
        const ty = after.y - before.y;
        const length = Math.hypot(tx, ty) || 1;
        return {
            x: size / 2 + (edge.x - ref.width / 2) * k,
            y: size / 2 + (edge.y - ref.height / 2) * k,
            nx: ty / length,
            ny: -tx / length
        };
    }

    function edgeRatio(angle) {
        if (!ready) return 0.4;
        return Math.min(ref.distanceAtAngle(angle) / ref.width, innerTarget * 1.25);
    }

    readonly property real handWidth: Math.max(4, size * 0.06)
    readonly property real dotSize: Math.max(6, size * 0.06)
    readonly property real numberSize: Math.max(8, size * 0.075)
    readonly property real tickInset: showTicks ? size * 0.075 : 0
    readonly property real numberDistance: inner - numberSize * 1.1 - tickInset

    SystemClock {
        id: clock
        enabled: root.live && !root.digital
        precision: root.showSeconds ? SystemClock.Seconds : SystemClock.Minutes
    }

    GlassShape {
        id: face
        visible: !root.digital
        anchors.fill: parent
        shape: MaterialShape[root.shapeName] ?? MaterialShape.Cookie12Sided
        fill: root.colors.fill
        animationDuration: Theme.anim.slow
        animationEasing.type: Easing.OutBack
        animationEasing.overshoot: Theme.anim.overshoot

    }

    MaterialShape {
        id: ref
        width: 200
        height: 200
        visible: false
        shape: face.shape
        animationDuration: 0

        onShapeChanged: Qt.callLater(root.remeasure)
        Component.onCompleted: Qt.callLater(root.remeasure)
    }

    Repeater {
        model: root.digital ? 0 : root.tickStyle === "all" ? 60 : root.tickStyle === "hours" ? 12 : 0

        Rectangle {
            required property int index
            readonly property real angle: index * (root.tickStyle === "all" ? 6 : 30)
            readonly property bool major: root.tickStyle === "hours" || index % 5 === 0
            readonly property var frame: (root.version, root.edgeFrame(angle))
            readonly property real length: root.size * (major ? 0.07 : 0.035)
            readonly property real reach: root.size * 0.03 + length / 2

            property real ex: frame.x
            property real ey: frame.y
            property real nx: frame.nx
            property real ny: frame.ny

            Behavior on ex { enabled: root.ready; NumberAnimation { duration: Theme.anim.slow; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.anim.emphasizedDecel } }
            Behavior on ey { enabled: root.ready; NumberAnimation { duration: Theme.anim.slow; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.anim.emphasizedDecel } }
            Behavior on nx { enabled: root.ready; NumberAnimation { duration: Theme.anim.slow; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.anim.emphasizedDecel } }
            Behavior on ny { enabled: root.ready; NumberAnimation { duration: Theme.anim.slow; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.anim.emphasizedDecel } }

            x: ex - nx * reach - width / 2
            y: ey - ny * reach - height / 2
            width: Math.max(major ? 2.5 : 1.5, root.size * (major ? 0.014 : 0.008))
            height: length
            radius: width / 2
            rotation: Math.atan2(nx, -ny) * 180 / Math.PI
            antialiasing: true
            color: Qt.alpha(root.colors.text, major ? 0.9 : 0.4)
        }
    }

    Repeater {
        model: root.showNumbers && !root.digital ? 12 : 0

        Text {
            required property int index
            readonly property real angle: (index + 1) * 30
            readonly property real distance: root.numberDistance

            x: root.width / 2 + distance * Math.sin(angle * Math.PI / 180) - width / 2
            y: root.height / 2 - distance * Math.cos(angle * Math.PI / 180) - height / 2
            text: index + 1
            font.family: Theme.font.family
            font.pixelSize: root.numberSize
            font.weight: Font.DemiBold
            color: Qt.alpha(root.colors.text, 0.7)
        }
    }

    Text {
        id: dateText

        property real sideRatio: (root.version, root.edgeRatio(180))
        readonly property real free: root.showNumbers ? root.numberDistance - root.numberSize * 0.9 : sideRatio * root.size - root.tickInset - root.size * 0.05
        readonly property real reach: Math.max(0, Math.min(root.inner * 0.5, Math.sqrt(Math.max(0, free * free - width * width / 4)) - height / 2))

        Behavior on sideRatio {
            enabled: root.ready
            NumberAnimation { duration: Theme.anim.slow; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.anim.emphasizedDecel }
        }

        visible: root.showDate && !root.digital
        x: root.width / 2 - width / 2
        y: root.height / 2 - height / 2 + reach
        text: root.analogDateStr
        font.family: Theme.font.family
        font.pixelSize: root.numberSize
        font.weight: Font.DemiBold
        color: root.colors.text
    }

    Rectangle {
        id: hourHand
        visible: !root.digital

        readonly property real length: root.inner * 0.55

        x: root.width / 2 - width / 2
        y: root.height / 2 - length
        width: root.handWidth
        height: length + width / 2
        radius: width / 2
        color: root.colors.text
        antialiasing: true

        transform: Rotation {
            origin.x: hourHand.width / 2
            origin.y: hourHand.length
            angle: root.hourAngle
        }
    }

    Rectangle {
        id: minuteHand
        visible: !root.digital

        readonly property real length: root.inner * 0.82

        x: root.width / 2 - width / 2
        y: root.height / 2 - length
        width: root.handWidth
        height: length + width / 2
        radius: width / 2
        color: Qt.alpha(root.colors.text, 0.6)
        antialiasing: true

        transform: Rotation {
            origin.x: minuteHand.width / 2
            origin.y: minuteHand.length
            angle: root.minuteAngle
        }
    }

    Rectangle {
        id: secondDot

        readonly property real distance: Math.max(root.inner * 0.5, (root.ready && face.width > 0 ? face.distanceAtAngle(root.secondAngle) : root.inner) - root.dotSize * 1.4 - root.tickInset)

        visible: root.showSeconds && !root.digital
        x: root.width / 2 + distance * Math.sin(root.secondAngle * Math.PI / 180) - width / 2
        y: root.height / 2 - distance * Math.cos(root.secondAngle * Math.PI / 180) - height / 2
        width: root.dotSize
        height: width
        radius: width / 2
        color: root.colors.text
    }

    // Digital face: the shell's desktop clock (hour : minute | month, day, weekday)
    GlassRect {
        anchors.fill: parent
        visible: root.digital
        fill: root.colors.fill
        radius: height * 0.32

        RowLayout {
            id: digitalRow

            readonly property real unit: parent.height / 100
            readonly property string fontFamily: GlobalConfig.appearance.font.clock

            anchors.centerIn: parent
            spacing: unit * 9
            scale: Math.min(1, (parent.width - parent.height * 0.3) / Math.max(1, implicitWidth))

            RowLayout {
                spacing: digitalRow.unit * 2

                Text {
                    text: Shell.Time.hourStr
                    font.family: digitalRow.fontFamily
                    font.pixelSize: digitalRow.unit * 62
                    font.weight: Font.Bold
                    color: Colors.primary
                }
                Text {
                    Layout.topMargin: -digitalRow.unit * 10
                    text: ":"
                    font.family: digitalRow.fontFamily
                    font.pixelSize: digitalRow.unit * 62
                    color: Colors.tertiary
                    opacity: 0.8
                }
                Text {
                    text: Shell.Time.minuteStr
                    font.family: digitalRow.fontFamily
                    font.pixelSize: digitalRow.unit * 62
                    font.weight: Font.Bold
                    color: Colors.secondary
                }
                Text {
                    Layout.alignment: Qt.AlignTop
                    Layout.topMargin: digitalRow.unit * 12
                    visible: Shell.Time.amPmStr !== ""
                    text: Shell.Time.amPmStr
                    font.family: digitalRow.fontFamily
                    font.pixelSize: digitalRow.unit * 16
                    color: Colors.secondary
                }
            }

            Rectangle {
                visible: root.showDate
                Layout.fillHeight: true
                Layout.preferredWidth: Math.max(2, digitalRow.unit * 3)
                Layout.topMargin: digitalRow.unit * 10
                Layout.bottomMargin: digitalRow.unit * 10
                radius: width / 2
                color: Colors.primary
                opacity: 0.8
            }

            ColumnLayout {
                visible: root.showDate
                spacing: 0

                Text {
                    text: root.digitalMonthStr
                    font.family: digitalRow.fontFamily
                    font.pixelSize: digitalRow.unit * 17
                    font.letterSpacing: digitalRow.unit * 2.5
                    font.weight: Font.Bold
                    color: Colors.secondary
                }
                Text {
                    text: root.digitalDayStr
                    font.family: digitalRow.fontFamily
                    font.pixelSize: digitalRow.unit * 38
                    font.weight: Font.Bold
                    color: Colors.primary
                }
                Text {
                    text: root.digitalWeekdayStr
                    font.family: digitalRow.fontFamily
                    font.pixelSize: digitalRow.unit * 17
                    font.letterSpacing: digitalRow.unit * 1.5
                    color: Colors.secondary
                }
            }
        }
    }
}
