pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import qs.services
import qs.modules.common
import qs.modules.common.widgets
import qs.modules.ii.fileManager
import ".."
import "../git"
import "../FileManagerFormat.js" as Fmt

/**
 * Virtualized FolderView matching Expressive File Manager's FolderView.tsx.
 *
 * Uses GridView / ListView (never Repeater for directory entries), quantized
 * thumbnail buckets via M3ESplitTrackSlider, dynamic M3EChip type filters,
 * floating selection toolbar, hover-expanding FAB, and real FileManagerService ops.
 */
FocusScope {
    id: root

    required property var store
    required property var menuHost
    required property var ui     // ops/FileUi
    property Item dragSurface: null
    property int paneIndex: 0
    property bool active: true
    property bool split: false
    property int otherIndex: -1

    signal trashMutated()

    // ── Drag-and-drop & Rubber-band Marquee state (Phase 5) ─────────────
    property string overFolderPath: ""
    property bool paneDropOver: false
    property bool marqueePressed: false
    property bool marqueeActive: false
    property real marqueeStartX: 0
    property real marqueeStartY: 0
    property real marqueeX: 0
    property real marqueeY: 0
    property real marqueeW: 0
    property real marqueeH: 0
    property var _marqueeBaseSel: []

    // ── Phase 15: Live inotify watch, EACCES state & Type-Ahead jump ────
    property string loadError: ""
    readonly property bool isPermissionDenied: /permission denied|eacces/i.test(loadError)
    property string typeAheadQuery: ""

    /// Where the cursor's row was before it was deleted or moved away: the arrows carry on
    /// from there. -1 when nothing was lost
    property int lostIndex: -1
    /// What the user asked to delete: once it leaves the listing, the item after it is selected
    property var _removing: []
    function expectRemoval(paths: var): void {
        root._removing = Array.from(paths ?? []);
    }
    onSelListChanged: if ((root.selList ?? []).length > 0) root.lostIndex = -1

    Timer {
        id: typeAheadClearTimer
        interval: 1200
        repeat: false
        onTriggered: root.typeAheadQuery = ""
    }

    // positionViewAtIndex ignores bottomMargin, which would leave the item under the SelectionBar.
    function _revealIndex(i: int): void {
        const grid = root.viewMode === "grid";
        const view = grid ? fileGrid : fileList;
        view.positionViewAtIndex(i, grid ? GridView.Contain : ListView.Contain);
        const item = view.itemAtIndex(i);
        if (!item)
            return;
        const overflow = item.y + item.height - (view.contentY + view.height - view.bottomMargin);
        if (overflow > 0)
            view.contentY += overflow;
    }

    function _jumpTypeAhead(ch: string): void {
        root.typeAheadQuery = root.typeAheadQuery + ch;
        typeAheadClearTimer.restart();
        const q = root.typeAheadQuery.toLowerCase();
        const list = root.visibleItems ?? [];
        for (let i = 0; i < list.length; i++) {
            const nm = String(list[i]?.name ?? "").toLowerCase();
            if (nm.startsWith(q)) {
                root.store.setSel([String(list[i].path)], String(list[i].path), root.paneIndex);
                root._revealIndex(i);
                return;
            }
        }
    }

    readonly property var pane: {
        const t = root.store?.activeTab;
        if (!t || !t.panes || t.panes.length === 0)
            return null;
        return t.panes[Math.max(0, Math.min(root.paneIndex, t.panes.length - 1))];
    }
    readonly property string loc: {
        const p = root.pane;
        if (!p || !p.history || p.history.length === 0)
            return "home";
        return p.history[Math.max(0, Math.min(p.idx ?? 0, p.history.length - 1))] || "home";
    }
    readonly property bool isTrash: loc === "trash"
    readonly property bool isVirtual: root.store ? root.store.isVirtual(loc) : false
    readonly property bool canWrite: !isVirtual && loc.length > 0
    readonly property string viewMode: pane?.view ?? "grid"
    readonly property int tileSize: pane?.tile ?? 146
    readonly property string sortKey: loc === "recent" ? "date" : (pane?.sort ?? "name")
    readonly property int sortDir: pane?.dir ?? 1
    readonly property string activeFilter: pane?.filter ?? "all"
    readonly property string searchQuery: String(pane?.query ?? "").trim()
    readonly property string renamingPath: String(pane?.renaming ?? "")
    readonly property var selList: pane?.sel ?? []

    property var rawItems: []
    property var dirInfo: null
    property bool loading: false
    property int _loadToken: 0
    property var _listing: null          // the request in flight
    property bool _staleListing: false   // a change arrived while a name was being typed
    property string _revealPath: ""      // scrolled into view once it is listed
    property string _renameWhenListed: ""

    // Search filters (type, age, size, contents)
    property string filterKind: ""
    property int filterDays: 0
    property int filterMinMb: 0
    property bool filterContent: false
    readonly property bool hasFilters: filterKind.length > 0 || filterDays > 0 || filterMinMb > 0 || filterContent
    readonly property bool searching: canWrite && (searchQuery.length > 0 || filterKind.length > 0 || filterDays > 0 || filterMinMb > 0)

    // Folder sizes, counted in the background while they are shown or sorted by
    property var folderSizes: ({})
    property var _sizeTicket: null
    readonly property bool wantSizes: canWrite && !searching && ((store?.showFolderSizes ?? false) || sortKey === "size")

    // ── Git: the branch and file states of the directory shown ──────────
    readonly property var gitDir: (root.canWrite && !root.searching) ? (Git.dirs[root.loc] ?? null) : null
    readonly property bool inRepo: String(root.gitDir?.root ?? "").length > 0

    function gitStateOf(item: var): string {
        return root.inRepo ? String(root.gitDir.entries[item.name] ?? root.gitDir.entries["*"] ?? "") : "";
    }

    function isRepoDir(item: var): bool {
        return !!item.isDir && (root.gitDir?.repos?.indexOf(item.name) ?? -1) >= 0;
    }

    // After the listing, so asking never delays showing the files
    Timer {
        id: gitDebounce
        interval: 150
        onTriggered: if (root.canWrite) Git.requestDir(root.loc)
    }
    Connections {
        target: Git
        function onChanged(repo) { gitDebounce.restart(); }
    }
    // Commands run in a terminal change the repository without touching this directory
    readonly property bool windowActive: Window.active
    onWindowActiveChanged: if (root.windowActive) gitDebounce.restart()

    // ── What the window overlay (ui) needs to know ──────────────────────
    readonly property bool hasOwnView: !!root.store?.folderViews?.[root.loc]
    readonly property int columns: viewMode === "grid" ? fileGrid.cols : 1
    readonly property int pageStep: viewMode === "grid"
        ? fileGrid.cols * Math.max(1, Math.floor(fileGrid.height / Math.max(1, fileGrid.cellHeight)))
        : Math.max(1, Math.floor(fileList.height / 54) - 1)

    function ensureVisible(index: int): void {
        if (index < 0)
            return;
        const view = root.viewMode === "grid" ? fileGrid : fileList;
        view.stopScroll();
        root._revealIndex(index);
    }

    /// Where row `index` sits, in this view's coordinates (for menus opened from the keyboard)
    function itemRect(index: int): rect {
        const view = root.viewMode === "grid" ? fileGrid : fileList;
        const item = index >= 0 ? view.itemAtIndex(index) : null;
        if (!item)
            return Qt.rect(root.width / 2 - 80, root.height / 3, 160, 40);
        const at = item.mapToItem(root, 0, 0);
        return Qt.rect(at.x, at.y, item.width, item.height);
    }

    property bool showLoadingIndicator: false

    Timer {
        id: loadingDelayTimer
        interval: 120
        repeat: false
        onTriggered: {
            if (root.loading)
                root.showLoadingIndicator = true;
        }
    }

    onLoadingChanged: {
        if (root.loading) {
            loadingDelayTimer.restart();
        } else {
            loadingDelayTimer.stop();
            root.showLoadingIndicator = false;
        }
    }

    readonly property var selMap: {
        const m = {};
        const list = root.selList ?? [];
        for (let i = 0; i < list.length; i++)
            m[list[i]] = true;
        return m;
    }

    readonly property var cutMap: {
        const m = {};
        const c = root.store?.clip;
        if (c && c.op === "cut" && Array.isArray(c.paths)) {
            for (let i = 0; i < c.paths.length; i++)
                m[c.paths[i]] = true;
        }
        return m;
    }

    readonly property var filterDefs: [
        { id: "all",    label: Translation.tr("All"),       icon: "apps" },
        { id: "folder", label: Translation.tr("Directories"),   icon: "folder" },
        { id: "image",  label: Translation.tr("Images"),    icon: "image" },
        { id: "video",  label: Translation.tr("Videos"),    icon: "movie" },
        { id: "audio",  label: Translation.tr("Audio"),     icon: "music_note" },
        { id: "docs",   label: Translation.tr("Documents"), icon: "description" },
        { id: "other",  label: Translation.tr("Other"),     icon: "category" }
    ]

    function matchesFilter(item, filterId: string): bool {
        if (filterId === "all")
            return true;
        const k = String(item?.kind ?? "text");
        if (filterId === "folder")
            return !!(item?.isDir || k === "folder");
        if (filterId === "image" || filterId === "video" || filterId === "audio")
            return k === filterId;
        if (filterId === "docs")
            return k === "pdf" || k === "doc" || k === "sheet" || k === "slides" || k === "text";
        return k === "code" || k === "archive" || k === "app" || k === "design" || k === "iso";
    }

    readonly property var presentFilters: {
        const out = [];
        const list = root.rawItems ?? [];
        for (let i = 0; i < root.filterDefs.length; i++) {
            const f = root.filterDefs[i];
            if (f.id === "all") {
                out.push({ id: f.id, label: f.label, icon: f.icon, count: list.length });
                continue;
            }
            let cnt = 0;
            for (let j = 0; j < list.length; j++) {
                if (root.matchesFilter(list[j], f.id))
                    cnt++;
            }
            if (cnt > 0)
                out.push({ id: f.id, label: f.label, icon: f.icon, count: cnt });
        }
        return out;
    }

    readonly property var visibleItems: {
        const list = root.rawItems ?? [];
        const filt = root.activeFilter;
        const filtered = [];
        for (let i = 0; i < list.length; i++) {
            if (root.matchesFilter(list[i], filt))
                filtered.push(list[i]);
        }
        const sk = root.sortKey;
        const sd = root.sortDir;
        filtered.sort((a, b) => {
            const aDir = !!(a.isDir || a.kind === "folder");
            const bDir = !!(b.isDir || b.kind === "folder");
            if (sk !== "date" && aDir !== bDir)
                return aDir ? -1 : 1;
            let r = 0;
            if (sk === "name")
                r = String(a.name ?? "").localeCompare(String(b.name ?? ""), undefined, { numeric: true, sensitivity: "base" });
            else if (sk === "date")
                r = Number(b.mtime ?? 0) - Number(a.mtime ?? 0);
            else if (sk === "size")
                r = Number(b.totalSize ?? b.size ?? 0) - Number(a.totalSize ?? a.size ?? 0);
            else if (sk === "type")
                r = String(a.kind ?? "").localeCompare(String(b.kind ?? "")) || String(a.name ?? "").localeCompare(String(b.name ?? ""));
            return r * sd;
        });
        return filtered;
    }

    readonly property real totalBytes: {
        let sum = 0;
        const list = root.visibleItems ?? [];
        for (let i = 0; i < list.length; i++)
            sum += Number(list[i].size ?? 0);
        return sum;
    }

    readonly property real selectedBytes: {
        let sum = 0;
        const list = root.visibleItems ?? [];
        for (let i = 0; i < list.length; i++) {
            if (root.selMap[list[i].path])
                sum += Number(list[i].size ?? 0);
        }
        return sum;
    }

    function filterMenu(which: string): var {
        const choices = which === "kind"
            ? [["", Translation.tr("Any type")], ["image", Translation.tr("Images")], ["video", Translation.tr("Videos")], ["audio", Translation.tr("Audio")],
                ["document", Translation.tr("Documents")], ["archive", Translation.tr("Archives")], ["code", Translation.tr("Code")], ["folder", Translation.tr("Directories")]]
            : which === "days"
                ? [[0, Translation.tr("Any time")], [1, Translation.tr("Last 24 hours")], [7, Translation.tr("Last 7 days")], [30, Translation.tr("Last 30 days")], [365, Translation.tr("Last year")]]
                : [[0, Translation.tr("Any size")], [10, Translation.tr("Over 10 MB")], [100, Translation.tr("Over 100 MB")], [1000, Translation.tr("Over 1 GB")]];
        const property = which === "kind" ? "filterKind" : which === "days" ? "filterDays" : "filterMinMb";
        return choices.map(([value, text]) => ({ text: text, checked: root[property] === value ? true : undefined, run: () => { root[property] = value; } }));
    }

    // ── Real data loader ────────────────────────────────────────────────
    /// How far down the view is scrolled
    function _scrollY(): real {
        const view = root.viewMode === "grid" ? fileGrid : fileList;
        return view.contentY - view.originY;
    }

    function _restoreScroll(savedY: real): void {
        Qt.callLater(() => {
            const view = root.viewMode === "grid" ? fileGrid : fileList;
            view.stopScroll();
            const maxY = Math.max(0, view.contentHeight - view.height + view.bottomMargin);
            view.contentY = view.originY + Math.max(0, Math.min(maxY, savedY));
        });
    }

    // ── Rows on screen ──────────────────────────────────────────────────
    property var shownItems: []

    // A few changes touch only their own tiles. Anything bigger starts over: the model
    // that finds the differences gets very slow with many of them
    function _present(): void {
        const next = root.visibleItems;
        if (!root._smallChange(root.shownItems, next)) {
            root.shownItems = [];
            // A new list starts at the top; whoever wants the old place restores it
            for (const view of [fileGrid, fileList]) {
                view.stopScroll();
                view.contentY = view.originY;
            }
        }
        root.shownItems = next;
    }

    /// Whether `after` is `before` with a few rows added, removed or updated, none reordered
    function _smallChange(before: var, after: var): bool {
        const limit = 50;
        if (before.length === 0 || Math.abs(before.length - after.length) > limit)
            return false;
        const at = new Map(before.map((e, i) => [e.path, i]));
        if (at.size !== before.length)
            return false;
        let last = -1, kept = 0, changed = 0;
        for (const e of after) {
            const i = at.get(e.path);
            if (i === undefined) {
                changed++;
            } else {
                if (i <= last)
                    return false;
                last = i;
                kept++;
                if (JSON.stringify(e) !== JSON.stringify(before[i]))
                    changed++;
            }
            if (changed > limit)
                return false;
        }
        return kept > 0 && changed + before.length - kept <= limit;
    }

    function _withSizes(items): var {
        const sizes = root.folderSizes;
        return items.map(e => e.isDir && sizes[e.path] !== undefined ? Object.assign({}, e, { totalSize: sizes[e.path] }) : e);
    }

    function _show(items, keepScroll: bool, savedY: real): void {
        // New rows would take the name field with them, and what was typed in it
        if (keepScroll && root.renamingPath.length > 0) {
            root._staleListing = true;
            return;
        }
        const before = keepScroll ? root.visibleItems : [];
        const held = [String(root.pane?.cursor ?? ""), ...(root.selList ?? [])];
        root.rawItems = root.wantSizes ? root._withSizes(items) : items;
        if (keepScroll) {
            root._restoreScroll(savedY);
            // Drop what no longer exists from the selection
            const here = {};
            for (const e of items)
                here[e.path] = true;
            const sel = root.selList.filter(p => here[p]);
            if (sel.length !== root.selList.length)
                root.store.setSel(sel, sel.indexOf(root.pane?.anchor ?? "") >= 0 ? root.pane.anchor : (sel[0] ?? ""), root.paneIndex);
            root._noteLost(before, held);
        }
        FileManagerService.requestThumbs(root.rawItems);
        if (root.wantSizes)
            root.refreshFolderSizes();
        if (root._revealPath.length > 0 && !items.some(e => e.path === root._revealPath)) {
            root.store.showToast(Translation.tr("“%1” is not there").arg(FileOps.basename(root._revealPath)), "error", "", null);
            root._revealPath = "";
            root.store.setSel([], "", root.paneIndex);
        }
        const wanted = root._revealPath.length > 0 ? root._revealPath : String(root.selList[0] ?? "");
        if (!keepScroll || root._revealPath.length > 0) {
            if (wanted.length > 0)
                Qt.callLater(() => root.ensureVisible(root.visibleItems.findIndex(e => e.path === wanted)));
        }
        root._revealPath = "";
        const rename = root._renameWhenListed;
        if (rename.length > 0 && items.some(e => e.path === rename)) {
            root._renameWhenListed = "";
            Qt.callLater(() => {
                root.ensureVisible(root.visibleItems.findIndex(e => e.path === rename));
                root.store.setPane({ renaming: rename }, root.paneIndex);
            });
        }
    }

    /// `held` is the cursor followed by the selection, as they were while `before` was shown
    function _noteLost(before: var, held: var): void {
        // With something still selected the arrows start from that
        if ((root.selList ?? []).length > 0)
            return;
        const now = new Set(root.visibleItems.map(e => e.path));
        const was = new Set(before.map(e => e.path));
        const gone = held.find(p => was.has(p) && !now.has(p));
        if (gone === undefined)
            return;
        const at = before.findIndex(e => e.path === gone);
        root.lostIndex = before.slice(0, at).filter(e => now.has(e.path)).length;
        if (!root._removing.some(p => was.has(p) && !now.has(p)))
            return;
        root._removing = [];
        // The one that moved into the gap, or the new last one if the end was deleted
        const i = Math.min(root.lostIndex, root.visibleItems.length - 1);
        if (i < 0)
            return;
        const next = root.visibleItems[i].path;
        root.store.setSel([next], next, root.paneIndex);
        Qt.callLater(() => root.ensureVisible(i));
    }

    function reload(preserveScroll): void {
        const keepScroll = !!preserveScroll;
        const savedY = keepScroll ? root._scrollY() : 0;
        const token = ++root._loadToken;
        FileOps.cancel(root._listing);
        root._listing = null;
        root._staleListing = false;
        root.loading = true;
        if (!keepScroll) {
            root.rawItems = [];
            root.lostIndex = -1;
            root._removing = [];
        }
        FileManagerService.cancelPendingThumbs();
        const target = root.loc;
        const hidden = root.store?.showHidden ?? false;
        // isVirtual, canWrite and searching hang off loc and may not have caught up yet
        const real = target.length > 0 && !(root.store?.isVirtual(target) ?? false);
        const searching = real && (root.searchQuery.length > 0 || root.filterKind.length > 0 || root.filterDays > 0 || root.filterMinMb > 0);
        const finish = res => {
            // The view may have been closed while the folder was being read
            if (!root || token !== root._loadToken)
                return;
            root.loading = false;
            root._listing = null;
            gitDebounce.restart();
            root.dirInfo = res?.ok ? (res.dir ?? null) : null;
            if (res?.notFolder && !searching) {
                // A file was given as the place to open: show its folder with it selected
                root._revealPath = target;
                root.store.revealFile(target, root.paneIndex);
                return;
            }
            root.loadError = res?.ok ? "" : String(res?.error ?? "");
            root._show(res?.ok && Array.isArray(res.items) ? res.items : [], keepScroll, savedY);
            root.applyPendingReveal();
            if (res && !res.ok)
                root.store.showToast(String(res.error ?? Translation.tr("Could not open directory")), "error", "", null);
        };
        // A huge folder or a search shows up while it is still being read
        const partial = items => {
            if (root && token === root._loadToken && !keepScroll)
                root.rawItems = items;
        };

        if (!keepScroll && searching)
            root.rawItems = [];
        if (target.startsWith("smart:")) {
            const sf = root.store.findSmartFolder(target);
            if (!sf) {
                finish({ ok: true, items: [] });
                return;
            }
            FileManagerService.querySmartFolder(String(sf.scope || "everywhere"), sf.conds || [],
                root.store.fileTags, hidden, finish, sf.recursive !== false, !!sf.includeFolders);
        } else if (searching) {
            root.dirInfo = null;
            root._listing = FileManagerService.searchDir(target, root.searchQuery, hidden, {
                kind: root.filterKind, days: root.filterDays, minMb: root.filterMinMb, content: root.filterContent
            }, partial, finish);
        } else if (target === "trash") {
            FileManagerService.loadTrash(finish);
        } else if (target === "recent") {
            FileManagerService.loadRecent(48, finish);
        } else if (target === "starred") {
            root._listing = FileManagerService.listDir("starred", true, finish);
        } else if (target.startsWith("tag:")) {
            root._listTagged(target.slice(4), finish);
        } else if (real) {
            root._listing = FileManagerService.listDir(target, hidden, finish, partial);
        } else {
            root.loading = false;
            root.rawItems = [];
        }
    }

    /// The files carrying `tag`, read from the directories they are in so each has its real
    /// type and size. Ones that are gone are left out.
    function _listTagged(tag: string, done: var): void {
        const map = root.store?.fileTags ?? {};
        const wanted = new Set(Object.keys(map).filter(p => Array.isArray(map[p]) && map[p].indexOf(tag) >= 0));
        const parents = Array.from(new Set(Array.from(wanted).map(p => FileOps.dirname(p))));
        let left = parents.length;
        let found = [];
        if (left === 0)
            done({ ok: true, items: found });
        for (const parent of parents) {
            FileOps.list(parent, true, res => {
                found = found.concat(res.items.filter(e => wanted.has(e.path)));
                if (--left === 0)
                    done({ ok: true, items: found });
            }, null);
        }
    }

    function refreshFolderSizes(): void {
        const dirs = root.rawItems.filter(e => e.isDir && !e.isSymlink).map(e => e.path);
        FileOps.cancel(root._sizeTicket);
        root._sizeTicket = null;
        if (!root.wantSizes || dirs.length === 0)
            return;
        const token = root._loadToken;
        const apply = m => {
            if (!root || token !== root._loadToken || !m.sizes || root.renamingPath.length > 0)
                return;
            let changed = false;
            const next = Object.assign({}, root.folderSizes);
            for (const path in m.sizes) {
                changed = changed || next[path] !== m.sizes[path];
                next[path] = m.sizes[path];
            }
            if (!changed)
                return;
            root.folderSizes = next;
            const y = root._scrollY();
            root.rawItems = root._withSizes(root.rawItems);
            root._restoreScroll(y);
        };
        root._sizeTicket = FileOps.request("dirsizes", { paths: dirs.slice(0, 400) }, { partial: apply, done: apply });
    }

    onWantSizesChanged: {
        if (root.wantSizes) {
            root.rawItems = root._withSizes(root.rawItems);
            root.refreshFolderSizes();
        } else {
            FileOps.cancel(root._sizeTicket);
            root.rawItems = root.rawItems.map(e => {
                if (e.totalSize === undefined)
                    return e;
                const copy = Object.assign({}, e);
                delete copy.totalSize;
                return copy;
            });
        }
    }

    function applyPendingReveal(): void {
        const want = String(root.store?.pendingRevealPath ?? "").trim();
        if (want.length === 0 || !root.active)
            return;
        const list = root.visibleItems ?? [];
        let foundIdx = -1;
        for (let i = 0; i < list.length; i++) {
            if (String(list[i]?.path ?? "") === want) {
                foundIdx = i;
                break;
            }
        }
        if (foundIdx < 0) {
            if (root.loc === root.store._parentOfPath(want)) {
                root.store.pendingRevealPath = "";
                root.store.pendingOpenDetails = false;
            }
            return;
        }
        root.store.setPane({ sel: [want], anchor: want }, root.paneIndex);
        if (root.store.pendingOpenDetails && root.store.detailsMode !== "pinned") {
            root.store.detailsMode = "pinned";
            root.store.detailsVisibilityChanged();
        }
        root.store.pendingRevealPath = "";
        root.store.pendingOpenDetails = false;
        Qt.callLater(() => {
            root._revealIndex(foundIdx);
        });
    }

    Timer {
        id: searchDebounce
        // Names are cheap to search; reading every file's contents is not
        interval: root.filterContent ? 280 : 70
        repeat: false
        onTriggered: root.reload()
    }

    // Changes on disk arrive in bursts, and wait while a name is being typed
    Timer {
        id: refreshDebounce
        interval: 150
        onTriggered: {
            if (root.renamingPath.length > 0)
                root._staleListing = true;
            else
                root.reload(true);
        }
    }

    function _watch(): void {
        if (!root.pane)
            return;
        const id = String(root.pane.id);
        if (!root.store.isVirtual(root.loc))
            FileOps.watch(id, root.loc);
        else if (root.loc === "trash")
            FileOps.watch(id, "trash");
        else
            FileOps.unwatch(id);
        root._watchId = id;
    }
    property string _watchId: ""
    readonly property string paneId: String(root.pane?.id ?? "")
    onPaneIdChanged: {
        if (root._watchId.length > 0 && root._watchId !== root.paneId)
            FileOps.unwatch(root._watchId);
        root._watch();
    }
    Component.onDestruction: {
        FileOps.cancel(root._listing);
        FileOps.cancel(root._sizeTicket);
        if (root._watchId.length > 0)
            FileOps.unwatch(root._watchId);
        if (root.ui?.view === root)
            root.ui.view = null;
    }

    onLocChanged: {
        searchDebounce.stop();
        root.filterKind = "";
        root.filterDays = 0;
        root.filterMinMb = 0;
        root.filterContent = false;
        root.ui?.typeClear();
        root._watch();
        root.reload();
    }
    onSearchQueryChanged: searchDebounce.restart()
    onFilterKindChanged: searchDebounce.restart()
    onFilterDaysChanged: searchDebounce.restart()
    onFilterMinMbChanged: searchDebounce.restart()
    onFilterContentChanged: if (root.searchQuery.length > 0) searchDebounce.restart()
    onRenamingPathChanged: {
        if (root.renamingPath.length === 0) {
            if (root._staleListing)
                refreshDebounce.restart();
            if (root.active)
                Qt.callLater(() => root.forceActiveFocus());
        }
    }
    onVisibleItemsChanged: {
        root._present();
        if (root.active && root.store)
            root.store.activeItems = root.visibleItems;
    }
    onActiveChanged: {
        if (root.active && root.store)
            root.store.activeItems = root.visibleItems;
    }
    Connections {
        target: root.store
        function onShowHiddenChanged() { root.reload(); }
        // Navigation within the same folder (reveal) only changes the selection
        function onRevealRequested(path, paneIndex) {
            if (paneIndex !== root.paneIndex)
                return;
            root.applyPendingReveal();
            root.ensureVisible(root.visibleItems.findIndex(e => e.path === path));
        }
        // A side sheet or the rail started (or turned back). Nothing has moved yet at this
        // instant, so the occupied width still matches the pane's laid-out width.
        function onPanesPushTargetChanged() {
            if (FileManagerStyle.reducedMotion)
                return;
            fileGrid.reflowing = true;
            reflowTimer.restart();
            fileGrid.latchPush();
        }
        function onPanesPushOccupiedChanged() {
            if (root.store.panesPushOccupied === root.store.panesPushTarget)
                fileGrid.pushWidth = NaN;
        }
    }
    // A resize during a push moves the end width too.
    Connections {
        target: root.Window.window
        function onWidthChanged() {
            if (!isNaN(fileGrid.pushWidth))
                fileGrid.latchPush();
        }
    }
    // Spans a push (elementMove), while tiles glide to their final slots.
    Timer {
        id: reflowTimer
        interval: Appearance.animation.elementMove.duration + 100
        onTriggered: fileGrid.reflowing = false
    }
    Connections {
        target: FileManagerService
        function onDirectoryMutated(dirPath) {
            if (dirPath === root.loc)
                refreshDebounce.restart();
        }
    }
    // Changes made by anything else, from the watch on this pane's directory
    Connections {
        target: FileOps
        function onChanged(watchId) {
            if (watchId === root.paneId)
                refreshDebounce.restart();
        }
    }
    Component.onCompleted: {
        root._watch();
        root.reload();
        if (root.active) {
            Qt.callLater(() => {
                if (root.active && !root.renamingPath)
                    root.forceActiveFocus();
            });
        }
    }

    // ── Rubber-band Marquee Multi-Selection (blocks scroll while dragging) ─
    function beginMarquee(hostX: real, hostY: real, mods): void {
        root.forceActiveFocus();
        root.store.focusPane(root.paneIndex);
        // A wheel glide already in flight must not move content under the rubber band
        fileGrid.stopScroll();
        fileList.stopScroll();
        root.marqueePressed = true;
        root.marqueeActive = false;
        root.marqueeStartX = Math.max(0, Math.min(contentHost.width, hostX));
        root.marqueeStartY = Math.max(0, Math.min(contentHost.height, hostY));
        const additive = ((mods & Qt.ControlModifier) !== 0) || ((mods & Qt.MetaModifier) !== 0);
        root._marqueeBaseSel = additive ? (root.selList ?? []).slice() : [];
        if (!additive)
            root.store.setSel([], "", root.paneIndex);
    }

    function moveMarquee(hostX: real, hostY: real): void {
        if (!root.marqueePressed)
            return;
        const cx = Math.max(0, Math.min(contentHost.width, hostX));
        const cy = Math.max(0, Math.min(contentHost.height, hostY));
        const l = Math.min(root.marqueeStartX, cx);
        const r = Math.max(root.marqueeStartX, cx);
        const t = Math.min(root.marqueeStartY, cy);
        const b = Math.max(root.marqueeStartY, cy);
        if (!root.marqueeActive && (r - l) < 4 && (b - t) < 4)
            return;
        root.marqueeActive = true;
        root.marqueeX = l;
        root.marqueeY = t;
        root.marqueeW = r - l;
        root.marqueeH = b - t;

        const list = root.visibleItems ?? [];
        const hits = [];
        if (root.viewMode === "grid" && fileGrid.cols > 0 && fileGrid.cellWidth > 0 && fileGrid.cellHeight > 0) {
            const p0 = contentHost.mapToItem(fileGrid, l, t);
            const p1 = contentHost.mapToItem(fileGrid, r, b);
            const cl = p0.x + fileGrid.contentX;
            const ct = p0.y + fileGrid.contentY;
            const cr = p1.x + fileGrid.contentX;
            const cb = p1.y + fileGrid.contentY;
            const cols = fileGrid.cols;
            const cw = fileGrid.cellWidth;
            const ch = fileGrid.cellHeight;
            for (let i = 0; i < list.length; i++) {
                const col = i % cols;
                const row = Math.floor(i / cols);
                // A mirrored grid fills its columns from the right
                const ix = (Translation.isRtl ? fileGrid.width - (col + 1) * cw : col * cw) + 6;
                const iy = row * ch + 6;
                if ((ix + cw - 12) > cl && ix < cr && (iy + ch - 12) > ct && iy < cb)
                    hits.push(list[i].path);
            }
        } else if (root.viewMode === "list") {
            const p0 = contentHost.mapToItem(fileList, l, t);
            const p1 = contentHost.mapToItem(fileList, r, b);
            const ct = p0.y + fileList.contentY;
            const cb = p1.y + fileList.contentY;
            if (p1.x > 0 && p0.x < fileList.width) {
                for (let i = 0; i < list.length; i++) {
                    const iy = i * 54 + 1;
                    if ((iy + 48) > ct && iy < cb)
                        hits.push(list[i].path);
                }
            }
        }

        const merged = [];
        const seen = {};
        for (let i = 0; i < root._marqueeBaseSel.length; i++) {
            const p = root._marqueeBaseSel[i];
            if (!seen[p]) { seen[p] = true; merged.push(p); }
        }
        for (let i = 0; i < hits.length; i++) {
            const p = hits[i];
            if (!seen[p]) { seen[p] = true; merged.push(p); }
        }
        root.store.setSel(merged, hits.length > 0 ? hits[0] : "", root.paneIndex);
    }

    function endMarquee(): void {
        root.marqueePressed = false;
        root.marqueeActive = false;
        root._marqueeBaseSel = [];
    }

    // ── Drag-and-drop initiation & target hit-testing ───────────────────
    /// On press, so the picture for the cursor is ready by the time the drag starts
    function prepareItemDrag(item, copyMode: bool): void {
        if (!item || !item.path || root.isTrash)
            return;
        const count = root.selMap[item.path] ? (root.selList ?? []).length : 1;
        root.store.dragChipRequested(count, String(item.name ?? ""), copyMode);
    }

    function startItemDrag(item, winX: real, winY: real, copyMode: bool): void {
        if (!item || !item.path || root.isTrash)
            return;
        root.store.focusPane(root.paneIndex);
        let paths = root.selMap[item.path] ? (root.selList ?? []).slice() : [item.path];
        if (!root.selMap[item.path])
            root.store.setSel([item.path], item.path, root.paneIndex);
        const selected = new Set(paths);
        const folders = root.visibleItems.filter(entry => entry.isDir && selected.has(entry.path)).map(entry => entry.path);
        root.store.startDrag(paths, String(item.name ?? ""), String(root.pane?.id ?? ""), winX, winY, copyMode, folders);
    }

    function updateDropHover(winX: real, winY: real): var {
        if (!root.store?.dragActive || !root.dragSurface) {
            root.clearDropHover();
            return null;
        }
        const localPt = root.dragSurface.mapToItem(root, winX, winY);
        if (localPt.x < 0 || localPt.y < 0 || localPt.x > root.width || localPt.y > root.height) {
            root.clearDropHover();
            return null;
        }
        const dragPaths = root.store.dragPaths ?? [];
        let hoverIdx = -1;
        if (root.viewMode === "grid" && fileGrid.visible) {
            const gp = root.dragSurface.mapToItem(fileGrid, winX, winY);
            if (gp.x >= 0 && gp.y >= 0 && gp.x <= fileGrid.width && gp.y <= fileGrid.height)
                hoverIdx = fileGrid.indexAt(gp.x + fileGrid.contentX, gp.y + fileGrid.contentY);
        } else if (root.viewMode === "list" && fileList.visible) {
            const lp = root.dragSurface.mapToItem(fileList, winX, winY);
            if (lp.x >= 0 && lp.y >= 0 && lp.x <= fileList.width && lp.y <= fileList.height)
                hoverIdx = fileList.indexAt(lp.x + fileList.contentX, lp.y + fileList.contentY);
        }
        if (hoverIdx >= 0 && hoverIdx < root.visibleItems.length) {
            const cand = root.visibleItems[hoverIdx];
            if (cand && (cand.isDir || cand.kind === "folder") && !root.isTrash && dragPaths.indexOf(cand.path) < 0) {
                root.overFolderPath = cand.path;
                root.paneDropOver = false;
                return { kind: "folder", dest: cand.path, label: String(cand.name ?? ""), paneId: String(root.pane?.id ?? ""), paneIndex: root.paneIndex };
            }
        }
        if (root.canWrite && String(root.pane?.id ?? "") !== root.store.dragSourcePaneId) {
            root.overFolderPath = "";
            root.paneDropOver = true;
            return { kind: "pane", dest: root.loc, label: Translation.tr(root.store.locationLabel(root.loc)), paneId: String(root.pane?.id ?? ""), paneIndex: root.paneIndex };
        }
        root.clearDropHover();
        return null;
    }

    function clearDropHover(): void {
        root.overFolderPath = "";
        root.paneDropOver = false;
    }

    function copySelectionToOtherPane(): void {
        if (!root.split || root.otherIndex < 0)
            return;
        const tab = root.store?.activeTab;
        if (!tab || !tab.panes || root.otherIndex >= tab.panes.length)
            return;
        const other = tab.panes[root.otherIndex];
        const dest = other.history[other.idx];
        if (!dest || root.store.isVirtual(dest)) {
            root.store.showToast(Translation.tr("The other pane is not a directory"), "block", "", null);
            return;
        }
        const paths = (root.selList ?? []).slice();
        if (paths.length === 0)
            return;
        FileManagerService.copyItems(paths, dest, res => {
            if (res && res.ok) {
                root.store.showToast(
                    Translation.tr("Copied %1 %2 to %3")
                        .arg(paths.length)
                        .arg(paths.length === 1 ? Translation.tr("item") : Translation.tr("items"))
                        .arg(Translation.tr(root.store.locationLabel(dest))),
                    "content_copy", "", null
                );
            } else {
                root.store.showToast(String(res?.error ?? Translation.tr("Copy failed")), "error", "", null);
            }
        });
    }

    // ── Selection & File Actions ────────────────────────────────────────
    function selectItem(item, mouse): void {
        root.forceActiveFocus();
        root.store.focusPane(root.paneIndex);
        const path = String(item?.path ?? "");
        const list = root.visibleItems ?? [];
        const mods = mouse ? mouse.modifiers : Qt.NoModifier;
        const anchor = String(root.pane?.anchor ?? "");

        if ((mods & Qt.ShiftModifier) && anchor.length > 0) {
            let aIdx = -1, bIdx = -1;
            for (let i = 0; i < list.length; i++) {
                if (list[i].path === anchor) aIdx = i;
                if (list[i].path === path) bIdx = i;
            }
            if (aIdx >= 0 && bIdx >= 0) {
                const lo = Math.min(aIdx, bIdx);
                const hi = Math.max(aIdx, bIdx);
                const range = [];
                for (let i = lo; i <= hi; i++)
                    range.push(list[i].path);
                root.store.setSel(range, anchor, root.paneIndex);
                return;
            }
        }
        if (mods & Qt.ControlModifier) {
            const cur = (root.selList ?? []).slice();
            const idx = cur.indexOf(path);
            if (idx >= 0) cur.splice(idx, 1);
            else cur.push(path);
            root.store.setSel(cur, path, root.paneIndex);
            return;
        }
        root.store.setSel([path], path, root.paneIndex);
    }

    function openItem(item): void {
        if (!item)
            return;
        if (root.isTrash) {
            root.store.showToast(Translation.tr("Restore the item to open it"), "restore_from_trash", "", null);
            return;
        }
        if (item.isDir || item.kind === "folder") {
            root.store.navigate(item.path, root.paneIndex);
        } else if (item.path.startsWith("/") && root.ui.isBrowsableArchive(item.path)) {
            root.ui.browseArchive(item.path);
        } else {
            // Said first: opening may answer with a message of its own
            root.store.showToast(Translation.tr("Opening “%1”").arg(FileOps.displayName(item)), "open_in_new", "", null);
            FileManagerService.openWithDefault(item.path);
        }
    }

    function selectAll(): void {
        const list = root.visibleItems ?? [];
        const paths = [];
        for (let i = 0; i < list.length; i++)
            paths.push(list[i].path);
        root.store.setSel(paths, paths.length > 0 ? paths[0] : "", root.paneIndex);
    }

    function invertSelection(): void {
        const list = root.visibleItems ?? [];
        const paths = [];
        for (let i = 0; i < list.length; i++) {
            if (!root.selMap[list[i].path])
                paths.push(list[i].path);
        }
        root.store.setSel(paths, "", root.paneIndex);
    }

    function createNewFolder(): void {
        if (!root.canWrite)
            return;
        FileManagerService.createFolder(root.loc, "", res => {
            if (res && res.ok && res.item) {
                // The name is asked for once the new item is on screen
                root.store.setSel([res.item.path], res.item.path, root.paneIndex);
                root._renameWhenListed = res.item.path;
                root.reload(true);
            } else {
                root.store.showToast(String(res?.error ?? Translation.tr("Failed to create directory")), "error", "", null);
            }
        });
    }

    function createNewFile(name: string): void {
        if (!root.canWrite)
            return;
        FileManagerService.createFile(root.loc, name, res => {
            if (res && res.ok && res.item) {
                // The name is asked for once the new item is on screen
                root.store.setSel([res.item.path], res.item.path, root.paneIndex);
                root._renameWhenListed = res.item.path;
                root.reload(true);
            } else {
                root.store.showToast(String(res?.error ?? Translation.tr("Failed to create file")), "error", "", null);
            }
        });
    }

    function commitRename(item, newName: string): void {
        root.store.setPane({ renaming: "" }, root.paneIndex);
        const clean = String(newName ?? "").trim();
        if (clean.length === 0 || clean === String(item?.name ?? ""))
            return;
        FileManagerService.renameItem(item.path, clean, res => {
            if (res && res.ok) {
                root.reload(true);
                root.store.setSel([res.newPath], res.newPath, root.paneIndex);
            } else {
                root.store.showToast(String(res?.error ?? Translation.tr("Rename failed")), "error", "", null);
            }
        });
    }

    function trashSelection(paths): void {
        const list = Array.isArray(paths) ? paths : (root.selList ?? []);
        if (list.length === 0 || root.isTrash)
            return;
        root.expectRemoval(list);
        FileManagerService.trashItems(list, res => {
            if (!res?.ok)
                root.expectRemoval([]);
            if (res?.cancelled)
                return;
            if (res && res.ok) {
                root.reload(true);
                root.trashMutated();
                const moved = res.trashed || list.length;
                if (res.deleted > 0 && res.trashed === 0)
                    root.store.showToast(Translation.tr("Permanently deleted"), "delete_forever", "", null);
                else
                    root.store.showToast(
                        Translation.tr("%1 %2 moved to trash").arg(moved).arg(moved === 1 ? Translation.tr("item") : Translation.tr("items")),
                        "delete", "", null
                    );
            } else {
                root.store.showToast(String(res?.error ?? Translation.tr("Failed to move to trash")), "error", "", null);
            }
        });
    }

    function restoreSelectedTrash(items): void {
        const names = [];
        for (let i = 0; i < items.length; i++) {
            if (items[i].trashName)
                names.push(items[i].trashName);
        }
        if (names.length === 0)
            return;
        FileManagerService.restoreTrash(names, res => {
            if (res && res.ok) {
                root.reload(true);
                root.trashMutated();
                root.store.showToast(Translation.tr("%1 restored").arg(res.restored ?? names.length), "restore_from_trash", "", null);
            }
        });
    }

    function deleteSelectedTrash(items): void {
        const names = [];
        for (let i = 0; i < items.length; i++) {
            if (items[i].trashName)
                names.push(items[i].trashName);
        }
        if (names.length === 0)
            return;
        root.expectRemoval(items.map(e => e.path));
        FileManagerService.deleteTrash(names, res => {
            if (!res?.ok)
                root.expectRemoval([]);
            if (res && res.ok) {
                root.reload(true);
                root.trashMutated();
                root.store.showToast(Translation.tr("Permanently deleted"), "delete_forever", "", null);
            }
        });
    }

    function emptyTrashNow(): void {
        FileManagerService.emptyTrash(res => {
            if (res && res.ok) {
                root.store.setSel([], "", root.paneIndex);
                root.reload(true);
                root.trashMutated();
                root.store.showToast(Translation.tr("Trash emptied"), "delete_forever", "", null);
            }
        });
    }

    function selectedItemObjects(): var {
        const out = [];
        const list = root.visibleItems ?? [];
        for (let i = 0; i < list.length; i++) {
            if (root.selMap[list[i].path])
                out.push(list[i]);
        }
        return out;
    }

    function openItemContextMenu(item, gx: real, gy: real): void {
        root.forceActiveFocus();
        root.store.focusPane(root.paneIndex);
        if (!root.selMap[item.path])
            root.store.setSel([item.path], item.path, root.paneIndex);
        root.ui.showMenu(root, item, gx, gy);
    }

    function openBgContextMenu(gx: real, gy: real): void {
        root.ui.showMenu(root, null, gx, gy);
    }

    // ── Keyboard (ops/FileUi handles every shortcut) ────────────────────
    Keys.onPressed: event => {
        if (!root.active || root.renamingPath.length > 0 || root.ui.modal)
            return;
        root.ui.view = root;
        if (root.store.searchOnType && event.text.length === 1 && event.text.charCodeAt(0) > 32 && event.text.charCodeAt(0) !== 127
            && !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))) {
            root.store.typeToSearchRequested(event.text);
            event.accepted = true;
            return;
        }
        event.accepted = root.ui.handleKey(root, event);
    }

    // Files dragged in from other programs
    DropArea {
        id: externalDrop
        anchors.fill: parent
        keys: ["text/uri-list"]
        enabled: !root.store?.dragActive
        z: 34

        property string folder: ""

        function target(x: real, y: real): string {
            const view = root.viewMode === "grid" ? fileGrid : fileList;
            const p = mapToItem(view, x, y);
            if (p.x < 0 || p.y < 0 || p.x > view.width || p.y > view.height)
                return "";
            const i = view.indexAt(p.x + view.contentX, p.y + view.contentY);
            const e = i >= 0 ? root.visibleItems[i] : null;
            return e && e.isDir && !root.isTrash ? e.path : "";
        }

        onPositionChanged: drag => {
            externalDrop.folder = externalDrop.target(drag.x, drag.y);
            root.overFolderPath = externalDrop.folder;
        }
        onExited: root.clearDropHover()
        onDropped: drop => {
            const dest = externalDrop.target(drop.x, drop.y) || (root.canWrite ? root.loc : "");
            root.clearDropHover();
            const paths = FileOps.urlsToPaths(drop.urls);
            if (paths.length === 0)
                return;
            if (root.isTrash) {
                FileOps.trash(paths, null);
            } else if (dest.length > 0) {
                const copy = drop.proposedAction === Qt.CopyAction;
                // Dropping something where it already is does nothing
                if (copy || !paths.every(p => FileOps.dirname(p) === dest))
                    FileOps.transfer(copy ? "copy" : "move", paths, dest, null);
            } else {
                return;
            }
            // "Move" is done here; the source must not delete anything itself
            drop.accept(Qt.CopyAction);
        }
        Rectangle {
            anchors.fill: parent
            anchors.margins: 8
            visible: externalDrop.containsDrag && externalDrop.folder.length === 0
            radius: 24
            color: "transparent"
            border.width: 2
            border.color: FileManagerStyle.colTertiary
        }
    }

    // ── Main layout ─────────────────────────────────────────────────────
    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        // ── Header (Title + count/size + TileSlider / Trash Empty) ──────
        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: root.split ? 20 : 28
            Layout.rightMargin: root.split ? 20 : 28
            Layout.topMargin: root.split ? 16 : 22
            Layout.bottomMargin: 10
            spacing: 16

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 4

                StyledText {
                    id: folderTitleText
                    property real titleSlideY: 0
                    Layout.fillWidth: true
                    elide: Text.ElideRight
                    text: root.searchQuery.length > 0
                        ? `“${root.searchQuery}”`
                        : Translation.tr(root.store.locationLabel(root.loc))
                    font.family: FileManagerStyle.fontTitle
                    font.pixelSize: root.split ? 30 : 40
                    font.variableAxes: FileManagerStyle.axesDisplay
                    color: FileManagerStyle.colOnSurface
                    transform: Translate { y: folderTitleText.titleSlideY }

                    onTextChanged: {
                        if (FileManagerStyle.reducedMotion) {
                            titleSlideY = 0;
                            opacity = 1.0;
                            return;
                        }
                        titleEnterAnim.restart();
                    }

                    ParallelAnimation {
                        id: titleEnterAnim
                        NumberAnimation {
                            target: folderTitleText
                            property: "titleSlideY"
                            from: 6
                            to: 0
                            duration: 240
                            easing.type: Easing.BezierSpline
                            easing.bezierCurve: Appearance.animationCurves.emphasizedDecel
                        }
                        NumberAnimation {
                            target: folderTitleText
                            property: "opacity"
                            from: 0.45
                            to: 1.0
                            duration: 200
                            easing.type: Easing.OutCubic
                        }
                    }
                }

                StyledText {
                    text: {
                        const n = root.visibleItems.length;
                        const base = `${n} ${n === 1 ? Translation.tr("item") : Translation.tr("items")} · ${Fmt.fmtSize(root.totalBytes)}`;
                        return root.searchQuery.length > 0 ? (base + " · " + Translation.tr("in this directory and subdirectories")) : base;
                    }
                    font.pixelSize: 13
                    font.weight: Font.Medium
                    color: FileManagerStyle.colSubtext
                }
            }

            DirectoryGitButton {
                visible: root.inRepo
                info: root.gitDir ?? ({})
                compact: root.split || root.width < 700
                onClicked: Git.show(root.store, root.gitDir.root, root.paneIndex)
            }

            // "Save as smart folder" tonal button when searching (FolderView.tsx:325-333)
            RippleButton {
                visible: root.searchQuery.length > 0
                Layout.alignment: Qt.AlignBottom
                implicitHeight: 40
                implicitWidth: saveSmartRow.implicitWidth + 32
                buttonRadius: 20
                padding: 0
                colBackground: FileManagerStyle.colSecondaryContainer
                colBackgroundHover: FileManagerStyle.colSecondaryContainerHover
                onClicked: {
                    const q = root.searchQuery;
                    const isRealDir = root.canWrite && !root.loc.startsWith("smart:");
                    const label = isRealDir
                        ? `“${q}” in ${root.store.locationLabel(root.loc)}`
                        : `“${q}”`;
                    root.store.addSmartFolder({
                        name: label,
                        icon: "search",
                        hue: "violet",
                        scope: isRealDir ? root.loc : "everywhere",
                        conds: [{ id: "cd-" + Date.now(), field: "name", op: "contains", value: q }]
                    }, root.paneIndex);
                }

                contentItem: Item {
                    anchors.fill: parent
                    Row {
                        id: saveSmartRow
                        anchors.centerIn: parent
                        spacing: 8
                        MaterialSymbol {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "folder_special"
                            iconSize: 18
                            fill: 1
                            color: FileManagerStyle.colOnSecondaryContainer
                        }
                        StyledText {
                            anchors.verticalCenter: parent.verticalCenter
                            text: Translation.tr("Save as smart folder")
                            font.pixelSize: 13
                            font.weight: Font.Bold
                            font.variableAxes: FileManagerStyle.axesRoundBold
                            color: FileManagerStyle.colOnSecondaryContainer
                        }
                    }
                }
            }

            // Trash header action
            RowLayout {
                visible: root.isTrash && root.visibleItems.length > 0
                spacing: 12

                StyledText {
                    Layout.maximumWidth: 180
                    horizontalAlignment: Text.AlignRight
                    wrapMode: Text.WordWrap
                    text: Translation.tr("Items are deleted forever after 30 days")
                    font.pixelSize: 12
                    color: FileManagerStyle.colSubtext
                }

                RippleButton {
                    implicitHeight: 40
                    implicitWidth: emptyRow.implicitWidth + 30
                    buttonRadius: 20
                    padding: 0
                    colBackground: FileManagerStyle.colErrorContainer
                    colBackgroundHover: Qt.darker(FileManagerStyle.colErrorContainer, 1.08)
                    onClicked: root.emptyTrashNow()

                    contentItem: Item {
                        anchors.fill: parent
                        Row {
                            id: emptyRow
                            anchors.centerIn: parent
                            spacing: 6
                            MaterialSymbol { anchors.verticalCenter: parent.verticalCenter; text: "delete_forever"; iconSize: 18; color: FileManagerStyle.colOnErrorContainer }
                            StyledText { anchors.verticalCenter: parent.verticalCenter; text: Translation.tr("Empty"); font.pixelSize: 14; font.weight: Font.Bold; color: FileManagerStyle.colOnErrorContainer }
                        }
                    }
                }
            }

            // M3E Tile Size Preview Slider (grid mode)
            M3ESplitTrackSlider {
                visible: root.viewMode === "grid" && !root.isTrash
                Layout.alignment: Qt.AlignBottom
                from: 88
                to: 240
                value: root.tileSize
                onMoved: v => root.store.setPane({ tile: Math.round(v) }, root.paneIndex)
            }
        }

        // ── Search filters (type, age, size, contents) ──────────────────
        SearchFilters {
            visible: root.canWrite && (root.searchQuery.length > 0 || root.hasFilters)
            Layout.fillWidth: true
            Layout.leftMargin: root.split ? 20 : 28
            Layout.rightMargin: root.split ? 20 : 28
            Layout.bottomMargin: 8
            kind: root.filterKind
            days: root.filterDays
            minMb: root.filterMinMb
            content: root.filterContent
            onMenuRequested: (which, x, y) => {
                // SearchFilters reports window coordinates
                const at = root.ui.mapFromItem(null, x, y);
                root.ui.popup(root.filterMenu(which), at.x, at.y);
            }
            onContentToggled: root.filterContent = !root.filterContent
            onCleared: {
                root.filterKind = "";
                root.filterDays = 0;
                root.filterMinMb = 0;
                root.filterContent = false;
            }
        }

        // ── Dynamic Filter Chips row (shown when >2 categories exist) ───
        Flickable {
            id: chipsFlick
            visible: root.presentFilters.length > 2
            Layout.fillWidth: true
            Layout.leftMargin: root.split ? 20 : 28
            Layout.rightMargin: root.split ? 20 : 28
            Layout.bottomMargin: 8
            implicitHeight: 36
            contentWidth: chipsRow.implicitWidth
            contentHeight: 36
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            TouchpadScrollHandler {
                flickable: chipsFlick
                orientation: Qt.Horizontal
            }

            Row {
                id: chipsRow
                spacing: 8
                anchors.verticalCenter: parent.verticalCenter

                Repeater {
                    model: root.presentFilters
                    delegate: M3EChip {
                        required property var modelData
                        label: modelData.label
                        symbol: modelData.icon
                        trailingCount: String(modelData.count)
                        selected: root.activeFilter === modelData.id
                        onClicked: root.store.setPane({ filter: modelData.id }, root.paneIndex)
                    }
                }
            }
        }

        // ── Virtualized Content Area (GridView or ListView) ─────────────
        Item {
            id: contentHost
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true

            // Background click clears selection; left-drag starts marquee (blocks scroll); right-click opens bg menu
            MouseArea {
                anchors.fill: parent
                z: -1
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                preventStealing: true
                onPressed: mouse => {
                    if (mouse.button === Qt.LeftButton) {
                        root.beginMarquee(mouse.x, mouse.y, mouse.modifiers);
                    } else if (mouse.button === Qt.RightButton) {
                        root.forceActiveFocus();
                        root.store.focusPane(root.paneIndex);
                        const pt = mapToGlobal(mouse.x, mouse.y);
                        root.openBgContextMenu(pt.x, pt.y);
                    }
                }
                onPositionChanged: mouse => {
                    if (mouse.buttons & Qt.LeftButton)
                        root.moveMarquee(mouse.x, mouse.y);
                }
                onReleased: mouse => {
                    if (mouse.button === Qt.LeftButton)
                        root.endMarquee();
                }
                onCanceled: root.endMarquee()
            }

            // Loading state (shown after 120ms so fast local folders never flicker)
            ColumnLayout {
                anchors.centerIn: parent
                visible: root.showLoadingIndicator && root.visibleItems.length === 0
                spacing: 12
                width: 240

                M3EWavyProgressBar {
                    Layout.fillWidth: true
                    value: 0.65
                    running: root.showLoadingIndicator
                    indicatorColor: FileManagerStyle.colPrimary
                    trackColor: FileManagerStyle.colSurfaceHighest
                }
                StyledText {
                    Layout.alignment: Qt.AlignHCenter
                    text: Translation.tr("Loading directory…")
                    font.pixelSize: 13
                    font.weight: Font.Medium
                    color: FileManagerStyle.colSubtext
                }
            }

            // Empty / Permission-Denied state
            M3EEmptyState {
                anchors.centerIn: parent
                visible: !root.loading && root.visibleItems.length === 0
                shape: root.isPermissionDenied
                    ? MaterialShape.Shape.Cookie7Sided
                    : (root.searchQuery.length > 0
                        ? MaterialShape.Shape.Clover4Leaf
                        : (root.isTrash ? MaterialShape.Shape.Scallop : MaterialShape.Shape.Flower))
                icon: root.isPermissionDenied ? "lock" : (root.searchQuery.length > 0 ? "search_off" : (root.isTrash ? "recycling" : "folder_open"))
                title: root.isPermissionDenied
                    ? Translation.tr("Permission denied")
                    : (root.searchQuery.length > 0
                        ? Translation.tr("Nothing here")
                        : (root.isTrash ? Translation.tr("Trash is spotless") : Translation.tr("Empty folder")))
                subtitle: root.isPermissionDenied
                    ? Translation.tr("You do not have permission to read %1.").arg(root.loc)
                    : (root.searchQuery.length > 0
                        ? Translation.tr("Try another term or search from a parent folder.")
                        : (root.isTrash
                            ? Translation.tr("Nothing to delete. Removed items stay here for 30 days.")
                            : Translation.tr("Drag files here or start by creating something new.")))
                actionLabel: root.isPermissionDenied
                    ? (root.loc.startsWith("/") ? Translation.tr("Open terminal as root") : "")
                    : (root.canWrite && !root.searching ? Translation.tr("New folder") : "")
                actionIcon: root.isPermissionDenied ? "admin_panel_settings" : "create_new_folder"
                onActionTriggered: {
                    if (root.isPermissionDenied)
                        FileOps.openTerminalAsRoot(root.loc);
                    else
                        root.createNewFolder();
                }
            }

            // ── GRID VIEW (Virtualized; interactive:false disables drag-flick so marquee works everywhere) ─
            GridView {
                id: fileGrid
                visible: root.viewMode === "grid" && root.visibleItems.length > 0
                anchors.left: parent.left
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                anchors.leftMargin: root.split ? 12 : 20
                // Sized for where a side sheet's or the rail's slide ends (panes share the row
                // equally), so columns re-deal once instead of on every frame; the pane clips any
                // overhang. Taken once: the pane's laid-out width trails the animated sheet widths
                // by a frame, so a live sum drifts across column boundaries mid-slide.
                property real pushWidth: NaN
                width: isNaN(pushWidth) ? Math.max(0, parent.width - 2 * anchors.leftMargin) : pushWidth
                function latchPush(): void {
                    const p = (root.store?.panesPushOccupied ?? 0) - (root.store?.panesPushTarget ?? 0);
                    pushWidth = p === 0 ? NaN : Math.max(0, parent.width - 2 * anchors.leftMargin + p / (root.split ? 2 : 1));
                }
                bottomMargin: 96
                clip: true
                cacheBuffer: 180
                reuseItems: true
                interactive: false
                property bool reflowing: false

                readonly property int cols: Math.max(1, Math.floor(width / (root.tileSize + 14)))
                readonly property int labelHeight: root.tileSize < 110 ? 38 : 54
                cellWidth: Math.floor(width / cols)
                cellHeight: Math.round(cellWidth + labelHeight)

                // Eased to the new cell size during a re-deal, centred in its cell meanwhile.
                property real tileWidth: cellWidth
                Behavior on tileWidth {
                    enabled: fileGrid.reflowing
                    NumberAnimation { duration: Appearance.animation.elementMoveSmall.duration; easing.type: Easing.BezierSpline; easing.bezierCurve: Appearance.animationCurves.expressiveEffects }
                }
                model: ScriptModel {
                    objectProp: "path"
                    values: root.viewMode === "grid" ? root.shownItems : []
                }

                // Wheel / touchpad scroll only (never click-and-drag flick; disabled during marquee).
                // Speed follows the shell's scrolling settings.
                function stopScroll(): void {
                    gridWheel.stopMotion();
                }
                WheelScroll {
                    id: gridWheel
                    wheelOnly: true
                    // Ctrl is left to the zoom handler
                    acceptedModifiers: Qt.NoModifier
                    enabled: canScroll && !root.marqueePressed
                }

                // Ctrl + wheel resizes the icons: one step per notch, or per notch's worth of finger travel
                WheelHandler {
                    id: gridZoom
                    property real travel: 0
                    target: null
                    acceptedModifiers: Qt.ControlModifier
                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                    onWheel: event => {
                        gridZoom.travel += event.angleDelta.y;
                        while (Math.abs(gridZoom.travel) >= 120) {
                            root.ui.zoom(root, gridZoom.travel > 0 ? 1 : -1);
                            gridZoom.travel -= gridZoom.travel > 0 ? 120 : -120;
                        }
                    }
                }

                ScrollBar.vertical: StyledScrollBar {}

                delegate: FileTileDelegate {
                    required property var modelData
                    required property int index
                    width: fileGrid.tileWidth
                    height: Math.round(fileGrid.tileWidth + fileGrid.labelHeight)
                    slotShift: (fileGrid.cellWidth - fileGrid.tileWidth) / 2
                    item: modelData
                    itemIndex: index
                    tileSize: root.tileSize
                    glide: fileGrid.reflowing
                    selected: !!root.selMap[modelData.path]
                    cut: !!root.cutMap[modelData.path]
                    dropOver: root.overFolderPath === modelData.path
                    renaming: root.renamingPath === modelData.path
                    starred: root.store.isStarred(modelData.path)
                    gitState: root.gitStateOf(modelData)
                    gitRepo: root.isRepoDir(modelData)
                    subText: root.isTrash && modelData.origDir ? ("from " + modelData.origDir.split("/").pop()) : ""
                    customIcon: String(root.store?.folderIcons?.[modelData.path]?.icon ?? "")
                    customHue: String(root.store?.folderIcons?.[modelData.path]?.hue ?? "")
                    repoBranch: {
                        if (!(modelData.isDir || modelData.kind === "folder")) return "";
                        const p = String(modelData.path ?? "");
                        const gitList = GitService.repos ?? [];
                        for (let i = 0; i < gitList.length; i++) {
                            if (String(gitList[i]?.path ?? "") === p) {
                                const b = String(gitList[i]?.branch ?? "git");
                                return b.indexOf("/") >= 0 ? b.split("/").pop() : b;
                            }
                        }
                        const tracked = root.store?.trackedRepos ?? [];
                        for (let j = 0; j < tracked.length; j++) {
                            if (String(tracked[j]) === p)
                                return "git";
                        }
                        return "";
                    }
                    fromPhone: {
                        const p = String(modelData.path ?? "");
                        return String(modelData.origin ?? "") === "phone" ||
                               p.indexOf("/Received/") >= 0 || p.endsWith("/Received") ||
                               p.indexOf("/gvfs/mtp:") >= 0 || p.indexOf("iilink") >= 0;
                    }
                    tags: root.store.tagsFor(modelData.path)
                    dragSurface: root.dragSurface
                    dragEnabled: !root.isTrash

                    onClicked: mouse => root.selectItem(modelData, mouse)
                    onDoubleClicked: root.openItem(modelData)
                    onMiddleClicked: if (modelData.isDir && !root.isTrash) root.store.openInBackground(modelData.path)
                    onContextMenuRequested: (gx, gy) => root.openItemContextMenu(modelData, gx, gy)
                    onRenameCommitted: newName => root.commitRename(modelData, newName)
                    onRenameCancelled: root.store.setPane({ renaming: "" }, root.paneIndex)
                    onDragPrepared: copyMode => root.prepareItemDrag(modelData, copyMode)
                    onDragStarted: (wx, wy, copyMode) => root.startItemDrag(modelData, wx, wy, copyMode)
                }
            }

            // ── LIST VIEW (Virtualized + Sticky Sort Header) ────────────
            ColumnLayout {
                visible: root.viewMode === "list" && root.visibleItems.length > 0
                anchors.fill: parent
                anchors.leftMargin: root.split ? 12 : 20
                anchors.rightMargin: root.split ? 12 : 20
                spacing: 2

                // Sticky 4-column sortable header
                RowLayout {
                    Layout.fillWidth: true
                    Layout.leftMargin: 12
                    Layout.rightMargin: 18
                    implicitHeight: 38
                    spacing: 12

                    Repeater {
                        model: [
                            { key: "name", label: Translation.tr("Name"),     w: -1 },
                            { key: "date", label: Translation.tr("Modified"), w: 150 },
                            { key: "type", label: Translation.tr("Type"),     w: 140 },
                            { key: "size", label: Translation.tr("Size"),     w: 90 }
                        ]

                        delegate: Item {
                            id: colHdr
                            required property var modelData
                            readonly property bool isCurrent: root.sortKey === modelData.key
                            Layout.fillWidth: modelData.w < 0
                            Layout.preferredWidth: modelData.w > 0 ? modelData.w : 100
                            implicitHeight: 32

                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    if (root.sortKey === colHdr.modelData.key)
                                        root.store.setPane({ dir: root.sortDir === 1 ? -1 : 1 }, root.paneIndex);
                                    else
                                        root.store.setPane({ sort: colHdr.modelData.key, dir: 1 }, root.paneIndex);
                                }
                            }

                            Row {
                                anchors.verticalCenter: parent.verticalCenter
                                anchors.right: colHdr.modelData.key === "size" ? parent.right : undefined
                                anchors.left: colHdr.modelData.key === "size" ? undefined : parent.left
                                spacing: 4

                                StyledText {
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: colHdr.modelData.label.toUpperCase()
                                    font.pixelSize: 11
                                    font.weight: Font.Bold
                                    font.variableAxes: FileManagerStyle.axesCaption
                                    color: colHdr.isCurrent ? FileManagerStyle.colPrimary : FileManagerStyle.colSubtext
                                }

                                MaterialSymbol {
                                    visible: colHdr.isCurrent
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: root.sortDir === 1 ? "arrow_downward" : "arrow_upward"
                                    iconSize: 14
                                    color: FileManagerStyle.colPrimary
                                }
                            }
                        }
                    }
                }

                ListView {
                    id: fileList
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    bottomMargin: 96
                    clip: true
                    cacheBuffer: 180
                    reuseItems: true
                    spacing: 4
                    interactive: false
                    model: ScriptModel {
                        objectProp: "path"
                        values: root.viewMode === "list" ? root.shownItems : []
                    }

                    function stopScroll(): void {
                        listWheel.stopMotion();
                    }
                    WheelScroll {
                        id: listWheel
                        wheelOnly: true
                        enabled: canScroll && !root.marqueePressed
                    }

                    ScrollBar.vertical: StyledScrollBar {}

                    delegate: FileListDelegate {
                        required property var modelData
                        width: fileList.width
                        item: modelData
                        selected: !!root.selMap[modelData.path]
                        cut: !!root.cutMap[modelData.path]
                        dropOver: root.overFolderPath === modelData.path
                        renaming: root.renamingPath === modelData.path
                        starred: root.store.isStarred(modelData.path)
                        gitState: root.gitStateOf(modelData)
                        gitRepo: root.isRepoDir(modelData)
                        subText: root.isTrash && modelData.origDir ? ("from " + modelData.origDir.split("/").pop()) : ""
                        customIcon: String(root.store?.folderIcons?.[modelData.path]?.icon ?? "")
                        customHue: String(root.store?.folderIcons?.[modelData.path]?.hue ?? "")
                        fromPhone: {
                            const p = String(modelData.path ?? "");
                            return String(modelData.origin ?? "") === "phone" ||
                                   p.indexOf("/Received/") >= 0 || p.endsWith("/Received") ||
                                   p.indexOf("/gvfs/mtp:") >= 0 || p.indexOf("iilink") >= 0;
                        }
                        tags: root.store.tagsFor(modelData.path)
                        dragSurface: root.dragSurface
                        dragEnabled: !root.isTrash

                        onClicked: mouse => root.selectItem(modelData, mouse)
                        onDoubleClicked: root.openItem(modelData)
                        onMiddleClicked: if (modelData.isDir && !root.isTrash) root.store.openInBackground(modelData.path)
                        onContextMenuRequested: (gx, gy) => root.openItemContextMenu(modelData, gx, gy)
                        onRenameCommitted: newName => root.commitRename(modelData, newName)
                        onRenameCancelled: root.store.setPane({ renaming: "" }, root.paneIndex)
                        onDragPrepared: copyMode => root.prepareItemDrag(modelData, copyMode)
                        onDragStarted: (wx, wy, copyMode) => root.startItemDrag(modelData, wx, wy, copyMode)
                    }
                }
            }

            // ── Rubber-band Marquee Selection Box (exact prototype .marquee) ─
            Rectangle {
                visible: root.marqueeActive
                x: root.marqueeX
                y: root.marqueeY
                width: root.marqueeW
                height: root.marqueeH
                radius: 14
                color: Qt.alpha(FileManagerStyle.colPrimary, 0.12)
                z: 30

                DashedBorder {
                    anchors.fill: parent
                    color: FileManagerStyle.colPrimary
                    borderWidth: 2
                    dashLength: 6
                    gapLength: 4
                    radius: 14
                }
            }
        }
    }

    // ── Cross-Pane Drop Overlay (exact prototype FolderView.tsx) ────────
    Rectangle {
        visible: root.paneDropOver
        anchors.fill: parent
        anchors.margins: 8
        radius: 24
        color: Qt.alpha(FileManagerStyle.colTertiaryContainer, 0.25)
        z: 35

        DashedBorder {
            anchors.fill: parent
            color: FileManagerStyle.colTertiary
            borderWidth: 2
            dashLength: 8
            gapLength: 5
            radius: 24
        }

        Rectangle {
            anchors.centerIn: parent
            implicitHeight: 48
            implicitWidth: dropOverlayRow.implicitWidth + 40
            radius: 24
            color: FileManagerStyle.colTertiaryContainer

            Row {
                id: dropOverlayRow
                anchors.centerIn: parent
                spacing: 12

                MaterialSymbol {
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.store?.dragCopyMode ? "content_copy" : "move_down"
                    iconSize: 24
                    color: FileManagerStyle.colOnTertiaryContainer
                }

                StyledText {
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.store?.dragCopyMode
                        ? Translation.tr("Copy into “%1”").arg(Translation.tr(root.store.locationLabel(root.loc)))
                        : Translation.tr("Drop into “%1”").arg(Translation.tr(root.store.locationLabel(root.loc)))
                    font.pixelSize: 15
                    font.weight: Font.Bold
                    font.variableAxes: FileManagerStyle.axesRound
                    color: FileManagerStyle.colOnTertiaryContainer
                }
            }
        }
    }

    // ── Bottom-left status corner pill (when nothing selected) ──────────
    // Opens the folder's space page. Remote and phone folders are left out: `du`
    // walks the whole tree whatever the depth, which is slow over the network.
    RippleButton {
        id: statusPill
        readonly property bool canMeasure: root.canWrite && !root.loc.startsWith("/run/user/")
            && root.loc.indexOf("/gvfs/") < 0 && root.loc.indexOf("/ii-tools/") < 0
        visible: root.selList.length === 0
        anchors.left: parent.left
        anchors.bottom: parent.bottom
        anchors.margins: 16
        implicitHeight: 32
        buttonRadius: 16
        // A Control stretches its contentItem, so the padding, not anchors, centres the row.
        horizontalPadding: 12
        verticalPadding: 0
        colBackground: Qt.alpha(FileManagerStyle.colSurfaceHigh, 0.92)
        colBackgroundHover: canMeasure ? Qt.alpha(FileManagerStyle.colSurfaceHighest, 0.92) : colBackground
        rippleEnabled: canMeasure
        pointingHandCursor: canMeasure
        z: 20
        onClicked: if (canMeasure) root.store.navigate("space:" + root.loc, root.paneIndex)

        StyledToolTip {
            extraVisibleCondition: statusPill.canMeasure
            text: Translation.tr("See what takes space here")
        }

        contentItem: Row {
            id: statusRow
            spacing: 8

            MaterialSymbol {
                anchors.verticalCenter: parent.verticalCenter
                text: "inventory_2"
                iconSize: 16
                color: FileManagerStyle.colOnSurfaceVariant
            }

            StyledText {
                anchors.verticalCenter: parent.verticalCenter
                text: {
                    const freeB = Number(root.dirInfo?.freeBytes ?? 0);
                    return `${root.visibleItems.length} ${Translation.tr("items")}` +
                           (freeB > 0 ? ` · ${Fmt.fmtSize(freeB, 0)} ${Translation.tr("free")}` : "");
                }
                font.pixelSize: 12
                font.weight: Font.DemiBold
                font.variableAxes: FileManagerStyle.axesCondensed
                color: FileManagerStyle.colOnSurfaceVariant
            }
        }
    }

    // ── Bottom-center Type-Aware Contextual SelectionBar (lazy-loaded) ──
    Loader {
        id: selBarLoader
        active: root.selList.length > 0
        visible: active
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 16
        z: 25

        sourceComponent: SelectionBar {
            store: root.store
            items: root.selectedItemObjects()
            selList: root.selList
            isTrash: root.isTrash
            compact: root.split || root.width < 760
            paneIndex: root.paneIndex
            canCopyOther: root.split && root.otherIndex >= 0
            maxWidth: Math.max(280, root.width - 24)

            onCopyOtherRequested: root.copySelectionToOtherPane()
            onTrashRequested: root.trashSelection(root.selList)
            onRestoreRequested: root.restoreSelectedTrash(root.selectedItemObjects())
            onDeleteForeverRequested: root.deleteSelectedTrash(root.selectedItemObjects())
            onClearRequested: root.store.setSel([], "", root.paneIndex)
        }
    }

    // ── Type-ahead mini pill (clears after 1.2s) ───────────────────────
    // Root-level so it can sit over the status pill: inside the content area its z could
    // not lift it above it. A match selects an item, which hides the status pill, so the
    // corner is then free unless a narrow pane's centred SelectionBar reaches it.
    Rectangle {
        id: typeAheadPill
        visible: root.typeAheadQuery.length > 0
        anchors.left: parent.left
        anchors.bottom: parent.bottom
        anchors.leftMargin: 16
        anchors.bottomMargin: 16 + (statusPill.visible ? statusPill.height + 8
            : (selBarLoader.active && selBarLoader.x < typeAheadPill.x + typeAheadPill.width + 8)
                ? selBarLoader.height + 8 : 0)
        z: 30
        implicitHeight: 34
        implicitWidth: taRow.implicitWidth + 24
        radius: 17
        color: FileManagerStyle.colInverseSurface

        Row {
            id: taRow
            anchors.centerIn: parent
            spacing: 6
            MaterialSymbol {
                anchors.verticalCenter: parent.verticalCenter
                text: "keyboard"
                iconSize: 15
                color: FileManagerStyle.colInverseOnSurface
            }
            StyledText {
                anchors.verticalCenter: parent.verticalCenter
                text: root.typeAheadQuery
                font.pixelSize: 12
                font.weight: Font.Bold
                color: FileManagerStyle.colInverseOnSurface
            }
        }
    }

    // ── New: the corner button and its menu (slides away when the selection bar opens) ──
    M3EFabMenu {
        id: newMenu
        visible: root.canWrite
        enabled: root.canWrite
        hidden: root.selList.length > 0
        label: Translation.tr("New")
        labelAxes: FileManagerStyle.axesRound

        colFab: FileManagerStyle.colTertiaryContainer
        colFabHover: FileManagerStyle.colTertiaryContainerHover
        colOnFab: FileManagerStyle.colOnTertiaryContainer
        colFabOpen: FileManagerStyle.colTertiary
        colOnFabOpen: FileManagerStyle.colOnTertiary
        colPill: FileManagerStyle.colTertiaryContainer
        colPillHover: FileManagerStyle.colTertiaryContainerHover
        colOnPill: FileManagerStyle.colOnTertiaryContainer
        colPrimaryPill: FileManagerStyle.colPrimary
        colPrimaryPillHover: FileManagerStyle.colPrimaryHover
        colOnPrimaryPill: FileManagerStyle.colOnPrimary

        // The menu holds the keyboard while it is open; the pane takes it back
        onOpenChanged: if (!open) root.forceActiveFocus()

        readonly property int clipCount: root.store?.clip?.paths?.length ?? 0

        actions: {
            const list = [];
            if (newMenu.clipCount > 0)
                list.push({ icon: "content_paste", label: Translation.tr("Paste %1").arg(newMenu.clipCount), primary: true,
                    onClick: () => root.ui.paste(root, "") });
            list.push({ icon: "create_new_folder", label: Translation.tr("Directory"), onClick: () => root.createNewFolder() });
            list.push({ icon: "note_add", label: Translation.tr("Text file"), onClick: () => root.createNewFile("New document.txt") });
            list.push({ icon: "markdown", label: Translation.tr("Markdown note"), onClick: () => root.createNewFile("Note.md") });
            list.push({ icon: "code", label: Translation.tr("Python script"), onClick: () => root.createNewFile("script.py") });
            return list;
        }
    }
}
