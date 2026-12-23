import QtQuick

// Workaround for Qt 6 QQuickItemView bug: delegates created or cached outside
// the viewport stay culled (QQuickItemPrivate::culled) when view transitions
// animate them into view, because QQuickItemView::showVisibleItems() does not
// re-run on transition progress or completion unless viewportMoved() fires.
QtObject {
    id: root

    required property var view

    readonly property bool active: Boolean(view) && (Boolean(view.move?.running)
        || Boolean(view.displaced?.running)
        || Boolean(view.addDisplaced?.running)
        || Boolean(view.removeDisplaced?.running)
        || Boolean(view.moveDisplaced?.running)
        || Boolean(view.add?.running)
        || Boolean(view.populate?.running))

    function refresh(): void {
        const v = root.view;
        if (!v || v.moving || v.dragging || v.flicking || v.count === 0)
            return;
        const horizontal = (v.orientation !== undefined && v.orientation === ListView.Horizontal)
            || (v.flow !== undefined && v.flow === GridView.FlowTopToBottom);
        if (horizontal) {
            const cx = v.contentX;
            v.contentX = cx + 0.001;
            v.contentX = cx;
        } else {
            const cy = v.contentY;
            v.contentY = cy + 0.001;
            v.contentY = cy;
        }
    }

    onActiveChanged: {
        _over = false;
        if (!active)
            Qt.callLater(refresh);
    }

    // `running` of a transition can stay true for ever: Qt doesn't count one down whose row was destroyed on the
    // way. So: only while the list shows, and never longer than any of its transitions takes.
    property bool _over: false

    readonly property FrameAnimation _frame: FrameAnimation {
        running: root.active && !root._over && Boolean(root.view?.visible)
        onRunningChanged: if (running) reset()
        onTriggered: {
            root.refresh();
            if (elapsedTime > 2)
                root._over = true;
        }
    }

    readonly property Connections _watch: Connections {
        function onCountChanged(): void {
            root._over = false;
        }

        target: root.view
    }
}
