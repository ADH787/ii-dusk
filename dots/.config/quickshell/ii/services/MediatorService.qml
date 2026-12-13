pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.Mpris
import qs
import qs.modules.common
import qs.services

/**
 * Bridge to the `mediator` CLI (scripts/mediator/mediator). It does the library scanning,
 * progress tracking and mpv launching; this only runs it with --json and keeps the
 * results for the browser window. Nothing here knows how episodes are parsed.
 */
Singleton {
    id: root

    signal providerStreamStarted()
    /// A stream was accepted and is being resolved: whatever asked for it can step aside
    signal providerStreamRequested()

    // The shipped shell carries its own backend: scripts/mediator/mediator, compiled on demand
    // from the source beside it. Packagers can point at a system mediator with mediator.binary.
    readonly property string binary: {
        const custom = String(Config.options?.mediator?.binary ?? "").trim();
        return custom !== "" ? custom : Quickshell.shellPath("scripts/mediator/mediator");
    }

    // The backend is compiled here, not shipped. Without the built binary, the first use builds it (cargo needed); progress and the Rebuild
    // button live in Settings > About > Compiled components. A failed build is not retried on
    // its own.
    readonly property RustHelperBuild backendBuild: RustHelperBuild {
        label: "Mediator"
        sourceDir: Quickshell.shellPath("scripts/mediator/mediator_src")
        crateName: "mediator"
        onCanInstallChanged: root.ensureBackend()
    }
    Process {
        id: backendCheck
        command: ["test", "-x", Quickshell.shellPath("scripts/mediator/mediator")]
        onExited: code => {
            if (code !== 0 && root.backendBuild.canInstall && !root.backendBuild.building && root.backendBuild.buildResult !== "failed" && String(Config.options?.mediator?.binary ?? "").trim() === "")
                root.backendBuild.install();
        }
    }
    function ensureBackend(): void { backendCheck.running = true; }

    // The private, last successful carousel survives closing Mediator and shell restarts.
    property var continueSnapshot: []
    property bool continueSnapshotReady: false
    property bool continueSnapshotUpdated: false
    readonly property string mediatorStateDir: Quickshell.env("MEDIATOR_STATE_DIR")
        || ((Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/mediator")
    readonly property string continueSnapshotDir: root.mediatorStateDir + "/native-episodes"

    function preloadContinueCache(): void { continueCacheDir.running = true; }

    function saveContinueSnapshot(items: var): void {
        root.continueSnapshotUpdated = true;
        root.continueSnapshot = items;
        root.continueSnapshotReady = true;
        root.warmImages(items.map(item => item.poster));
        continueCacheWrite.restart();
    }

    Process {
        id: continueCacheDir
        command: ["mkdir", "-p", "-m", "700", root.continueSnapshotDir]
        onExited: code => {
            if (code === 0) {
                continueCacheFile.reload();
                if (root.continueSnapshotUpdated) continueCacheWrite.restart();
            }
        }
    }
    Timer {
        id: continueCacheWrite
        interval: 150
        onTriggered: continueCacheFile.setText(JSON.stringify({ version: 1, items: root.continueSnapshot }))
    }
    FileView {
        id: continueCacheFile
        path: root.continueSnapshotDir + "/.continue-carousel"
        atomicWrites: true
        printErrors: false
        onSaveFailed: error => console.warn("[Mediator] continue cache not saved:", error)
        onLoaded: {
            if (root.continueSnapshotUpdated) return;
            try {
                const cache = JSON.parse(text());
                if (cache.version === 1 && Array.isArray(cache.items)) {
                    root.continueSnapshot = cache.items.slice(0, 9);
                    root.continueSnapshotReady = true;
                    root.warmImages(root.continueSnapshot.map(item => item.poster));
                }
            } catch (e) {}
        }
    }

    property var watchLater: []
    property var watchLaterWrite: null
    property bool watchLaterReady: false
    property string watchLaterError: ""
    readonly property bool watchLaterCanEdit: root.watchLaterReady && root.watchLaterWrite === null
    property var watchLaterMetadataAttempts: ({})
    property var watchLaterMetadataResult: null
    signal watchLaterMetadataUnavailable(string key)
    onWatchLaterChanged: {
        const artwork = [];
        for (const item of root.watchLater)
            artwork.push(item.poster, item.metadata?.background, item.metadata?.banner, item.metadata?.logo);
        root.warmImages(artwork);
        Qt.callLater(root.cacheWatchLaterMetadata);
    }

    property var companionOverlayPage: null
    property var companionWindowPage: null
    readonly property var companionPage: GlobalStates.mediatorAppOpen
        ? (GlobalStates.mediatorWindowed ? root.companionWindowPage : root.companionOverlayPage) : null

    function watchLaterEntry(kind: string, title: var): var {
        const name = String(title?.display || title?.name || title?.title || "").trim();
        const id = String(title?.id ?? "").trim();
        const poster = String(title?.poster ?? "");
        if (name === "")
            return null;
        if (kind === "local" && id !== "")
            return { key: "local:" + id, kind, name, poster,
                card: { id, year: title.year, rating: title.rating, lib: title.lib } };
        if (kind === "stremio" && id !== "") {
            const type = title.type === "series" ? "series" : "movie";
            return { key: "stremio:" + type + ":" + id, kind, name, poster,
                card: { id, type, name, poster, year: String(title.year ?? "") } };
        }
        if (kind === "anime") {
            const search = String(title.search || name);
            const anilistId = Number(title.id) || 0;
            return { key: "anime:" + (anilistId > 0 ? anilistId : search.trim().toLowerCase()),
                kind, name, poster, card: { id: anilistId, title: name, search, poster,
                    year: String(title.year ?? ""), format: String(title.format ?? ""), episodes: Number(title.episodes ?? 0) } };
        }
        return null;
    }

    function findWatchLater(entry: var): var {
        if (!entry)
            return null;
        return root.watchLater.find(item => item.key === entry.key)
            ?? root.watchLater.find(item => item.kind === "anime" && entry.kind === "anime"
                && (!item.card.id || !entry.card.id) && root.normTitle(item.name) === root.normTitle(entry.name))
            ?? null;
    }

    function isWatchLater(entry: var): bool {
        return root.findWatchLater(entry) !== null;
    }

    property var watchLaterCompletion: null

    function toggleWatchLater(entry: var, metadata = null): void {
        root.setWatchLater(entry, !root.isWatchLater(entry), null, metadata);
    }

    function setWatchLater(entry: var, saved: bool, done = null, metadata = null): bool {
        if (!entry || !root.watchLaterCanEdit)
            return false;
        const existing = root.findWatchLater(entry);
        if (Boolean(existing) === saved) {
            if (done) Qt.callLater(() => done(true, ""));
            return true;
        }
        const items = saved ? [root.withWatchLaterMetadata(entry, metadata)].concat(root.watchLater)
            : root.watchLater.filter(item => item.key !== existing.key);
        root.writeWatchLater(items, done);
        return true;
    }

    function writeWatchLater(items, done): void {
        root.watchLaterError = "";
        root.watchLaterCompletion = done;
        root.watchLaterWrite = items;
        watchLaterFile.setText(JSON.stringify(items));
    }

    function withWatchLaterMetadata(item, metadata): var {
        if (item.kind === "local" || !metadata || String(metadata.id) !== String(item.card.id))
            return item;
        if (item.kind === "stremio" && (metadata.type !== item.card.type || !metadata.name || !Array.isArray(metadata.videos)))
            return item;
        if (item.kind === "anime" && (!metadata.title || !Array.isArray(metadata.genres)))
            return item;
        return Object.assign({}, item, { metadata, metadataAt: Date.now(),
            poster: metadata.poster || item.poster });
    }

    // Seed missing snapshots from old bookmarks and ORB saves. Reopening a saved title also
    // refreshes snapshots older than a day while the current copy remains available.
    function cacheWatchLaterMetadata(item = null): void {
        if (item && Date.now() - Number(item.metadataAt ?? 0) >= 86400000)
            watchLaterMetadataProc.refreshKey = item.key;
        if (!root.watchLaterCanEdit || watchLaterMetadataProc.running)
            return;
        const result = root.watchLaterMetadataResult;
        if (result) {
            root.watchLaterMetadataResult = null;
            const previous = root.watchLater.find(saved => saved.key === result.key);
            if (previous && Number(previous.metadataAt ?? 0) <= result.startedAt) {
                const updated = root.withWatchLaterMetadata(previous, result.metadata);
                if (updated !== previous) {
                    root.writeWatchLater(root.watchLater.map(saved => saved === previous ? updated : saved), null);
                    return;
                }
            }
        }
        const refreshKey = watchLaterMetadataProc.refreshKey;
        const canFetch = saved => (saved.kind === "stremio" || (saved.kind === "anime" && Number(saved.card.id) > 0))
            && Date.now() - Number(root.watchLaterMetadataAttempts[saved.key] ?? 0) >= 300000;
        const next = root.watchLater.find(saved => saved.key === refreshKey && canFetch(saved))
            ?? root.watchLater.find(saved => !saved.metadata && canFetch(saved));
        watchLaterMetadataProc.refreshKey = "";
        if (!next)
            return;
        watchLaterMetadataProc.startedAt = Date.now();
        root.watchLaterMetadataAttempts[next.key] = watchLaterMetadataProc.startedAt;
        watchLaterMetadataProc.entry = next;
        const args = next.kind === "stremio" ? ["stremio", "meta", next.card.type] : ["anime-browse", "media"];
        watchLaterMetadataProc.command = ["timeout", "20s", root.binary].concat(args, String(next.card.id));
        watchLaterMetadataProc.running = true;
    }

    Process {
        id: watchLaterMetadataProc
        property string refreshKey: ""
        property var entry: null
        property double startedAt: 0
        property string output: ""
        stdout: StdioCollector { onStreamFinished: watchLaterMetadataProc.output = text }
        onExited: code => {
            let metadata = null;
            if (code === 0) {
                try {
                    const data = JSON.parse(output);
                    metadata = entry.kind === "anime" ? data?.[0] : data;
                } catch (error) {}
            }
            if (metadata && root.withWatchLaterMetadata(entry, metadata) !== entry)
                root.watchLaterMetadataResult = { key: entry.key, metadata, startedAt };
            else
                root.watchLaterMetadataUnavailable(entry.key);
            output = "";
            Qt.callLater(root.cacheWatchLaterMetadata);
        }
    }

    function finishWatchLaterWrite(ok: bool): void {
        const done = root.watchLaterCompletion;
        root.watchLaterCompletion = null;
        root.watchLaterWrite = null;
        const error = root.watchLaterError;
        if (done) Qt.callLater(() => done(ok, error));
        Qt.callLater(root.cacheWatchLaterMetadata);
    }

    FileView {
        id: watchLaterFile
        path: root.mediatorStateDir + "/watch-later.json"
        atomicWrites: true
        printErrors: false
        watchChanges: true
        onFileChanged: reload()
        onLoaded: {
            try {
                const items = JSON.parse(text());
                if (!Array.isArray(items))
                    throw new Error("expected a list");
                root.watchLater = items.filter(item => item?.key && item.name && item.card
                    && ["local", "anime", "stremio"].includes(item.kind));
                root.watchLaterError = "";
                root.watchLaterReady = true;
            } catch (error) {
                root.watchLaterReady = false;
                root.watchLaterError = Translation.tr("Could not read Watch Later.");
            }
        }
        onLoadFailed: error => {
            root.watchLaterReady = error === FileViewError.FileNotFound;
            root.watchLaterError = root.watchLaterReady ? "" : Translation.tr("Could not read Watch Later.");
            if (root.watchLaterReady)
                root.watchLater = [];
        }
        onSaved: {
            if (root.watchLaterWrite !== null)
                root.watchLater = root.watchLaterWrite;
            root.finishWatchLaterWrite(true);
        }
        onSaveFailed: error => {
            root.watchLaterError = Translation.tr("Could not save Watch Later.");
            root.finishWatchLaterWrite(false);
            console.warn("[Mediator] Watch Later could not be saved:", error);
        }
    }

    property var followedShows: []
    property var followingWrite: null
    property bool followingReady: false
    property string followingError: ""
    readonly property bool followingCanEdit: root.followingReady && root.followingWrite === null
    property var episodeUpdates: ({})
    property var releaseQueue: []
    readonly property bool releasesBusy: releasesProc.entry !== null || root.releaseQueue.length > 0

    property double releaseClock: Date.now()
    readonly property var newEpisodeReleases: root.followedShows.map(entry => ({
        entry: entry, status: root.newEpisodeStatus(entry, root.releaseClock)
    })).filter(release => release.status !== null)

    function updateReleaseShelf(): void {
        if (!GlobalStates.mediatorAppOpen)
            return;
        root.refreshNewEpisodes();
    }

    onFollowedShowsChanged: root.updateReleaseShelf()
    onReleasesBusyChanged: if (!root.releasesBusy) Qt.callLater(root.updateReleaseShelf)
    Connections {
        target: GlobalStates
        function onMediatorAppOpenChanged() { root.updateReleaseShelf(); }
    }
    Timer {
        interval: 60000
        running: GlobalStates.mediatorAppOpen && root.followedShows.length > 0
        repeat: true
        onTriggered: root.updateReleaseShelf()
    }

    function isFollowing(entry): bool {
        return Boolean(entry) && root.followedShows.some(show => show.key === entry.key);
    }

    function toggleFollowing(entry): void {
        if (!entry || !root.followingCanEdit)
            return;
        root.followingError = "";
        root.followingWrite = root.isFollowing(entry) ? root.followedShows.filter(show => show.key !== entry.key)
            : [entry].concat(root.followedShows);
        followingFile.setText(JSON.stringify(root.followingWrite));
    }

    FileView {
        id: followingFile
        path: root.mediatorStateDir + "/following.json"
        atomicWrites: true
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: {
            try {
                const items = JSON.parse(text());
                if (!Array.isArray(items)) throw new Error("expected a list");
                root.followedShows = items.filter(item => item?.key && item.name && item.card
                    && ["local", "anime", "stremio"].includes(item.kind));
                root.followingReady = true;
                root.followingError = "";
            } catch (error) {
                root.followingReady = false;
                root.followingError = Translation.tr("Could not read followed shows.");
            }
        }
        onLoadFailed: error => {
            root.followingReady = error === FileViewError.FileNotFound;
            root.followingError = root.followingReady ? "" : Translation.tr("Could not read followed shows.");
            if (root.followingReady) root.followedShows = [];
        }
        onSaved: {
            if (root.followingWrite !== null) root.followedShows = root.followingWrite;
            root.followingWrite = null;
        }
        onSaveFailed: {
            root.followingWrite = null;
            root.followingError = Translation.tr("Could not save followed shows.");
        }
    }

    function refreshNewEpisodes(force = false): void {
        root.releaseClock = Date.now();
        if (root.releasesBusy)
            return;
        const cutoff = Date.now() - 15 * 60 * 1000;
        root.releaseQueue = root.followedShows.filter(entry => force || (root.episodeUpdates[entry.key]?.checkedAt ?? 0) < cutoff);
        root.nextReleaseLookup();
    }

    function nextReleaseLookup(): void {
        if (releasesProc.running || root.releaseQueue.length === 0)
            return;
        const entry = root.releaseQueue[0];
        releasesProc.entry = entry;
        root.releaseQueue = root.releaseQueue.slice(1);
        const args = entry.kind === "local" ? ["show", entry.card.id, "--all", "--json"]
            : entry.kind === "stremio" ? ["stremio", "meta", "series", entry.card.id]
            : Number(entry.card.id) > 0 ? ["anime-browse", "media", String(entry.card.id)] : [];
        if (args.length === 0) {
            root.episodeUpdates = Object.assign({}, root.episodeUpdates, { [entry.key]: { checkedAt: Date.now(), unavailable: true } });
            releasesProc.entry = null;
            Qt.callLater(root.nextReleaseLookup);
            return;
        }
        releasesProc.command = ["timeout", "15s", root.binary].concat(args);
        releasesProc.running = true;
    }

    Process {
        id: releasesProc
        property var entry: null
        stdout: StdioCollector { id: releasesReply; waitForEnd: true }
        stderr: StdioCollector { waitForEnd: true }
        onExited: code => {
            const entry = releasesProc.entry;
            let data = null;
            try { data = JSON.parse(releasesReply.text); } catch (error) {}
            if (Array.isArray(data)) data = data[0] ?? null;
            if (root.isFollowing(entry)) {
                const valid = code === 0 && data && String(data.id) === String(entry.card.id) && !data.error;
                root.episodeUpdates = Object.assign({}, root.episodeUpdates, { [entry.key]: {
                    checkedAt: Date.now(), data: valid ? data : root.episodeUpdates[entry.key]?.data,
                    unavailable: !valid
                } });
            }
            releasesProc.entry = null;
            Qt.callLater(root.nextReleaseLookup);
        }
    }

    function newEpisodeStatus(entry, now): var {
        const data = root.episodeUpdates[entry.key]?.data;
        if (!data)
            return null;
        const today = Qt.formatDate(new Date(now), "yyyy-MM-dd");
        const recent = Qt.formatDate(new Date(now - 14 * 24 * 60 * 60 * 1000), "yyyy-MM-dd");
        const recentDate = date => /^\d{4}-\d{2}-\d{2}$/.test(String(date)) && date >= recent && date <= today;
        const dateLabel = date => Qt.formatDate(new Date(date + "T12:00:00"), "ddd, MMM d");
        if (entry.kind === "stremio") {
            const unwatched = (data.videos ?? []).filter(video => video.id && Number(video.season) > 0
                && Number(video.episode) > 0 && recentDate(video.released)
                && !StremioService.episodeState(entry.card, video.id)?.watched);
            const last = unwatched.sort((a, b) => String(b.released).localeCompare(String(a.released))
                || Number(b.season) - Number(a.season) || Number(b.episode) - Number(a.episode))[0];
            if (!last)
                return null;
            const tag = "S" + String(last.season).padStart(2, "0") + "E" + String(last.episode).padStart(2, "0");
            return { rank: 1, text: Translation.tr("%1 aired %2").arg(tag).arg(dateLabel(last.released)) };
        }

        const episodes = data.entries ?? [];
        if (entry.kind === "local") {
            const newest = episodes.filter(item => item.kind === "episode" && !item.progress?.watched
                && recentDate(item.episode_info?.airdate))
                .sort((a, b) => b.episode_info.airdate.localeCompare(a.episode_info.airdate))[0];
            if (newest)
                return { rank: 0, text: Translation.tr("%1 available in your library").arg(newest.code) };
        }

        const airing = data.next_airing ?? data.info?.next_airing;
        const when = Number(airing?.at ?? 0) * 1000;
        const date = when > 0 ? Qt.formatDate(new Date(when), "yyyy-MM-dd") : airing?.date;
        if (!airing?.episode || when > now || !recentDate(date))
            return null;
        if (entry.kind === "anime" && root.streamHistory.some(state => Number(state.anilist_id) === Number(entry.card.id)
                && Number(state.episode_number) === Number(airing.episode) && state.watched))
            return null;
        if (entry.kind === "local" && episodes.some(item => item.progress?.watched
                && Number(item.episode) === Number(airing.episode)
                && (airing.season ? Number(item.season) === Number(airing.season) : item.episode_info?.airdate === date)))
            return null;
        return { rank: 1, text: Translation.tr("Episode %1 aired %2").arg(airing.episode).arg(dateLabel(date)) };
    }

    property var titles: []
    property var recent: []
    property var detail: null
    property bool loading: false
    property bool loaded: false
    property string error: ""
    property string detailId: ""
    property var settings: ({})
    property bool saving: false
    property string saveError: ""
    /// "" before a test, then "testing", "ok" or "failed", with a line to show
    property string jellyfinState: ""
    property string jellyfinMessage: ""

    // Playback preferences that belong to this shell session. Watch Together is intentionally
    // separate from mediator's persistent config so a one-off Syncplay session is easy to turn
    // on and cannot silently change normal playback later.
    property bool watchTogether: false
    property bool playbackBusy: false
    property string playbackMessage: ""
    property string playbackError: ""

    // AniList account and actions. The status object is deliberately the backend's redacted
    // JSON view: it contains token_set, never the token itself.
    property var anilistStatus: ({})
    property bool anilistBusy: false
    property string anilistAction: ""
    property string anilistMessage: ""
    property string anilistError: ""
    property var anilistResult: null
    property bool openAniListAfterStatus: false
    // Streaming hub: the user's AniList queue and the native provider's own history.
    property var anilistWatching: []
    property bool anilistWatchingBusy: false
    property string anilistWatchingError: ""
    property var streamHistory: []
    property bool streamHistoryBusy: false
    property string streamHistoryError: ""
    property bool streamHistoryReloadQueued: false

    // Persistent cover cache shared with the backend (`mediator cache-images`).
    // The index is read from disk at startup so an already-cached cover is used
    // immediately instead of downloading the remote URL again.
    readonly property string mediatorCacheDir: {
        const override = String(Quickshell.env("MEDIATOR_CACHE_DIR") || "").trim();
        if (override !== "")
            return override.replace(/\/+$/, "");
        const base = String(Quickshell.env("XDG_CACHE_HOME") || "").trim();
        const home = String(Quickshell.env("HOME") || "").trim();
        return (base !== "" ? base : `${home}/.cache`) + "/mediator";
    }
    property var imageCache: ({})
    property var imageCachePending: []

    // Native provider browsing is intentionally separate from the legacy ani-cli command. The
    // GUI resolves provider ids and episodes itself, so no terminal picker is involved.
    property bool providerSearchBusy: false
    property var providerSearchResults: []
    property string providerSearchQuery: ""
    property string providerSearchError: ""
    property int providerSearchRequest: 0
    property bool providerEpisodesBusy: false
    property var providerEpisodes: []
    property var providerEpisodesTitle: ({})
    property string providerEpisodesError: ""
    property int providerEpisodesRequest: 0

    // The playback process stays alive while mpv plays. The service emits providerStreamStarted
    // only after the backend has resolved an exact episode and is about to launch mpv.
    property bool streamBusy: false
    property bool streamResolving: false
    property string streamMessage: ""
    property bool cachedResume: false
    property string cachedResumeEpisode: ""
    property string streamError: ""
    // Set when a direct stream failed and a torrent could stand in: { reason, payload }.
    // The banner offers "Play torrent" (useTorrentInstead) or "Not now" (dismissDirectFailed).
    property var directFailed: null
    property var _lastLaunch: null
    /// The worker's player takes episode changes itself (it says so when it starts)
    property bool workerSwitches: false
    /// The episode change asked of the running player: { payload, torrent }
    property var switchRequest: null
    /// The episode playing carries on meanwhile, so its controls stay usable
    readonly property bool switchingInPlayer: root.switchRequest !== null
    // Quality of direct movie and series streams: one setting, changeable while one plays
    readonly property string streamQuality: String(root.settings?.streaming?.quality ?? "best")
    /// The picture the worker says is playing (720 for 720p); 0 until it has said
    property int nativeVideoHeight: 0
    property bool nativeVideoDirect: true
    /// The quality being looked for in the running player
    property string qualityPending: ""
    property string qualityNote: ""
    /// The running player can reload its episode in another quality: its worker is ours to ask
    readonly property bool qualityLive: root.nativeActive && root.nativeWorkerActive && root.workerSwitches
        && root.nativeControlPid > 0 && !root.watchTogether
        && !(SyncplayService.mediatorOwned && SyncplayService.connected)
        && String(root.nativeState?.show_id ?? "").startsWith("stremio:")
    /// The torrent question is about a start that never played. After a failed switch inside the
    /// player, what was playing still is, so the pill and bubble keep showing that.
    readonly property bool directFailedStart: root.directFailed !== null
        && !(Boolean(root.directFailed.payload?.inPlayer) && root.nativeWorkerActive)
    property string streamQuery: ""
    property string providerPendingShowId: ""
    property string providerPendingEpisodeId: ""

    // Native provider playback is a long-lived worker process. Its socket name is derived
    // from the worker PID, so controls must always carry this PID instead of targeting the
    // newest unrelated local session.
    property var nativeState: ({})
    property bool nativeStateBusy: false
    property string nativeStateError: ""
    // The worker PID identifies the owned IPC socket. It is not the mpv PID and may
    // disappear during a shell reload while the exact mpv MPRIS player survives.
    property int nativePlayerPid: 0
    property bool nativeWorkerActive: false
    property string nativeMatchedMprisBusName: ""
    property bool nativeDaemonHold: false
    property var nativePendingLaunch: null
    property int nativeLaunchGeneration: 0
    property bool nativeStateReloadQueued: false
    /// The stream the worker's mpv was last seen playing. A series is one mpv playlist, so Enter
    /// or `>` changes the episode inside a single worker: the remembered state must be re-read.
    property string nativeSeenPath: ""
    Timer {
        id: nativeEpisodeReload
        interval: 150  // the daemon only reports a new episode once the worker has saved it
        onTriggered: {
            root.loadNativeState();
            root.loadStreamHistory();
        }
    }
    readonly property bool nativeHasState: String(nativeState?.show_id ?? "").trim() !== ""
        && String(nativeState?.episode_id ?? "").trim() !== ""
    readonly property string nativeExpectedTrackTitle: {
        const title = String(root.nativeState?.title ?? "").trim();
        const episode = String(root.nativeState?.episode_number ?? "").trim();
        if (title === "")
            return "";
        // Mirrors the label mediator gives mpv: movies are the bare title, Stremio
        // episodes read "Title S01E02", provider episodes "Title Episode 2".
        if (episode === "")
            return String(root.nativeState?.show_id ?? "").startsWith("stremio:") ? title : "";
        return /^S\d+E\d+$/.test(episode) ? `${title} ${episode}` : `${title} Episode ${episode}`;
    }
    readonly property var nativeMprisPlayer: root._nativeMprisPlayer()
    readonly property bool nativeMprisPlaying: root.nativeMprisPlayer
        ? (root.nativeMprisPlayer.isPlaying === true
            || root.nativeMprisPlayer.playbackState === MprisPlaybackState.Playing)
        : false
    /// A stream the shell did not start itself (the shell was reloaded mid-episode, so its worker
    /// handle is gone): the daemon still lists the session and tags it with the stream identity
    readonly property var nativeAdopted: root.nativeWorkerActive ? null
        : (root.nowPlaying.find(session => session?.native && String(session?.native?.show_id ?? "") !== ""
            && String(session?.path ?? "").trim() !== "") ?? null)
    readonly property int nativeControlPid: root.nativeWorkerActive ? root.nativePlayerPid
        : Number(root.nativeAdopted?.pid ?? root.localSession?.pid ?? 0)
    readonly property bool nativeActive: root.nativeWorkerActive || root.nativeAdopted !== null || root.localSession !== null
        || (root.nativeMprisPlayer !== null && root.nativeMprisPlayer.playbackState !== MprisPlaybackState.Stopped)
    // The bar pill is an activity, not a permanent bookmark: show while the player is
    // open, while an episode is resolving, and for a short grace period after close.
    property bool nativeLinger: false
    property bool nativeWasActive: false
    readonly property int nativeLingerMs: 120000
    readonly property bool nativePillVisible: root.nativeActive || root.streamBusy || root.nativeLinger || root.directFailed !== null
    readonly property var nativeNow: root.nativeWorkerActive && root.nativePlayerPid > 0
        ? (root.nowPlaying.find(session => Number(session?.pid ?? 0) === root.nativePlayerPid
            && String(session?.path ?? "").trim() !== "") ?? null)
        : (root.nativeAdopted ?? root.localSession)
    /// mpv's own session (its real time-pos, held while it buffers) - the MPRIS clock keeps
    /// extrapolating through a stall, and a stream's launcher pid is not mpv's
    readonly property var nativeSession: root.nativeExpectedTrackTitle !== ""
        ? (root.nowPlaying.find(session => String(session?.media_title ?? "") === root.nativeExpectedTrackTitle
            && Number(session?.duration ?? 0) > 0) ?? root.nativeNow)
        : root.nativeNow
    /// A local-library show or movie mediator itself is playing: a daemon session with a catalog title.
    /// It has no worker or saved stream state, but gets the same pill and card, fed from the session.
    readonly property var localSession: root.nativeWorkerActive ? null
        : (root.nowPlaying.find(session => String(session?.title_id ?? "") !== ""
            && !String(session.title_id).startsWith("online/")
            && String(session?.path ?? "").trim() !== "") ?? null)
    readonly property bool localPlaying: root.localSession !== null
    /// What the pill and card show: the stream worker's saved state, or the local session in the same shape
    readonly property var _localState: root.localSession ? ({
        show_id: String(root.localSession.title_id),
        episode_id: String((root.localSession.episodes?.length ?? 0) > 0 ? root.localSession.path
            : (root.localSession.code || root.localSession.label || root.localSession.path)),
        title: String(root.localSession.title ?? ""),
        poster: String(root.localSession.poster ?? ""),
        episode_number: String(root.localSession.label ?? ""),
        episode_title: String(root.localSession.episode_title ?? ""),
        episodes: root.localSession.episodes ?? [],
        local: true,
        movie: String(root.localSession.lib ?? "") === "movies"
    }) : null
    /// The last library/Jellyfin episode, kept after its player closes so the pill (which lingers)
    /// shows what was watched last rather than the last streamed title
    property var lastLocal: null
    property bool lastWasLocal: false
    on_LocalStateChanged: {
        if (root._localState !== null) {
            root.lastLocal = root._localState;
            root.lastWasLocal = true;
        }
    }
    onNativeWorkerActiveChanged: if (root.nativeWorkerActive) root.lastWasLocal = false
    // Not while a stream is opening: the pill and bubble show what is on its way
    readonly property bool _showLastLocal: root._localState === null && !root.streamResolving
        && root.lastWasLocal && root.lastLocal !== null
    /// A start whose direct stream failed. The saved state falls back to the last thing that did
    /// play, but the pill and card are asking about a torrent for this one, so they show this one.
    readonly property var _failedState: {
        const p = root.directFailedStart ? root.directFailed.payload : null;
        if (!p)
            return null;
        return {
            show_id: String(p.showId), episode_id: String(p.episodeId),
            title: String(p.title ?? ""), poster: String(p.poster ?? ""),
            episode_number: root.episodeCode(p.episodeId),
            episode_title: "", episodes: []
        };
    }
    readonly property var displayState: root._failedState
        ?? root._localState ?? (root._showLastLocal ? root.lastLocal : root.nativeState)
    readonly property bool displayHasState: root._failedState !== null
        || root.localPlaying || root._showLastLocal || root.nativeHasState
    readonly property bool nativeBuffering: root.nativeSession?.buffering === true
    /// mpv has the stream open but nothing to show yet (a torrent still finding peers): its
    /// player reports "playing" and a clock that keeps running, so go by the missing length
    readonly property bool nativeLoading: root.nativeActive && (root.nativeMprisPlayer
        ? !(Number(MprisController.trackLengthOf(root.nativeMprisPlayer) ?? 0) > 0)
        : root.nativeNow ? !(Number(root.nativeNow.duration ?? 0) > 0) : false)
    readonly property real nativePosition: root.nativeLoading ? Number(root.nativeState?.position ?? 0)
        : root.nativeSession && Number(root.nativeSession.duration ?? 0) > 0 ? Number(root.nativeSession.position ?? 0)
        : root.nativeMprisPlayer
        ? Number(MprisController.trackPositionOf(root.nativeMprisPlayer) ?? 0)
        : root.nativeNow
            ? Number(root.nativeNow.position ?? 0)
            : Number(root.nativeState?.position ?? 0)
    readonly property real nativeDuration: root.nativeMprisPlayer
        ? Number(MprisController.trackLengthOf(root.nativeMprisPlayer) ?? 0)
        : root.nativeNow
            ? Number(root.nativeNow.duration ?? 0)
            : Number(root.nativeState?.duration ?? 0)
    readonly property bool nativePaused: root.nativeMprisPlayer
        ? !root.nativeMprisPlaying
        : root.nativeNow ? Boolean(root.nativeNow.paused) : false

    function _isMpvMprisPlayer(player: var): bool {
        if (!player)
            return false;
        const identity = String(player.identity ?? "").trim().toLowerCase();
        const desktop = String(player.desktopEntry ?? "").trim().toLowerCase();
        const bus = String(player.dbusName ?? "").trim();
        return identity === "mpv" || desktop === "mpv"
            || /^org\.mpris\.MediaPlayer2\.mpv(?:\.|$)/.test(bus);
    }

    /// The daemon's own player: mpv's MPRIS plugin is off in Mediator's mpv, so this is the one entry
    function _isMediatorMprisPlayer(player: var): bool {
        return String(player?.dbusName ?? "") === "org.mpris.MediaPlayer2.mediator";
    }

    /// The daemon's player is the remembered episode when its metadata says so: artist the show, title
    /// the episode's own name. This needs no daemon session, which only exists while something holds
    /// the socket - after a shell reload nothing does, and without this the pill vanished until the
    /// app was opened, leaving the generic media bubble in its place.
    function _mediatorPlayerIsRemembered(player: var): bool {
        if (!root.nativeHasState)
            return false;
        const show = String(root.nativeState?.title ?? "").trim();
        const title = String(player?.trackTitle ?? "").trim();
        const artist = String(player?.trackArtist ?? "").trim();
        if (show === "")
            return false;
        const episodeId = String(root.nativeState?.episode_id ?? "");
        const episode = (root.nativeState?.episodes ?? []).find(e => String(e?.id ?? "") === episodeId);
        const episodeTitle = String(episode?.title ?? "").trim();
        if (artist === show)
            return episodeTitle === "" || title === episodeTitle || title === root.nativeExpectedTrackTitle;
        // A movie has no artist: the title is the show's
        return artist === "" && (title === show || title === root.nativeExpectedTrackTitle);
    }

    function _nativeMprisCandidates(): var {
        const expected = root.nativeExpectedTrackTitle;
        const mediatorSession = (root.nativeSession !== null && root.nativeSession !== undefined) || root.localPlaying;
        return (MprisController.allPlayers ?? []).filter(player => {
            // Its title is the episode's own, not mpv's forced "Show S01E02" label: the daemon session
            // already matched on that label
            if (root._isMediatorMprisPlayer(player))
                // A running stream worker owns the daemon's player outright. Matching its titles
                // against the remembered episode failed for a moment on every playlist advance
                // (the player already shows the new episode, the saved state is a beat behind), which
                // handed it to the generic media bubble.
                return player.playbackState !== MprisPlaybackState.Stopped
                    && (root.nativeWorkerActive || mediatorSession || root._mediatorPlayerIsRemembered(player));
            if (expected === "")
                return false;
            if (!root._isMpvMprisPlayer(player))
                return false;
            if (String(player.trackTitle ?? "").trim() !== expected)
                return false;
            return player.playbackState !== MprisPlaybackState.Stopped;
        });
    }

    /// One player with this title, or when a leftover mpv shares it, the one actually playing.
    /// Never whichever happens to come first in the global MPRIS list.
    function _onlyCandidate(candidates: var): var {
        if (candidates.length === 1)
            return candidates[0];
        const playing = candidates.filter(p => p.isPlaying === true || p.playbackState === MprisPlaybackState.Playing);
        return playing.length === 1 ? playing[0] : null;
    }

    function _nativeMprisPlayer(): var {
        const candidates = root._nativeMprisCandidates();
        if (root.nativeMatchedMprisBusName !== "")
            return candidates.find(player => String(player.dbusName ?? "") === root.nativeMatchedMprisBusName) ?? null;
        return root._onlyCandidate(candidates);
    }

    function refreshNativeMprisMatch(): void {
        const candidates = root._nativeMprisCandidates();
        if (root.nativeMatchedMprisBusName !== "") {
            const cached = candidates.find(player => String(player.dbusName ?? "")
                === root.nativeMatchedMprisBusName);
            if (cached)
                return;
            root.nativeMatchedMprisBusName = "";
        }
        const only = root._onlyCandidate(candidates);
        if (only)
            root.nativeMatchedMprisBusName = String(only.dbusName ?? "");
    }

    function _nativeMprisGone(): void {
        root.refreshNativeMprisMatch();
        if (!root.nativeMprisPlayer && !root.nativeWorkerActive
                && root.nativePendingLaunch && !providerPlayProc.running) {
            const pending = root.nativePendingLaunch;
            root.nativePendingLaunch = null;
            nativeStopWatchdog.stop();
            root.streamBusy = true;
            root.streamResolving = true;
            Qt.callLater(() => root._launchProviderEpisode(pending));
        }
    }

    Connections {
        target: MprisController
        function onAllPlayersChanged() { root.refreshNativeMprisMatch(); }
    }

    Instantiator {
        model: Mpris.players
        delegate: Connections {
            required property var modelData
            target: modelData
            function onTrackTitleChanged() { root.refreshNativeMprisMatch(); }
            function onPlaybackStateChanged() { root.refreshNativeMprisMatch(); }
        }
    }

    Timer {
        id: nativeMprisPositionTimer
        interval: 1000
        repeat: true
        running: root.nativeMprisPlayer !== null
        onTriggered: root.nativeMprisPlayer?.positionChanged()
    }

    Timer {
        id: nativePillLingerTimer
        interval: root.nativeLingerMs
        repeat: false
        onTriggered: root.nativeLinger = false
    }

    onNativeActiveChanged: {
        if (root.nativeActive) {
            root.nativeWasActive = true;
            root.nativeLinger = false;
            nativePillLingerTimer.stop();
        } else if (root.nativeWasActive) {
            root.nativeWasActive = false;
            root.nativeLinger = true;
            nativePillLingerTimer.restart();
        }
    }

    onNativeStateChanged: {
        if (root.cachedResume && root.nativeState?.episode_id && root.nativeState.episode_id !== root.cachedResumeEpisode)
            root.cachedResume = false;
        root.refreshNativeMprisMatch();
        root.warmImages([root.nativeState?.poster]);
    }
    onStreamHistoryChanged: root.warmImages((root.streamHistory || []).map(item => item?.poster))
    onAnilistWatchingChanged: root.warmImages((root.anilistWatching || []).map(item => item?.poster))
    onProviderSearchResultsChanged: root.warmImages((root.providerSearchResults || []).map(item => item?.poster))
    onNativeMprisPlayerChanged: {
        // mpv is on MPRIS as soon as it launches, long before it shows anything: wait for the
        // worker to say so, and only count the player itself if that never comes
        if (root.nativeMprisPlayer && root.streamResolving && !providerPlayProc.hasStarted
                && !mprisStartFallback.running)
            mprisStartFallback.start();
        // Not inline: it rewrites nativeMatchedMprisBusName, which this very property depends on
        Qt.callLater(root._nativeMprisGone);
    }

    Component.onCompleted: {
        root.ensureBackend();
        root.preloadContinueCache();
        root.nativeWasActive = root.nativeActive;
        Qt.callLater(root.loadNativeState);
        Qt.callLater(root.loadStreamHistory);
        Qt.callLater(root.refreshHistory);
        Qt.callLater(root.loadSettings);
        Qt.callLater(() => root.mediatorPlayerPresentChanged());
    }

    // Current cache-images writes to posters. Read the older images index as well so
    // artwork already downloaded by earlier builds remains available.
    ArtworkIndex { path: root.mediatorCacheDir + "/images/index.json" }
    ArtworkIndex { path: root.mediatorCacheDir + "/posters/index.json" }

    component ArtworkIndex: FileView {
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: {
            try {
                root.mergeCachedImages(JSON.parse(text()));
            } catch (e) {}
        }
    }

    function mergeCachedImages(images): void {
        const next = Object.assign({}, root.imageCache);
        for (const url in images) {
            const path = String(images[url] ?? "").trim();
            if (path !== "")
                next[url] = path.startsWith("file:") ? path : `file://${path}`;
        }
        root.imageCache = next;
    }

    function loadSettings(): void {
        settingsProc.running = true;
    }

    /// Write {"section.key": value} through `mediator config set`. The patch travels in the
    /// environment, so an API key never shows up in a process listing.
    function saveSettings(patch: var, done = null): bool {
        if (root.saving || saveProc.running)
            return false;
        saveProc.done = done;
        root.saving = true;
        root.saveError = "";
        saveProc.pendingPatch = patch;
        saveProc.environment = ({ MEDIATOR_CONFIG_PATCH: JSON.stringify(patch) });
        saveProc.running = true;
        return true;
    }

    function testJellyfin(): void {
        root.jellyfinState = "testing";
        root.jellyfinMessage = "Connecting…";
        jellyfinProc.running = true;
    }

    /// Watch Together plays through the shell's Syncplay session, not a separate Syncplay window.
    function _togetherPrefix(): var {
        return root.watchTogether ? SyncplayService.mediatorCommandPrefix : [];
    }

    function _localCommand(subcommand: string, args: var): var {
        return root._togetherPrefix().concat([root.binary]).concat(root.watchTogether ? ["-s"] : []).concat([subcommand]).concat(args || []);
    }

    function openAniListConsent(): void {
        const url = String(root.anilistStatus.auth_url ?? "").trim();
        if (url !== "") {
            Quickshell.execDetached(["xdg-open", url]);
            root.anilistMessage = "AniList consent opened in your browser.";
            root.anilistError = "";
            return;
        }
        // status --json supplies the built-in public client id from the backend. This avoids
        // keeping a second copy of that id in the shell configuration.
        root.openAniListAfterStatus = true;
        root.loadAniListStatus();
    }

    function loadAniListStatus(): void {
        if (anilistProc.running)
            return;
        root.anilistAction = "status";
        root.anilistBusy = true;
        root.anilistMessage = "Checking AniList…";
        root.anilistError = "";
        anilistProc.command = [root.binary, "anilist", "status", "--json"];
        anilistProc.stdinPayload = "";
        anilistProc.stdinEnabled = true;
        anilistProc.running = true;
    }

    function connectAniList(tokenOrUrl: string): void {
        const token = String(tokenOrUrl ?? "").trim();
        if (token === "") {
            root.anilistError = "Paste the token or the redirected AniList URL first.";
            return;
        }
        if (anilistProc.running)
            return;
        root.anilistAction = "login";
        root.anilistBusy = true;
        root.anilistMessage = "Checking AniList token…";
        root.anilistError = "";
        // The token is sent through stdin and is never included in Process.command or an
        // environment variable. Clear the payload immediately after Process writes it.
        anilistProc.command = [root.binary, "anilist", "login", "--token-stdin", "--json"];
        anilistProc.stdinPayload = token;
        anilistProc.stdinEnabled = true;
        anilistProc.running = true;
    }

    function logoutAniList(): void {
        if (anilistProc.running)
            return;
        root.anilistAction = "logout";
        root.anilistBusy = true;
        root.anilistMessage = "Signing out of AniList…";
        root.anilistError = "";
        anilistProc.command = [root.binary, "anilist", "logout", "--json"];
        anilistProc.stdinPayload = "";
        anilistProc.stdinEnabled = true;
        anilistProc.running = true;
    }

    function syncAniListAll(): void {
        _syncAniList(["--all", "--fetch"], "sync-all");
    }

    function retryAniList(): void {
        _syncAniList(["--pending", "--fetch"], "sync-pending");
    }

    function syncAniListTitle(id: string): void {
        if (String(id ?? "").trim() === "")
            return;
        _syncAniList([id, "--fetch"], "sync-title");
    }

    function _syncAniList(args: var, action: string): void {
        if (anilistProc.running)
            return;
        root.anilistAction = action;
        root.anilistBusy = true;
        root.anilistMessage = action === "sync-pending" ? "Retrying pending AniList updates…"
            : action === "sync-title" ? "Syncing this anime with AniList…" : "Syncing local anime with AniList…";
        root.anilistError = "";
        anilistProc.command = [root.binary, "anilist", "sync"].concat(args || []).concat(["--json"]);
        anilistProc.stdinPayload = "";
        anilistProc.stdinEnabled = true;
        anilistProc.running = true;
    }

    function scoreAniListTitle(id: string, value: string, season: string): void {
        const titleId = String(id ?? "").trim();
        const score = String(value ?? "").trim();
        if (titleId === "" || score === "") {
            root.anilistError = "Enter a score before sending it to AniList.";
            return;
        }
        if (anilistProc.running)
            return;
        root.anilistAction = "score";
        root.anilistBusy = true;
        root.anilistMessage = "Saving AniList score…";
        root.anilistError = "";
        const args = [root.binary, "anilist", "score", titleId, score];
        const seasonText = String(season ?? "").trim();
        const n = Number(seasonText);
        if (seasonText !== "" && Number.isFinite(n) && n >= 0)
            args.push("--season", String(Math.trunc(n)));
        args.push("--json");
        anilistProc.command = args;
        anilistProc.stdinPayload = "";
        anilistProc.stdinEnabled = true;
        anilistProc.running = true;
    }

    function _finishAniList(resultText: string, errText: string, code: int): void {
        const action = root.anilistAction;
        let parsed = null;
        try {
            parsed = JSON.parse(String(resultText ?? "").trim());
        } catch (e) {}
        root.anilistResult = parsed;
        if (action === "status") {
            if (parsed && typeof parsed === "object") {
                root.anilistStatus = parsed;
                if (parsed.ok) {
                    root.anilistError = "";
                    root.anilistMessage = parsed.pending > 0
                        ? `${parsed.username || "AniList"} connected · ${parsed.pending} pending update${parsed.pending === 1 ? "" : "s"}`
                        : `${parsed.username || "AniList"} connected`;
                } else {
                    root.anilistError = String(parsed.error || "AniList is not connected");
                    root.anilistMessage = "AniList is not connected";
                }
            } else if (code !== 0) {
                root.anilistError = String(errText ?? "").trim().replace(/^mediator:\s*/, "")
                    || "Could not read AniList status.";
            }
            if (root.openAniListAfterStatus) {
                root.openAniListAfterStatus = false;
                const url = String(root.anilistStatus.auth_url ?? "").trim();
                if (url !== "")
                    Quickshell.execDetached(["xdg-open", url]);
            }
            return;
        }

        if (code !== 0) {
            const detail = String(errText ?? "").trim().replace(/^mediator:\s*/, "");
            root.anilistError = detail || (action === "login" ? "AniList rejected that token."
                : action === "logout" ? "Could not sign out of AniList."
                : "AniList could not complete that request.");
            root.anilistMessage = "";
            return;
        }
        root.anilistError = "";
        if (action === "login") {
            root.anilistMessage = parsed?.username ? `Connected as ${parsed.username}.` : "AniList connected.";
            root.loadSettings();
            Qt.callLater(root.loadAniListStatus);
        } else if (action === "logout") {
            root.anilistMessage = "AniList disconnected.";
            root.loadSettings();
            root.anilistStatus = ({ configured: false, ok: false, pending: 0 });
        } else if (action === "score") {
            root.anilistMessage = "AniList score saved.";
            Qt.callLater(root.loadAniListStatus);
        } else {
            let rows = Array.isArray(parsed) ? parsed : [];
            let saves = 0, errors = 0;
            for (const row of rows) {
                saves += (row.saves ?? []).length;
                errors += (row.errors ?? []).length;
            }
            root.anilistMessage = saves > 0 ? `AniList sync saved ${saves} update${saves === 1 ? "" : "s"}.`
                : "AniList sync is up to date.";
            if (errors > 0)
                root.anilistError = `${errors} AniList update${errors === 1 ? "" : "s"} failed; retry pending.`;
            Qt.callLater(root.loadAniListStatus);
        }
    }

    /// Bumped when a poster is replaced; the fragment gives the same file a new image-cache key
    property int posterVersion: 0
    property string posterMessage: ""
    property bool posterBusy: false

    function posterUrl(path): string {
        // Streamed titles carry the poster's web address, not a cached file
        if (/^(https?|file):/.test(String(path ?? "")))
            return root.cachedImage(path);
        return path ? `file://${path}#${root.posterVersion}` : "";
    }

    /// Replace a title's poster with an image file or an http(s) URL.
    function setPoster(id: string, source: string): void {
        if (posterProc.running || source.trim() === "")
            return;
        root.posterBusy = true;
        root.posterMessage = "";
        posterProc.command = [root.binary, "posters", "set", id, source.trim(), "--json"];
        posterProc.running = true;
    }

    function refreshHistory(): void {
        if (!historyProc.running)
            historyProc.running = true;
    }

    function refresh(): void {
        // The Continue row must not wait on the library listing: `list` stays alive after it has
        // printed, refreshing the Jellyfin cache behind itself, and `history` is cheap and independent
        root.refreshHistory();
        if (listProc.running) {
            root.refreshStale = true;
            return;
        }
        root.refreshStale = false;
        root.loading = true;
        listProc.running = true;
    }

    /// Open a title's page: the old page goes blank until the new one arrives.
    function loadDetail(id: string): void {
        root.detailId = id;
        root.detail = null;
        root.fetchDetail();
    }

    /// Re-read the open page in place (an episode got marked, info arrived): what is shown
    /// stays until the answer lands, so the list does not flash or lose its place.
    function reloadDetail(): void {
        if (root.detailId !== "")
            root.fetchDetail();
    }

    /// One `show` at a time; a request that arrives meanwhile runs right after, for whatever id is open then.
    function fetchDetail(): void {
        if (detailProc.running) {
            root.detailStale = true;
            return;
        }
        root.detailStale = false;
        detailProc.requestedId = root.detailId;
        detailProc.command = [root.binary, "show", root.detailId, "--all", "--json"];
        detailProc.running = true;
    }
    property bool detailStale: false

    /// 3:07 or 1:02:09
    function clock(sec): string {
        const t = Math.max(0, Math.round(sec ?? 0));
        const h = Math.floor(t / 3600), m = Math.floor(t % 3600 / 60), r = t % 60;
        const pad = n => (n < 10 ? "0" : "") + n;
        return h > 0 ? `${h}:${pad(m)}:${pad(r)}` : `${m}:${pad(r)}`;
    }

    function clearDetail(): void {
        root.detailId = "";
        root.detail = null;
    }

    /// Read tracks and resolution from a title's files (ffprobe, cached); reloads the page when done.
    property string probingId: ""
    function probeTitle(id: string): void {
        if (probeProc.running)
            return;
        root.probingId = id;
        probeProc.command = [root.binary, "probe", id];
        probeProc.running = true;
    }

    function openTrailer(url: string): void {
        Quickshell.execDetached(["mpv", "--force-window=immediate", url]);
    }

    function clearProviderSearch(): void {
        root.providerSearchRequest += 1;
        root.providerEpisodesRequest += 1;
        root.providerSearchQuery = "";
        root.providerSearchResults = [];
        root.providerSearchError = "";
        root.providerEpisodes = [];
        root.providerEpisodesTitle = ({});
        root.providerEpisodesError = "";
    }

    function loadStreamHistory(): void {
        if (streamHistoryProc.running) {
            root.streamHistoryReloadQueued = true;
            return;
        }
        root.streamHistoryBusy = true;
        root.streamHistoryError = "";
        streamHistoryProc.replyText = "";
        streamHistoryProc.errorText = "";
        streamHistoryProc.command = [root.binary, "stream-state", "--all", "--json"];
        streamHistoryProc.running = true;
    }

    function loadAniListWatching(): void {
        if (anilistWatchingProc.running)
            return;
        root.anilistWatchingBusy = true;
        root.anilistWatchingError = "";
        anilistWatchingProc.replyText = "";
        anilistWatchingProc.errorText = "";
        anilistWatchingProc.command = [root.binary, "anilist", "watching", "--json", "--limit", "30"];
        anilistWatchingProc.running = true;
    }

    function cachedImage(url): string {
        const key = String(url ?? "").trim();
        if (key === "")
            return "";
        const hit = root.imageCache[key];
        return hit ? String(hit) : key;
    }

    function warmImages(urls): void {
        if (!Array.isArray(urls))
            return;
        const pending = root.imageCachePending.slice();
        const known = root.imageCache || ({});
        for (const raw of urls) {
            const url = String(raw ?? "").trim();
            if (!/^https?:\/\//i.test(url))
                continue;
            if (known[url] || pending.indexOf(url) !== -1
                    || imageCacheProc.batch.indexOf(url) !== -1)
                continue;
            pending.push(url);
        }
        if (pending.length === root.imageCachePending.length)
            return;
        root.imageCachePending = pending;
        if (!imageCacheProc.running)
            Qt.callLater(root._drainImageCache);
    }

    function _drainImageCache(): void {
        if (imageCacheProc.running || root.imageCachePending.length === 0)
            return;
        const batch = root.imageCachePending.slice(0, 12);
        root.imageCachePending = root.imageCachePending.slice(batch.length);
        imageCacheProc.batch = batch;
        imageCacheProc.replyText = "";
        imageCacheProc.command = [root.binary, "cache-images", "--json"].concat(batch);
        imageCacheProc.running = true;
    }

    function loadStreaming(): void {
        root.loadStreamHistory();
        root.loadAniListStatus();
        root.loadAniListWatching();
    }

    function loadNativeState(): void {
        if (nativeStateProc.running) {
            root.nativeStateReloadQueued = true;
            return;
        }
        nativeStateProc.requestGeneration = root.nativeLaunchGeneration;
        root.nativeStateBusy = true;
        root.nativeStateError = "";
        nativeStateProc.replyText = "";
        nativeStateProc.errorText = "";
        nativeStateProc.command = [root.binary, "stream-state", "--json"];
        nativeStateProc.running = true;
    }

    function _nativeLaunchPayload(showId: string, episodeId: string, title: string,
                                  dub: bool, quality: string, poster: string,
                                  anilistId, anilistSeason, anilistTotal): var {
        return {
            showId: String(showId ?? "").trim(),
            episodeId: String(episodeId ?? "").trim(),
            title: String(title ?? "").trim(),
            dub: Boolean(dub),
            quality: String(quality ?? "best").trim() || "best",
            poster: String(poster ?? "").trim(),
            anilistId: Number(anilistId ?? 0) || 0,
            anilistSeason: Number(anilistSeason ?? 0) || 0,
            anilistTotal: Number(anilistTotal ?? 0) || 0
        };
    }

    /// "tt0903747:1:2" -> "S01E02"; movies and anime ids carry no code
    function episodeCode(episodeId): string {
        const m = String(episodeId ?? "").match(/^tt\d+:(\d+):(\d+)$/);
        return m ? "S" + m[1].padStart(2, "0") + "E" + m[2].padStart(2, "0") : "";
    }

    // ── Telling the user how a start went ───────────────────────────────────
    // The browser steps aside as soon as a stream is accepted, so the outcome is announced here.
    property int streamNoticeId: 0

    function _dropStreamNotice(): void {
        if (root.streamNoticeId !== 0)
            Notifications.discardNotification(root.streamNoticeId);
        root.streamNoticeId = 0;
    }

    function _launchName(payload: var): string {
        const code = root.episodeCode(payload?.episodeId);
        return String(payload?.title ?? "") + (code !== "" ? " " + code : "");
    }

    function _announceStarted(): void {
        GlobalStates.osdPillRequested("play_circle", Translation.tr("Playing %1").arg(root._launchName(root._lastLaunch)), "");
    }

    function _announceFailed(problem: string, payload: var): void {
        root._dropStreamNotice();
        const torrent = root.directFailed !== null;
        root.streamNoticeId = Notifications.publishInternalNotification({
            appName: "Mediator",
            appIcon: "movie",
            summary: Translation.tr("Couldn't play %1").arg(root._launchName(payload)),
            body: torrent ? Translation.tr("The direct stream isn't working. A torrent starts slower but usually works.") : problem,
            actions: torrent ? [{ identifier: "__qs_mediator_torrent", text: Translation.tr("Play torrent") }] : [],
            actionPayload: { episodeId: String(payload?.episodeId ?? "") }
        }) ?? 0;
    }

    // Answered from the card or dismissed: the notification has nothing left to offer
    onDirectFailedChanged: if (root.directFailed === null) root._dropStreamNotice()

    Connections {
        target: Notifications
        function onInternalActionInvoked(identifier, notificationId, payload) {
            if (identifier === "__qs_mediator_torrent"
                    && String(root.directFailed?.payload?.episodeId ?? "") === String(payload?.episodeId ?? ""))
                root.useTorrentInstead();
        }
    }

    /// The stream this shell asked for is playing
    function _streamStarted(): void {
        providerPlayProc.hasStarted = true;
        mprisStartFallback.stop();
        root.streamResolving = false;
        root.streamMessage = "Playing anime stream…";
        root.streamError = "";
        root.loadNativeState();
        root.loadStreamHistory();
        root._announceStarted();
        root.providerStreamStarted();
    }

    function _launchProviderEpisode(payload: var): void {
        if (!payload || String(payload.showId ?? "").trim() === ""
                || String(payload.episodeId ?? "").trim() === "") {
            root.streamError = "Select an exact anime episode first.";
            root.streamBusy = false;
            root.streamResolving = false;
            return;
        }
        root.directFailed = null;
        root._dropStreamNotice();
        root._forgetSwitch();
        root._forgetQuality();
        mprisStartFallback.stop();
        root.workerSwitches = false;
        root._lastLaunch = payload;
        root.streamBusy = true;
        root.streamResolving = true;
        root.streamQuery = String(payload.title ?? "");
        // The bubble and bar pill read the remembered state: until the new episode reports in, it
        // would still describe the previous show, and its player would match nothing and get its own bubble.
        root.nativeState = ({
            "show_id": String(payload.showId), "episode_id": String(payload.episodeId),
            "title": String(payload.title ?? ""), "poster": String(payload.poster ?? ""),
            "episode_number": root.episodeCode(payload.episodeId), "episode_title": "", "episodes": [],
            "position": 0, "duration": 0, "watched": false, "dub": Boolean(payload.dub),
            "quality": String(payload.quality ?? "best")
        });
        root.cachedResume = false;
        root.streamMessage = "Resolving episode source…";
        root.streamError = "";
        root.providerPendingShowId = String(payload.showId);
        root.providerPendingEpisodeId = String(payload.episodeId);
        const command = root._togetherPrefix().concat([root.binary]).concat(root.watchTogether ? ["-s"] : []).concat(["stream-play", String(payload.showId),
            String(payload.episodeId), "--title", String(payload.title ?? ""), "--json"]);
        if (String(payload.poster ?? "").trim() !== "")
            command.push("--poster", String(payload.poster));
        if (payload.dub)
            command.push("--dub");
        if (payload.allowTorrent)
            command.push("--allow-torrent");
        // movies and series follow the streaming.quality setting
        if (!String(payload.showId).startsWith("stremio:") && String(payload.quality ?? "").trim() !== "")
            command.push("--quality", String(payload.quality).trim());
        // Prefer an explicit AniList id from the streaming section. Otherwise, once
        // this show has matched, reuse that identity for later episodes instead of
        // re-searching a season name.
        let anilistId = Number(payload.anilistId ?? 0) || 0;
        let anilistSeason = Number(payload.anilistSeason ?? 0) || 0;
        let anilistTotal = Number(payload.anilistTotal ?? 0) || 0;
        const mapped = root.nativeState;
        if (anilistId <= 0 && String(mapped?.show_id ?? "") === String(payload.showId)
                && Number(mapped?.anilist_id ?? 0) > 0) {
            anilistId = Number(mapped.anilist_id);
            anilistSeason = Number(mapped.season ?? 0);
            anilistTotal = Number(mapped.total ?? 0);
        }
        if (anilistId > 0) {
            command.push("--anilist-id", String(anilistId),
                "--season", String(anilistSeason),
                "--total", String(anilistTotal));
        }
        providerPlayProc.hasStarted = false;
        providerPlayProc.errorText = "";
        providerPlayProc.replyError = "";
        providerPlayProc.generation = ++root.nativeLaunchGeneration;
        providerPlayProc.command = command;
        // Hold the daemon independently of Browser windows. The hold is balanced when this
        // worker exits, so an idle shell does not keep a companion process or library scan.
        if (!root.nativeDaemonHold) {
            root.nativeDaemonHold = true;
            root.retain();
        }
        providerPlayProc.running = true;
        // Deferred: the caller is often a button in the window this closes
        Qt.callLater(() => root.providerStreamRequested());
    }

    function useTorrentInstead(): void {
        const p = root.directFailed?.payload;
        root.directFailed = null;
        if (!p)
            return;
        const next = Object.assign({}, p, { "allowTorrent": true, "inPlayer": false });
        if (!p.inPlayer || !root.nativeActive)
            root._launchProviderEpisode(next);
        else if (root._canSwitchInPlayer(next))
            root._switchInPlayer(next, true);
        else
            root._restartForEpisode(next);
    }

    // ── Changing episode without closing the player ─────────────────────────
    /// Same show, language and quality, on a player whose worker is ours to ask. Anything else
    /// needs a new worker: another show, or a player left over from before a shell reload.
    function _canSwitchInPlayer(payload: var): bool {
        const running = root._lastLaunch;
        return root.nativeWorkerActive && root.workerSwitches && root.nativeControlPid > 0
            && root.nativePendingLaunch === null && !root.watchTogether
            && !(SyncplayService.mediatorOwned && SyncplayService.connected)
            && running !== null && String(payload.showId) === String(running.showId)
            && Boolean(payload.dub) === Boolean(running.dub)
            && (String(payload.showId).startsWith("stremio:")
                || String(payload.quality) === String(running.quality));
    }

    /// A `script-message` straight to the player's own socket, where the worker listens
    function _scriptMessage(args: var): var {
        const sock = (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/mediator-" + root.nativeControlPid + ".sock";
        return ["python3", "-c",
            "import json,socket,sys\nc=socket.socket(socket.AF_UNIX);c.settimeout(2);c.connect(sys.argv[1])\n"
            + "c.sendall(json.dumps({'command':['script-message']+sys.argv[2:]}).encode()+b'\\n')",
            sock].concat(args);
    }

    function _switchInPlayer(payload: var, torrent: bool): void {
        root.directFailed = null;
        root._dropStreamNotice();
        root._forgetQuality();   // the new request overtakes it in the player
        root.switchRequest = { "payload": payload, "torrent": torrent };
        root.streamResolving = true;
        root.cachedResume = false;
        root.streamMessage = "Switching episode…";
        root.streamError = "";
        episodeGotoProc.command = root._scriptMessage(["mediator-goto", String(payload.episodeId), torrent ? "torrent" : ""]);
        episodeGotoProc.running = true;
        switchAckTimer.restart();
        Qt.callLater(() => root.providerStreamRequested());
    }

    function _forgetSwitch(): void {
        switchAckTimer.stop();
        switchTimer.stop();
        root.switchRequest = null;
    }

    /// The worker never took the request: change episode the old way, with a new player
    function _switchUnanswered(): void {
        const request = root.switchRequest;
        if (!request)
            return;
        root._forgetSwitch();
        root.workerSwitches = false;
        root.streamResolving = false;
        root._restartForEpisode(request.payload);
    }

    /// The worker's lines about a switch: `switching`, then `switched` or `switch_failed`
    function _switchReply(reply: var): void {
        const request = root.switchRequest;
        const episodeId = String(reply.switching ?? reply.switched ?? reply.switch_failed ?? "");
        if (!request || String(request.payload.episodeId) !== episodeId)
            return;
        if (reply.switching !== undefined) {
            switchAckTimer.stop();
            switchTimer.restart();
            return;
        }
        root._forgetSwitch();
        root.streamResolving = false;
        root.streamMessage = "Playing anime stream…";
        root.loadNativeState();
        root.loadStreamHistory();
        if (reply.switched !== undefined) {
            root._lastLaunch = request.payload;
            root._announceStarted();
            root.providerStreamStarted();
            return;
        }
        const failed = Object.assign({}, request.payload, { "inPlayer": true });
        const reason = String(reply.reason ?? "");
        if (reply.direct && !request.torrent)
            root.directFailed = { "reason": reason, "payload": failed };
        else
            root.streamError = reason || "Could not change episode.";
        root._announceFailed(root.streamError, failed);
    }

    function qualityName(quality: string): string {
        return quality === "best" ? Translation.tr("Best")
            : quality === "lowest" ? Translation.tr("Lowest") : `${quality}p`;
    }

    /// Saves the quality for every movie and series, and asks a running player for it
    function setStreamQuality(quality: string): void {
        if (root.qualityPending !== "" || root.switchRequest !== null)
            return;
        root.qualityNote = "";
        qualityNoteTimer.stop();
        const streaming = Object.assign({}, root.settings?.streaming ?? {}, { "quality": quality });
        root.settings = Object.assign({}, root.settings ?? {}, { "streaming": streaming });
        qualitySaveProc.wanted = quality;
        if (!qualitySaveProc.running)
            qualitySaveProc.save();
        if (root.qualityLive && root.nativeVideoDirect) {
            root.qualityPending = quality;
            qualityProc.command = root._scriptMessage(["mediator-quality", quality]);
            qualityProc.running = true;
            qualityAckTimer.restart();
        } else if (root.nativeActive) {
            root._noteQuality(Translation.tr("Applies the next time you press play"));
        }
    }

    function _noteQuality(text: string): void {
        root.qualityNote = text;
        qualityNoteTimer.restart();
    }

    function _forgetQuality(): void {
        qualityAckTimer.stop();
        qualityTimer.stop();
        qualityNoteTimer.stop();
        root.qualityPending = "";
        root.qualityNote = "";
    }

    /// The worker's lines about a quality change
    function _qualityReply(reply: var): void {
        const quality = String(reply.quality_switching ?? reply.quality_switched
            ?? reply.quality_kept ?? reply.quality_failed ?? "");
        if (root.qualityPending === "" || quality !== root.qualityPending)
            return;
        qualityAckTimer.stop();
        if (reply.quality_switching !== undefined) {
            qualityTimer.restart();
            return;
        }
        root._forgetQuality();
        const height = Number(reply.height ?? 0);
        if (reply.quality_failed !== undefined)
            root._noteQuality(Translation.tr("Couldn't change the quality: %1").arg(String(reply.reason ?? "")));
        else if (height > 0 && Number(quality) > 0 && String(height) !== quality)
            root._noteQuality(Translation.tr("Closest found: %1").arg(`${height}p`));
        else if (reply.quality_kept !== undefined && height > 0)
            root._noteQuality((quality === "lowest" ? Translation.tr("Already the lowest found: %1")
                : Translation.tr("Already the best found: %1")).arg(`${height}p`));
    }

    function dismissDirectFailed(): void {
        root.directFailed = null;
    }

    function searchProvider(query: string): void {
        const text = String(query ?? "").trim();
        if (text === "") {
            root.providerSearchError = "Enter an anime title to search.";
            root.providerSearchResults = [];
            return;
        }
        if (providerSearchProc.running)
            return;
        root.providerSearchRequest += 1;
        providerSearchProc.requestId = root.providerSearchRequest;
        root.providerSearchQuery = text;
        root.providerSearchBusy = true;
        root.providerSearchError = "";
        root.providerSearchResults = [];
        providerSearchProc.replyText = "";
        providerSearchProc.errorText = "";
        providerSearchProc.command = [root.binary, "stream-search", text, "--json"];
        providerSearchProc.running = true;
    }

    function loadProviderEpisodes(show: var): void {
        const id = String(show?.id ?? "").trim();
        if (id === "") {
            root.providerEpisodesError = "The provider result has no stable id.";
            return;
        }
        if (providerEpisodesProc.running)
            return;
        root.providerEpisodesRequest += 1;
        providerEpisodesProc.requestId = root.providerEpisodesRequest;
        root.providerEpisodesBusy = true;
        root.providerEpisodesError = "";
        root.providerEpisodes = [];
        root.providerEpisodesTitle = show;
        providerEpisodesProc.replyText = "";
        providerEpisodesProc.errorText = "";
        providerEpisodesProc.command = [root.binary, "stream-episodes", id, "--json"];
        providerEpisodesProc.running = true;
    }

    function playProviderEpisode(showId: string, episodeId: string, title: string,
                                  dub: bool, quality: string, poster, switchCurrent,
                                  anilistId, anilistSeason, anilistTotal): void {
        const id = String(showId ?? "").trim();
        const ep = String(episodeId ?? "").trim();
        if (id === "" || ep === "") {
            root.streamError = "Select an exact anime episode first.";
            return;
        }
        // Clicking the episode that is already loaded is a resume, not a switch. While another
        // is on its way it means "stay here", which the player has to be told.
        if (root.nativeActive && !root.switchingInPlayer
                && String(root.nativeState?.show_id ?? "") === id
                && String(root.nativeState?.episode_id ?? "") === ep) {
            if (root.nativePaused)
                root.nativeControl("play");
            return;
        }
        if (root.streamBusy || providerPlayProc.running || root.nativeActive) {
            if (!Boolean(switchCurrent)) {
                root.streamError = "An anime stream is already playing; close it before starting another.";
                return;
            }
            const request = root._nativeLaunchPayload(id, ep, title, dub, quality, poster,
                anilistId, anilistSeason, anilistTotal);
            if (root._canSwitchInPlayer(request)) {
                // asked twice: starting the lookup over would only delay it
                if (String(root.switchRequest?.payload?.episodeId ?? "") !== ep)
                    root._switchInPlayer(request, false);
                return;
            }
            if ((root.nativePendingLaunch?.showId ?? "") === id
                    && (root.nativePendingLaunch?.episodeId ?? "") === ep) {
                root.streamError = "That episode is already queued.";
                return;
            }
            if (root.streamResolving && !root.nativeMprisPlayer) {
                root.streamError = "Wait for the current episode to finish opening.";
                return;
            }
            if (!root.nativeWorkerActive && !root.nativeMprisPlayer) {
                root.streamError = "Wait for the current episode to finish opening.";
                return;
            }
            root._restartForEpisode(request);
            return;
        }
        root.nativePendingLaunch = null;
        root._launchProviderEpisode(root._nativeLaunchPayload(id, ep, title, dub, quality, poster,
            anilistId, anilistSeason, anilistTotal));
    }

    /// Quit the running player, then open this episode in a new one
    function _restartForEpisode(payload: var): void {
        root._forgetSwitch();
        root.nativePendingLaunch = payload;
        root.streamError = "";
        root.streamMessage = "Switching episode…";
        root.streamResolving = true;
        const player = root.nativeMprisPlayer;
        if (player) {
            // MPRIS survives a shell reload even when the provider worker does not.
            // Quit the exact matched mpv and wait for that bus to disappear before
            // resolving the queued episode.
            if (player.canQuit !== false && typeof player.quit === "function")
                player.quit();
            else if (typeof player.stop === "function")
                player.stop();
        } else {
            // Use the exact owned socket: daemon discovery may lag player readiness.
            nativeStopProc.command = [root.binary, "stream-control", String(root.nativeControlPid), "stop", "--json"];
            nativeStopProc.running = true;
        }
        nativeStopWatchdog.restart();
        Qt.callLater(() => root.providerStreamRequested());
    }

    /// Plays or switches to the episode at `index` of the list the pill and card show (a stream
    /// or a library show). The card's episode list and the Syncplay window both call this.
    function launchEpisode(index: int): void {
        const saved = root.displayState;
        const episodes = Array.isArray(saved?.episodes) ? saved.episodes : [];
        // Another pick overtakes a change inside the player, but not a start
        if (index < 0 || index >= episodes.length
                || (root.streamResolving && !root.switchingInPlayer)
                || (root.streamBusy && !root.nativeActive))
            return;
        const episode = episodes[index];
        const episodeId = String(episode?.id ?? "");
        // In a Syncplay room fed by this worker, an episode the room already holds is a move
        // inside the room: the player stays open and everyone follows. Restarting the player
        // would drop out of the room and rejoin it.
        if (SyncplayService.mediatorOwned && SyncplayService.connected && saved?.local !== true) {
            const current = episodes.findIndex(e => String(e?.id ?? "") === String(saved?.episode_id ?? ""));
            const inRoom = Math.max(0, SyncplayService.playlistIndex) + (index - current);
            if (current >= 0 && index !== current && inRoom >= 0 && inRoom < SyncplayService.playlistItems.length) {
                SyncplayService.playlistPlay(inRoom);
                return;
            }
            // Not in the room yet (an earlier episode, or one past what the worker has fed in):
            // the worker adds it and moves the room, so the player stays open
            if (current >= 0 && index !== current && root.nativeActive && root.nativeControlPid > 0) {
                roomGotoProc.command = root._scriptMessage(["mediator-room-goto", episodeId]);
                roomGotoProc.running = true;
                return;
            }
        }
        if (saved?.local === true) {
            if (episodeId !== String(saved?.episode_id ?? "") && root.localPlaying)
                root.playLocalEpisode(episodeId);
            return;
        }
        const showId = String(saved?.show_id ?? "");
        const title = String(saved?.title ?? showId);
        const dub = Boolean(saved?.dub);
        const quality = String(saved?.quality ?? "best");
        const poster = String(saved?.poster ?? "");
        if (showId === "" || episodeId === "")
            return;
        if (episodeId === String(saved?.episode_id ?? "") && !root.switchingInPlayer) {
            if (!root.nativeActive)
                root.playProviderEpisode(showId, episodeId, title, dub, quality, poster);
            return;
        }
        if (root.streamBusy || root.nativeActive)
            root.switchNativeEpisode(showId, episodeId, title, dub, quality, poster);
        else
            root.playProviderEpisode(showId, episodeId, title, dub, quality, poster);
    }

    function switchNativeEpisode(showId: string, episodeId: string, title: string,
                                 dub: bool, quality: string, poster): void {
        root.playProviderEpisode(showId, episodeId, title, dub, quality, poster, true);
    }

    /// playerctl next/previous on a stream: move to the neighbouring episode of the saved list
    function stepNativeEpisode(dir: int): void {
        // In a Syncplay room mpv's own playlist holds one entry; the room's list is the one to move in
        if (SyncplayService.mediatorOwned && SyncplayService.connected) {
            const target = Math.max(0, SyncplayService.playlistIndex) + dir;
            if (target >= 0 && target < SyncplayService.playlistItems.length) {
                SyncplayService.playlistPlay(target);
                return;
            }
        }
        if (!root.nativeActive || !root.nativeHasState)
            return;
        const episodes = Array.isArray(root.nativeState.episodes) ? root.nativeState.episodes : [];
        const current = String(root.nativeState.episode_id ?? "");
        const index = episodes.findIndex(item => String(item?.id ?? "") === current);
        const target = episodes[index + dir];
        if (index < 0 || !target)
            return;
        root.switchNativeEpisode(String(root.nativeState.show_id), String(target.id),
            String(root.nativeState.title ?? ""), Boolean(root.nativeState.dub),
            String(root.nativeState.quality ?? "best"), String(root.nativeState.poster ?? ""));
    }

    function playRememberedNative(): void {
        if (!root.nativeHasState) {
            root.streamError = "No native anime episode has been saved yet.";
            return;
        }
        const state = root.nativeState;
        let episodeId = String(state.episode_id ?? "");
        // A finished episode should continue with the next one. The terminal
        // `stream-resume` already does this; keep the bar pill's play button in step
        // with it instead of replaying the episode that just ended.
        if (Boolean(state.watched)) {
            const episodes = Array.isArray(state.episodes) ? state.episodes : [];
            const index = episodes.findIndex(item => String(item?.id ?? "") === episodeId);
            if (index >= 0 && index + 1 < episodes.length)
                episodeId = String(episodes[index + 1]?.id ?? episodeId);
        }
        if (episodeId === "") {
            root.streamError = "No native anime episode has been saved yet.";
            return;
        }
        root.playProviderEpisode(String(state.show_id), episodeId,
            String(state.title ?? ""), Boolean(state.dub),
            String(state.quality ?? "best"), String(state.poster ?? ""));
    }

    function nativeControl(action: string, value): bool {
        const player = root.nativeMprisPlayer;
        if (player) {
            if (action === "toggle" && player.canTogglePlaying !== false
                    && typeof player.togglePlaying === "function") {
                player.togglePlaying();
                return true;
            }
            if (action === "pause" && typeof player.pause === "function") {
                player.pause();
                return true;
            }
            if (action === "play" && typeof player.play === "function") {
                player.play();
                return true;
            }
            if (action === "seek_to" && value !== null && value !== undefined) {
                player.position = Math.max(0, Number(value) || 0);
                return true;
            }
            if (action === "stop") {
                if (player.canQuit !== false && typeof player.quit === "function")
                    player.quit();
                else if (typeof player.stop === "function")
                    player.stop();
                return true;
            }
        }
        if (root.nativeControlPid <= 0) {
            root.streamError = "The Mediator player is not running.";
            return false;
        }
        if (nativeControlProc.running)
            return false;
        const command = [root.binary, "stream-control", String(root.nativeControlPid), action, "--json"];
        if (value !== null && value !== undefined)
            command.push("--value", String(value));
        nativeControlProc.command = command;
        nativeControlProc.running = true;
        return true;
    }

    function titleById(id: string): var {
        return root.titles.find(t => t.id === id) ?? null;
    }

    // ── What the library already holds, so the online pages can say so ──

    /// Lower-case words only, without a trailing "(2011)", so "Hunter x Hunter (2011)" meets "Hunter x Hunter"
    function normTitle(text: string): string {
        return String(text ?? "").toLowerCase().replace(/\(\s*(19|20)\d\d\s*\)/g, " ")
            .replace(/&/g, " and ").replace(/[^a-z0-9]+/g, " ").trim();
    }

    readonly property var ownedIndex: {
        const out = ({});
        for (const t of root.titles) {
            for (const name of [t.name, t.display]) {
                const key = root.normTitle(name);
                if (key !== "" && out[key] === undefined)
                    out[key] = t;
            }
        }
        return out;
    }

    /// The library title that goes by one of these names (and a year no more than one apart), or null
    function ownedFor(names: var, year: var): var {
        const y = Number(year ?? 0);
        for (const name of (Array.isArray(names) ? names : [names])) {
            const hit = root.ownedIndex[root.normTitle(name)];
            if (!hit)
                continue;
            const hy = Number(hit.year ?? 0);
            if (y > 0 && hy > 0 && Math.abs(y - hy) > 1)
                continue;
            return hit;
        }
        return null;
    }

    // ── Streamed titles, shaped like library titles so the carousel can show them ──

    function nextEpisodeOf(state: var): var {
        const episodes = Array.isArray(state?.episodes) ? state.episodes : [];
        const i = episodes.findIndex(e => String(e?.id ?? "") === String(state?.episode_id ?? ""));
        return i >= 0 && i + 1 < episodes.length ? episodes[i + 1] : null;
    }

    function _episodeTag(number: var): string {
        const n = String(number ?? "");
        return n === "" ? "" : (/^S\d+E\d+$/.test(n) ? n : "Ep " + n);
    }

    /// Start or resume a streamed title: the next episode once the last one was finished
    /// Take streamed shows off Continue watching (all their remembered episodes)
    function forgetStreams(showIds: var): void {
        const ids = (showIds || []).map(String).filter(x => x !== "");
        if (ids.length === 0)
            return;
        // Gone from the row right away; the helper confirms by the reload that follows
        root.streamHistory = (root.streamHistory || []).filter(h => !ids.includes(String(h?.show_id ?? "")));
        if (ids.includes(String(root.nativeState?.show_id ?? "")) && !root.nativeActive)
            root.nativeState = ({});
        forgetProc.command = [root.binary, "stream-forget", "--json"].concat(ids);
        forgetProc.running = true;
    }

    /// Take one card off the home Continue watching row: a streamed show or a library title
    function forgetResume(item: var): void {
        if (!item)
            return;
        root.saveContinueSnapshot((root.continueSnapshot || []).filter(entry => entry.id !== item.id));
        if (item.stream) {
            root.forgetStreams([String(item.stream.show_id ?? "")]);
            return;
        }
        forgetLocalProc.command = ["timeout", "15s", root.binary, "history", "--forget", String(item.id)];
        forgetLocalProc.running = true;
    }

    Process {
        id: forgetLocalProc
        onExited: root.recentChanged()
    }

    Process {
        id: forgetProc
        onExited: root.loadStreamHistory()
    }

    /**
     * One record per show, for "continue watching".
     *
     * An episode opened for a few seconds (a misclick, skipping ahead to find the right
     * one) is the newest record but not where the viewer is: it used to replace an episode
     * half-watched the day before. Such a brief, unfinished record only wins when the show
     * has nothing else. The row still sorts by the latest touch of the show.
     */
    readonly property real briefSeconds: 60

    function isBrief(s: var): bool {
        return !s?.watched && Number(s?.position ?? 0) < root.briefSeconds;
    }

    function streamShows(list: var, keep: var): var {
        const best = ({});
        const touched = ({});
        for (const s of (Array.isArray(list) ? list : [])) {
            const show = String(s?.show_id ?? "");
            if (show === "" || (keep && !keep(s)))
                continue;
            const at = Number(s.updated_at ?? 0);
            touched[show] = Math.max(touched[show] ?? 0, at);
            const cur = best[show];
            const better = !cur
                || (root.isBrief(cur) && !root.isBrief(s))
                || (root.isBrief(cur) === root.isBrief(s) && at > Number(cur.updated_at ?? 0));
            if (better)
                best[show] = s;
        }
        return Object.keys(best).sort((a, b) => touched[b] - touched[a]).map(k => best[k]);
    }

    function resumeStream(state: var): void {
        if (!state)
            return;
        if (String(state.show_id).startsWith("stremio:")) {
            StremioService.resume(state);
            return;
        }
        let episodeId = String(state.episode_id ?? "");
        if (state.watched) {
            const next = root.nextEpisodeOf(state);
            if (next)
                episodeId = String(next.id);
        }
        root.playProviderEpisode(String(state.show_id), episodeId,
            String(state.title ?? ""), Boolean(state.dub), String(state.quality ?? "best"),
            String(state.poster ?? ""), true, Number(state.anilist_id ?? 0),
            Number(state.season ?? 0), Number(state.total ?? 0));
    }

    readonly property var streamResumeRow: root.streamResumeItems(root.streamHistory)

    function streamResumeItems(history: var): var {
        const out = [];
        for (const s of root.streamShows(history)) {
            const show = String(s.show_id);
            const next = s.watched ? root.nextEpisodeOf(s) : null;
            if (s.watched && !next)
                continue;  // finished, and nothing after it
            const code = root._episodeTag(s.watched ? next.number : s.episode_number);
            out.push({
                "id": "stream:" + show, "name": String(s.title ?? ""), "display": String(s.title ?? ""),
                "poster": String(s.poster ?? ""), "lib": "stream", "source": "stream",
                "watched": 0, "total": 0, "last_played": Number(s.updated_at ?? 0),
                "next": { "reason": s.watched ? "next" : "resume", "code": code, "label": code,
                          "position": s.watched ? 0 : Number(s.position ?? 0), "duration": Number(s.duration ?? 0) },
                "stream": s
            });
        }
        return out;
    }

    /// Resume where you left off, or play the next episode. Leaves mpv running on its own.
    function continueTitle(id: string): void {
        root._playLibrary(id, "", root._localCommand("continue", [id, "--rewatch"]));
    }

    function playPath(id: string, path: string): void {
        root._playLibrary(id, path, root._localCommand("play", [id, "--path", path, "--resume"]));
    }

    /// A show plays as one series (the file, else Jellyfin, else a direct stream) on a worker the
    /// shell starts itself, so the episode changes inside the player. Everything else, movies and
    /// anime included, `fallback` plays from its files.
    function _playLibrary(id: string, path: string, fallback: var): void {
        if (playbackProc.running || seriesProc.running)
            return;
        root.playbackBusy = true;
        root.playbackMessage = "Starting playback…";
        root.playbackError = "";
        // a room is made of the files its members hold: keep to them
        if (root.watchTogether) {
            playbackProc.command = fallback;
            playbackProc.running = true;
            return;
        }
        seriesProc.fallback = fallback;
        seriesProc.command = ["timeout", "15s", root.binary, "series", id, "--json"].concat(path !== "" ? ["--path", path] : []);
        seriesProc.running = true;
    }

    Process {
        id: seriesProc
        property var fallback: []
        stdout: StdioCollector {
            onStreamFinished: {
                let target = null;
                try {
                    target = JSON.parse(text);
                } catch (e) {}
                if (!target?.ok) {
                    playbackProc.command = seriesProc.fallback;
                    playbackProc.running = true;
                    return;
                }
                root.playbackBusy = false;
                root.playbackMessage = "";
                root.playProviderEpisode(String(target.show_id), String(target.episode_id),
                    String(target.title ?? ""), false, "", String(target.poster ?? ""), true);
            }
        }
    }

    /// Mark one episode watched or unwatched, then reload what the detail view shows.
    function setWatched(id: string, code: string, watched: bool): void {
        root.mark([root.binary, watched ? "watched" : "unwatched", id, "--from", code, "--to", code]);
    }

    /// A movie has one file: mark the whole title.
    function setWatchedAll(id: string, watched: bool): void {
        root.mark([root.binary, watched ? "watched" : "unwatched", id]);
    }

    // Marks run one after another: a busy Process keeps only the newest command it is given,
    // so ticking three episodes quickly would lose the middle one.
    property var markQueue: []

    function mark(command: var): void {
        root.markQueue = root.markQueue.concat([command]);
        if (!markProc.running)
            root.nextMark();
    }

    function nextMark(): void {
        if (root.markQueue.length === 0)
            return;
        markProc.command = root.markQueue[0];
        root.markQueue = root.markQueue.slice(1);
        markProc.running = true;
    }

    // ── the live companion (mediator daemon) ──
    /// Windows that want live updates hold a reference; the socket closes when none does.
    property int holders: 0
    readonly property bool wanted: root.holders > 0
    property bool linked: false
    /// Every mpv mediator started: [{title, label, position, duration, paused, ...}]
    property var nowPlaying: []
    readonly property var now: root.nowPlaying.length > 0 ? root.nowPlaying[0] : null
    /// Background fetch of posters, summaries, banners and episode names
    property var enrich: ({ running: false, done: 0, total: 0, current: "", errors: 0 })
    readonly property string sockPath: `${Quickshell.env("XDG_RUNTIME_DIR")}/mediator-daemon.sock`
    property bool enrichRequested: false
    property bool refreshStale: false

    function retain(): void {
        root.holders++;
    }

    function release(): void {
        root.holders = Math.max(0, root.holders - 1);
    }

    /// Playback mediator started outside the shell (the CLI, another launcher) has no worker to hold
    /// the daemon connection: while the daemon's own MPRIS player exists, hold it so the pill and
    /// island learn about the session
    property bool mprisHold: false
    readonly property bool mediatorPlayerPresent: (MprisController.allPlayers ?? []).some(p => root._isMediatorMprisPlayer(p))
    onMediatorPlayerPresentChanged: {
        if (root.mediatorPlayerPresent && !root.mprisHold) {
            root.mprisHold = true;
            root.retain();
        } else if (!root.mediatorPlayerPresent && root.mprisHold) {
            root.mprisHold = false;
            root.release();
        }
    }

    function send(msg: var): void {
        if (!root.linked)
            return;
        sock.write(JSON.stringify(msg) + "\n");
        sock.flush();
    }

    /// pause/play/toggle, seek (+value seconds), seek_to, next, prev, stop, speed, volume
    function control(action: string, value: var): void {
        root.send({ cmd: "control", action: action, value: value });
    }

    /// Switch the running local/Jellyfin session to another episode of the same title
    function playLocalEpisode(path: string): void {
        root.send({ cmd: "control", action: "play_path", path: path, pid: Number(root.localSession?.pid ?? 0) });
    }

    /// scope: "missing" (what has no info yet), "all", or one title id
    /// `auto`: the app asked on its own (not a page that needs the lookup), so the "fetch
    /// missing posters automatically" setting can turn it off
    function startEnrich(scope: string, refresh: bool, auto: bool): void {
        root.send({ cmd: "enrich", scope: scope, refresh: refresh, auto: Boolean(auto) });
    }

    function stopEnrich(): void {
        root.send({ cmd: "enrich_stop" });
    }

    function _applyEvent(msg: var): void {
        if (msg.event === "now") {
            root.nowPlaying = msg.sessions;
            const live = root.nativeNow ?? root.nowPlaying.find(session => String(session?.title_id ?? "").startsWith("online/"));
            const ref = live?.native;
            if (ref && String(ref.episode_id ?? "") !== "") {
                // The daemon read this episode from the worker's own state file, so a reload now
                // sees it: compare ids, not paths.
                const key = `${ref.show_id}|${ref.episode_id}`;
                if (key !== root.nativeSeenPath) {
                    if (root.nativeSeenPath !== "")
                        nativeEpisodeReload.restart();
                    root.nativeSeenPath = key;
                }
            } else {
                // An older daemon without `native`: fall back to noticing the path change
                const path = String(live?.path ?? "");
                if (path !== "" && path !== root.nativeSeenPath) {
                    if (root.nativeSeenPath !== "")
                        nativeEpisodeReload.restart();
                    root.nativeSeenPath = path;
                }
            }
        } else if (msg.event === "step") {
            root.stepNativeEpisode(Number(msg.dir) < 0 ? -1 : 1);
        } else if (msg.event === "enrich") {
            root.enrich = msg;
        } else if (msg.event === "changed") {
            root.refresh();
            root.reloadDetail();
        } else if (msg.event === "info") {
            if (msg.id === root.detailId)
                root.reloadDetail();
        }
    }

    onWantedChanged: {
        if (root.wanted) {
            ensureProc.running = true;
            // Titles added since the shell started (a finished download) get their poster and info
            if (sock.connected && !root.enrich.running)
                root.startEnrich("missing", false, true);
        } else {
            retry.stop();
            sock.connected = false;
        }
    }

    Process {
        id: ensureProc
        command: [root.binary, "daemon", "start"]
        onExited: if (root.wanted) sock.connected = true
    }

    Socket {
        id: sock
        path: root.sockPath
        connected: false
        parser: SplitParser {
            onRead: line => {
                try {
                    root._applyEvent(JSON.parse(line));
                } catch (e) {}
            }
        }
        onConnectedChanged: {
            root.linked = sock.connected;
            if (sock.connected) {
                sock.write(JSON.stringify({ cmd: "subscribe" }) + "\n");
                sock.flush();
                // Once per shell session: fill in whatever has no info yet. Cheap when there is nothing to do.
                if (!root.enrichRequested) {
                    root.enrichRequested = true;
                    root.startEnrich("missing", false, true);
                }
            } else {
                root.nowPlaying = [];
                if (root.wanted)
                    retry.restart();
            }
        }
        // A failed connect never flips `connected`, so it has to be retried from here
        onError: if (root.wanted) retry.restart()
    }

    Timer {
        id: retry
        interval: 2000
        onTriggered: if (root.wanted && !root.linked) {
            sock.connected = false;
            ensureProc.running = true;
        }
    }

    Process {
        id: metaProc
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const r = JSON.parse(text);
                    if (r.id === root.detailId && r.meta && !r.meta.error && root.detail)
                        root.detail = Object.assign({}, root.detail, { meta: r.meta });
                } catch (e) {}
            }
        }
    }

    Process {
        id: listProc
        command: [root.binary, "list", "--json"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.titles = JSON.parse(text);
                    root.error = "";
                    root.loaded = true;
                } catch (e) {
                    root.error = text.trim() || "mediator list returned nothing";
                }
                root.loading = false;
            }
        }
        onExited: (code, status) => {
            if (code !== 0) {
                root.error = `mediator exited with ${code}`;
                root.loading = false;
            }
            if (root.refreshStale)
                root.refresh();
        }
    }

    Process {
        id: historyProc
        command: [root.binary, "history", "-n", "14", "--json"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.recent = JSON.parse(text);
                } catch (e) {
                    root.recent = [];
                }
            }
        }
    }

    Process {
        id: detailProc
        property string requestedId: ""
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(text);
                    if (d.id === root.detailId) {
                        root.detail = d;
                        // Nothing cached yet: ask the sources, the page fills in when they answer
                        if (!d.meta) {
                            metaProc.command = [root.binary, "meta", d.id];
                            metaProc.running = true;
                        }
                    }
                } catch (e) {
                    root.error = "could not read the episode list";
                }
            }
        }
        onExited: {
            // The page moved on, or something changed, while this one was reading
            if (root.detailStale || (root.detailId !== "" && root.detailId !== detailProc.requestedId))
                root.fetchDetail();
        }
    }

    Process {
        id: probeProc
        onExited: {
            const id = root.probingId;
            root.probingId = "";
            if (id !== "" && id === root.detailId)
                root.reloadDetail();
        }
    }

    Process {
        id: markProc
        onExited: {
            if (root.markQueue.length > 0) {
                root.nextMark();
                return;
            }
            root.reloadDetail();
            root.refresh();
        }
    }

    Process {
        id: settingsProc
        command: [root.binary, "config", "show", "--json"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.settings = JSON.parse(text);
                } catch (e) {
                    root.error = "could not read the settings";
                }
            }
        }
    }

    Process {
        id: saveProc
        property var done: null
        property var pendingPatch: ({})
        command: [root.binary, "config", "set", "--json"]
        stderr: StdioCollector {
            id: saveErr
        }
        onExited: (code, status) => {
            root.saveError = code === 0 ? "" : saveErr.text.trim().replace(/^mediator: /, "") || "could not save";
            const done = saveProc.done;
            saveProc.done = null;
            root.saving = false;
            if (done) {
                const error = root.saveError;
                Qt.callLater(() => done(code === 0, error));
            }
            if (code !== 0)
                return;
            root.loadSettings();
            const keys = Object.keys(saveProc.pendingPatch);
            if (keys.some(k => k.startsWith("jellyfin.")))
                root.testJellyfin();
            if (keys.some(k => k.startsWith("anilist.")))
                Qt.callLater(root.loadAniListStatus);
            root.refresh();
        }
    }

    Process {
        id: jellyfinProc
        command: [root.binary, "jellyfin", "status", "--json"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const r = JSON.parse(text);
                    root.jellyfinState = r.ok ? "ok" : "failed";
                    root.jellyfinMessage = r.ok ? `${r.server} ${r.version} · ${r.libraries.map(l => l.name).join(", ")}` : r.error;
                } catch (e) {
                    root.jellyfinState = "failed";
                    root.jellyfinMessage = "no answer from mediator";
                }
            }
        }
    }

    Process {
        id: anilistProc
        property string stdinPayload: ""
        property string replyText: ""
        property string errorText: ""
        stdinEnabled: false

        onRunningChanged: {
            if (!running)
                return;
            replyText = "";
            errorText = "";
            if (stdinPayload !== "") {
                write(stdinPayload + "\n");
                // Closing stdin makes `--token-stdin` finish reading. The payload is cleared
                // before the process can be inspected so it cannot appear in later commands.
                stdinPayload = "";
            }
            stdinEnabled = false;
        }

        stdout: StdioCollector {
            onStreamFinished: anilistProc.replyText = text
        }
        stderr: StdioCollector {
            onStreamFinished: anilistProc.errorText = text
        }
        onExited: (code, status) => {
            const finishedAction = root.anilistAction;
            root.anilistBusy = false;
            root._finishAniList(anilistProc.replyText, anilistProc.errorText, code);
            if (root.anilistAction === finishedAction)
                root.anilistAction = "";
        }
    }

    Process {
        id: playbackProc
        property string errorText: ""
        stderr: StdioCollector {
            onStreamFinished: playbackProc.errorText = text
        }
        onExited: (code, status) => {
            root.playbackBusy = false;
            if (code === 0) {
                root.playbackError = "";
                root.playbackMessage = "Playback finished.";
            } else {
                root.playbackMessage = "";
                root.playbackError = playbackProc.errorText.trim().replace(/^mediator:\s*/, "")
                    || `Playback could not start (exit ${code}).`;
            }
        }
    }

    Process {
        id: providerSearchProc
        property int requestId: 0
        property string replyText: ""
        property string errorText: ""
        stdout: StdioCollector {
            onStreamFinished: providerSearchProc.replyText = text
        }
        stderr: StdioCollector {
            onStreamFinished: providerSearchProc.errorText = text
        }
        onExited: (code, status) => {
            root.providerSearchBusy = false;
            if (requestId !== root.providerSearchRequest)
                return;
            let parsed = null;
            try {
                parsed = JSON.parse(String(replyText ?? "").trim());
            } catch (e) {}
            if (code !== 0 || !parsed?.ok) {
                root.providerSearchResults = [];
                root.providerSearchError = String(parsed?.error || errorText || "Provider search failed.")
                    .trim().replace(/^mediator:\s*/, "");
                return;
            }
            root.providerSearchResults = Array.isArray(parsed.results) ? parsed.results : [];
            if (root.providerSearchResults.length === 0)
                root.providerSearchError = "No anime matched that search.";
        }
    }

    Process {
        id: providerEpisodesProc
        property int requestId: 0
        property string replyText: ""
        property string errorText: ""
        stdout: StdioCollector {
            onStreamFinished: providerEpisodesProc.replyText = text
        }
        stderr: StdioCollector {
            onStreamFinished: providerEpisodesProc.errorText = text
        }
        onExited: (code, status) => {
            root.providerEpisodesBusy = false;
            if (requestId !== root.providerEpisodesRequest)
                return;
            let parsed = null;
            try {
                parsed = JSON.parse(String(replyText ?? "").trim());
            } catch (e) {}
            if (code !== 0 || !parsed?.ok) {
                root.providerEpisodes = [];
                root.providerEpisodesError = String(parsed?.error || errorText || "Could not load episodes.")
                    .trim().replace(/^mediator:\s*/, "");
                return;
            }
            root.providerEpisodes = Array.isArray(parsed.episodes) ? parsed.episodes : [];
            if (root.providerEpisodes.length === 0)
                root.providerEpisodesError = "No episodes are available for this anime.";
        }
    }

    Timer {
        id: nativeStopWatchdog
        interval: 8000
        onTriggered: {
            if (!root.nativePendingLaunch)
                return;
            root.nativePendingLaunch = null;
            root.streamResolving = false;
            root.streamError = "The player did not close. Close mpv, then try again.";
        }
    }

    Process {
        id: roomGotoProc
    }

    Timer {
        id: mprisStartFallback
        interval: 30000
        onTriggered: {
            if (root.nativeMprisPlayer && root.streamResolving && !root.nativePendingLaunch
                    && !providerPlayProc.hasStarted)
                root._streamStarted();
        }
    }

    Process {
        id: episodeGotoProc
        onExited: (code, status) => {
            if (code !== 0)
                root._switchUnanswered();
        }
    }

    Timer {
        id: switchAckTimer
        interval: 4000
        onTriggered: root._switchUnanswered()
    }

    Process {
        id: qualitySaveProc
        property string wanted: ""
        property string saving: ""
        function save(): void {
            saving = wanted;
            command = [root.binary, "config", "set", "streaming.quality", saving];
            running = true;
        }
        onExited: (code, status) => {
            if (qualitySaveProc.wanted !== qualitySaveProc.saving) {
                Qt.callLater(qualitySaveProc.save);
                return;
            }
            if (code !== 0)
                root._noteQuality(Translation.tr("Couldn't save the quality setting"));
            root.loadSettings();
        }
    }

    Process {
        id: qualityProc
        onExited: (code, status) => {
            if (code !== 0 && root.qualityPending !== "") {
                root._forgetQuality();
                root._noteQuality(Translation.tr("Applies the next time you press play"));
            }
        }
    }

    // A player started before this was added does not answer
    Timer {
        id: qualityAckTimer
        interval: 4000
        onTriggered: {
            root._forgetQuality();
            root._noteQuality(Translation.tr("Applies the next time you press play"));
        }
    }

    Timer {
        id: qualityTimer
        interval: 150000
        onTriggered: {
            root._forgetQuality();
            root._noteQuality(Translation.tr("Mediator gave no answer about the quality."));
        }
    }

    Timer {
        id: qualityNoteTimer
        interval: 8000
        onTriggered: root.qualityNote = ""
    }

    // Long: a slow source can take minutes to say no
    Timer {
        id: switchTimer
        interval: 360000
        onTriggered: {
            root._forgetSwitch();
            root.streamResolving = false;
            root.streamError = "Mediator gave no answer about the episode change.";
        }
    }

    Process {
        id: nativeStopProc
        stderr: StdioCollector { id: nativeStopError }
        onExited: (code, status) => {
            if (code !== 0 && root.nativePendingLaunch) {
                nativeStopWatchdog.stop();
                root.nativePendingLaunch = null;
                root.streamResolving = false;
                root.streamError = nativeStopError.text.trim() || "Could not close the current player. Try again.";
            }
        }
    }

    Process {
        id: nativeControlProc
        stdout: StdioCollector { id: nativeControlReply }
        onExited: (code, status) => {
            if (code !== 0) {
                let reply = null;
                try { reply = JSON.parse(nativeControlReply.text); } catch (e) {}
                root.streamError = reply?.error || "The native player is no longer available.";
            }
        }
    }

    Process {
        id: nativeStateProc
        property int requestGeneration: 0
        property string replyText: ""
        property string errorText: ""
        stdout: StdioCollector {
            onStreamFinished: nativeStateProc.replyText = text
        }
        stderr: StdioCollector {
            onStreamFinished: nativeStateProc.errorText = text
        }
        onExited: (code, status) => {
            root.nativeStateBusy = false;
            if (root.nativeStateReloadQueued) {
                root.nativeStateReloadQueued = false;
                Qt.callLater(root.loadNativeState);
            }
            if (requestGeneration !== root.nativeLaunchGeneration)
                return;
            let parsed = null;
            try {
                parsed = JSON.parse(String(replyText ?? "").trim());
            } catch (e) {}
            if (code !== 0 || !parsed?.ok) {
                root.nativeStateError = String(parsed?.error || errorText
                    || "Could not read saved anime playback.").trim().replace(/^mediator:\s*/, "");
                return;
            }
            root.nativeStateError = "";
            root.nativeState = parsed.state && typeof parsed.state === "object"
                ? parsed.state : ({});
        }
    }

    Process {
        id: imageCacheProc
        property var batch: []
        property string replyText: ""
        stdout: StdioCollector {
            onStreamFinished: imageCacheProc.replyText = text
        }
        stderr: StdioCollector { }
        onExited: (code, status) => {
            let parsed = null;
            try {
                parsed = JSON.parse(String(replyText ?? "").trim());
            } catch (e) {}
            if (parsed?.images && typeof parsed.images === "object")
                root.mergeCachedImages(parsed.images);
            imageCacheProc.batch = [];
            if (root.imageCachePending.length > 0)
                Qt.callLater(root._drainImageCache);
        }
    }

    Process {
        id: streamHistoryProc
        property string replyText: ""
        property string errorText: ""
        stdout: StdioCollector {
            onStreamFinished: streamHistoryProc.replyText = text
        }
        stderr: StdioCollector {
            onStreamFinished: streamHistoryProc.errorText = text
        }
        onExited: (code, status) => {
            root.streamHistoryBusy = false;
            let parsed = null;
            try {
                parsed = JSON.parse(String(replyText ?? "").trim());
            } catch (e) {}
            if (code === 0 && parsed?.ok) {
                root.streamHistory = Array.isArray(parsed.recent) ? parsed.recent : [];
                root.streamHistoryError = "";
            } else {
                root.streamHistory = [];
                root.streamHistoryError = String(parsed?.error || errorText
                    || "Could not read streaming history.").trim().replace(/^mediator:\s*/, "");
            }
            if (root.streamHistoryReloadQueued) {
                root.streamHistoryReloadQueued = false;
                Qt.callLater(root.loadStreamHistory);
            }
        }
    }

    Process {
        id: anilistWatchingProc
        property string replyText: ""
        property string errorText: ""
        stdout: StdioCollector {
            onStreamFinished: anilistWatchingProc.replyText = text
        }
        stderr: StdioCollector {
            onStreamFinished: anilistWatchingProc.errorText = text
        }
        onExited: (code, status) => {
            root.anilistWatchingBusy = false;
            let parsed = null;
            try {
                parsed = JSON.parse(String(replyText ?? "").trim());
            } catch (e) {}
            if (code === 0 && parsed?.ok) {
                root.anilistWatching = Array.isArray(parsed.entries) ? parsed.entries : [];
                root.anilistWatchingError = "";
            } else {
                root.anilistWatching = [];
                root.anilistWatchingError = String(parsed?.error || errorText
                    || "Could not read the AniList queue.").trim().replace(/^mediator:\s*/, "");
            }
        }
    }

    Process {
        id: providerPlayProc
        property bool hasStarted: false
        property int generation: 0
        property string errorText: ""
        property string replyError: ""
        stdout: SplitParser {
            onRead: line => {
                let parsed = null;
                try {
                    parsed = JSON.parse(String(line).trim());
                } catch (e) {}
                if (parsed?.error)
                    providerPlayProc.replyError = String(parsed.error);
                if (parsed?.switching !== undefined || parsed?.switched !== undefined
                        || parsed?.switch_failed !== undefined) {
                    root._switchReply(parsed);
                    return;
                }
                if (parsed?.video !== undefined) {
                    root.nativeVideoHeight = Number(parsed.video ?? 0);
                    root.nativeVideoDirect = parsed.direct !== false;
                    return;
                }
                if (parsed?.quality_switching !== undefined || parsed?.quality_switched !== undefined
                        || parsed?.quality_kept !== undefined || parsed?.quality_failed !== undefined) {
                    root._qualityReply(parsed);
                    return;
                }
                if (parsed?.progress && !providerPlayProc.hasStarted)
                    root.streamMessage = String(parsed.progress);
                if (parsed?.direct_failed)
                    root.directFailed = { "reason": String(parsed.reason ?? ""), "payload": root._lastLaunch };
                if (parsed?.started) {
                    root.cachedResumeEpisode = String(root._lastLaunch?.episodeId ?? "");
                    root.cachedResume = parsed.cached_resume === true;
                    // read even when the player was counted first: only this says who owns it
                    root.nativePlayerPid = Number(parsed.pid ?? 0);
                    root.workerSwitches = parsed.goto === true;
                    root.nativeWorkerActive = true;
                    if (!providerPlayProc.hasStarted)
                        root._streamStarted();
                }
            }
        }
        stderr: StdioCollector {
            onStreamFinished: providerPlayProc.errorText = text
        }
        onExited: (code, status) => {
            root.cachedResume = false;
            const detail = (providerPlayProc.errorText.trim()
                || providerPlayProc.replyError).replace(/^mediator:\s*/, "");
            const pending = root.nativePendingLaunch;
            const started = providerPlayProc.hasStarted;
            const waitingForMpris = pending && root.nativeMprisPlayer !== null;
            if (!waitingForMpris)
                nativeStopWatchdog.stop();
            root._forgetSwitch();
            root._forgetQuality();
            root.nativeVideoHeight = 0;
            root.nativeVideoDirect = true;
            mprisStartFallback.stop();
            root.workerSwitches = false;
            // the player closed: a question about changing its episode goes with it
            if (root.directFailed?.payload?.inPlayer)
                root.directFailed = null;
            root.nativePlayerPid = 0;
            root.nativeWorkerActive = false;
            root.nativeSeenPath = "";
            if (root.nativeDaemonHold) {
                root.nativeDaemonHold = false;
                root.release();
            }
            root.providerPendingShowId = "";
            root.providerPendingEpisodeId = "";
            if (pending) {
                root.streamBusy = true;
                root.streamResolving = true;
                if (!waitingForMpris) {
                    // The exact MPRIS player is gone, so the queued identity can be
                    // resolved now. If it is still present, _nativeMprisGone owns
                    // this handoff and the watchdog remains active.
                    root.nativePendingLaunch = null;
                    Qt.callLater(() => root._launchProviderEpisode(pending));
                }
                return;
            }
            root.streamBusy = false;
            root.streamResolving = false;
            root.loadNativeState();
            root.loadStreamHistory();
            if (root.anilistStatus?.configured)
                root.loadAniListWatching();
            if (code === 0 && started) {
                root.streamError = "";
                root.streamMessage = "Continue watching is ready.";
            } else if (root.directFailed) {
                // not an error: the banner asks whether a torrent should play instead
                root.streamError = "";
                root.streamMessage = "";
                root._announceFailed("", root._lastLaunch);
            } else {
                root.streamMessage = "";
                root.streamError = detail || `Could not start anime stream (exit ${code}).`;
                if (!started)
                    root._announceFailed(root.streamError, root._lastLaunch);
            }
        }
    }

    /**
     * If the shell reloads, the provider worker (and its IPC loop) can die while mpv
     * survives. MPRIS still knows the position, so persist it here instead of adding
     * another tracker. Normal playback keeps writing through the worker; this only
     * covers the adopted-player case. A player reading a library file is not one: its
     * position belongs to that file, not to the episode streamed last.
     */
    Process {
        id: nativeCheckpointProc
        stdout: StdioCollector { }
        stderr: StdioCollector { }
    }

    Timer {
        id: nativeCheckpointTimer
        interval: 10000
        repeat: true
        running: root.nativeActive && !root.nativeWorkerActive && root.localSession === null
            && root.nativeHasState && !root.streamResolving && root.nativeDuration > 0
        onTriggered: {
            if (nativeCheckpointProc.running)
                return;
            const state = root.nativeState;
            const showId = String(state?.show_id ?? "").trim();
            const episodeId = String(state?.episode_id ?? "").trim();
            if (showId === "" || episodeId === "")
                return;
            nativeCheckpointProc.command = [root.binary, "stream-checkpoint",
                showId, episodeId,
                "--position", String(root.nativePosition),
                "--duration", String(root.nativeDuration),
                "--json"];
            nativeCheckpointProc.running = true;
        }
    }

    Process {
        id: posterProc
        stderr: StdioCollector {
            id: posterErr
        }
        onExited: (code, status) => {
            root.posterBusy = false;
            if (code === 0) {
                root.posterVersion++;
                root.posterMessage = "Poster updated";
                root.refresh();
            } else {
                root.posterMessage = posterErr.text.trim().replace(/^mediator: /, "") || "Could not set the poster";
            }
        }
    }
}
