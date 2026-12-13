pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts

import qs.modules.common
import qs.modules.common.widgets
import qs.modules.ii.audioPlayer.components
import qs.services

/** The rail: what is playing, the places to find music, the library and the settings */
Item {
    id: root

    required property var controller
    property bool forceCollapsed: false
    property bool userCollapsed: false
    readonly property bool collapsed: root.forceCollapsed || root.userCollapsed
    /// An opened album or artist keeps the tab it was opened from lit
    readonly property string section: {
        const c = root.controller;
        if (c.settingsOpen)
            return "settings";
        if (c.nowOpen)
            return "now";
        return c.currentTab === "library" ? "library:" + c.librarySection : c.currentTab;
    }

    implicitWidth: root.collapsed ? AudioPlayerStyle.railWidthCollapsed : AudioPlayerStyle.railWidth
    Behavior on implicitWidth {
        enabled: !Appearance.reducedMotion
        animation: Appearance.animation.elementMove.numberAnimation.createObject(this)
    }

    /// People asking to join and songs suggested, waiting on the host
    readonly property int waiting: (MusicService.together.requests?.length ?? 0)
        + (MusicService.together.suggestions?.length ?? 0)

    function row(key: string, label: string, icon: string): var {
        return { key: key, label: label, icon: icon, active: root.section === key };
    }

    function trigger(row: var): void {
        if (row.key === "now")
            root.controller.openNow();
        else if (row.key === "settings")
            root.controller.toggleSettings();
        else if (row.key.startsWith("library:"))
            root.controller.openLibrary(row.key.slice(8));
        else
            root.controller.selectTab(row.key);
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        Item {
            Layout.fillWidth: true
            implicitHeight: 56

            HoverHandler { id: brandHover }

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: root.collapsed ? 0 : 4
                anchors.rightMargin: root.collapsed ? 0 : 4
                spacing: 12

                MaterialShapeWrappedMaterialSymbol {
                    visible: !root.collapsed
                    shape: brandHover.hovered ? MaterialShape.Shape.Sunny : MaterialShape.Shape.Flower
                    text: "music_note"
                    iconSize: 22
                    fill: 1
                    padding: 11
                    color: Appearance.colors.colPrimary
                    colSymbol: Appearance.colors.colOnPrimary
                }

                ColumnLayout {
                    visible: !root.collapsed
                    Layout.fillWidth: true
                    spacing: 2
                    StyledText {
                        text: Translation.tr("Music")
                        font.family: Appearance.font.family.title
                        font.pixelSize: 23
                        font.variableAxes: AudioPlayerStyle.axesDisplay
                        color: Appearance.colors.colOnSurface
                    }
                    StyledText {
                        Layout.fillWidth: true
                        text: "YouTube Music"
                        elide: Text.ElideRight
                        font.pixelSize: 11
                        font.variableAxes: AudioPlayerStyle.axesCondensed
                        color: Appearance.colors.colSubtext
                    }
                }

                AudioIconButton {
                    Layout.alignment: root.collapsed ? Qt.AlignHCenter : Qt.AlignVCenter
                    Layout.fillWidth: root.collapsed
                    size: 38
                    iconSize: 20
                    enabled: !root.forceCollapsed
                    symbol: root.collapsed ? "left_panel_open" : "left_panel_close"
                    tip: root.collapsed ? Translation.tr("Expand sidebar") : Translation.tr("Collapse sidebar")
                    onClicked: root.userCollapsed = !root.userCollapsed
                }
            }
        }

        Flickable {
            id: flick
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.topMargin: 4
            contentWidth: width
            contentHeight: column.implicitHeight + 8
            boundsBehavior: Flickable.StopAtBounds
            clip: true

            WheelScroll {}

            ColumnLayout {
                id: column
                width: flick.width
                spacing: 0

                M3ERailGroup {
                    Layout.fillWidth: true
                    collapsed: root.collapsed
                    rows: [
                        root.row("now", Translation.tr("Now playing"), "graphic_eq"),
                        root.row("home", Translation.tr("Home"), "home"),
                        root.row("search", Translation.tr("Search"), "search"),
                        Object.assign(root.row("queue", Translation.tr("Queue"), "queue_music"),
                            { badge: !root.collapsed && MusicService.queue.length > 0 ? MusicService.queue.length : null }),
                        Object.assign(root.row("together", Translation.tr("Listen together"), "group"),
                            { badge: !root.collapsed && root.waiting > 0 ? root.waiting : null })
                    ]
                    onRowTriggered: row => root.trigger(row)
                }

                M3ECollapsibleSection {
                    Layout.fillWidth: true
                    title: Translation.tr("Library")
                    collapsed: root.collapsed

                    M3ERailGroup {
                        Layout.fillWidth: true
                        collapsed: root.collapsed
                        rows: root.controller.librarySections.map(s => root.row("library:" + s.id, s.label, s.icon))
                        onRowTriggered: row => root.trigger(row)
                    }
                }
            }
        }

        M3ERailGroup {
            Layout.fillWidth: true
            Layout.topMargin: 8
            collapsed: root.collapsed
            rows: [root.row("settings", Translation.tr("Settings"), "settings")]
            onRowTriggered: row => root.trigger(row)
        }
    }
}
