//@ pragma UseQApplication
//@ pragma Env QS_NO_RELOAD_POPUP=1
//@ pragma Env QT_QUICK_CONTROLS_STYLE=Basic
//@ pragma Env QT_QUICK_FLICKABLE_WHEEL_DECELERATION=10000

// File Manager: standalone Material 3 Expressive file manager integrated into the ii shell.
// Runs in its own qs -p process so closing it returns 100% of its RAM to the OS:
//   qs -p ~/.config/quickshell/ii/apps/filemanager.qml [ipc call filemanager open [path]]
// Imports resolve against apps/ (slim Appearance/Config/GlobalStates; see apps/README.md).

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs
import qs.services
import qs.modules.common
import qs.modules.common.widgets
import "./filemanager"
import "./filemanager/chrome"
import "./filemanager/views"
import "./filemanager/details"
import "./filemanager/ops"

ApplicationWindow {
    id: root

    visible: true
    width: Math.min(1600, Math.round((Screen.width || 1920) * 0.88))
    height: Math.min(900, Math.round((Screen.height || 1080) * 0.84))
    // Never larger than a small screen can show
    minimumWidth: Math.min(880, Math.round((Screen.width || 1920) * 0.65))
    minimumHeight: Math.min(560, Math.round((Screen.height || 1080) * 0.65))
    title: "File Manager"
    // Mirror the whole window for right-to-left languages
    contentItem.LayoutMirroring.enabled: Translation.isRtl
    contentItem.LayoutMirroring.childrenInherit: true
    color: Appearance.windowColor(FileManagerStyle.colSurface)

    // The helper ends with the process, so closing in the middle of a copy would leave it half done
    readonly property bool textFieldFocused: {
        const item = root.activeFocusItem;
        return !!item && item.cursorPosition !== undefined && item.text !== undefined;
    }

    property bool quitting: false

    function finish(): void {
        // The Home page asks the shell to watch the phone's recent photos
        FileManagerService.releasePhoneGallery();
        Qt.quit();
    }

    onActiveChanged: {
        TransferService.windowFocused = root.active;
        if (root.active) {
            FileManagerService.loadIiLinkPhones();
            gameCenterLoader.item?.refresh();
        }
    }

    function requestClose(): void {
        if (root.quitting || !FileOps.busy) {
            root.finish();
            return;
        }
        root.raise();
        root.requestActivate();
        FileOps.ask({
            title: Translation.tr("Stop and close?"),
            message: Translation.tr("Files are still being processed. Closing now leaves the work unfinished."),
            input: false, danger: true, confirmText: Translation.tr("Close anyway"),
            accept: () => {
                root.quitting = true;
                root.finish();
            }
        });
    }

    onClosing: close => {
        if (!root.quitting && FileOps.busy) {
            close.accepted = false;
            root.requestClose();
            return;
        }
        root.finish();
    }

    readonly property alias fmStore: store

    Loader {
        id: gameCenterLoader
        active: store.activeTab?.panes?.some(pane => pane.history?.[pane.idx] === "games") ?? false
        Component.onCompleted: setSource("filemanager/hubs/GameCenterBridge.qml", { store: root.fmStore })
    }

    FileManagerStore {
        id: store
        gameCenter: gameCenterLoader.item
        panesPushOccupied: (detailsPanelLoader.item?.pushOccupied ?? 0) + (connectServerLoader.item?.pushOccupied ?? 0) + sidebar.pushOccupied
        panesPushTarget: (detailsPanelLoader.item?.pushTarget ?? 0) + (connectServerLoader.item?.pushTarget ?? 0) + sidebar.pushTarget
        onNavigationChanged: {
            gcTimer.restart();
            Qt.callLater(() => {
                if (!root.textFieldFocused && !store.activeRenameInput) {
                    const fv = panesHost.activeFolderView();
                    if (fv)
                        fv.forceActiveFocus();
                }
            });
        }
        onTabSwitched: {
            store.captureOpenTabs();
            gcTimer.restart();
        }
        onDetailsVisibilityChanged: if (!store.detailsVisible) gcTimer.restart()
        onTypeToSearchRequested: ch => toolbar.focusSearchWithText(ch)

        onDragChipRequested: (count, label, copyMode) => dragChip.prepare(count, label, copyMode)

        // A real system drag from the first pixels, so other programs and windows can take the files.
        // Drops back on this window come in through ownDrag below.
        onSystemDragRequested: paths => {
            const uris = FileOps.uriList(paths) + "\r\n";
            nativeDrag.Drag.mimeData = {
                "text/uri-list": uris,
                "text/plain": paths.join("\n"),
                "application/x-ii-fm-drag": "1"
            };
            // An automatic drag starts the moment Drag.active turns on
            nativeDrag.Drag.active = true;
        }

        onDragMoved: (winX, winY, copyMode) => {
            const sideHit = sidebar.hitTestDrop(winX, winY);
            if (sideHit) {
                panesHost.clearDropHover();
                store.dragTargetLabel = sideHit.label;
                return;
            }
            const crumbHit = toolbar.hitTestDrop(windowSurface, winX, winY);
            if (crumbHit) {
                panesHost.clearDropHover();
                store.dragTargetLabel = crumbHit.label;
                return;
            }
            const paneHit = panesHost.hitTestDrop(winX, winY);
            store.dragTargetLabel = paneHit ? paneHit.label : "";
        }

        onDragDropped: (winX, winY, copyMode) => {
            const paths = (store.dragPaths ?? []).slice();
            if (paths.length === 0)
                return;
            const hit = sidebar.hitTestDrop(winX, winY) || toolbar.hitTestDrop(windowSurface, winX, winY) || panesHost.hitTestDrop(winX, winY);
            sidebar.clearDropHover();
            panesHost.clearDropHover();
            if (!hit)
                return;

            if (hit.kind === "phone") {
                fileUi.sendToPhone(hit.phone, paths);
                return;
            }
            if (hit.kind === "pin") {
                for (const path of store.dragFolderPaths)
                    store.pinFolderToGroup(path, hit.dest);
                return;
            }
            if (!hit.dest)
                return;

            if (hit.kind === "trash") {
                FileManagerService.trashItems(paths, res => {
                    if (res?.cancelled)
                        return;
                    if (res && res.ok) {
                        store.setSel([], "");
                        sidebar.refreshTrashCount();
                        const parents = {};
                        for (let i = 0; i < paths.length; i++) {
                            const p = String(paths[i] ?? "");
                            const sl = p.lastIndexOf("/");
                            const par = sl <= 0 ? "/" : p.slice(0, sl);
                            if (!parents[par]) {
                                parents[par] = true;
                                FileManagerService.directoryMutated(par);
                            }
                        }
                        FileManagerService.directoryMutated("trash");
                        store.showToast(
                            res.deleted > 0 && res.trashed === 0 ? Translation.tr("Permanently deleted") : Translation.tr("%1 %2 moved to trash").arg(res.trashed || paths.length).arg((res.trashed || paths.length) === 1 ? Translation.tr("item") : Translation.tr("items")),
                            "delete", "", null
                        );
                    } else {
                        store.showToast(String(res?.error ?? Translation.tr("Failed to move to trash")), "error", "", null);
                    }
                });
                return;
            }

            const dest = String(hit.dest);
            const sameRoot = FileManagerService.rootMountOf(paths[0]) === FileManagerService.rootMountOf(dest);
            const doCopy = copyMode || !sameRoot;
            const doneCb = res => {
                if (res && res.ok) {
                    const destPaths = Array.isArray(res.destPaths) ? res.destPaths : [];
                    if (!doCopy)
                        store.setSel([], "");
                    if (hit.kind === "pane" && hit.paneIndex !== undefined && hit.paneIndex >= 0 && destPaths.length > 0) {
                        store.focusPane(hit.paneIndex);
                        store.setSel(destPaths, destPaths[0], hit.paneIndex);
                    }
                    store.showToast(
                        (doCopy ? Translation.tr("Copied %1 %2 to %3") : Translation.tr("Moved %1 %2 to %3"))
                            .arg(paths.length)
                            .arg(paths.length === 1 ? Translation.tr("item") : Translation.tr("items"))
                            .arg(hit.label),
                        doCopy ? "content_copy" : "drive_file_move", "", null
                    );
                } else {
                    store.showToast(String(res?.error ?? Translation.tr("Transfer failed")), "error", "", null);
                }
            };
            if (doCopy)
                FileManagerService.copyItems(paths, dest, doneCb);
            else
                FileManagerService.moveItems(paths, dest, doneCb);
        }

        onDragEnded: {
            sidebar.clearDropHover();
            panesHost.clearDropHover();
        }
    }

    onWidthChanged: windowGeometrySave.restart()
    onHeightChanged: windowGeometrySave.restart()
    Timer {
        id: windowGeometrySave
        interval: 350
        onTriggered: {
            if (store.prefsLoaded && root.visibility === Window.Windowed)
                store.saveWindowGeometry(root.width, root.height);
        }
    }
    Connections {
        target: store
        function onPrefsLoadedChanged() {
            if (!store.prefsLoaded || root.visibility !== Window.Windowed)
                return;
            if (store.windowWidth >= root.minimumWidth)
                root.width = Math.min(Screen.width || 1920, store.windowWidth);
            if (store.windowHeight >= root.minimumHeight)
                root.height = Math.min(Screen.height || 1080, store.windowHeight);
        }
    }

    Component.onCompleted: {
        TransferService.windowFocused = root.active;
        FileManagerService.loadRoots(null);
        deferredRcloneTimer.start();
    }

    Timer {
        id: deferredRcloneTimer
        interval: 350
        repeat: false
        running: false
        onTriggered: FileManagerService.loadRcloneRemotes(null)
    }

    // Reclaim destroyed Loader subtrees and textures promptly after page/tab switches.
    // Two-pass GC collects deleteLater QObjects first, then JS wrappers so jemalloc memtrim returns RAM to OS.
    Timer {
        id: gcTimer
        interval: 280
        repeat: false
        onTriggered: {
            gc();
            gcFollowupTimer.restart();
        }
    }

    Timer {
        id: gcFollowupTimer
        interval: 1200
        repeat: false
        onTriggered: gc()
    }

    // Single-instance IPC handler: launcher & shell reuse the running process.
    IpcHandler {
        target: "filemanager"

        function open(path: string): void {
            const target = String(path ?? "").trim();
            if (target.length > 0)
                store.navigate(target);
            root.raise();
            root.requestActivate();
        }

        function openPath(path: string): void {
            open(path);
        }

        function openTab(path: string): void {
            const target = String(path ?? "").trim();
            store.newTab(target.length > 0 ? target : "home");
            root.raise();
            root.requestActivate();
        }

        function revealItem(path: string): void {
            const target = String(path ?? "").trim();
            if (target.length > 0)
                store.revealItem(target, false);
            root.raise();
            root.requestActivate();
        }

        function showProperties(path: string): void {
            const target = String(path ?? "").trim();
            if (target.length > 0)
                store.revealItem(target, true);
            root.raise();
            root.requestActivate();
        }

        function openWith(path: string): void {
            const target = String(path ?? "").trim();
            if (target.length > 0)
                store.openOpenWith({ path: target }, [target]);
            root.raise();
            root.requestActivate();
        }

        function quit(): void {
            root.requestClose();
        }

        function setWindowSize(w: int, h: int): void {
            if (w >= 880) root.width = w;
            if (h >= 560) root.height = h;
        }

        function screenshot(path: string): void {
            const out = String(path || "/tmp/fm-shot.png").trim();
            windowSurface.grabToImage(result => {
                result.saveToFile(out);
            });
        }

        function showOnboarding(): void {
            store.openOnboardingWelcome();
            root.raise();
            root.requestActivate();
        }

        function startTour(): void {
            store.startOnboardingTour();
            root.raise();
            root.requestActivate();
        }
    }

    // Global window shortcuts (Tab / Search / Location / Navigation)
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+T"; onActivated: store.newTab("home") }
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+W"; onActivated: store.closeTab(store.activeTabId) }
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+F"; onActivated: toolbar.focusSearch() }
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+L"; onActivated: toolbar.focusBreadcrumbEdit() }
    Shortcut { enabled: !fileUi.modal; sequence: "Alt+Left"; onActivated: store.back() }
    Shortcut { enabled: !fileUi.modal; sequence: "Alt+Right"; onActivated: store.forward() }
    Shortcut { enabled: !fileUi.modal; sequence: "Alt+Up"; onActivated: store.up() }

    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+Shift+T"; onActivated: store.reopenClosedTab() }
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+Tab"; onActivated: store.cycleTab(1) }
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+Shift+Tab"; onActivated: store.cycleTab(-1) }
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+B"; onActivated: store.toggleSidebar() }
    Repeater {
        model: 9
        delegate: Item {
            required property int index
            Shortcut { enabled: !fileUi.modal; sequence: "Alt+" + (index + 1); onActivated: store.switchTabIndex(index + 1) }
        }
    }
    Shortcut { enabled: !fileUi.modal; sequence: "Ctrl+,"; onActivated: store.navigate(store.currentLocation === "settings" ? "home" : "settings") }

    ScreenFitScale {
        anchors.fill: parent
        screen: root.screen

        Item {
            id: windowSurface
            anchors.fill: parent
            focus: true

            // Window-level type-to-search / type-ahead fallback: ensures typing works immediately
            // even after clicking a sidebar destination, tab, or toolbar button.
            Keys.onPressed: event => {
                if (fileUi.modal || root.textFieldFocused)
                    return;
                const ctrl = (event.modifiers & Qt.ControlModifier) !== 0;
                const alt = (event.modifiers & Qt.AltModifier) !== 0;
                const meta = (event.modifiers & Qt.MetaModifier) !== 0;
                if (ctrl || alt || meta)
                    return;
                if (!event.text || event.text.length !== 1 || event.text.charCodeAt(0) <= 32 || event.text.charCodeAt(0) === 127)
                    return;
                const fv = panesHost.activeFolderView();
                if (!fv)
                    return;
                if (store.searchOnType) {
                    toolbar.focusSearchWithText(event.text);
                } else {
                    fv._jumpTypeAhead(event.text);
                }
                event.accepted = true;
            }

            // Main M3E window frame matching App.tsx (Sidebar + TabBar/Toolbar/Panes/Details).
            RowLayout {
                anchors.fill: parent
                anchors.margins: FileManagerStyle.paneGap
                spacing: FileManagerStyle.paneGap
                enabled: !store.openWithOpen

                // ── Responsive Collapsible Sidebar (Clock-Style Rail) ───
                FileManagerSidebar {
                    id: sidebar
                    Layout.fillHeight: true
                    store: store
                    menuHost: contextMenu
                    dragSurface: windowSurface
                    ui: fileUi
                    forceCollapsed: root.width < 1100 && !store.sideEdit
                }

                // ── Main content column ─────────────────────────────────
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    spacing: 0

                    FileManagerTabBar {
                        id: tabBar
                        Layout.fillWidth: true
                        store: store
                        onCloseWindowRequested: root.requestClose()
                    }

                    FileManagerToolbar {
                        id: toolbar
                        Layout.fillWidth: true
                        store: store
                        menuHost: contextMenu
                        firstTabActive: (store.tabs?.length ?? 0) > 0 && store.tabs[0].id === store.activeTabId

                        onCreateFolderRequested: {
                            const fv = panesHost.activeFolderView();
                            if (fv) fv.createNewFolder();
                        }

                        onCreateFileRequested: name => {
                            const fv = panesHost.activeFolderView();
                            if (fv) fv.createNewFile(name);
                        }

                        onCompressRequested: {
                            const sel = store.activePane?.sel ?? [];
                            if (sel.length > 0)
                                FileOps.compress(sel, "zip", "", null, null);
                        }

                        onShareRequested: {
                            const sel = store.activePane?.sel ?? [];
                            if (sel.length > 0)
                                fileUi.quickShare(sel);
                        }

                        onPasteRequested: {
                            const fv = panesHost.activeFolderView();
                            if (fv) fileUi.paste(fv, "");
                        }

                        onCopyRequested: cut => {
                            const sel = store.activePane?.sel ?? [];
                            if (sel.length > 0)
                                store.setClip(sel, cut ? "cut" : "copy");
                        }

                        onRenameRequested: {
                            const sel = store.activePane?.sel ?? [];
                            if (sel.length === 1)
                                store.setPane({ renaming: sel[0] });
                        }

                        onTrashRequested: {
                            const fv = panesHost.activeFolderView();
                            if (fv) fv.trashSelection(store.activePane?.sel ?? []);
                        }

                        onSelectAllRequested: {
                            const fv = panesHost.activeFolderView();
                            if (fv) fv.selectAll();
                        }

                        onInvertSelectionRequested: {
                            const fv = panesHost.activeFolderView();
                            if (fv) fv.invertSelection();
                        }
                    }

                    // Panes + Details row
                    RowLayout {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        Layout.topMargin: FileManagerStyle.paneGap
                        // Each side sheet carries its own gap (M3ESideSheetSlot).
                        spacing: 0

                        // Dual side-by-side PanesHost (Phase 5)
                        PanesHost {
                            id: panesHost
                            Layout.fillWidth: true
                            Layout.fillHeight: true
                            store: root.fmStore
                            menuHost: contextMenu
                            ui: fileUi
                            dragSurface: windowSurface
                            onTrashMutated: sidebar.refreshTrashCount()
                        }

                        // Contextual Details Side Sheet (URL-loaded & async; 0 compile cost before first frame)
                        Loader {
                            id: detailsPanelLoader
                            asynchronous: true
                            Layout.fillHeight: true
                            readonly property bool wantOpen: root.fmStore.detailsVisible
                            // A sheet restored open at window start holds its width from the first frame;
                            // any later one is loaded at 0 and slides in.
                            property bool slideIn: false
                            Layout.preferredWidth: item ? item.Layout.preferredWidth : (wantOpen && !slideIn ? FileManagerStyle.detailsWidthNormal : 0)
                            Layout.leftMargin: item ? item.Layout.leftMargin : (wantOpen && !slideIn ? FileManagerStyle.paneGap : 0)
                            // Not a binding on `item`: deactivating destroys the item, which re-ran
                            // such a binding while `active` was being written (a binding loop).
                            property bool sheetMounted: false
                            active: wantOpen || sheetMounted
                            visible: active
                            onActiveChanged: {
                                if (active) {
                                    setSource(Qt.resolvedUrl("./filemanager/details/DetailsPanel.qml"), { store: root.fmStore, slideIn: slideIn });
                                } else {
                                    source = "";
                                    // Saved prefs can close the sheet before its first load.
                                    slideIn = true;
                                }
                            }
                            onLoaded: {
                                slideIn = true;
                                sheetMounted = item.shouldMount;
                            }
                            Component.onCompleted: {
                                slideIn = !active;
                                if (active && !item)
                                    Qt.callLater(() => {
                                        if (detailsPanelLoader.active && !detailsPanelLoader.item)
                                            detailsPanelLoader.setSource(Qt.resolvedUrl("./filemanager/details/DetailsPanel.qml"), { store: root.fmStore });
                                    });
                            }
                            Connections {
                                target: detailsPanelLoader.item
                                function onTrashMutated() { sidebar.refreshTrashCount(); }
                                function onShouldMountChanged() { detailsPanelLoader.sheetMounted = detailsPanelLoader.item.shouldMount; }
                            }
                        }

                        // Connect to Server Side Sheet (URL-loaded on demand; 0 startup compile cost)
                        Loader {
                            id: connectServerLoader
                            Layout.fillHeight: true
                            readonly property bool wantOpen: !!root.fmStore.connectServerOpen
                            Layout.preferredWidth: item ? item.Layout.preferredWidth : 0
                            Layout.leftMargin: item ? item.Layout.leftMargin : 0
                            property bool sheetMounted: false
                            active: wantOpen || sheetMounted
                            visible: active
                            onActiveChanged: {
                                if (active) {
                                    setSource(Qt.resolvedUrl("./filemanager/chrome/ConnectServerSheet.qml"), { store: root.fmStore, slideIn: true });
                                } else {
                                    source = "";
                                }
                            }
                            onLoaded: sheetMounted = item.shouldMount
                            Connections {
                                target: connectServerLoader.item
                                function onAddressEntered(uri) { fileUi.mountNet(uri); }
                                function onShouldMountChanged() { connectServerLoader.sheetMounted = connectServerLoader.item.shouldMount; }
                            }
                        }
                    }
                }
            }

            // This window's own drag while it is over the window. Other drags lack the key and pass through.
            DropArea {
                id: ownDrag
                anchors.fill: parent
                z: 99
                enabled: store.dragActive
                keys: ["application/x-ii-fm-drag"]

                function copying(event): bool {
                    return store.dragStartedAsCopy || event.proposedAction === Qt.CopyAction;
                }

                onEntered: drag => store.updateDrag(drag.x, drag.y, ownDrag.copying(drag))
                onPositionChanged: drag => store.updateDrag(drag.x, drag.y, ownDrag.copying(drag))
                onExited: store.leaveDrag()
                onDropped: drop => {
                    store.finishDrag(drop.x, drop.y, ownDrag.copying(drop));
                    // Handled here; the source side has nothing to remove
                    drop.accept(Qt.CopyAction);
                }
            }

            // The source of the system drag
            Item {
                id: nativeDrag
                Drag.dragType: Drag.Automatic
                Drag.supportedActions: Qt.CopyAction | Qt.MoveAction | Qt.LinkAction
                Drag.proposedAction: Qt.MoveAction
                Drag.onDragFinished: {
                    nativeDrag.Drag.active = false;
                    nativeDrag.Drag.mimeData = ({});
                    nativeDrag.Drag.imageSource = "";
                    store.cancelDrag();
                }
            }

            // The picture that follows the cursor, in and out of the window. Drawn off screen and grabbed.
            Rectangle {
                id: dragChip
                property int count: 1
                property string label: ""
                property bool copying: false
                property var grab: null // the image lives as long as this does

                function prepare(count: int, label: string, copying: bool): void {
                    nativeDrag.Drag.imageSource = "";
                    dragChip.count = count;
                    dragChip.label = label;
                    dragChip.copying = copying;
                    dragChipTimer.restart();
                }

                x: -2000
                y: -2000
                implicitHeight: 40
                implicitWidth: dragChipRow.implicitWidth + 24
                width: implicitWidth
                height: implicitHeight
                radius: 20
                color: dragChip.copying ? FileManagerStyle.colTertiaryContainer : FileManagerStyle.colPrimaryContainer

                Timer {
                    id: dragChipTimer
                    interval: 1 // one turn for the new text to be laid out
                    onTriggered: dragChip.grabToImage(result => {
                        dragChip.grab = result;
                        if (!nativeDrag.Drag.active)
                            nativeDrag.Drag.imageSource = result.url;
                    })
                }

                Row {
                    id: dragChipRow
                    anchors.centerIn: parent
                    spacing: 8

                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        width: 24
                        height: 24
                        radius: 12
                        color: dragChip.copying ? FileManagerStyle.colTertiary : FileManagerStyle.colPrimary

                        StyledText {
                            anchors.centerIn: parent
                            text: String(dragChip.count)
                            font.pixelSize: 12
                            font.weight: Font.Bold
                            font.variableAxes: FileManagerStyle.axesDigits
                            color: dragChip.copying ? FileManagerStyle.colOnTertiary : FileManagerStyle.colOnPrimary
                        }
                    }

                    StyledText {
                        anchors.verticalCenter: parent.verticalCenter
                        width: Math.min(180, implicitWidth)
                        elide: Text.ElideRight
                        text: dragChip.label
                        font.pixelSize: 13
                        font.weight: Font.Bold
                        font.variableAxes: FileManagerStyle.axesRound
                        color: dragChip.copying ? FileManagerStyle.colOnTertiaryContainer : FileManagerStyle.colOnPrimaryContainer
                    }
                }
            }

            // Inside the window, says what letting go here would do, below the cursor's picture
            Rectangle {
                id: dragGhost
                visible: store.dragActive && store.dragInside && store.dragTargetLabel.length > 0
                x: Math.max(8, Math.min(windowSurface.width - width - 8, store.dragWindowX + 14))
                y: Math.max(8, Math.min(windowSurface.height - height - 8, store.dragWindowY + 48))
                implicitHeight: 40
                implicitWidth: Math.min(280, dragGhostRow.implicitWidth + 24)
                radius: 20
                color: store.dragCopyMode ? FileManagerStyle.colTertiaryContainer : FileManagerStyle.colPrimaryContainer
                z: 100

                StyledRectangularShadow {
                    target: dragGhost
                }

                Row {
                    id: dragGhostRow
                    anchors.centerIn: parent
                    spacing: 8

                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        width: 24
                        height: 24
                        radius: 12
                        color: store.dragCopyMode ? FileManagerStyle.colTertiary : FileManagerStyle.colPrimary

                        StyledText {
                            anchors.centerIn: parent
                            text: String((store.dragPaths ?? []).length)
                            font.pixelSize: 12
                            font.weight: Font.Bold
                            font.variableAxes: FileManagerStyle.axesDigits
                            color: store.dragCopyMode ? FileManagerStyle.colOnTertiary : FileManagerStyle.colOnPrimary
                        }
                    }

                    StyledText {
                        anchors.verticalCenter: parent.verticalCenter
                        width: Math.min(180, implicitWidth)
                        elide: Text.ElideRight
                        text: store.dragTargetLabel.length > 0
                            ? `${store.dragCopyMode ? Translation.tr("Copy to") : Translation.tr("Move to")} ${store.dragTargetLabel}`
                            : store.dragLabel
                        font.pixelSize: 13
                        font.weight: Font.Bold
                        font.variableAxes: FileManagerStyle.axesRound
                        color: store.dragCopyMode ? FileManagerStyle.colOnTertiaryContainer : FileManagerStyle.colOnPrimaryContainer
                    }
                }
            }

            // Window-level overlays (URL-loaded on demand: 0 startup compile cost, 0 RAM when closed)
            Loader {
                id: onboardingLoader
                anchors.fill: parent
                z: 8500
                active: store.onboardingMode !== ""
                onActiveChanged: if (!active) gcTimer.restart()
                asynchronous: true
                visible: status === Loader.Ready
                Component.onCompleted: setSource("filemanager/chrome/FileManagerOnboarding.qml", {
                    store: root.fmStore, sidebarTarget: sidebar, contentTarget: panesHost
                })
            }

            Loader {
                id: openWithLoader
                anchors.fill: parent
                z: 8600
                active: store.openWithOpen
                onActiveChanged: if (!active) {
                    gcTimer.restart();
                    Qt.callLater(() => fileUi.refocus());
                }
                sourceComponent: OpenWithDialog {
                    store: root.fmStore
                }
            }

            FileManagerMenuHost {
                id: contextMenu
                mirrored: Translation.isRtl
            }

            // Menus, dialogs, transfers and name clashes
            FileUi {
                id: fileUi
                anchors.fill: parent
                store: root.fmStore
                panes: panesHost
                toolbar: toolbar
                windowActive: root.active
            }

            M3ESnackbar {
                z: 95
                toast: store.toast
                onDismissed: store.dismissToast()
            }

            // The mouse's back and forward buttons walk the history, like Alt+Left and Alt+Right.
            // Only those buttons are taken, so clicks, wheel and marquee reach the views below.
            MouseArea {
                anchors.fill: parent
                z: 90
                enabled: !fileUi.modal
                cursorShape: undefined
                acceptedButtons: Qt.BackButton | Qt.ForwardButton
                onPressed: mouse => {
                    if (mouse.button === Qt.BackButton)
                        store.back();
                    else
                        store.forward();
                }
            }
        }
    }
}
