pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts

import qs.services
import qs.modules.common
import qs.modules.common.widgets

/**
 * Where you are, and everything that is about the whole app rather than one note.
 *
 * New note at the top, where the mail sidebar puts Compose. The places and the notebooks
 * in the middle, each a group shaped at its ends. And at the bottom the two things that
 * are not places at all — finding a note, and changing how the app behaves — because a
 * rail that mixes "which notes am I looking at" with "find something" and "change
 * something" in one column makes all three harder to find.
 *
 * Two, and no more. A third full-width button here reads as a third place, which is
 * exactly the confusion the split was meant to end: anything else that is about the whole
 * app — the statistics, for one — belongs in the bar across the top instead.
 */
Item {
    id: root

    property bool expanded: true
    /// False while the window is too narrow for the labels.
    property bool canToggle: true
    property string scope: "all"
    /// Held down while the settings page is the one open, the way a place is while you are
    /// in it: the button opens somewhere, so it has to be able to say you are there.
    property bool settingsOpen: false
    readonly property string query: searchBox.text
    readonly property bool searchFocused: searchBox.hasActiveFocus

    signal scopePicked(string scope)
    signal createRequested()
    signal templatesRequested()
    signal settingsRequested()
    signal toggleRequested()

    // Which row of a group is held down, so its neighbours can round toward it
    property string pressedScope: ""

    function isHot(entry): bool {
        return !!entry && (root.scope === entry.id || root.pressedScope === entry.id);
    }

    clip: true

    function clearSearch(): void {
        searchBox.text = "";
    }

    function focusSearch(): void {
        searchBox.focusInput();
    }

    function clearSearchFocus(): void {
        searchBox.clearFocus();
    }

    readonly property var focusNotes: SpacesService.session && !SpacesService.session.end ? SpacesService.session.notes ?? [] : []
    readonly property var places: (root.focusNotes.length ? [
        { id: "focus", icon: "center_focus_strong", name: SpacesService.session.name }
    ] : []).concat([
        { id: "all", icon: "description", name: Translation.tr("All notes") },
        { id: "recent", icon: "history", name: Translation.tr("Recent") },
        { id: "favorites", icon: "star", name: Translation.tr("Favourites") },
        { id: "trash", icon: "delete", name: Translation.tr("Trash") }
    ])

    readonly property var notebooks: Array.from(NotesService.notebooks ?? [])

    function countFor(scopeId) {
        if (scopeId === "focus") return root.focusNotes.length;
        const live = Array.from(NotesService.index.notes ?? []).filter(note => note.trashedAt === 0);
        if (scopeId === "all")
            return live.length;
        if (scopeId === "favorites")
            return live.filter(note => note.favorite).length;
        if (scopeId === "recent")
            return Math.min(20, live.length);
        if (scopeId === "trash")
            return Array.from(NotesService.index.notes ?? []).filter(note => note.trashedAt > 0).length;
        return live.filter(note => note.notebookId === scopeId || note.sectionId === scopeId).length;
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        // ── Brand ───────────────────────────────────────────────────────
        Item {
            Layout.fillWidth: true
            implicitHeight: 64

            HoverHandler { id: brandHover }

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: root.expanded ? 4 : 0
                anchors.rightMargin: root.expanded ? 4 : 0
                spacing: 10

                MaterialShapeWrappedMaterialSymbol {
                    visible: root.expanded
                    shape: brandHover.hovered ? MaterialShape.Shape.Sunny : MaterialShape.Shape.Cookie9Sided
                    text: "note_stack"
                    iconSize: 22
                    fill: 1
                    padding: 11
                    color: Appearance.colors.colPrimary
                    colSymbol: Appearance.colors.colOnPrimary
                }

                StyledText {
                    visible: root.expanded
                    Layout.fillWidth: true
                    text: Translation.tr("Notes")
                    elide: Text.ElideRight
                    font.family: Appearance.font.family.title
                    font.pixelSize: 22
                    font.variableAxes: ({ "wght": 740, "wdth": 100, "ROND": 100 })
                    color: Appearance.colors.colOnSurface
                }

                NotesIconButton {
                    Layout.alignment: Qt.AlignVCenter | Qt.AlignHCenter
                    symbol: root.expanded ? "left_panel_close" : "left_panel_open"
                    tooltipText: root.expanded ? Translation.tr("Collapse the sidebar") : Translation.tr("Expand the sidebar")
                    enabled: root.canToggle
                    opacity: root.canToggle ? 1 : 0.4
                    colBackground: "transparent"
                    colBackgroundHover: Appearance.colors.colLayer1Hover
                    colBackgroundActive: Appearance.colors.colLayer1Active
                    colIcon: Appearance.colors.colOnSurface
                    onTriggered: root.toggleRequested()
                }
            }
        }

        /**
         * Compose, and the one other way to start a note.
         *
         * The templates were reachable from exactly one place: the button in the middle of
         * the empty-notes placeholder, which anybody with a single note in the store never
         * sees again. They belong beside the button that makes notes, on the same row, so
         * the rail's bottom stays at two things.
         */
        RowLayout {
            Layout.fillWidth: true
            Layout.topMargin: 4
            Layout.bottomMargin: 16
            spacing: 6

        RippleButton {
            id: composeButton
            Layout.fillWidth: true
            implicitHeight: 52
            buttonRadius: NotesMetrics.pillRadius(composeButton.implicitHeight)
            colBackgroundToggled: Appearance.colors.colPrimary
            // The soft container, not primary. Primary belongs to whichever place you are
            // in; two bright blocks stacked made "make a note" and "where I am" shout at
            // each other. It is also exactly how Compose sits in the mail sidebar.
            colBackground: Appearance.colors.colSecondaryContainer
            colBackgroundHover: Appearance.colors.colSecondaryContainerHover
            colBackgroundActive: Appearance.colors.colSecondaryContainerActive

            onClicked: root.createRequested()

            // Icon and label centred as one group, which is how the mail sidebar's own
            // Compose button is built. The previous arrangement pinned the icon to the
            // left and let the label stretch, so the pair sat against the left edge of a
            // 186px pill with forty pixels of nothing after it.
            contentItem: Item {
                anchors.fill: parent

                RowLayout {
                    anchors.centerIn: parent
                    spacing: 12

                    MaterialSymbol {
                        Layout.alignment: Qt.AlignVCenter
                        text: "edit"
                        iconSize: 20
                        color: Appearance.m3colors.m3onSecondaryContainer
                    }

                    StyledText {
                        Layout.alignment: Qt.AlignVCenter
                        text: Translation.tr("New note")
                        visible: root.expanded
                        font.pixelSize: 15
                        font.weight: Font.DemiBold
                        color: Appearance.m3colors.m3onSecondaryContainer
                        elide: Text.ElideRight
                    }
                }
            }

            StyledToolTip {
                text: Translation.tr("New note")
                extraVisibleCondition: !root.expanded
            }
        }

        RippleButton {
            id: templatesButton
            Layout.preferredWidth: 52
            implicitHeight: 52
            visible: root.expanded
            buttonRadius: NotesMetrics.pillRadius(templatesButton.implicitHeight)
            colBackground: Appearance.colors.colSecondaryContainer
            colBackgroundHover: Appearance.colors.colSecondaryContainerHover
            colBackgroundActive: Appearance.colors.colSecondaryContainerActive

            onClicked: root.templatesRequested()

            // Aligned, not merely anchored: a `Control` positions its `contentItem` in the
            // content rect and stretches it to that width, so a `Text` inside draws its
            // glyph at the left edge unless it is told to centre. Ten pixels off, which is
            // exactly what it looked like beside the pill.
            contentItem: MaterialSymbol {
                anchors.centerIn: parent
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                text: "dashboard_customize"
                iconSize: Appearance.font.pixelSize.huge
                color: Appearance.m3colors.m3onSecondaryContainer
            }

            StyledToolTip {
                text: Translation.tr("Start from a template")
            }
        }

        }

        Flickable {
            id: railScroll
            Layout.fillWidth: true
            Layout.fillHeight: true
            contentHeight: railColumn.implicitHeight
            // Clipped, because a scrolled row must not paint over the pane's corner — so
            // the rows are inset instead, leaving the two-percent hover scale somewhere to
            // grow rather than a slice taken off both ends of it.
            clip: true

            ColumnLayout {
                id: railColumn
                width: railScroll.width
                spacing: 3

                Repeater {
                    model: root.places
                    delegate: M3ERailItem {
                        required property var modelData
                        required property int index
                        Layout.fillWidth: root.expanded
                        Layout.preferredWidth: root.expanded ? -1 : 56
                        Layout.alignment: Qt.AlignHCenter
                        isFirst: index === 0
                        isLast: index === root.places.length - 1
                        prevHot: root.isHot(root.places[index - 1])
                        nextHot: root.isHot(root.places[index + 1])
                        collapsed: !root.expanded
                        symbol: modelData.icon
                        label: modelData.name
                        badgeText: String(root.countFor(modelData.id))
                        current: root.scope === modelData.id
                        onDownChanged: root.pressedScope = down ? modelData.id : ""
                        onTriggered: root.scopePicked(modelData.id)
                    }
                }

                StyledText {
                    Layout.topMargin: 12
                    Layout.leftMargin: 12
                    visible: root.expanded && SpacesService.spaces.length > 0
                    text: Translation.tr("Spaces")
                    color: Appearance.colors.colOnSurfaceVariant
                }
                Repeater {
                    model: SpacesService.spaces
                    delegate: NotesRailItem {
                        required property var modelData
                        required property int index
                        Layout.fillWidth: true
                        isFirst: index === 0
                        isLast: index === SpacesService.spaces.length - 1
                        prevIsCurrent: root.scope === "space:" + SpacesService.spaces[index - 1]?.id
                        nextIsCurrent: root.scope === "space:" + SpacesService.spaces[index + 1]?.id
                        expanded: root.expanded
                        symbol: modelData.icon || "workspaces"
                        label: modelData.name
                        count: SpacesService.notesFor(modelData).length
                        current: root.scope === "space:" + modelData.id
                        onTriggered: root.scopePicked("space:" + modelData.id)
                    }
                }

                // The gap that says "these are a different kind of place", without the
                // word: the notebooks carry their own icons and names, and a caption over
                // them was one label more than the rail needed.
                Item {
                    Layout.preferredHeight: 16
                    visible: root.notebooks.length > 0
                }

                Repeater {
                    model: root.notebooks
                    delegate: M3ERailItem {
                        required property var modelData
                        required property int index
                        Layout.fillWidth: root.expanded
                        Layout.preferredWidth: root.expanded ? -1 : 56
                        Layout.alignment: Qt.AlignHCenter
                        isFirst: index === 0
                        isLast: index === root.notebooks.length - 1
                        prevHot: root.isHot(root.notebooks[index - 1])
                        nextHot: root.isHot(root.notebooks[index + 1])
                        collapsed: !root.expanded
                        symbol: modelData.icon.length > 0 ? modelData.icon : "book"
                        label: modelData.title
                        badgeText: String(root.countFor(modelData.id))
                        current: root.scope === modelData.id
                        onDownChanged: root.pressedScope = down ? modelData.id : ""
                        onTriggered: root.scopePicked(modelData.id)
                    }
                }
            }

            TouchpadScrollHandler {
                flickable: railScroll
            }
        }

        NotesSearchBox {
            id: searchBox
            Layout.fillWidth: true
            Layout.topMargin: 20
            Layout.bottomMargin: 8
            expanded: root.expanded
            placeholder: Translation.tr("Search notes")
            onCleared: root.clearSearch()
        }

        // Below the search, where the mail sidebar keeps its own Settings.
        M3ERailItem {
            Layout.fillWidth: root.expanded
            Layout.preferredWidth: root.expanded ? -1 : 56
            Layout.alignment: Qt.AlignHCenter
            collapsed: !root.expanded
            symbol: "settings"
            label: root.expanded ? Translation.tr("Settings") : Translation.tr("Notes settings")
            current: root.settingsOpen
            isFirst: true
            isLast: true
            onTriggered: root.settingsRequested()
        }
    }
}
