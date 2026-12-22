pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Caelestia.Config
import Caelestia.I18n
import qs.components
import qs.components.containers
import qs.services
import qs.modules.nexus

// What the settings search finds: matching pages first, then the settings on
// them (from SearchIndex). Picking one opens its page (and sub-page) and
// flashes the setting.
VerticalFadeFlickable {
    id: root

    required property NexusState nState
    readonly property string query: nState.searchText.trim().toLowerCase()
    readonly property var results: query ? SearchIndex.search(query) : []

    function openFirst(): void {
        if (results.length > 0)
            nState.goTo(results[0]);
    }

    onQueryChanged: {
        if (query)
            SearchIndex.ensureLoaded();
    }

    Component.onCompleted: {
        if (query)
            SearchIndex.ensureLoaded();
    }

    contentHeight: content.implicitHeight
    clip: true

    ColumnLayout {
        id: content

        anchors.left: parent.left
        anchors.right: parent.right
        spacing: Tokens.spacing.extraSmall

        StyledText {
            Layout.fillWidth: true
            Layout.topMargin: Tokens.padding.large
            visible: root.query && root.results.length === 0
            horizontalAlignment: Text.AlignHCenter
            text: Tr.tr("No settings match \"%1\"").arg(root.nState.searchText.trim())
            color: Colours.palette.m3onSurfaceVariant
            font: Tokens.font.body.medium
            wrapMode: Text.WordWrap
        }

        // Grouped by page like the pages' tree (the page with the best match first); the first
        // match is a filled pill (Enter opens it)
        Repeater {
            model: {
                const groups = [];
                root.results.forEach((r, i) => {
                    let g = groups.find(x => x.page === r.page);
                    if (!g) {
                        g = {
                            page: r.page,
                            items: []
                        };
                        groups.push(g);
                    }
                    g.items.push(Object.assign({}, r, {
                        rank: i
                    }));
                });
                return groups;
            }

            ColumnLayout {
                id: group

                required property var modelData
                required property int index
                readonly property var page: PageRegistry.pages[modelData.page]

                Layout.fillWidth: true
                Layout.topMargin: index === 0 ? Tokens.padding.small : Tokens.spacing.small
                spacing: Tokens.spacing.extraSmall / 2

                RowLayout {
                    Layout.fillWidth: true
                    Layout.leftMargin: Tokens.padding.medium
                    Layout.rightMargin: Tokens.padding.medium
                    Layout.topMargin: Tokens.padding.extraSmall
                    Layout.bottomMargin: Tokens.padding.extraSmall
                    spacing: Tokens.spacing.medium

                    MaterialIcon {
                        text: group.page?.icon ?? "tune"
                        color: Colours.palette.m3primary
                        fontStyle: Tokens.font.icon.small
                    }

                    StyledText {
                        Layout.fillWidth: true
                        text: group.page?.label ?? ""
                        color: Colours.palette.m3primary
                        font: Tokens.font.label.large
                        elide: Text.ElideRight
                    }
                }

                Repeater {
                    model: group.modelData.items

                    StyledRect {
                        id: item

                        required property var modelData
                        readonly property bool best: modelData.rank === 0
                        // The place, without the page's name (it's the group's)
                        readonly property string where: {
                            const w = modelData.where ?? "";
                            const name = group.page?.label ?? "";
                            return w.startsWith(name + " › ") ? w.slice(name.length + 3) : w === name ? "" : w;
                        }

                        Layout.fillWidth: true
                        implicitHeight: layout.implicitHeight + Tokens.padding.small * 2
                        radius: Tokens.rounding.full
                        color: best ? Colours.palette.m3primary : "transparent"

                        StateLayer {
                            color: item.best ? Colours.palette.m3onPrimary : Colours.palette.m3onSurface
                            onClicked: root.nState.goTo(item.modelData)
                        }

                        RowLayout {
                            id: layout

                            anchors.fill: parent
                            anchors.leftMargin: Tokens.padding.largeIncreased + Tokens.padding.small
                            anchors.rightMargin: Tokens.padding.medium
                            spacing: Tokens.spacing.medium

                            MaterialIcon {
                                text: item.modelData.path.length === 0 ? (item.modelData.icon || "tune") : item.modelData.icon ? "subdirectory_arrow_right" : "tune"
                                color: item.best ? Colours.palette.m3onPrimary : Colours.palette.m3onSurfaceVariant
                                fontStyle: Tokens.font.icon.small
                            }

                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 0

                                StyledText {
                                    Layout.fillWidth: true
                                    text: item.modelData.title
                                    color: item.best ? Colours.palette.m3onPrimary : Colours.palette.m3onSurface
                                    font: Tokens.font.body.small
                                    elide: Text.ElideRight
                                }

                                StyledText {
                                    Layout.fillWidth: true
                                    visible: text
                                    text: item.where
                                    color: item.best ? Qt.alpha(Colours.palette.m3onPrimary, 0.75) : Colours.palette.m3onSurfaceVariant
                                    font: Tokens.font.label.small
                                    elide: Text.ElideRight
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
