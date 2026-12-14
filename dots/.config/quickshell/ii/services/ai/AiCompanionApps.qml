pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import qs
import qs.services
import qs.modules.common

/**
 * The shell's own apps, reachable from the voice orb and from the assistant.
 *
 * The apps are not desktop entries: Music, Books, Mediator and the rest are QML
 * windows this shell owns, opened over its own IPC. `open()` is one table of them, so
 * "open my books", "show the calendar" and a model choosing `app_open` all take the
 * same route, and adding an app is one row rather than a new branch in three files.
 *
 * Nothing here takes a free-form IPC name: `open()` resolves a name against this
 * table first, so a window title the model read cannot become an IPC call. The few
 * commands with a range of their own (`music`, `phone`, `browser`) are the only ways
 * past the table, and each validates its arguments.
 */
Singleton {
    id: root

    // ── What can be opened ────────────────────────────────────────────────
    /**
     * `names` are what a person says; `target`/`openFn` are the IPC call.
     * `argFn` is the call that takes an argument instead (a tab, a path, a page);
     * `argKind` says how to read one:
     *   "tab"    the app's own tab id ("search", "library", ...)
     *   "path"   a file or folder, expanded against $HOME
     *   "query"  free text the app searches for
     *   "page"   a Settings page id
     *   "ref"    an app-specific reference (a surah, a poem slug)
     *   "none"   the app takes no argument
     */
    readonly property var catalogue: [
        { id: "music", names: ["music", "songs", "player", "tunes"], target: "music", openFn: "open",
          argFn: "open", argKind: "tab", note: "Music" },
        { id: "files", names: ["files", "file manager", "explorer", "folders"], target: "fileManager", openFn: "open",
          argFn: "open", argKind: "path", note: "File manager" },
        { id: "camera", names: ["camera", "webcam"], target: "camera", openFn: "open",
          argKind: "none", note: "Camera" },
        { id: "calendar", names: ["calendar", "agenda", "schedule"], special: "calendar",
          argKind: "none", note: "Calendar" },
        { id: "mediator", names: ["mediator", "movies", "shows", "series", "watch"], target: "mediator", openFn: "open",
          argFn: "open", argKind: "tab", note: "Mediator" },
        { id: "books", names: ["books", "library", "reading", "reader"], target: "books", openFn: "open",
          special: "books", argKind: "query", note: "Books" },
        { id: "notes", names: ["notes", "notebook", "journal"], target: "notes", openFn: "open",
          argKind: "none", note: "Notes" },
        { id: "anki", names: ["anki", "flashcards", "cards"], target: "anki", openFn: "open",
          argFn: "open", argKind: "ref", note: "Anki" },
        { id: "youtube", names: ["youtube", "videos"], target: "youtube", openFn: "open",
          argFn: "search", urlFn: "play", argKind: "query", note: "YouTube" },
        { id: "wikipedia", names: ["wikipedia", "wiki"], target: "wikipedia", openFn: "open",
          argFn: "search", argKind: "query", note: "Wikipedia" },
        { id: "settings", names: ["settings", "preferences"], target: "settings", openFn: "open",
          argFn: "openPage", argKind: "page", note: "Settings" },
        { id: "torrents", names: ["torrents", "bittorrent"], target: "torrents", openFn: "open",
          argFn: "open", argKind: "tab", note: "Torrents" },
        { id: "downloads", names: ["downloads", "downloader"], target: "downloads", openFn: "open",
          argFn: "open", argKind: "tab", note: "Downloads" },
        { id: "health", names: ["health", "wellness"], target: "health", openFn: "open",
          argFn: "openTab", argKind: "tab", note: "Health" },
        { id: "usage", names: ["usage", "screen time", "stats"], target: "usage", openFn: "open",
          argFn: "openTab", argKind: "tab", note: "Usage" },
        { id: "clock", names: ["clock", "alarms", "world clock"], target: "clock", openFn: "open",
          argFn: "openTab", argKind: "tab", note: "Clock" },
        { id: "weather", names: ["weather", "forecast"], target: "weatherApp", openFn: "open",
          argFn: "openPage", argKind: "tab", note: "Weather" },
        { id: "audioPlayer", names: ["audio player", "local music"], target: "audioPlayer", openFn: "open",
          argFn: "open", argKind: "path", note: "Audio player" },
        { id: "gallery", names: ["gallery", "images", "photos", "image viewer"], target: "gallery", openFn: "open",
          argFn: "openPath", argKind: "path", note: "Gallery" },
        { id: "packages", names: ["packages", "software"], target: "packages", openFn: "open",
          argFn: "open", argKind: "tab", note: "Packages" },
        { id: "monitor", names: ["monitor", "system monitor", "resources"], target: "monitor", openFn: "open",
          argFn: "open", argKind: "tab", note: "System monitor" },
        { id: "mixer", names: ["mixer", "volume mixer"], target: "mixer", openFn: "open",
          argFn: "open", argKind: "tab", note: "Volume mixer" },
        { id: "soundscapes", names: ["soundscapes", "ambient", "noise"], target: "soundscapes", openFn: "open",
          argFn: "open", argKind: "tab", note: "Soundscapes" },
        { id: "modes", names: ["modes", "routines"], target: "modes", openFn: "open",
          argKind: "none", note: "Modes" },
        { id: "panadoro", names: ["panadoro", "habits", "pomodoro"], target: "panadoro", openFn: "open",
          argFn: "open", argKind: "tab", note: "Panadoro" },
        { id: "quran", names: ["quran", "mushaf"], target: "quran", openFn: "open",
          argFn: "goto", argKind: "ref", note: "Quran" },
        { id: "diwan", names: ["diwan", "poetry"], target: "diwan", openFn: "open",
          argFn: "search", argKind: "query", note: "Diwan" },
        { id: "syncplay", names: ["syncplay", "watch together"], target: "syncplay", openFn: "open",
          argKind: "none", note: "Syncplay" },
        { id: "quickshare", names: ["quickshare", "share files"], target: "quickshare", openFn: "open",
          argKind: "none", note: "QuickShare" },
        { id: "easyeffects", names: ["easyeffects", "audio effects"], target: "easyeffects", openFn: "open",
          argFn: "openTab", argKind: "tab", note: "Audio effects" },
        { id: "games", names: ["games", "game center"], target: "gamecenter", openFn: "open",
          argKind: "none", note: "Games" }
    ]

    readonly property var ids: root.catalogue.map(item => item.id)

    /** The catalogue row a name refers to, or null. */
    function resolve(name): var {
        const want = String(name ?? "").toLowerCase().replace(/^the\s+/, "").trim();
        if (want.length === 0)
            return null;
        for (const item of root.catalogue) {
            if (item.id === want || item.names.indexOf(want) >= 0)
                return item;
        }
        // "the music app", "my books": a contained whole word is enough.
        for (const item of root.catalogue) {
            if (item.names.some(name => name.length > 2 && (want === name || want.startsWith(name + " ")
                    || want.endsWith(" " + name) || want.indexOf(" " + name + " ") >= 0)))
                return item;
        }
        return null;
    }

    function expandPath(path: string): string {
        const text = String(path ?? "").trim();
        if (text === "~")
            return FileUtils.trimFileProtocol(Directories.home);
        if (text.startsWith("~/"))
            return FileUtils.trimFileProtocol(Directories.home) + text.slice(1);
        return text;
    }

    /** One IPC call into the shell's own app. Arguments are passed as one argv item, never a shell. */
    function call(target: string, fn: string, arg = ""): void {
        const argv = ["qs", "-p", Quickshell.shellPath(""), "ipc", "call", String(target), String(fn)];
        if (String(arg ?? "").length > 0)
            argv.push(String(arg));
        Quickshell.execDetached(argv);
    }

    // ── Desktop applications ─────────────────────────────────────────────────
    /** The installed application whose name or desktop id best matches, or null. */
    function desktopApp(query): var {
        const wanted = String(query ?? "").toLowerCase().trim();
        if (wanted.length < 2)
            return null;
        const apps = Array.from(DesktopEntries.applications.values).filter(entry => entry && !entry.noDisplay);
        const rank = entry => {
            const name = String(entry.name ?? "").toLowerCase();
            const id = String(entry.id ?? "").toLowerCase().replace(/\.desktop$/, "");
            if (name === wanted || id === wanted) return 0;
            if (name.startsWith(wanted) || id.startsWith(wanted)) return 1;
            if (name.includes(wanted)) return 2;
            return 9;
        };
        const hit = apps.map(entry => ({entry: entry, rank: rank(entry)})).filter(item => item.rank < 9)
            .sort((a, b) => a.rank - b.rank || String(a.entry.name).length - String(b.entry.name).length)[0];
        return hit ? hit.entry : null;
    }

    /** Launches an installed desktop application. Not one of the shell's own apps. */
    function launch(query): var {
        const entry = root.desktopApp(query);
        if (!entry)
            return { ok: false, note: "no app called " + root.short(query, 30) };
        entry.execute();
        return { ok: true, note: "Opened " + String(entry.name ?? query) };
    }

    // ── Opening ─────────────────────────────────────────────────────────────
    /**
     * Opens one of the shell's apps. `arg` is read by `argKind`: a tab, a path, a
     * search query, a Settings page, or an app-specific reference. With no argument
     * the app opens where it was. Returns { ok, note }.
     */
    function open(name, arg = ""): var {
        const entry = root.resolve(name);
        if (entry === null)
            return { ok: false, note: "no app called " + root.short(name) };
        const value = String(arg ?? "").trim();
        switch (entry.special) {
        case "calendar":
            return root.calendar(value);
        case "books":
            return root.books(value);
        }
        if (value.length > 0) {
            if (entry.urlFn && root.looksLikeUrl(value))
                root.call(entry.target, entry.urlFn, value);
            else if (entry.argFn)
                root.call(entry.target, entry.argFn, entry.argKind === "path" ? root.expandPath(value) : value);
            else
                root.call(entry.target, entry.openFn);
        } else {
            root.call(entry.target, entry.openFn);
        }
        return { ok: true, note: root.openedNote(entry, value) };
    }

    function openedNote(entry, value): string {
        const where = String(value ?? "").length > 0 ? " on " + root.short(value, 40) : "";
        return "Opened " + entry.note + where;
    }

    /** "open the calendar" shows the calendar panel; "calendar next" answers without opening it. */
    function calendar(mode = ""): var {
        const what = String(mode).toLowerCase();
        if (what === "next" || what === "what's next" || what === "whats next")
            return { ok: true, note: root.nextEventLine() || "Nothing on the calendar." };
        GlobalStates.openSearchPanel("calendar");
        return { ok: true, note: "Opened the calendar" };
    }

    /** The library, continued where it was left, or opened on a title. */
    function books(query = ""): var {
        const wanted = String(query ?? "").toLowerCase().replace(/^the\s+/, "").trim();
        // Books scans on open, so a spoken title usually arrives before the list exists.
        // Ask for a scan and finish the request when it lands, instead of searching [].
        if (BooksService.loading || (BooksService.books ?? []).length === 0) {
            root.pendingBook = { query: wanted, until: Date.now() + 12000 };
            if (!BooksService.loading)
                BooksService.refresh();
            bookWait.restart();
            return { ok: true, note: wanted.length === 0 ? "Opening Books" : "Looking through your library" };
        }
        return root.openBook(wanted);
    }

    /** Picks a book from the scan that is already in memory. */
    function openBook(wanted): var {
        const all = Array.from(BooksService.books ?? []);
        const started = all.filter(book => book.page !== null && book.page !== undefined)
            .sort((a, b) => Number(b.lastRead ?? 0) - Number(a.lastRead ?? 0));
        const pick = wanted.length === 0
            ? started[0] ?? null
            : all.find(book => `${book.title ?? ""} ${book.author ?? ""}`.toLowerCase().includes(wanted)) ?? null;
        if (pick !== null) {
            BooksService.open(pick);
            return { ok: true, note: "Opened " + root.short(pick.title, 60) + (wanted.length === 0 ? " where you left it" : "") };
        }
        root.call("books", "open");
        return { ok: true, note: wanted.length === 0 ? "Opened Books" : "Opened Books; no title matched " + root.short(wanted, 40) };
    }

    property var pendingBook: null
    property Connections booksWatch: Connections {
        target: BooksService
        function onBooksChanged() { root.drainPendingBook() }
    }
    Timer {
        id: bookWait
        interval: 12000
        onTriggered: root.drainPendingBook()
    }
    function drainPendingBook(): void {
        const pending = root.pendingBook;
        if (pending === null)
            return;
        root.pendingBook = null;
        bookWait.stop();
        root.setNote(root.openBook(pending.query).note);
    }

    // ── Music ────────────────────────────────────────────────────────────────
    property var pendingPlay: null

    /**
     * `play <query>` opens Music, searches, and plays the first song when the results
     * land. `search` only shows them. `next`/`previous`/`toggle` go straight to the
     * player, whether or not the window is open.
     */
    function music(mode, query = ""): var {
        const what = String(mode ?? "").toLowerCase();
        if (what === "next") { MusicService.next(); return { ok: true, note: "Next track" }; }
        if (what === "previous" || what === "prev") { MusicService.prev(); return { ok: true, note: "Previous track" }; }
        if (what === "toggle" || what === "pause" || what === "play_pause")
            { MusicService.toggle(); return { ok: true, note: "Toggled playback" }; }
        if (what === "open")
            return root.open("music", String(query ?? "").trim());
        const text = String(query ?? "").trim();
        if (what === "play" || what === "search") {
            if (text.length === 0)
                return { ok: false, note: "Which song?" };
            root.call("music", "open", "search");
            root.pendingPlay = what === "play" ? { query: text, until: Date.now() + 15000 } : null;
            MusicService.search(text, "songs");
            // A search asked before comes back at once, before anything can signal it.
            if (!MusicService.searching)
                root.playPending();
            return { ok: true, note: (what === "play" ? "Playing " : "Searching music for ") + root.short(text, 50) };
        }
        return root.open("music", what);
    }

    // The search results are a separate process from the player, so the play waits for them.
    property Connections musicWatch: Connections {
        target: MusicService
        function onSearchItemsChanged() { root.playPending(); }
    }

    function playPending(): void {
        const pending = root.pendingPlay;
        if (pending === null || Date.now() > pending.until)
            return;
        if (String(MusicService.searchQuery ?? "").toLowerCase() !== String(pending.query).toLowerCase())
            return;
        const song = Array.from(MusicService.searchItems ?? []).find(item => item && item.kind === "song");
        root.pendingPlay = null;
        if (!song) {
            root.setNote("No song matched " + root.short(pending.query, 40));
            return;
        }
        MusicService.playOne(song);
        root.setNote("Playing " + root.short(song.title ?? pending.query, 60));
    }
    property string lastNote: ""
    property double lastNoteAt: 0

    function setNote(text): void {
        root.lastNote = String(text ?? "");
        root.lastNoteAt = Date.now();
    }

    /** Something an action finished after its turn answered, so the next turn can say it happened. */
    function recentNote(): string {
        return root.lastNote.length > 0 && Date.now() - root.lastNoteAt < 120000 ? root.lastNote : "";
    }

    // ── What the player did after the handoff ────────────────────────────────
    // "Streaming X" only means Mediator was asked. Whether it opened is known seconds later.
    signal playbackSettled(bool ok, string note)
    property string watchedPlayback: ""
    property string watchedLocalId: ""
    function watchPlayback(label, localId = ""): void {
        root.watchedPlayback = String(label);
        root.watchedLocalId = String(localId);
        root.playbackWait.restart();
    }
    function settlePlayback(ok, problem): void {
        const label = root.watchedPlayback;
        if (label.length === 0)
            return;
        root.watchedPlayback = "";
        root.watchedLocalId = "";
        root.playbackWait.stop();
        const note = ok ? label + " started playing"
            : "Mediator could not play " + label + ": " + root.short(problem, 160);
        root.setNote(note);
        root.playbackSettled(ok, note);
    }
    // A local file reports nothing until the player closes, so silence just ends the watch.
    property Timer playbackWait: Timer {
        interval: 120000
        onTriggered: {
            root.watchedPlayback = "";
            root.watchedLocalId = "";
        }
    }
    property Connections playbackWatch: Connections {
        target: MediatorService
        function onProviderStreamStarted() {
            if (root.watchedLocalId === "")
                root.settlePlayback(true, "");
        }
        function onLocalSessionChanged() {
            if (root.watchedLocalId !== "" && root.watchedLocalId === String(MediatorService.localSession?.title_id ?? ""))
                root.settlePlayback(true, "");
        }
        function onStreamErrorChanged() {
            if (root.watchedLocalId === "" && MediatorService.streamError !== "")
                root.settlePlayback(false, MediatorService.streamError);
        }
        function onPlaybackErrorChanged() {
            if (root.watchedLocalId !== "" && MediatorService.playbackError !== "")
                root.settlePlayback(false, MediatorService.playbackError);
        }
        function onDirectFailedChanged() {
            if (root.watchedLocalId === "" && MediatorService.directFailed)
                root.settlePlayback(false, "the direct stream failed, and Mediator is asking on screen whether to try a torrent");
        }
    }

    // ── Mediator ─────────────────────────────────────────────────────────────
    readonly property var mediatorTabs: ["all", "anime", "shows", "movies", "streaming", "stremio",
        "watch-later", "new-episodes", "settings"]

    function mediatorTab(tab): var {
        const key = String(tab ?? "").trim().toLowerCase().replace(/^(watch later|new episodes)$/, value => value.replace(" ", "-"));
        if (!root.mediatorTabs.includes(key))
            return { ok: false, note: "Unknown Mediator tab" };
        if (key === "new-episodes" && MediatorService.newEpisodeReleases.length === 0) {
            MediatorService.refreshNewEpisodes();
            return { ok: false, note: MediatorService.releasesBusy ? "Checking for newly released episodes" : "There are no new episodes" };
        }
        GlobalStates.openMediatorApp(key === "streaming" ? "stream" : key);
        return { ok: true, note: "Opened Mediator " + key.replace("-", " ") };
    }

    function mediatorRead(view): var {
        if (view === "watch-later") {
            if (!MediatorService.watchLaterReady)
                return { ok: false, note: MediatorService.watchLaterError || "Watch Later is loading" };
            const items = MediatorService.watchLater.slice(0, 20).map(item => ({ name: item.name, source: item.kind }));
            return { ok: true, note: items.length ? items.map(item => item.name).slice(0, 5).join(", ")
                : "Watch Later is empty", data: { total: MediatorService.watchLater.length, items: items } };
        }
        if (view === "continue") {
            const items = root.mediatorResumeItems().slice(0, 10).map(item => ({
                name: item.name, episode: item.next?.code, position: item.next?.position
            }));
            return { ok: true, note: items.length ? items.map(item => item.name).slice(0, 5).join(", ")
                : "No titles to continue", data: items };
        }
        if (view === "settings") {
            const settings = MediatorService.settings;
            if (!settings?.playback) {
                MediatorService.loadSettings();
                return { ok: false, note: "Mediator settings are loading" };
            }
            return { ok: true, note: "Read Mediator settings", data: {
                playback: settings.playback, streaming: settings.streaming,
                addons: settings.addons, watch_together: MediatorService.watchTogether
            } };
        }
        const active = MediatorService.nativeActive;
        const state = active ? MediatorService.displayState : null;
        const data = { active: active, starting: MediatorService.streamBusy || (!active && MediatorService.playbackBusy),
            title: state?.title || "", episode: state?.episode_number || "",
            paused: active && MediatorService.nativePaused, buffering: active && MediatorService.nativeBuffering,
            position: active ? Math.floor(MediatorService.nativePosition) : 0 };
        return { ok: true, note: data.starting ? "Mediator is starting playback"
            : !active ? "Mediator is idle" : (data.paused ? "Paused: " : "Playing: ") + (data.title || "Mediator")
                + (data.episode ? " " + data.episode : ""),
            data: data };
    }

    function mediatorReadDetails(view, done): void {
        if (!["downloads", "addons"].includes(view)) {
            root.callDone(done, root.mediatorRead(view));
            return;
        }
        if (mediatorReadProc.running || mediatorReadProc.job) {
            root.callDone(done, { ok: false, note: "Mediator is already answering a request" });
            return;
        }
        mediatorReadProc.job = { view: view, done: done };
        mediatorReadProc.command = view === "downloads"
            ? ["python3", "-I", DownloadsService.script, "list"]
            : [MediatorService.binary, "sources", "--no-test", "--json"];
        mediatorReadProc.running = true;
    }

    Process {
        id: mediatorReadProc
        property var job: null
        stdout: StdioCollector { id: mediatorReadReply; waitForEnd: true }
        onExited: {
            const job = mediatorReadProc.job;
            mediatorReadProc.job = null;
            let reply = null;
            try { reply = JSON.parse(mediatorReadReply.text); } catch (error) {}
            if (job.view === "downloads" && Array.isArray(reply?.jobs)) {
                const jobs = reply.jobs.filter(item => /^(anime:|stremio-hls:)/.test(String(item.tag ?? "")));
                const list = jobs.slice(0, 25).map(item => ({ title: item.title, state: item.status, percent: item.percent }));
                root.callDone(job.done, { ok: true, note: jobs.length + " Mediator jobs in Downloads",
                    data: { total: jobs.length, jobs: list } });
            } else if (job.view === "addons" && Array.isArray(reply?.sources)) {
                const items = reply.sources.filter(item => ["bundled", "yours"].includes(item.from))
                    .map(item => ({ name: item.name, enabled: item.enabled, status: item.state }));
                root.callDone(job.done, { ok: true, note: items.length + " Mediator add-ons", data: items });
            } else {
                root.callDone(job.done, { ok: false, note: "Could not read Mediator " + job.view });
            }
        }
    }

    function mediatorResumeItems(): var {
        const local = Array.from(MediatorService.recent ?? []).filter(t => t.next && t.watched < t.total);
        return local.concat(MediatorService.streamResumeRow ?? [])
            .sort((a, b) => Number(b.last_played ?? 0) - Number(a.last_played ?? 0))
            .filter((t, index, all) => all.findIndex(item => MediatorService.normTitle(item.name) === MediatorService.normTitle(t.name)) === index);
    }

    function mediatorPlayback(action, seconds = 0): var {
        if (action === "resume" && !MediatorService.nativeActive && !MediatorService.streamBusy && !MediatorService.playbackBusy) {
            const latest = root.mediatorResumeItems()[0];
            if (!latest)
                return { ok: false, note: "No saved episode or movie to continue" };
            if (latest.stream)
                MediatorService.resumeStream(latest.stream);
            else
                MediatorService.continueTitle(String(latest.id));
            return { ok: true, note: "Starting " + latest.name };
        }
        if (!MediatorService.nativeActive)
            return { ok: false, note: "Mediator has no active player" };
        if (action === "next" || action === "previous") {
            const state = MediatorService.displayState;
            const episodes = Array.isArray(state?.episodes) ? state.episodes : [];
            const index = episodes.findIndex(item => String(item.id) === String(state.episode_id));
            const target = index + (action === "next" ? 1 : -1);
            if (index < 0 || !episodes[target] || MediatorService.streamBusy)
                return { ok: false, note: "No " + action + " episode is available right now" };
            MediatorService.launchEpisode(target);
            return { ok: true, note: "Switching to the " + action + " episode" };
        }
        if (action === "seek" && Number.isFinite(seconds)) {
            const duration = Number(MediatorService.nativeDuration);
            if (duration <= 0 || MediatorService.nativeBuffering)
                return { ok: false, note: "Mediator cannot seek while playback is loading" };
            const position = Math.max(0, Math.min(duration, Number(MediatorService.nativePosition) + seconds));
            return MediatorService.nativeControl("seek_to", position)
                ? { ok: true, note: "Requested seek to " + Math.floor(position) + " seconds" }
                : { ok: false, note: "Mediator's player is unavailable or busy" };
        }
        const control = { resume: "play", pause: "pause", stop: "stop" }[action];
        if (!control)
            return { ok: false, note: "Unknown Mediator playback action" };
        return MediatorService.nativeControl(control)
            ? { ok: true, note: "Requested " + action + " in Mediator" }
            : { ok: false, note: "Mediator's player is unavailable or busy" };
    }

    function mediatorPlayingTitle(): var {
        const state = MediatorService.displayState;
        if (!MediatorService.nativeActive || MediatorService.streamResolving || MediatorService.switchingInPlayer
                || MediatorService.directFailed || !state?.show_id)
            return null;
        let entry;
        if (state.local) {
            entry = MediatorService.watchLaterEntry("local", MediatorService.titleById(String(state.show_id))
                ?? { id: state.show_id, name: state.title, poster: state.poster });
        } else {
            const stream = String(state.show_id).match(/^stremio:(series|movie):([^:]+)$/);
            entry = stream ? MediatorService.watchLaterEntry("stremio",
                { id: stream[2], type: stream[1], name: state.title, poster: state.poster })
                : MediatorService.watchLaterEntry("anime", { id: state.anilist_id, title: state.title,
                    poster: state.poster, episodes: state.total, format: Number(state.season) === 0 ? "MOVIE" : "TV" });
        }
        return entry ? { entry: entry, state: state, localPath: state.local ? MediatorService.localSession?.path : null } : null;
    }

    function mediatorSaveCurrent(done): var {
        const context = MediatorService.companionPage ?? root.mediatorPlayingTitle();
        if (!context)
            return { ok: false, note: "Open a title in Mediator or start playing it, then say “save this show.”" };
        return root.finishWatchLater(context.entry, true, done);
    }

    function mediatorDownloadNext(done): var {
        const page = MediatorService.companionPage;
        const playing = root.mediatorPlayingTitle();
        const sameTitle = page && playing && (page.entry.key === playing.entry.key
            || (page.entry.kind === "anime" && playing.entry.kind === "anime" && page.showId
                && page.showId === String(playing.state.show_id)));
        if (page && playing && !sameTitle)
            return { ok: false, note: "You’re viewing " + page.entry.name + " and playing " + playing.entry.name
                + ". Say which title and episode to download." };
        const context = sameTitle ? Object.assign({}, page, { state: playing.state, localPath: playing.localPath })
            : page ?? playing;
        if (!context)
            return { ok: false, note: "Open a show in Mediator or start playing an episode first." };
        const entry = context.entry;
        if (entry.card.type === "movie" || entry.card.format === "MOVIE" || context.state?.movie)
            return { ok: false, note: entry.name + " is a movie." };
        if (entry.kind === "anime") {
            const state = context.state;
            const target = state && MediatorService.nextEpisodeOf(state);
            if (!target?.id || !state?.show_id)
                return { ok: false, note: state ? "No next episode of " + entry.name + " is available."
                    : "Start an episode of " + entry.name + ", or say which episode to download." };
            root.queueAnimeDownload(root.animeDownloadPayload(state.show_id, entry.name, [target],
                state.episodes.length, state.dub === true, state.quality), entry.name + " episode " + target.number, done);
            return { ok: true, note: "Checking the next episode of " + entry.name };
        }
        if (entry.kind === "local") {
            const detail = context.detail?.id === entry.card.id ? context.detail : MediatorService.detail;
            if (detail?.id === entry.card.id && Array.isArray(detail.entries))
                return root.downloadNextLocal(context, detail, done);
            return root.readNextEpisode(["show", entry.card.id, "--all", "--json"], context, done,
                reply => root.downloadNextLocal(context, reply, done));
        }
        if (!context.state?.episode_id)
            return { ok: false, note: "Start an episode of " + entry.name + ", or say which episode to download." };
        if (Array.isArray(context.videos) && context.videos.length)
            return root.downloadNextStremio(context.videos, entry.card, context.state.episode_id, [], done);
        return root.readNextEpisode(["stremio", "meta", "series", entry.card.id], context, done,
            reply => reply.id === entry.card.id
                ? root.downloadNextStremio(reply.videos, entry.card, context.state.episode_id, [], done)
                : { ok: false, note: "Could not verify the episode list for " + entry.name });
    }

    function downloadNextLocal(context, detail, done): var {
        const entry = context.entry;
        if (detail.id !== entry.card.id || !Array.isArray(detail.entries))
            return { ok: false, note: "Could not read the library episodes for " + entry.name };
        if (detail.lib === "movies" || detail.episodes === 0)
            return { ok: false, note: entry.name + " is a movie." };
        const episodes = detail.entries.filter(item => item.kind === "episode");
        const current = context.localPath
            ? episodes.find(item => item.path === context.localPath)
            : episodes.filter(item => item.progress?.watched || Number(item.progress?.position ?? 0) > 0)
                .sort((a, b) => Number(b.progress?.updated ?? 0) - Number(a.progress?.updated ?? 0))[0];
        if (!current?.episode)
            return { ok: false, note: "Play an episode of " + entry.name + ", or say which episode to download." };
        const season = Number(current.season ?? 1);
        const number = Number(current.episode_end || current.episode);
        if (episodes.some(item => Number(item.season ?? 1) === season && Number(item.episode) <= number + 1
                && Number(item.episode_end || item.episode) >= number + 1))
            return { ok: false, note: entry.name + " S" + root.two(season) + "E" + root.two(number + 1) + " is already in your library." };
        const imdb = [detail.info?.imdb_id, detail.info?.imdb, detail.info?.imdbId, detail.meta?.imdb_id,
            detail.meta?.imdb, detail.meta?.imdbId, detail.imdb_id].find(id => /^tt\d+$/.test(String(id)));
        if (!imdb)
            return { ok: false, note: "I can’t verify the next episode from the library page. Open its streaming title, or say which episode to download." };
        const card = { id: imdb, type: "series", name: detail.name || entry.name, year: detail.year };
        const episodeId = imdb + ":" + season + ":" + number;
        return root.readNextEpisode(["stremio", "meta", "series", imdb], context, done,
            reply => reply.id === imdb ? root.downloadNextStremio(reply.videos, card, episodeId, episodes, done)
                : { ok: false, note: "Could not verify the episode list for " + entry.name });
    }

    function downloadNextStremio(videos, card, currentId, libraryEpisodes, done): var {
        const episodes = (Array.isArray(videos) ? videos : []).filter(item => item.id && Number(item.season) > 0 && Number(item.episode) > 0)
            .sort((a, b) => Number(a.season) - Number(b.season) || Number(a.episode) - Number(b.episode));
        const index = episodes.findIndex(item => String(item.id) === String(currentId));
        if (index < 0)
            return { ok: false, note: "I couldn’t match the current episode of " + card.name };
        const next = episodes.slice(index + 1).find(item => item.season !== episodes[index].season
            || item.episode !== episodes[index].episode);
        if (!next || (next.released && next.released > new Date().toISOString().slice(0, 10)))
            return { ok: false, note: "No next episode of " + card.name + " is available yet." };
        const label = card.name + " S" + root.two(next.season) + "E" + root.two(next.episode);
        if (libraryEpisodes.some(item => Number(item.season ?? 1) === Number(next.season)
                && Number(item.episode) <= Number(next.episode) && Number(item.episode_end || item.episode) >= Number(next.episode)))
            return { ok: false, note: label + " is already in your library." };
        if (!StremioService.downloadEpisode(card, String(next.id), reply => root.completeMediatorDownload(label, reply, done)))
            return { ok: false, note: "Mediator is already queueing a download." };
        return { ok: true, note: "Checking " + label };
    }

    function readNextEpisode(args, context, done, finish): var {
        if (nextEpisodeProc.running || nextEpisodeProc.job)
            return { ok: false, note: "Mediator is already checking an episode." };
        nextEpisodeProc.job = { name: context.entry.name, done: done, finish: finish };
        nextEpisodeProc.command = ["timeout", "25s", MediatorService.binary].concat(args);
        nextEpisodeProc.running = true;
        return { ok: true, note: "Checking the next episode of " + context.entry.name };
    }

    Process {
        id: nextEpisodeProc
        property var job: null
        stdout: StdioCollector { id: nextEpisodeReply; waitForEnd: true }
        stderr: StdioCollector { waitForEnd: true }
        onExited: code => {
            const job = nextEpisodeProc.job;
            nextEpisodeProc.job = null;
            let reply = null;
            try { reply = JSON.parse(nextEpisodeReply.text); } catch (error) {}
            const result = code === 0 && reply ? job.finish(reply)
                : { ok: false, note: "Could not read the episode list for " + job.name };
            if (!result.ok)
                root.callDone(job.done, result);
        }
    }

    function finishWatchLater(entry, saved, done): var {
        if (!entry || !MediatorService.setWatchLater(entry, saved, (ok, error) => {
            const result = { ok: ok, note: ok ? (saved ? "Saved " + entry.name + " to Watch Later"
                : "Removed " + entry.name + " from Watch Later") : error };
            root.callDone(done, result);
        })) {
            const result = { ok: false, note: MediatorService.watchLaterError || "Watch Later is busy or still loading" };
            root.callDone(done, result);
            return result;
        }
        return { ok: true, note: (saved ? "Saving " : "Removing ") + entry.name };
    }

    function mediatorWatchLater(query, saved, provider, done): var {
        const value = String(query ?? "").trim();
        if (value === "" || !MediatorService.watchLaterCanEdit) {
            const result = { ok: false, note: value === "" ? "Which title?"
                : MediatorService.watchLaterError || "Watch Later is busy or still loading" };
            root.callDone(done, result);
            return result;
        }
        if (!saved) {
            const wanted = MediatorService.normTitle(value).replace(/^the /, "");
            const nameOf = item => MediatorService.normTitle(item.name).replace(/^the /, "");
            const hits = MediatorService.watchLater.filter(item => wanted !== "" && nameOf(item).includes(wanted)
                && (provider === "auto" || provider === item.kind));
            const exact = hits.filter(item => nameOf(item) === wanted);
            const matches = exact.length > 0 ? exact : hits;
            if (matches.length === 1)
                return root.finishWatchLater(matches[0], false, done);
            const result = { ok: false, note: matches.length ? "Several saved titles match. Say the full title or source."
                : "That title is not in Watch Later" };
            root.callDone(done, result);
            return result;
        }
        if (provider === "anime")
            return root.streamOnline(value, 0, 0, done, "bookmark");
        if (provider === "stremio")
            return root.beginStremio(value, 0, 0, done, "bookmark");
        if (!MediatorService.loaded)
            return root.waitForMediator(() => root.mediatorWatchLater(value, saved, provider, done), done, value);
        const title = root.findMediatorTitle(value);
        return title ? root.finishWatchLater(MediatorService.watchLaterEntry("local", title), true, done)
            : root.beginStremio(value, 0, 0, done, "bookmark");
    }

    /** The library Mediator has already listed (local files and Jellyfin). */
    function mediatorTitles(): var {
        return Array.from(MediatorService.titles ?? []);
    }

    /** The title a spoken name means: exact id/name, then a prefix, then a contained word. */
    function findMediatorTitle(query): var {
        const want = MediatorService.normTitle(query);
        if (want.length < 2)
            return null;
        const rank = title => {
            const id = String(title.id ?? "").toLowerCase();
            const slug = id.split("/").pop();
            const names = [title.name, title.display, slug].map(name => MediatorService.normTitle(name)).filter(name => name.length > 0);
            if (id === String(query).toLowerCase() || names.indexOf(want) >= 0) return 0;
            if (names.some(name => name.startsWith(want))) return 1;
            if (names.some(name => name.includes(want) || want.includes(name))) return 2;
            return 9;
        };
        const hits = root.mediatorTitles().map(title => ({title: title, rank: rank(title)}))
            .filter(item => item.rank < 9)
            .sort((a, b) => a.rank - b.rank
                || Number(b.title.episodes ?? 0) - Number(a.title.episodes ?? 0)
                || String(a.title.name).length - String(b.title.name).length);
        return hits.length > 0 ? hits[0].title : null;
    }

    /** A show from Continue watching that was streamed, matched by name; null when none is. */
    function findStreamedTitle(query): var {
        const want = MediatorService.normTitle(query);
        if (want.length < 2)
            return null;
        const rank = name => {
            const key = MediatorService.normTitle(name);
            return key === want ? 0 : key.startsWith(want) ? 1 : key.includes(want) || want.includes(key) ? 2 : 9;
        };
        const hits = MediatorService.streamResumeItems(MediatorService.streamHistory ?? [])
            .map(item => ({ item: item, rank: rank(item.name) })).filter(hit => hit.rank < 9)
            .sort((a, b) => a.rank - b.rank || Number(b.item.last_played ?? 0) - Number(a.item.last_played ?? 0));
        return hits.length > 0 ? hits[0].item : null;
    }

    /**
     * "pachinko episode 3" -> { title: "pachinko", season: 0, episode: 3 }. Also reads
     * "s02e03", "season 2 episode 3" and "ep 3". The words are removed from the title, so
     * a show whose name holds "e" or a number is still matched by its remaining name.
     */
    function parseTitleRequest(text): var {
        let rest = String(text ?? "").trim();
        let season = 0, episode = 0, match = null;
        match = rest.match(/\bs\s*(\d{1,2})\s*e\s*(\d{1,3})\b/i)
            || rest.match(/\bseason\s*(\d{1,2})\s*(?:,|\s)\s*(?:episode|ep|e)\s*(\d{1,3})\b/i);
        if (match) {
            season = Number(match[1]);
            episode = Number(match[2]);
        } else if ((match = rest.match(/\b(?:episode|ep)\.?\s*(\d{1,3})\b/i))) {
            episode = Number(match[1]);
        } else if ((match = rest.match(/\be\s*(\d{1,3})\b/i))) {
            episode = Number(match[1]);
        } else if ((match = rest.match(/\bseason\s*(\d{1,2})\b/i))) {
            season = Number(match[1]);
        }
        if (match) {
            const before = rest.slice(0, match.index);
            let after = rest.slice(match.index + match[0].length);
            if (before.trim() === "")
                after = after.trim().replace(/^(?:of|from)\s+/i, "");
            rest = (before + " " + after).replace(/\s+/g, " ").trim();
        }
        rest = rest.replace(/\b(?:of|from)\s*$/i, "").replace(/\s+/g, " ").trim();
        return { title: rest, season: season, episode: episode };
    }

    /** Calls a completion once the caller has had a chance to return "pending" first. */
    function callDone(done, result): void {
        if (typeof done === "function")
            Qt.callLater(() => done(result));
    }

    /**
     * "watch the wire" opens Mediator on that title's page. A tab name still opens the
     * tab. With an episode ("watch the wire episode 9") it plays that episode instead,
     * because watching an episode is the request.
     */
    function mediatorWatch(query, done = null): var {
        const request = root.parseTitleRequest(query);
        if (request.episode > 0)
            return root.mediatorPlay(request.title, request.season, request.episode, done);
        return root.mediatorOpenTitle(request.title, "auto", done);
    }

    function mediatorOpenTitle(query, provider, done): var {
        const value = String(query ?? "").trim();
        if (value === "") {
            const result = { ok: false, note: "Which Mediator title or tab?" };
            root.callDone(done, result);
            return result;
        }
        if (root.mediatorTabs.includes(value.toLowerCase().replace(/^(watch later|new episodes)$/, value => value.replace(" ", "-")))) {
            const result = root.mediatorTab(value);
            root.callDone(done, result);
            return result;
        }
        if (provider === "anime")
            return root.streamOnline(value, 0, 0, done, "open");
        if (provider === "stremio")
            return root.stremioOpen(value, done);
        if (!MediatorService.loaded)
            return root.waitForMediator(() => root.mediatorOpenTitle(value, provider, done), done, value);
        const title = root.findMediatorTitle(value);
        if (title === null)
            return root.stremioOpen(value, done);
        GlobalStates.openMediatorApp("", null, String(title.id ?? ""));
        const result = { ok: true, note: "Opened " + root.short(title.name, 60) };
        root.callDone(done, result);
        return result;
    }

    /** "stream pachinko episode 3": a local title, or an online provider when it is not owned. */
    function mediatorStream(query, done = null, provider = "auto"): var {
        const request = root.parseTitleRequest(query);
        return root.mediatorPlay(request.title, request.season, request.episode, done, provider);
    }

    /**
     * Resumes a local/Jellyfin title, plays one exact episode of it, or — when the library
     * does not have it — asks the general streaming provider (Stremio) for it. `provider`
     * is "auto" (Stremio), "stremio", or "anime" for Mediator's anime provider. Every path
     * reports back through `done`, synchronously or later.
     */
    function mediatorPlay(query, season = 0, episode = 0, done = null, provider = "auto"): var {
        const value = String(query ?? "").trim();
        if (value.length === 0) {
            const result = { ok: false, note: "Which show?" };
            root.callDone(done, result);
            return result;
        }
        if (provider === "auto" && !MediatorService.loaded)
            return root.waitForMediator(() => root.mediatorPlay(value, season, episode, done, provider), done, value);
        const title = provider === "auto" ? root.findMediatorTitle(value) : null;
        // What was already streamed comes before any search: "resume X" means the X in Continue watching
        if (title === null && provider === "auto" && episode <= 0) {
            const streamed = root.findStreamedTitle(value);
            if (streamed !== null) {
                if (MediatorService.playbackBusy) {
                    const busy = { ok: false, note: "Mediator is already starting playback" };
                    root.callDone(done, busy);
                    return busy;
                }
                MediatorService.resumeStream(streamed.stream);
                root.watchPlayback(root.short(streamed.name, 60));
                const code = String(streamed.next?.code ?? "");
                const played = { ok: true, note: "Playing " + root.short(streamed.name, 60) + (code.length > 0 ? " " + code : ""),
                    data: { name: streamed.name, next: streamed.next } };
                root.setNote(played.note);
                root.callDone(done, played);
                return played;
            }
        }
        if (title === null)
            return provider === "anime"
                ? root.streamOnline(value, season, episode, done)
                : root.stremioPlay(value, season, episode, done);
        if (episode > 0)
            return root.playLocalEpisode(title, season, episode, done);
        if (MediatorService.playbackBusy) {
            const result = { ok: false, note: "Mediator is already starting playback" };
            root.callDone(done, result);
            return result;
        }
        MediatorService.continueTitle(String(title.id ?? ""));
        root.watchPlayback(root.short(title.name, 60), title.id);
        const next = title.next ?? {};
        const code = String(next.code ?? "");
        const result = { ok: true, note: "Playing " + root.short(title.name, 60) + (code.length > 0 ? " " + code : ""),
            data: { id: title.id, name: title.name, next: next } };
        root.setNote(result.note);
        root.callDone(done, result);
        return result;
    }

    /**
     * Downloads instead of playing: the whole title for a movie, one episode when an
     * episode is named, or a season with "season 2". A local title is already on disk.
     * Stremio's queue resolves the stream itself, so the URL never has to leave it.
     */
    function mediatorDownloadText(text, done = null, provider = "auto"): var {
        const request = root.parseTitleRequest(text);
        return root.mediatorDownload(request.title, request.season, request.episode, done, provider);
    }

    function mediatorDownload(query, season = 0, episode = 0, done = null, provider = "auto"): var {
        const value = String(query ?? "").trim();
        if (value.length === 0) {
            const result = { ok: false, note: "Which title?" };
            root.callDone(done, result);
            return result;
        }
        if (provider === "auto" && !MediatorService.loaded)
            return root.waitForMediator(() => root.mediatorDownload(value, season, episode, done, provider), done, value);
        const title = provider === "auto" ? root.findMediatorTitle(value) : null;
        if (title !== null) {
            const result = { ok: false, note: root.short(title.name, 50) + " is already in your library" };
            root.setNote(result.note);
            root.callDone(done, result);
            return result;
        }
        return provider === "anime"
            ? root.streamOnline(value, season, episode, done, "download")
            : root.stremioDownload(value, season, episode, done);
    }

    // One exact episode of a title already listed: the path comes from the same `show`
    // data the detail page uses, so Jellyfin URLs and local files both work.
    property var episodeJob: null
    function playLocalEpisode(title, season, episode, done): var {
        if (episodeProc.running) {
            const busy = { ok: false, note: "Mediator is already reading an episode list" };
            root.callDone(done, busy);
            return busy;
        }
        root.episodeJob = { id: String(title.id ?? ""), name: String(title.name ?? ""), season: season, episode: episode, done: done };
        console.log("[voice] episode lookup", title.id, "S" + season + "E" + episode);
        episodeProc.replyText = "";
        episodeProc.errorText = "";
        episodeProc.command = [MediatorService.binary, "show", String(title.id ?? ""), "--all", "--json"];
        episodeProc.running = true;
        return { ok: true, note: "Finding episode " + episode + " of " + root.short(title.name ?? "", 50) };
    }

    function finishPlay(result, done): void {
        console.log("[voice] play", result.ok ? "started" : "refused", result.note);
        root.setNote(result.note);
        root.callDone(done, result);
    }

    Process {
        id: episodeProc
        property string replyText: ""
        property string errorText: ""
        stdout: StdioCollector {
            onStreamFinished: episodeProc.replyText = String(text)
        }
        stderr: StdioCollector {
            onStreamFinished: episodeProc.errorText = String(text).trim()
        }
        onExited: (code, status) => {
            const job = root.episodeJob;
            console.log("[voice] episode proc exit", code, "bytes", episodeProc.replyText.length, "job", job ? job.name : "none");
            if (!job)
                return;
            root.episodeJob = null;
            let found = null;
            try {
                found = JSON.parse(episodeProc.replyText);
            } catch (error) {}
            if (code !== 0 || !found) {
                root.finishPlay({ ok: false, note: episodeProc.errorText || "Could not read " + job.name }, job.done);
                return;
            }
            const entries = Array.from(found.entries ?? []);
            const pick = entries.find(entry => Number(entry.episode ?? 0) === job.episode
                && (job.season <= 0 || Number(entry.season ?? 0) === job.season));
            if (!pick) {
                root.finishPlay({ ok: false, note: "No episode " + job.episode + " in " + job.name }, job.done);
                return;
            }
            if (MediatorService.playbackBusy) {
                root.finishPlay({ ok: false, note: "Mediator is already starting playback" }, job.done);
                return;
            }
            MediatorService.playPath(job.id, String(pick.path ?? ""));
            root.watchPlayback(root.short(job.name, 60), job.id);
            const episodeCode = String(pick.code ?? "");
            root.finishPlay({
                ok: true,
                note: "Playing " + root.short(job.name, 50) + (episodeCode.length > 0 ? " " + episodeCode : ""),
                data: { id: job.id, name: job.name, code: episodeCode }
            }, job.done);
        }
    }

    // ── Online anime, through Mediator's provider ───────────────────────────
    // A local miss is not a refusal: Mediator can search its anime provider, list the
    // provider's episodes and play an exact one. The service owns the three processes and
    // their JSON, so this only waits for the transitions and picks the result.
    property var onlineJob: null
    property var onlineShow: null

    function pickProviderShow(results, query): var {
        const want = MediatorService.normTitle(query);
        const rank = show => {
            const name = MediatorService.normTitle(show.title ?? show.name ?? "");
            if (name === want) return 0;
            if (name.startsWith(want)) return 1;
            if (name.includes(want)) return 2;
            return 9;
        };
        const hits = results.map(show => ({show: show, rank: rank(show)}))
            .filter(item => item.rank < 9)
            .sort((a, b) => a.rank - b.rank || String(a.show.title ?? "").length - String(b.show.title ?? "").length);
        return hits.length > 0 ? hits[0].show : null;
    }

    function streamOnline(query, season, episode, done, mode = "play"): var {
        const value = String(query ?? "").trim();
        if (value === "") {
            const result = { ok: false, note: "Which anime?" };
            root.callDone(done, result);
            return result;
        }
        if (root.onlineJob !== null || MediatorService.providerSearchBusy || MediatorService.providerEpisodesBusy) {
            const busy = { ok: false, note: "An anime search is already running" };
            root.callDone(done, busy);
            return busy;
        }
        root.onlineJob = { query: value, season: season, episode: episode, done: done, stage: "search", mode: mode };
        root.onlineShow = null;
        onlineWait.restart();
        MediatorService.searchProvider(value);
        return { ok: true, note: "Searching for " + root.short(value, 50) };
    }

    /** Episodes of a title the library does not hold, without playing anything. */
    function streamInfo(query, season, done): var {
        return root.streamOnline(query, season, 0, done, "info");
    }

    function finishOnline(ok, note, data): void {
        const job = root.onlineJob;
        root.onlineJob = null;
        root.onlineShow = null;
        onlineWait.stop();
        console.log("[voice] online", ok ? "playing" : "refused", note);
        root.setNote(note);
        root.callDone(job?.done, { ok: ok, note: note, data: data ?? null });
    }

    property Connections onlineWatch: Connections {
        target: MediatorService
        // The service clears `busy` before it records the error, so read the outcome one
        // turn later: the error text and the cleared result list are both in place then.
        function onProviderSearchBusyChanged() {
            if (!MediatorService.providerSearchBusy)
                Qt.callLater(root.handleProviderSearchDone);
        }
        function onProviderEpisodesBusyChanged() {
            if (!MediatorService.providerEpisodesBusy)
                Qt.callLater(root.handleProviderEpisodesDone);
        }
    }

    function handleProviderSearchDone(): void {
        const job = root.onlineJob;
        if (!job || job.stage !== "search")
            return;
        if (String(MediatorService.providerSearchQuery ?? "").trim().toLowerCase() !== job.query.toLowerCase()) {
            root.finishOnline(false, "The anime search was replaced by another request", null);
            return;
        }
        const results = Array.from(MediatorService.providerSearchResults ?? []);
        if (results.length === 0) {
            const reason = String(MediatorService.providerSearchError ?? "").trim();
            root.finishOnline(false, reason.length > 0 ? reason : "No anime matched " + job.query, null);
            return;
        }
        root.onlineShow = root.pickProviderShow(results, job.query);
        if (!root.onlineShow) {
            root.finishOnline(false, "No anime matched " + job.query, null);
            return;
        }
        if (job.mode === "bookmark" || job.mode === "open") {
            const show = root.onlineShow;
            const name = String(show.title ?? show.name ?? job.query);
            if (job.mode === "bookmark") {
                const done = job.done;
                job.done = null;
                root.finishOnline(true, "Found " + name, null);
                root.finishWatchLater(MediatorService.watchLaterEntry("anime", { id: show.anilist_id, title: name, search: name, poster: show.poster }), true, done);
            } else {
                GlobalStates.openMediatorApp("stream", null, "", { show_id: show.id, title: name,
                    anilist_id: Number(show.anilist_id ?? 0), total: Number(show.total ?? 0) });
                root.finishOnline(true, "Opened " + name, null);
            }
            return;
        }
        job.stage = "episodes";
        MediatorService.loadProviderEpisodes(root.onlineShow);
    }

    function handleProviderEpisodesDone(): void {
        const job = root.onlineJob;
        if (!job || job.stage !== "episodes")
            return;
        if (String(MediatorService.providerEpisodesTitle?.id ?? "") !== String(root.onlineShow?.id ?? "")) {
            root.finishOnline(false, "The episode list was replaced by another request", null);
            return;
        }
        const episodes = Array.from(MediatorService.providerEpisodes ?? []);
        if (episodes.length === 0) {
            const reason = String(MediatorService.providerEpisodesError ?? "").trim();
            root.finishOnline(false, reason.length > 0 ? reason : "No episodes are available", null);
            return;
        }
        const show = root.onlineShow ?? ({});
        if (job.mode === "info") {
            const list = episodes.slice(0, 60).map(item => ({
                number: Number(item.number ?? 0),
                title: String(item.title ?? ""),
                id: String(item.id ?? "")
            }));
            root.finishOnline(true, root.short(show.title ?? job.query, 50) + ": " + list.length + " episodes",
                { show: show, episodes: list, online: true });
            return;
        }
        if (job.mode === "download") {
            const showId = String(show.id ?? "");
            const showTitle = String(show.title ?? job.query);
            let list = episodes;
            if (job.episode > 0)
                list = episodes.filter(item => Number(item.number ?? 0) === job.episode);
            else if (job.season > 0) {
                const inSeason = episodes.filter(item => Number(item.season ?? 0) === job.season);
                if (inSeason.length > 0 || job.season !== 1 || episodes.some(item => Number(item.season ?? 0) > 0))
                    list = inSeason;
            }
            if (showId.length === 0 || list.length === 0) {
                root.finishOnline(false, "The provider has no such episode of " + root.short(showTitle, 40), null);
                return;
            }
            const payload = root.animeDownloadPayload(showId, showTitle, list, episodes.length);
            const label = list.length > 1 ? showTitle : showTitle + " episode " + String(list[0].number);
            const done = job.done;
            job.done = null;
            root.finishOnline(true, "Preparing download for " + root.short(label, 60), null);
            root.queueAnimeDownload(payload, label, done);
            return;
        }
        const inSeason = episodes.filter(item => Number(item.season ?? 0) === job.season);
        const numbered = episodes.some(item => Number(item.season ?? 0) > 0);
        const candidates = job.season <= 0 || (job.season === 1 && !numbered) ? episodes : inSeason;
        let pick = job.episode > 0 ? candidates.find(item => Number(item.number ?? 0) === job.episode) : null;
        if (job.episode <= 0 && job.season > 0) {
            pick = candidates[0];
        } else if (job.episode <= 0) {
            const showState = MediatorService.streamShows(MediatorService.streamHistory,
                state => String(state.show_id) === String(show.id))[0];
            const target = showState?.watched ? MediatorService.nextEpisodeOf(showState)?.id : showState?.episode_id;
            pick = episodes.find(item => String(item.id) === String(target)) ?? episodes[0];
        }
        if (!pick || String(show.id ?? "").length === 0 || String(pick.id ?? "").length === 0) {
            root.finishOnline(false, "No matching playable episode of " + String(show.title ?? job.query), null);
            return;
        }
        MediatorService.playProviderEpisode(String(show.id), String(pick.id), String(show.title ?? job.query),
            false, "best", String(show.poster ?? ""), true, 0, 0, 0);
        const refusal = String(MediatorService.streamError ?? "");
        if (refusal.length > 0) {
            root.finishOnline(false, "Mediator could not start " + root.short(show.title ?? job.query, 60) + ": " + root.short(refusal, 160), null);
            return;
        }
        root.watchPlayback(root.short(show.title ?? job.query, 60));
        const number = Number(pick.number ?? 0);
        root.finishOnline(true, "Streaming " + root.short(show.title ?? job.query, 50) + (number > 0 ? " episode " + number : ""),
            { show: show, episode: pick });
    }

    Timer {
        id: onlineWait
        interval: 90000
        onTriggered: {
            if (root.onlineJob !== null)
                root.finishOnline(false, "The anime search timed out", null);
        }
    }

    // ── General streaming: Stremio addons, through Mediator ────────────────
    // Movies and series the library does not hold come from Mediator's Stremio addons:
    // search → one title's metadata (with its episodes) → the normal play path. This is
    // also the default online provider; the anime provider is an explicit alternative.
    property var stremioJob: null

    function stremioPlay(query, season, episode, done): var {
        return root.beginStremio(query, season, episode, done, "play");
    }
    function stremioDownload(query, season, episode, done): var {
        return root.beginStremio(query, season, episode, done, "download");
    }
    function stremioInfo(query, season, done): var {
        return root.beginStremio(query, season, 0, done, "info");
    }
    function stremioOpen(query, done): var {
        return root.beginStremio(query, 0, 0, done, "open");
    }

    function beginStremio(query, season, episode, done, mode): var {
        const value = String(query ?? "").trim();
        if (value.length === 0) {
            const result = { ok: false, note: "Which title?" };
            root.callDone(done, result);
            return result;
        }
        if (root.stremioJob !== null) {
            const busy = { ok: false, note: "A streaming search is already running" };
            root.callDone(done, busy);
            return busy;
        }
        root.stremioJob = { query: value, season: season, episode: episode, done: done, mode: mode,
            stage: "search", card: null, startedAt: Date.now(), attempts: 1 };
        stremioWait.restart();
        stremioPoll.restart();
        console.log("[voice] stremio search via", MediatorService.binary, JSON.stringify(value));
        StremioService.search(value);
        return { ok: true, note: (mode === "info" ? "Looking for " : "Searching for ") + root.short(value, 50) };
    }

    function pickStremioCard(results, query): var {
        const want = MediatorService.normTitle(query);
        const rank = card => {
            const name = MediatorService.normTitle(card.name ?? "");
            if (name === want) return 0;
            if (name.startsWith(want)) return 1;
            if (name.includes(want)) return 2;
            return 9;
        };
        // Where the catalog listed each card among its own kind: its best match is 0. A stub film
        // that shares a famous series' name sits far down its list, so this beats "newest first".
        const seen = ({});
        const hits = results.map(card => {
            const kind = String(card.type ?? "");
            seen[kind] = (seen[kind] ?? -1) + 1;
            return { card: card, rank: rank(card), place: seen[kind] };
        }).filter(item => item.rank < 9)
            .sort((a, b) => a.rank - b.rank
                || a.place - b.place
                || (a.card.type === "series" ? -1 : 1) - (b.card.type === "series" ? -1 : 1)
                || Number(String(b.card.year ?? "").slice(0, 4)) - Number(String(a.card.year ?? "").slice(0, 4)));
        return hits.length > 0 ? hits[0].card : null;
    }

    function handleStremioResults(): void {
        const job = root.stremioJob;
        if (!job || job.stage !== "search" || StremioService.busy)
            return;
        if (StremioService.searchQuery !== job.query) {
            root.finishStremio(false, "The streaming search was replaced by another request", null);
            return;
        }
        const results = Array.from(StremioService.results ?? []);
        if (results.length === 0) {
            const notice = String(StremioService.notice ?? "").trim();
            // Empty while the search is still starting is not "nothing found": the clear
            // signal and the process start are not ordered. Poll, and re-issue once if the
            // service was busy enough that the new command was dropped.
            if (notice === "") {
                if (Date.now() - job.startedAt > 3000 && job.attempts < 2) {
                    job.attempts += 1;
                    job.startedAt = Date.now();
                    StremioService.search(job.query);
                }
                return;
            }
            root.finishStremio(false, notice !== "Nothing found." ? notice : "Nothing on Stremio matched " + job.query, null);
            return;
        }
        const card = root.pickStremioCard(results, job.query);
        if (card === null) {
            root.finishStremio(false, "Nothing on Stremio matched " + job.query, null);
            return;
        }
        if (job.mode === "bookmark") {
            const done = job.done;
            job.done = null;
            root.finishStremio(true, "Found " + card.name, null);
            root.finishWatchLater(MediatorService.watchLaterEntry("stremio", card), true, done);
            return;
        }
        job.stage = "meta";
        job.card = card;
        StremioService.openTitle(card);
    }

    function handleStremioTitle(): void {
        const job = root.stremioJob;
        if (!job || job.stage !== "meta")
            return;
        const title = StremioService.title;
        if (!title || String(title.id ?? "") !== String(job.card?.id ?? "") || title.type !== job.card?.type)
            return;
        const isSeries = String(title.type ?? "") === "series";
        const videos = Array.from(title.videos ?? []);
        if (isSeries && videos.length === 0)
            return; // metadata still arriving
        const name = String(title.name ?? job.query);

        if (job.mode === "open") {
            job.stage = "done";
            GlobalStates.openMediatorApp("stremio");
            root.finishStremio(true, "Opened " + root.short(name, 60), { name: name, provider: "stremio" });
            return;
        }

        if (job.mode === "info") {
            const seasons = Array.from(new Set(videos.map(v => Number(v.season ?? 0)).filter(n => n > 0))).sort((a, b) => a - b);
            // One short line each: the model is given a capped result, and a whole series
            // with ids and artwork was cut off before the first episode name.
            const list = videos.filter(v => job.season <= 0 || Number(v.season ?? 0) === job.season)
                .map(v => "S" + Number(v.season ?? 0) + "E" + Number(v.episode ?? 0) + " " + String(v.title ?? "")
                    + (job.season > 0 && v.released ? " (" + String(v.released).slice(0, 10) + ")" : ""));
            const count = isSeries ? list.length : 1;
            const summary = name + ": " + (isSeries
                ? count + " episodes" + (seasons.length > 0 ? " in " + seasons.length + (seasons.length === 1 ? " season" : " seasons") : "")
                : "movie");
            job.stage = "done";
            root.finishStremio(true, summary, { name: name, provider: "stremio", seasons: seasons, episodes: isSeries ? list : [] });
            return;
        }

        if (job.mode === "download") {
            let label = name;
            let start;
            if (!isSeries) {
                if (job.season > 0 || job.episode > 0) {
                    root.finishStremio(false, name + " is a movie", null);
                    return;
                }
                start = done => StremioService.downloadBest(String(title.id), done);
            } else if (job.episode > 0) {
                const pick = videos.find(v => Number(v.episode ?? 0) === job.episode
                    && (job.season <= 0 || Number(v.season ?? 0) === job.season));
                if (!pick || (pick.released && pick.released > new Date().toISOString().slice(0, 10))) {
                    root.finishStremio(false, "That episode of " + name + " is unavailable", null);
                    return;
                }
                label += " S" + root.two(Number(pick.season)) + "E" + root.two(Number(pick.episode));
                start = done => StremioService.downloadBest(String(pick.id), done);
            } else if (job.season > 0 && videos.some(v => Number(v.season) === job.season)) {
                label += " season " + job.season;
                start = done => StremioService.downloadSeason(job.season, done);
            } else {
                root.finishStremio(false, job.season > 0 ? name + " has no season " + job.season
                    : "Which episode or season of " + name + "?", null);
                return;
            }
            job.stage = "queue";
            const done = job.done;
            if (!start(reply => root.completeMediatorDownload(label, reply, done))) {
                root.finishStremio(false, "Mediator is already queueing a download", null);
                return;
            }
            job.done = null;
            root.finishStremio(true, "Preparing download for " + root.short(label, 60), null);
            return;
        }

        job.stage = "done";
        let videoId = String(title.id ?? "");
        let label = name;
        if (!isSeries && (job.season > 0 || job.episode > 0)) {
            root.finishStremio(false, name + " is a movie", null);
            return;
        }
        if (isSeries) {
            let pick = null;
            if (job.episode > 0)
                pick = videos.find(v => Number(v.episode ?? 0) === job.episode
                    && (job.season <= 0 || Number(v.season ?? 0) === job.season));
            else if (job.season > 0)
                pick = videos.find(v => Number(v.season ?? 0) === job.season);
            else {
                const history = StremioService.historyFor(title);
                const target = StremioService.resumeTarget(history);
                pick = videos.find(v => String(v.id) === String(target?.id)) ?? videos[0];
            }
            if (!pick || (pick.released && pick.released > new Date().toISOString().slice(0, 10))) {
                root.finishStremio(false, "Stremio has no available "
                    + (job.episode > 0 ? "episode " + job.episode : "episodes")
                    + (job.season > 0 ? " in season " + job.season : "") + " of " + name, null);
                return;
            }
            videoId = String(pick.id ?? "");
            label += " S" + root.two(Number(pick.season ?? 0)) + "E" + root.two(Number(pick.episode ?? 0));
        }
        if (StremioService.starting) {
            root.finishStremio(false, "Mediator is already starting something", null);
            return;
        }
        StremioService.playEpisode(videoId);
        if (!StremioService.starting && !StremioService.busy) {
            root.finishStremio(false, "Mediator could not start " + root.short(label, 60), null);
            return;
        }
        // A switch the player refuses is reported at once, before there is anything to watch.
        const refusal = String(MediatorService.streamError ?? "");
        if (refusal.length > 0) {
            root.finishStremio(false, "Mediator could not start " + root.short(label, 60) + ": " + root.short(refusal, 160), null);
            return;
        }
        root.watchPlayback(root.short(label, 60));
        root.finishStremio(true, "Streaming " + root.short(label, 60), { name: name, videoId: videoId, provider: "stremio" });
    }

    function completeMediatorDownload(label, reply, done): void {
        const ok = reply?.ok === true && reply.result !== "error";
        const count = Number(reply?.queued ?? reply?.started ?? 0);
        const failed = Number(reply?.failed ?? 0);
        const note = !ok ? (reply?.error || "Could not queue " + label)
            : reply.result === "have" || reply.total === 0 ? "Nothing left to download for " + label
            : reply.result === "active" ? label + " is already downloading"
            : reply.total !== undefined || reply.queued !== undefined
                ? "Queued " + count + " for " + label + (failed ? ". " + failed + " unavailable" : "")
                : "Queued " + label;
        root.setNote(note);
        root.callDone(done, { ok: ok, note: note });
    }

    function animeDownloadPayload(showId, title, list, count, dub = false, quality = "best"): var {
        return {
            show: String(showId), title: title, pad: count > 99 ? 3 : 2,
            dub: dub, quality: String(quality || "best"),
            height: Number(Config.options.mediator.animeDownloadQuality ?? 1080),
            episodes: list.map(item => ({ id: String(item.id ?? ""), number: String(item.number ?? "") }))
        };
    }

    function queueAnimeDownload(payload, label, done): void {
        if (animeQueueProc.running || animeQueueProc.job) {
            root.callDone(done, { ok: false, note: "Mediator is already queueing an anime download" });
            return;
        }
        animeQueueProc.job = { label: label, done: done };
        animeQueueProc.command = [MediatorService.binary, "download",
            payload.episodes.length > 1 ? "anime-season" : "anime-episode", JSON.stringify(payload)];
        animeQueueProc.running = true;
    }

    Process {
        id: animeQueueProc
        property var job: null
        stdout: StdioCollector { id: animeQueueReply; waitForEnd: true }
        stderr: StdioCollector { id: animeQueueError; waitForEnd: true }
        onExited: code => {
            const job = animeQueueProc.job;
            animeQueueProc.job = null;
            let reply = null;
            try { reply = JSON.parse(animeQueueReply.text); } catch (error) {}
            if (code !== 0 || !reply)
                reply = { error: reply?.error || animeQueueError.text.trim() };
            root.completeMediatorDownload(job.label, reply, job.done);
        }
    }

    function finishStremio(ok, note, data): void {
        const job = root.stremioJob;
        root.stremioJob = null;
        stremioWait.stop();
        stremioPoll.stop();
        root.setNote(note);
        console.log("[voice] stremio", ok ? "ok" : "refused", note);
        root.callDone(job?.done, { ok: ok, note: note, data: data ?? null });
    }

    property Connections stremioWatch: Connections {
        target: StremioService
        function onResultsChanged() { Qt.callLater(root.handleStremioResults) }
        function onNoticeChanged() { Qt.callLater(root.handleStremioResults) }
        function onTitleChanged() { Qt.callLater(root.handleStremioTitle) }
    }

    Timer {
        id: stremioWait
        interval: 60000
        onTriggered: {
            if (root.stremioJob !== null)
                root.finishStremio(false, "The streaming search timed out", null);
        }
    }
    Timer {
        id: stremioPoll
        interval: 800
        repeat: true
        onTriggered: {
            root.handleStremioResults();
            root.handleStremioTitle();
        }
    }

    function waitForMediator(run, done, title): var {
        if (root.pendingMediator !== null) {
            const result = { ok: false, note: "Mediator is already looking up a title" };
            root.callDone(done, result);
            return result;
        }
        root.pendingMediator = { run: run, done: done };
        if (!MediatorService.loading)
            MediatorService.refresh();
        mediatorWait.restart();
        return { ok: true, note: "Looking for " + root.short(title, 40) };
    }

    property var pendingMediator: null
    property Connections mediatorWatchConn: Connections {
        target: MediatorService
        function onTitlesChanged() { root.drainPendingMediator() }
        function onLoadedChanged() { root.drainPendingMediator() }
    }
    Timer {
        id: mediatorWait
        interval: 12000
        onTriggered: root.failPendingMediator()
    }
    function failPendingMediator(): void {
        const pending = root.pendingMediator;
        if (pending === null)
            return;
        root.pendingMediator = null;
        const result = { ok: false, note: "Could not read the Mediator library" };
        root.setNote(result.note);
        root.callDone(pending.done ?? null, result);
    }
    function drainPendingMediator(): void {
        const pending = root.pendingMediator;
        if (pending === null || !MediatorService.loaded)
            return;
        root.pendingMediator = null;
        mediatorWait.stop();
        root.setNote(pending.run().note);
    }

    /** What was watched last and what comes next, for the orb's context. */
    function mediatorLine(): string {
        const current = root.mediatorRead("status");
        if (current.data.active || current.data.starting)
            return "Mediator: " + current.note;
        const title = root.mediatorResumeItems()[0];
        const code = String(title?.next?.code ?? "");
        return title ? "Continue watching: " + root.short(title.name, 50) + (code ? " " + code : "") : "";
    }

    // ── Phone ────────────────────────────────────────────────────────────────
    readonly property bool phoneLive: IiLinkService.phoneConnected

    function phone(action, arg = ""): var {
        const what = String(action ?? "").toLowerCase();
        if (what === "status" || what === "battery" || what === "")
            return { ok: root.phoneLive, note: root.phoneLine() || "No phone is connected." };
        if (!root.phoneLive)
            return { ok: false, note: "No phone is connected" };
        if (what === "mirror" || what === "screen") {
            GlobalStates.openPhoneMirror();
            return { ok: true, note: "Showing the phone screen" };
        }
        if (what === "camera") {
            root.call("phoneCamera", "toggle");
            return { ok: true, note: "Toggled the phone camera" };
        }
        if (what === "ring" || what === "find" || what === "ping") {
            root.call("iiLink", "ping", String(arg ?? "").trim() || "Your PC is looking for you.");
            return { ok: true, note: "Sent a ping to the phone" };
        }
        if (what === "contacts") {
            GlobalStates.policiesRequestTabIcon = "smartphone";
            GlobalStates.openLeftSidebar();
            PhoneContactsService.setSearchQuery(String(arg ?? "").trim());
            return { ok: true, note: "Opened contacts" + (String(arg ?? "").length > 0 ? " for " + root.short(arg, 40) : "") };
        }
        if (what === "answer" || what === "pickup") {
            if (!PhoneCallService.active)
                return { ok: false, note: "No call is ringing" };
            PhoneCallService.answer();
            return { ok: true, note: "Answering" };
        }
        if (what === "decline" || what === "hangup" || what === "hang up") {
            if (!PhoneCallService.active)
                return { ok: false, note: "No call is active" };
            PhoneCallService.decline();
            return { ok: true, note: "Ended the call" };
        }
        return { ok: false, note: "unknown phone action " + root.short(what, 20) };
    }

    function phoneLine(): string {
        if (!root.phoneLive)
            return "";
        const peer = IiLinkService.primaryPeer;
        const status = IiLinkService.phoneStatus;
        const bits = [];
        bits.push(String(peer?.name ?? "phone"));
        if (status?.battery) {
            bits.push(Number(status.battery.level ?? -1) + "%");
            if (status.battery.charging === true)
                bits.push("charging");
        }
        const net = String(status?.net?.type ?? "");
        if (net.length > 0)
            bits.push(net);
        if (PhoneCallService.active)
            bits.push("call " + String(PhoneCallService.callState ?? "active"));
        return "phone: " + bits.join(", ");
    }

    // ── Browser ──────────────────────────────────────────────────────────────
    function looksLikeUrl(text): bool {
        const value = String(text ?? "").trim();
        if (/^https?:\/\//i.test(value))
            return true;
        return /^[\w-]+(\.[\w-]+)+(\/\S*)?$/.test(value) && value.indexOf(" ") < 0;
    }

    function urlFor(text): string {
        const value = String(text ?? "").trim();
        if (/^https?:\/\//i.test(value))
            return value;
        if (/^[\w-]+(\.[\w-]+)+(\/\S*)?$/.test(value) && value.indexOf(" ") < 0)
            return "https://" + value;
        return "";
    }

    function searchUrl(query): string {
        const base = String(Config.options?.search?.engineBaseUrl ?? "https://www.google.com/search?q=");
        return base + encodeURIComponent(String(query ?? "").trim());
    }

    /**
     * `open <url|query>`: a URL (or a bare domain) opens as it is, anything else is a
     * web search. `search <query>` always searches. No argument opens the browser on
     * the search engine's home.
     */
    function browser(mode, target = ""): var {
        const what = String(mode ?? "").toLowerCase();
        const text = String(target ?? "").trim();
        if (what === "search") {
            if (text.length === 0)
                return { ok: false, note: "Search the web for what?" };
            Qt.openUrlExternally(root.searchUrl(text));
            return { ok: true, note: "Searching the web for " + root.short(text, 50) };
        }
        const url = root.urlFor(text);
        if (url.length > 0) {
            Qt.openUrlExternally(url);
            return { ok: true, note: "Opened " + root.short(url, 60) };
        }
        if (text.length > 0) {
            Qt.openUrlExternally(root.searchUrl(text));
            return { ok: true, note: "Searching the web for " + root.short(text, 50) };
        }
        Qt.openUrlExternally("https://www.google.com");
        return { ok: true, note: "Opened the browser" };
    }

    // ── Modes ────────────────────────────────────────────────────────────────
    /** Start a mode by name, or stop the active one with "off". */
    function mode(name): var {
        const want = String(name ?? "").toLowerCase().replace(/\s+mode$/, "").trim();
        if (want === "off" || want === "stop" || want === "none") {
            if (!Modes.active)
                return { ok: false, note: "No mode is running" };
            Modes.deactivate();
            return { ok: true, note: "Stopped the mode" };
        }
        const list = Array.from(Modes.modes ?? []);
        const hit = list.find(m => String(m.id ?? "").toLowerCase() === want)
            ?? list.find(m => String(m.name ?? m.label ?? "").toLowerCase() === want)
            ?? list.find(m => String(m.name ?? m.label ?? "").toLowerCase().includes(want));
        if (!hit || want.length === 0)
            return { ok: false, note: "No mode called " + root.short(want, 30) };
        Modes.activate(String(hit.id ?? ""));
        return { ok: true, note: "Started " + String(hit.name ?? hit.label ?? hit.id) };
    }

    // ── Notes ────────────────────────────────────────────────────────────────
    function note(text): var {
        const value = String(text ?? "").trim();
        if (value.length === 0)
            return { ok: false, note: "Nothing to write down" };
        root.call("notes", "capture", value);
        return { ok: true, note: "Saved a note" };
    }

    // ── Context ──────────────────────────────────────────────────────────────
    function nextEventLine(): string {
        const result = Ai.timeIntegration.nextCalendarEvent();
        if (!result?.available || !result.event)
            return "";
        const start = new Date(String(result.event.start).replace(" ", "T"));
        const when = isNaN(start.getTime()) ? String(result.event.start ?? "")
            : Qt.formatDateTime(start, "ddd HH:mm");
        const minutes = isNaN(start.getTime()) ? -1 : Math.round((start.getTime() - Date.now()) / 60000);
        const soon = minutes >= 0 && minutes <= 90 ? " (in " + minutes + " min)" : "";
        return "next event: " + (result.event.state === "inProgress" ? "now: " : "") + (result.event.title || "untitled")
            + " " + when + soon;
    }

    function booksLine(): string {
        const started = Array.from(BooksService.books ?? [])
            .filter(book => book.page !== null && book.page !== undefined && BooksService.pagesFor(book) > 0)
            .sort((a, b) => Number(b.lastRead ?? 0) - Number(a.lastRead ?? 0));
        const book = started[0];
        if (!book)
            return "";
        const percent = Math.round(BooksService.progressFor(book) * 100);
        return "reading: " + root.short(book.title, 50) + ", " + percent + "%";
    }

    function openAppsLine(): string {
        const open = [];
        if (GlobalStates.musicOpen) open.push("music");
        if (GlobalStates.fileManagerOpen) open.push("files");
        if (GlobalStates.cameraOpen) open.push("camera");
        if (GlobalStates.booksOpen) open.push("books");
        if (GlobalStates.mediatorAppOpen) open.push("mediator");
        if (GlobalStates.notesOpen) open.push("notes");
        return open.length > 0 ? "shell apps open: " + open.join(", ") : "";
    }

    /** Short lines about the apps and devices, for the orb's per-turn context. */
    function context(): string {
        return [root.openAppsLine(), root.booksLine(), root.mediatorLine(), root.phoneLine(), root.nextEventLine()]
            .filter(line => String(line ?? "").length > 0).join("\n");
    }

    // ── Small helpers ────────────────────────────────────────────────────────
    function two(n): string {
        return (Number(n) < 10 ? "0" : "") + String(Number(n));
    }
    function short(text, limit = 30): string {
        const value = String(text ?? "").replace(/\s+/g, " ").trim();
        return value.length > limit ? value.slice(0, limit - 1) + "…" : value;
    }
}
