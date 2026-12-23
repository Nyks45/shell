import QtQuick

// Mouse wheel scrolling for a ListView or GridView that stays clickable (put it inside one, with
// `view` set to it). A Flickable turns the wheel into a flick, and takes a click made during a
// flick just to stop it: the first click after scrolling was lost. This glides over the same
// distance with an animation instead (StyledFlickable does the same). Touchpads and fingers are
// the view's own business.
WheelHandler {
    id: root

    required property Flickable view
    // Come to rest on multiples of this (a list of cards of one height)
    property real step: 0
    property real to

    readonly property NumberAnimation glide: NumberAnimation {
        target: root.view
        property: "contentY"
        easing.type: Easing.OutQuad
    }

    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    enabled: view.interactive && view.contentHeight > view.height
    onWheel: event => {
        if (event.pixelDelta.y !== 0 || event.angleDelta.y === 0) {
            glide.stop();
            event.accepted = false;
            return;
        }
        view.cancelFlick();
        const v = view.maximumFlickVelocity / 4;
        const a = Math.max(1, view.flickDeceleration);
        const minY = view.originY - view.topMargin;
        const maxY = Math.max(minY, view.originY + view.contentHeight + view.bottomMargin - view.height);
        // From where a running glide is heading, so quick notches add up
        const from = glide.running ? to : view.contentY;
        const notches = event.angleDelta.y / 120;
        let y = from - notches * (step > 0 ? step : Math.round(v * v / (2 * a)));
        if (step > 0 && Math.abs(notches) >= 1)
            y = minY + Math.round((y - minY) / step) * step;
        to = Math.max(minY, Math.min(maxY, Math.round(y)));
        glide.to = to;
        glide.duration = step > 0 ? 200 : Math.round(v / a * 1000);
        glide.restart();
        event.accepted = true;
    }
}
