import "modules/common"
import "modules/common/idleDim"
import "services"
import "panelFamilies"
import "modules/ii/aiCompanion"
import qs.modules.ii.killMode
import qs.services.calendarImports
import qs.services.maintenance

import QtQuick
import QtQuick.Window
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland

Scope {
    id: root
     AiCompanion {}
    KillMode {}
    property string openRgbApplyScript: Quickshell.shellPath("scripts/colors/openRGB/apply_openrgb.py")
    property bool openRgbStartupApplied: false

    // Stuff for every panel family
    ReloadPopup {}
    IdleDim {} // hypridle's 120 s dim, see hypr/hypridle.conf

    // This file is compiled only after CoreDesktop has painted the wallpaper,
    // bar and island. Services then follow the panel queue in small batches;
    // desktop widgets are released after those batches have all started.
    Component.onCompleted: {
        if (Qt.application) {
            Qt.application.applicationName = "quickshell";
            Qt.application.organizationName = "Unknown Organization";
            Qt.application.organizationDomain = "unknown.organization";
        }
        FullGameMode.recover(); // Undo a full game mode session this shell replaces (Hyprland overrides, wallpaper)
        deferredServicesTimer.restart();
        Qt.callLater(root.maybeStartDeferredServices);
    }

    // Start-up parses the config, the translations and the app list, and the garbage from that
    // would otherwise sit in the JS heap until the engine next feels pressure. Collect it once,
    // after the panels exist.
    Timer {
        interval: 25000
        running: true
        onTriggered: gc()
    }

    // Compiled QML piles up in ~/.cache/quickshell/qmlcache for every path ever loaded (test
    // trees, backups, scratch copies). Drop entries whose source is gone, at most once a day,
    // well after start-up and at idle priority.
    Timer {
        interval: 180000
        running: true
        onTriggered: qmlCachePrune.running = true
    }
    Process {
        id: qmlCachePrune
        command: ["nice", "-n", "19", "ionice", "-c", "3", "python3",
            Quickshell.shellPath("scripts/maintenance/prune-qmlcache.py")]
        stdout: StdioCollector {
            onStreamFinished: if (text.trim().length > 0) console.info("[Startup]", text.trim())
        }
    }

    // Settings is its own process and compiles its ~430 files on the first open after
    // they change (~3 s behind an empty window, plus its module cache rebuild). Do both
    // here instead, well after start-up and at idle priority; nothing runs when
    // nothing changed.
    Timer {
        interval: 90000
        running: true
        onTriggered: settingsPrewarm.running = true
    }
    Process {
        id: settingsPrewarm
        command: ["nice", "-n", "19", "ionice", "-c", "3", "bash",
            Quickshell.shellPath("scripts/apps/launch-settings.sh"), "prewarm"]
    }

    // MangoHud has to be in Steam's environment before a game starts, so the
    // wiring happens at shell start instead of when the HUD is first opened.
    Process {
        id: perfAutoWire
        command: ["python3", Quickshell.shellPath("scripts/perfOverlay/perf_monitor.py"), "autowire",
            "--dir", String(Directories.cache).replace(/^file:\/\//, "") + "/perf-overlay/mangohud"]
        onExited: exitCode => {
            if (exitCode === 0)
                Config.options.overlay.perfMonitor.gamesAutoWired = true;
        }
    }

    // Gate: wait for the panel queue to drain (PanelSchedule.idle) so the services never compete
    // with panel incubation, but never longer than ~12 s in case a hold is stuck. Then the
    // services start in small batches, one per tick, instead of one long frame-blocking call.
    property int deferredWaited: 0
    property int deferredNext: 0
    property bool deferredServicesComplete: false
    property bool deferredStarted: false
    property int deferredMaxBatchMs: 0

    function maybeStartDeferredServices() {
        if (deferredStarted || (!PanelSchedule.idle && deferredWaited < 12000)) return;
        deferredStarted = true;
        deferredServicesTimer.stop();
        deferredNext = 0;
        deferredStepTimer.restart();
    }

    Connections {
        target: PanelSchedule
        function onIdleChanged() {
            if (PanelSchedule.idle) Qt.callLater(root.maybeStartDeferredServices);
        }
    }
    Timer {
        id: deferredServicesTimer
        interval: 1000
        onTriggered: {
            root.deferredWaited += interval;
            root.maybeStartDeferredServices();
            if (!root.deferredStarted) deferredServicesTimer.restart();
        }
    }
    Timer {
        id: deferredStepTimer
        interval: 32
        repeat: true
        onTriggered: {
            const started = Date.now();
            const more = root.deferredStep(root.deferredNext++);
            root.deferredMaxBatchMs = Math.max(root.deferredMaxBatchMs, Date.now() - started);
            if (!more) {
                stop();
                root.deferredServicesComplete = true;
                console.info("[Startup] Background services ready; slowest batch:", root.deferredMaxBatchMs, "ms");
            }
        }
    }

    // Desktop widgets are the most visible thing after the bar, so they go next, not after
    // the ~50 remaining panels and the deferred services. This stage only exists once the
    // wallpaper, bar and island have painted; the short delay lets the remaining-panels
    // queue start so the widgets' compile lands between panels instead of ahead of the lock.
    Timer {
        interval: 250
        running: !StartupState.widgetsReady
        onTriggered: StartupState.releaseWidgets()
    }

    // Everything at once (family switches).
    function loadDeferredServices() {
        for (let i = 0; root.deferredStep(i); i++) {}
    }

    // Returns false when there is no step n (or the family skips the rest).
    function deferredStep(n) {
        switch (n) {
        case 0:
        if (!Config.options.overlay.perfMonitor.gamesAutoWired)
            perfAutoWire.running = true;
        Hyprsunset.load();
        DisplayColorFilter.load();
        Cliphist.refresh();
        Updates.load();
        ShellUpdates.load(); // Touch singleton: the fork-update probe must run whether or not Settings is open
        FeatureDeps.checkCore(); // One late probe: notifies once if core packages are missing
        QuickshellRebuild.building; // Touch singleton: the pacman hook offers a Qt rebuild over its IPC
        // The summary owns an AiTextTask, which resolves the complete AI
        // catalog, Settings index and session store. Do not create that graph
        // when the optional summary is disabled; opening the About page still
        // loads it on demand through ShellUpdateSummaryCard.
        if (Config.options?.update?.aiSummary)
            ShellUpdateSummary.load();
        return true;
        case 1:
        if (Config.options?.light?.darkMode?.automatic ?? false)
            DarkModeService.automatic;
        if (Config.options?.sounds?.enable)
            SoundService.indexReady; // Instantiate only if sound themes/effects are enabled
        if (Config.options?.background?.mediaMode?.musicVideo?.enable)
            VideoColorSampler.active;
        if (Config.options?.waterReminder?.enable)
            WaterReminderService.enabled;
        if (Config.options?.calendar?.timetable?.notifications?.enable)
            CalendarNotifier.enabled;
        MediatorService.preloadContinueCache(); // Keep Continue Watching ready before the browser opens
        Todo.list; // Touch singleton: monitors due task notifications and done history
        AlarmService.alarms; // Touch singleton: alarms ring, catch up after a suspend and schedule the wake timer
        RemindersService.loaded; // Touch singleton: reminders alert, catch up after a suspend and schedule the wake timer
        return true;
        case 2:
        StaleFocusRelease.active; // Drops the keyboard from a window silently sent off screen
        if (Config.options?.lock?.sddmSync ?? true)
            SddmSync.enabled; // Keeps the optional SDDM theme in step with the lock; idle unless installed
        ClosedWindows.count; // Registers the reopen bind and keeps the closed-window stack; idle while disabled
        TouchpadGestures.enabled; // Keeps the compositor's touchpad gesture snapshot in step with the config
        // The Lite family leaves the optional services below unloaded: each is a singleton with
        // its own state, timers and often a helper process, and none has a surface in Lite.
        return !PanelFamily.isLite;
        case 3:
        BedtimeService.enabled; // Bedtime reminders and tracking; idles when off but keeps its IPC
        PanadoroService.loaded; // Habits, tasks and focus: keeps the timer and sync alive with the window closed
        if (Config.options?.clockApp?.reminders?.todoSync?.enable ?? false)
            RemindersSync.enabled; // Two-way Microsoft To Do sync
        if (Config.options?.clockApp?.phoneAlarm?.enable ?? true)
            PhoneAlarmService.enabled; // Mirrors the phone's next alarm over ADB
        if (Config.options?.health?.enable ?? true)
            HealthService.enabled; // Runs health_watch: failed services, crashes, new errors, disks
        if (Config.options?.iiTools?.enable ?? true)
            IiLinkService.enabled; // ii tools phone link: reads peers.json, runs ii_link only with a paired phone
        return true;
        case 4: {
        const timetable = Config.options?.calendar?.timetable;
        const hasCalendarSubscriptions = (timetable?.imports?.enable ?? false) || ((timetable?.subscriptions ?? []).length > 0);
        if (hasCalendarSubscriptions)
            CalendarSubscriptions.enabled;
        if (Config.options?.calendar?.timetable?.imports?.enable) {
            if (Config.options?.calendar?.timetable?.imports?.gmailIcs?.enable)
                GmailCalendarImport.enabled;
            if (Config.options?.calendar?.timetable?.imports?.outlook?.enable)
                OutlookCalendarImport.enabled;
            if (Config.options?.calendar?.timetable?.imports?.outlook?.icsAttachments?.enable)
                OutlookIcsImport.enabled;
        }
        if (Config.options?.calendar?.timetable?.birthdays?.enable)
            BirthdaysService.enabled;
        if (Config.options?.googleDrive?.enabled)
            GoogleDriveService.configured;
        if (Config.options?.appStats?.enable ?? false)
            AppStats.stateDir; // Instantiate only when usage tracking is enabled
        if ((Config.options?.appStats?.enable ?? false) && (Config.options?.screenTime?.enable ?? true))
            ScreenTimeLimits.enabled; // Daily limits: counts focused time and opens the block screen
        if (Config.options?.notes?.enable ?? true)
            NotesService.ready; // Touch singleton only when the notes feature is enabled
        if (Config.options?.modes?.enable ?? false)
            Modes.ready; // Touch singleton only when modes are enabled
        return true;
        }
        case 5:
        if (Config.options?.tiling?.enable)
            TilingAssistant.enabled; // Touch singleton: watches for window drags, does nothing while disabled
        if (Config.options?.launcher?.typeToSearch?.enable ?? false)
            TypeToSearch.armed; // Register binds only when type-to-search is enabled
        if (Config.options?.interactions?.touchGestures?.enable ?? true)
            TouchGestureService.enabled; // Start the touch helper only when gestures are enabled
        TabletButtons.enabled; // Registers the tablet button binds and IPC; idle while disabled
        if (Config.options?.bar?.workspaces?.arranger?.autoCloseGaps ?? false)
            WorkspaceArranger.enabled; // Start the arranger's watcher only when auto-close gaps is enabled
        // IconThemes is loaded by the settings page when its data is actually needed.
        IiIconPack.busy; // Touch singleton: registers the iconPack IPC; idle until Settings or IPC asks for something
        if (Config.options?.dictation?.enabled)
            DictationService.installed; // Touch singleton: registers the dictation keybind, whose surfaces are all optional
        if (Config.options?.budsLink?.enabled)
            BudsLinkService.serviceAvailable; // Touch singleton: candidate-aware BudsLink lifecycle
        // EarbudsControlService is created by the media/Bluetooth surfaces on demand.
        if (Config.options && Config.options.policies && Config.options.policies.phone !== 0) {
            KdeConnectService.available;
            PhoneContactsService.available;
            PhoneScrcpyService.available;
        }
        if (Config.options?.localMedia?.enabled) {
            LocalMediaService.hasSession; // Touch singleton: local media player service
            LocalMediaSelection.lastSelectionDescription; // Touch singleton: local media picker
        }
        root.applyOpenRgbIfEnabled();
        return true;
        default:
            return false;
        }
    }

    // Panel families. The list and the switch itself live on PanelFamily now — this file
    // owning a second copy of the family names is how the two drift apart.
    Connections {
        target: PanelFamily
        function onCurrentChanged() {
            HyprlandProfiles.syncPanelFamily();
            if (!PanelFamily.isLite)
                Qt.callLater(root.loadDeferredServices);
        }
    }

    // "Reduce motion" turns Hyprland's animations off too, in any family. Lite keeps them off
    // whatever the switch says, and leaving Lite must not undo a switch that is still on.
    readonly property bool reduceMotion: Config.ready
        && ((Config.options.appearance.reduceMotion ?? false) || Appearance.powerSaverMotionOff)
    onReduceMotionChanged: HyprlandProfiles.syncReduceMotion()

    function cyclePanelFamily() {
        PanelFamily.cycle();
    }

    function applyOpenRgbIfEnabled() {
        if (openRgbStartupApplied)
            return;
        if (!Config.ready)
            return;
        if (!(Config.options && Config.options.appearance && Config.options.appearance.openrgb && Config.options.appearance.openrgb.enable))
            return;
        if (!(Config.options && Config.options.appearance && Config.options.appearance.openrgb && Config.options.appearance.openrgb.applyOnStartup))
            return;
        openRgbStartupApplied = true;
        openRgbApplyProc.command = ["python3", openRgbApplyScript];
        openRgbApplyProc.running = false;
        openRgbApplyProc.running = true;
    }

    Connections {
        target: Config
        function onReadyChanged() {
            if (Config.ready)
                root.applyOpenRgbIfEnabled();
        }
    }

    Process {
        id: openRgbApplyProc
    }

    // Families are loaded by URL rather than as inline components: an inline `component: X {}`
    // compiles X and its whole import closure at startup even when that family is never active. With a URL,
    // nothing is compiled until the family is wanted.
    //
    // LazyLoader.setSource() compiles the component but never incubates it, and setActive(true)
    // before a component exists is a silent no-op, so `active` must depend on `source` to avoid
    // the family never loading when the two bindings settle in the wrong order.
    component PanelFamilyLoader: LazyLoader {
        required property string identifier
        required property string familyUrl
        property bool extraCondition: true
        readonly property bool wanted: Config.ready && PanelFamily.current === identifier && extraCondition
        source: wanted ? familyUrl : ""
        active: wanted && source !== ""
    }

    PanelFamilyLoader {
        identifier: "ii"
        familyUrl: Qt.resolvedUrl("panelFamilies/IllogicalImpulseFamily.qml")
    }

    PanelFamilyLoader {
        identifier: "tablet"
        familyUrl: Qt.resolvedUrl("panelFamilies/TabletFamily.qml")
    }

    PanelFamilyLoader {
        identifier: "lite"
        familyUrl: Qt.resolvedUrl("panelFamilies/LiteFamily.qml")
    }

    // Settings runs as a standalone process (apps/settingsApp/settings.qml)
    // launched by GlobalStates.openSettings / toggleSettings / openSettingsPage,
    // so closing it returns all of its RAM to the OS.

    // Welcome runs in-process so it shares Config, GlobalStates and the same
    // Quickshell lifecycle as Settings and is also destroyed on close.
    Loader {
        id: welcomeLoader
        property bool keptAlive: false
        active: Config.ready && (GlobalStates.welcomeOpen || keptAlive)
        asynchronous: true
        source: "modules/welcome/WelcomeWindow.qml"
    }

    Timer {
        id: welcomeUnloadTimer
        interval: 400
        onTriggered: if (!GlobalStates.welcomeOpen) welcomeLoader.keptAlive = false
    }

    Connections {
        target: GlobalStates
        function onWelcomeOpenChanged() {
            if (GlobalStates.welcomeOpen) {
                welcomeUnloadTimer.stop();
                welcomeLoader.keptAlive = true;
            } else if (welcomeLoader.keptAlive) {
                welcomeUnloadTimer.restart();
            }
        }
    }

    // The Welcome's stand-in while it is stepped aside for Edit Mode. A layer
    // surface rather than a smaller window: a Wayland toplevel cannot place
    // itself beside the toolbar, and this has to.
    // A number on each physical panel while the displays step asks which is
    // which. One surface per screen, so the answer is on the screen itself.
    LazyLoader {
        id: displayIdentifyLoader
        readonly property bool wanted: Config.ready && GlobalStates.displayIdentifyActive
        source: wanted ? "modules/welcome/WelcomeDisplayIdentifier.qml" : ""
        active: wanted && source !== ""
    }

    LazyLoader {
        id: welcomeCollapsedLoader
        readonly property bool wanted: Config.ready && GlobalStates.welcomeOpen && GlobalStates.welcomeCollapsed
        source: wanted ? "modules/welcome/WelcomeCollapsedPill.qml" : ""
        active: wanted && source !== ""
    }

    // ── The Welcome, when the setup script asked for one ─────────────────────
    //
    // A marker written by the SHELL would mean "I have greeted this user", and
    // that is a one-way door: after the first install it would never open
    // again - not on a reinstall, not after `./setup resetfirstrun`. Deciding
    // is the setup's job, and it already knows the difference between a first
    // install and an update (`INSTALL_FIRSTRUN`).
    //
    // So the setup asks in whichever way can work. If a shell is already
    // running it calls `qs -c ii ipc call welcome open` and this is not
    // involved at all. A real first install is run from a TTY with no shell to
    // answer - and `hyprctl reload` does not re-run exec-once, so it will not
    // start one - and there the setup leaves this file behind instead. Read
    // once, opened once, deleted.
    property bool welcomeRequested: false

    FileView {
        id: welcomeRequest
        path: Directories.welcomeRequestPath
        // No file is the normal state - every start without a pending request
        // would otherwise log a read failure - so the miss is silent and
        // onLoadFailed needs no handler.
        printErrors: false
        onLoaded: root.welcomeRequested = true
        Component.onCompleted: welcomeRequest.reload()
    }

    // Let the session draw itself before a window lands on top of it: on a
    // first login this runs while the bar and the wallpaper are still arriving.
    Timer {
        interval: 2500
        repeat: false
        running: root.welcomeRequested && Config.ready
        onTriggered: {
            root.welcomeRequested = false;
            Quickshell.execDetached(["rm", "-f", welcomeRequest.path]);
            // The clean workspace is `openWelcome`'s own business now — the
            // install's terminal is only the loudest case of the clutter every
            // way in has to get out from under.
            GlobalStates.openWelcome();
        }
    }

    // Shortcuts
    IpcHandler {
        target: "panelFamily"

        function cycle() {
            root.cyclePanelFamily();
        }

        /// Opens the chooser rather than switching. The cycle above stays for anyone who
        /// scripted it, but it is the wrong default: it walks through the family in between.
        function pick(): void {
            GlobalStates.shellSwitcherOpen = true;
        }

        function set(familyId: string): void {
            PanelFamily.select(familyId);
        }

        function list(): string {
            return PanelFamily.available.map(family => family.id).join("\n");
        }
    }

    GlobalShortcut {
        name: "panelFamilyCycle"
        description: "Cycles panel family"

        onPressed: root.cyclePanelFamily()
    }

    GlobalShortcut {
        name: "panelFamilyPicker"
        description: "Opens the shell chooser"

        onPressed: GlobalStates.shellSwitcherOpen = !GlobalStates.shellSwitcherOpen
    }
}
