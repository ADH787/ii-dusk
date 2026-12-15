pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import QtQuick.Window

import qs
import qs.services
import qs.modules.common
import qs.modules.common.widgets
import qs.modules.ii.audioPlayer.components

/**
 * The Music app inside its window, framed like the audio player and the File Manager: the
 * sidebar sits on the window, and a toolbar, the page and the player bar float beside it as
 * rounded panes. The big now-playing view, an opened album or artist and the settings sit
 * over the current tab and close back to it.
 */
FocusScope {
    id: root

    signal closeRequested()

    readonly property bool compact: root.width < 700

    readonly property var tabIds: ["home", "search", "library", "queue", "together"]
    readonly property var librarySections: [
        { id: "favorites", icon: "favorite", label: Translation.tr("Favourites") },
        { id: "artists", icon: "artist", label: Translation.tr("Artists") },
        { id: "downloads", icon: "download_done", label: Translation.tr("Downloads") },
        { id: "history", icon: "history", label: Translation.tr("History") },
        { id: "taste", icon: "insights", label: Translation.tr("Your taste") }
    ]

    property string currentTab: "home"
    property string librarySection: "favorites"
    property string searchText: ""
    property string searchKind: "songs"
    property bool settingsOpen: false
    property bool nowOpen: false
    property bool collectionOpen: false
    property string collectionKind: "album"
    property bool artistOpen: false
    // Pages left behind on the way in (artist -> album -> back), kept whole so going back is instant
    property var backStack: []
    readonly property bool overlayOpen: root.settingsOpen || root.nowOpen || root.collectionOpen || root.artistOpen
    readonly property bool shown: root.Window.window?.visible ?? true

    /// The songs of the library section on show; the artists and taste sections have none
    readonly property var libraryTracks: root.librarySection === "favorites" ? MusicService.favorites
        : root.librarySection === "downloads" ? MusicService.downloads
        : root.librarySection === "history" ? MusicService.history : []

    function songCount(n: int): string {
        return n === 1 ? Translation.tr("1 song") : Translation.tr("%1 songs").arg(n);
    }

    /// Hand the keys back from a text field. Focusing the FocusScope itself would not do it:
    /// that returns them to the field that had them.
    function releaseKeys(): void {
        keySink.forceActiveFocus();
    }

    function selectTab(tabId: string): void {
        if (!root.tabIds.includes(tabId))
            return;
        // A hidden field must not keep the keyboard
        root.releaseKeys();
        root.settingsOpen = false;
        root.nowOpen = false;
        root.collectionOpen = false;
        root.artistOpen = false;
        root.backStack = [];
        root.currentTab = tabId;
        if (tabId === "search")
            Qt.callLater(toolbar.focusSearch);
    }

    function openLibrary(section: string): void {
        root.librarySection = section;
        root.selectTab("library");
    }

    function openNow(): void {
        root.releaseKeys();
        root.settingsOpen = false;
        root.nowOpen = true;
    }

    function toggleSettings(): void {
        root.releaseKeys();
        root.settingsOpen = !root.settingsOpen;
    }

    function runSearch(): void {
        searchDebounce.stop();
        MusicService.search(root.searchText, root.searchKind);
    }

    onSearchTextChanged: {
        if (root.searchText.trim().length >= 2 && root.searchText.trim() !== MusicService.searchQuery)
            searchDebounce.restart();
        else
            searchDebounce.stop();
    }

    Timer {
        id: searchDebounce
        interval: 350
        onTriggered: root.runSearch()
    }

    /// What the Shuffle button mixes: the Library's open list, or Home's picks
    readonly property var shuffleTracks: {
        if (root.currentTab === "library")
            return root.libraryTracks;
        const seen = {}, picks = [];
        for (const shelf of MusicService.homeShelves) {
            for (const t of shelf.tracks) {
                if (!seen[t.id]) {
                    seen[t.id] = true;
                    picks.push(t);
                }
            }
        }
        return picks.length > 0 ? picks : MusicService.favorites;
    }

    function goBack(): void {
        root.releaseKeys();
        if (root.settingsOpen)
            root.settingsOpen = false;
        else if (root.nowOpen)
            root.nowOpen = false;
        else if (root.backStack.length > 0) {
            const prev = root.backStack[root.backStack.length - 1];
            root.backStack = root.backStack.slice(0, -1);
            if (prev.kind === "artist") {
                MusicService.restoreArtist(prev.data);
                root.collectionOpen = false;
                root.artistOpen = true;
            } else {
                MusicService.collection = prev.data;
                MusicService.collectionLoading = false;
                MusicService.collectionError = "";
                root.collectionKind = prev.collectionKind;
                root.artistOpen = false;
                root.collectionOpen = true;
            }
        } else {
            root.collectionOpen = false;
            root.artistOpen = false;
        }
    }

    /// Remember the page being left, if there is one
    function pushCurrent(): void {
        if (root.artistOpen)
            root.backStack = root.backStack.concat([{ kind: "artist", data: MusicService.artist }]);
        else if (root.collectionOpen)
            root.backStack = root.backStack.concat([{ kind: "collection", data: MusicService.collection,
                collectionKind: root.collectionKind }]);
    }

    function openCollection(kind: string, id: string): void {
        root.releaseKeys();
        root.pushCurrent();
        MusicService.openCollection(kind, id);
        root.collectionKind = kind;
        root.settingsOpen = false;
        root.nowOpen = false;
        root.artistOpen = false;
        root.collectionOpen = true;
    }

    function openArtist(id: string, name: string, art: string): void {
        root.releaseKeys();
        root.pushCurrent();
        MusicService.openArtist(id, name, art);
        root.settingsOpen = false;
        root.nowOpen = false;
        root.collectionOpen = false;
        root.artistOpen = true;
    }

    // Any artist name in the app asks for the page this way
    Connections {
        target: MusicService
        function onArtistRequested(id: string, name: string, art: string): void {
            root.openArtist(id, name, art);
        }
    }

    function consumePendingTab(): void {
        const pending = GlobalStates.musicPendingTab;
        GlobalStates.musicPendingTab = "";
        if (root.tabIds.includes(pending))
            root.selectTab(pending);
    }

    Component.onCompleted: {
        root.searchKind = MusicService.searchKind;
        root.searchText = MusicService.searchQuery;
        root.consumePendingTab();
    }

    onShownChanged: {
        if (root.shown) {
            // Keys first: opening on Search then moves them to its field
            root.releaseKeys();
            root.consumePendingTab();
        } else {
            root.settingsOpen = false;
        }
    }

    // A field that held the keys is destroyed on close; take them back
    Connections {
        target: root.Window.window
        function onActiveFocusItemChanged() {
            if (root.Window.window && !root.Window.window.activeFocusItem)
                Qt.callLater(root.releaseKeys);
        }
    }

    Keys.onPressed: event => {
        const ctrl = event.modifiers & Qt.ControlModifier;
        const typing = toolbar.searchFocused;
        if (ctrl && event.key >= Qt.Key_1 && event.key < Qt.Key_1 + root.tabIds.length) {
            root.selectTab(root.tabIds[event.key - Qt.Key_1]);
            event.accepted = true;
        } else if (ctrl && (event.key === Qt.Key_W || event.key === Qt.Key_Q)) {
            root.closeRequested();
            event.accepted = true;
        } else if (ctrl && event.key === Qt.Key_Comma) {
            root.toggleSettings();
            event.accepted = true;
        } else if (ctrl && event.key === Qt.Key_L) {
            if (root.nowOpen)
                root.goBack();
            else
                root.openNow();
            event.accepted = true;
        } else if (ctrl && event.key === Qt.Key_F) {
            root.selectTab("search");
            event.accepted = true;
        } else if (event.key === Qt.Key_Escape) {
            // The first press leaves the search field
            if (typing)
                root.releaseKeys();
            else if (root.overlayOpen)
                root.goBack();
            else
                root.closeRequested();
            event.accepted = true;
        } else if (!typing && event.key === Qt.Key_Space) {
            MusicService.toggle();
            event.accepted = true;
        } else if (!typing && event.key === Qt.Key_Right && ctrl) {
            MusicService.next();
            event.accepted = true;
        } else if (!typing && event.key === Qt.Key_Left && ctrl) {
            MusicService.prev();
            event.accepted = true;
        }
    }

    Item {
        id: keySink
        focus: true
    }

    Rectangle {
        anchors.fill: parent
        color: AudioPlayerStyle.colWindow
    }

    RowLayout {
        anchors.fill: parent
        anchors.margins: AudioPlayerStyle.gap
        spacing: AudioPlayerStyle.gap

        MusicSidebar {
            controller: root
            Layout.fillHeight: true
            forceCollapsed: root.width < AudioPlayerStyle.railExpandMin
        }

        ColumnLayout {
            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: AudioPlayerStyle.gap

            // The Now playing banner names the page itself
            RowLayout {
                Layout.fillWidth: true
                spacing: AudioPlayerStyle.gap

                MusicToolbar {
                    id: toolbar
                    controller: root
                    Layout.fillWidth: true
                    visible: !root.nowOpen || root.settingsOpen
                }
                // Now playing names the page itself, so its row holds only the close button
                Item {
                    Layout.fillWidth: true
                    visible: !toolbar.visible
                }
                WindowCloseButton {
                    diameter: toolbar.visible ? toolbar.implicitHeight : 48
                    onClicked: root.closeRequested()
                }
            }

            Item {
                Layout.fillWidth: true
                Layout.fillHeight: true

                Rectangle {
                    anchors.fill: parent
                    radius: AudioPlayerStyle.radiusPane
                    color: AudioPlayerStyle.colPane
                }

                Loader {
                    anchors.fill: parent
                    visible: !root.overlayOpen
                    sourceComponent: root.currentTab === "home" ? homeComponent
                        : root.currentTab === "search" ? searchComponent
                        : root.currentTab === "library" ? libraryComponent
                        : root.currentTab === "together" ? togetherComponent : queueComponent
                }

                Loader {
                    anchors.fill: parent
                    active: root.collectionOpen
                    visible: active && !root.settingsOpen && !root.nowOpen
                    sourceComponent: CollectionPage { controller: root }
                }

                Loader {
                    anchors.fill: parent
                    active: root.artistOpen
                    visible: active && !root.settingsOpen && !root.nowOpen
                    sourceComponent: ArtistPage {
                        compact: root.compact
                        onCollectionRequested: (kind, id) => root.openCollection(kind, id)
                    }
                }

                Loader {
                    anchors.fill: parent
                    active: root.settingsOpen
                    visible: active
                    sourceComponent: MusicSettingsPage {}
                }

                Loader {
                    anchors.fill: parent
                    active: root.nowOpen && !root.settingsOpen
                    visible: active
                    sourceComponent: NowPlaying {}
                }

                // Any press on the page ends typing in the search field. A point handler only
                // watches, so the press still reaches what is under it.
                Item {
                    anchors.fill: parent
                    PointHandler {
                        onActiveChanged: if (active) root.releaseKeys()
                    }
                }
            }

            PlayerBar {
                Layout.fillWidth: true
                shownOnScreen: root.shown
                onExpandRequested: root.openNow()
                onPressed: root.releaseKeys()
            }
        }
    }

    Component { id: homeComponent; HomePage {} }
    Component {
        id: searchComponent
        SearchPage {
            controller: root
            onCollectionRequested: (kind, id) => root.openCollection(kind, id)
        }
    }
    Component { id: libraryComponent; LibraryPage { controller: root } }
    Component { id: queueComponent; QueuePage {} }
    Component { id: togetherComponent; TogetherPage { controller: root } }
}
