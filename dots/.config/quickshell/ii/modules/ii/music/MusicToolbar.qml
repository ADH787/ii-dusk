pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts

import qs.modules.common
import qs.modules.common.widgets
import qs.modules.ii.audioPlayer.components
import qs.services

/** Where you are, the search, and what can be done with the page */
Rectangle {
    id: root

    required property var controller
    readonly property var c: root.controller
    readonly property bool back: root.c.settingsOpen || root.c.artistOpen || root.c.collectionOpen
    readonly property string tab: root.back ? "" : root.c.currentTab
    readonly property bool narrow: root.width < 560
    /// No room for labelled buttons beside the title
    readonly property bool tight: root.width < 360
    readonly property bool library: root.tab === "library"
    readonly property bool songList: root.library && !["artists", "taste"].includes(root.c.librarySection)
    readonly property bool searchFocused: input.activeFocus

    function focusSearch(): void {
        if (root.tab !== "search")
            return;
        input.forceActiveFocus();
        input.selectAll();
    }

    function greeting(): string {
        const h = new Date().getHours();
        return h < 5 ? Translation.tr("Still up?") : h < 12 ? Translation.tr("Good morning")
            : h < 18 ? Translation.tr("Good afternoon") : Translation.tr("Good evening");
    }

    implicitHeight: 64
    radius: AudioPlayerStyle.radiusToolbar
    color: AudioPlayerStyle.colPane

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: root.back ? 10 : (root.narrow ? 16 : 22)
        anchors.rightMargin: 10
        spacing: 8

        AudioIconButton {
            visible: root.back
            size: 44
            symbol: "arrow_back"
            tip: Translation.tr("Back")
            onClicked: root.c.goBack()
        }

        ColumnLayout {
            // The search field takes the whole bar when there is little of it
            visible: !(root.narrow && root.tab === "search")
            Layout.fillWidth: true
            Layout.leftMargin: root.back ? 4 : 0
            spacing: 0
            StyledText {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignLeft
                text: {
                    if (root.c.settingsOpen)
                        return Translation.tr("Music settings");
                    if (root.c.artistOpen)
                        return Translation.tr("Artist");
                    if (root.c.collectionOpen)
                        return root.c.collectionKind === "playlist" ? Translation.tr("Playlist") : Translation.tr("Album");
                    if (root.tab === "home")
                        return root.greeting();
                    if (root.tab === "search")
                        return Translation.tr("Search");
                    if (root.tab === "queue")
                        return Translation.tr("Queue");
                    if (root.tab === "together")
                        return Translation.tr("Listen together");
                    return root.c.librarySections.find(s => s.id === root.c.librarySection)?.label ?? "";
                }
                font.family: Appearance.font.family.title
                font.pixelSize: 20
                font.variableAxes: AudioPlayerStyle.axesDisplay
                color: Appearance.colors.colOnSurface
                elide: Text.ElideRight
            }
            StyledText {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignLeft
                visible: text.length > 0
                text: {
                    if (root.tab === "home")
                        return MusicService.history.length > 0 ? Translation.tr("Pick up where you left off") : "";
                    if (root.tab === "queue")
                        return root.c.songCount(MusicService.queue.length);
                    if (root.songList)
                        return root.c.songCount(root.c.libraryTracks.length);
                    return "";
                }
                font.pixelSize: 12
                font.variableAxes: AudioPlayerStyle.axesCondensed
                color: Appearance.colors.colSubtext
                elide: Text.ElideRight
            }
        }

        Rectangle {
            visible: root.tab === "search"
            Layout.fillWidth: root.narrow
            Layout.preferredWidth: Math.max(220, Math.min(460, root.width * 0.55))
            implicitHeight: 44
            radius: 22
            color: input.activeFocus ? AudioPlayerStyle.colFieldFocus : AudioPlayerStyle.colField
            Behavior on color {
                enabled: !Appearance.reducedMotion
                ColorAnimation { duration: 150 }
            }

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 16
                anchors.rightMargin: 6
                spacing: 10
                MaterialSymbol {
                    text: "search"
                    iconSize: 20
                    color: input.activeFocus ? Appearance.colors.colPrimary : Appearance.colors.colSubtext
                }
                TextInput {
                    id: input
                    horizontalAlignment: LayoutMirroring.enabled ? TextInput.AlignLeft : undefined
                    Layout.fillWidth: true
                    Layout.alignment: Qt.AlignVCenter
                    onTextChanged: root.c.searchText = text
                    onAccepted: root.c.runSearch()
                    color: Appearance.colors.colOnSurface
                    selectionColor: Appearance.colors.colPrimary
                    selectedTextColor: Appearance.colors.colOnPrimary
                    font.pixelSize: 14
                    font.family: Appearance.font.family.main
                    selectByMouse: true
                    clip: true
                    Component.onCompleted: text = root.c.searchText
                    StyledText {
                        width: parent.width
                        anchors.verticalCenter: parent.verticalCenter
                        visible: input.text.length === 0
                        text: Translation.tr("Song, artist or album")
                        color: Appearance.colors.colSubtext
                        font.pixelSize: 14
                        elide: Text.ElideRight
                    }
                    Connections {
                        target: root.controller
                        function onSearchTextChanged(): void {
                            if (input.text !== root.c.searchText)
                                input.text = root.c.searchText;
                        }
                    }
                }
                AudioIconButton {
                    size: 32
                    iconSize: 18
                    visible: input.text.length > 0
                    symbol: "close"
                    tip: Translation.tr("Clear search")
                    onClicked: { root.c.searchText = ""; input.forceActiveFocus(); }
                }
            }
        }

        // ── what the page offers ──
        AudioIconButton {
            visible: !root.tight && root.library && root.c.librarySection === "favorites" && root.c.libraryTracks.length > 0
            size: 44
            symbol: "download"
            tip: Translation.tr("Download all")
            onClicked: MusicService.downloadLikes()
        }
        AudioIconButton {
            visible: root.songList
            size: 44
            symbol: "shuffle"
            tone: "tonal"
            tip: Translation.tr("Shuffle these songs")
            enabled: root.c.libraryTracks.length > 1
            onClicked: MusicService.shuffleAndPlay(root.c.libraryTracks)
        }
        AudioIconButton {
            visible: root.songList && root.tight
            size: 44
            symbol: "play_arrow"
            tone: "primary"
            tip: Translation.tr("Play")
            enabled: root.c.libraryTracks.length > 0
            onClicked: MusicService.play(root.c.libraryTracks, 0)
        }
        AudioPillButton {
            visible: root.songList && !root.tight
            primary: true
            symbol: "play_arrow"
            label: Translation.tr("Play")
            enabled: root.c.libraryTracks.length > 0
            onClicked: MusicService.play(root.c.libraryTracks, 0)
        }
        AudioIconButton {
            visible: root.tight && root.tab === "home" && root.c.shuffleTracks.length > 1
            size: 44
            symbol: "shuffle"
            tone: "primary"
            tip: Translation.tr("Shuffle")
            onClicked: MusicService.shuffleAndPlay(root.c.shuffleTracks)
        }
        AudioPillButton {
            visible: !root.tight && root.tab === "home" && root.c.shuffleTracks.length > 1
            primary: true
            symbol: "shuffle"
            label: Translation.tr("Shuffle")
            onClicked: MusicService.shuffleAndPlay(root.c.shuffleTracks)
        }
        AudioIconButton {
            visible: root.tight && root.tab === "queue" && MusicService.queue.length > 1
            size: 44
            symbol: "delete_sweep"
            tone: "tonal"
            tip: Translation.tr("Clear")
            onClicked: MusicService.clearQueue()
        }
        AudioPillButton {
            visible: !root.tight && root.tab === "queue" && MusicService.queue.length > 1
            symbol: "delete_sweep"
            label: Translation.tr("Clear")
            onClicked: MusicService.clearQueue()
        }
    }
}
