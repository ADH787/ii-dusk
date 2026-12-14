import QtQuick
import Quickshell
import qs
import qs.services
import qs.modules.common
import qs.modules.ii.dynamicIsland.core
import qs.modules.ii.lock
import "panelFamilies"

// Owns the actual ii wallpaper and bars for the entire engine generation.
// The rest of the family is loaded later; it never replaces these windows.
Scope {
    id: root

    readonly property bool activeFamily: Config.ready && Config.options.panelFamily === "ii"
    property bool barExtraCondition: true
    readonly property bool usingWrappedFrame: GlobalStates.barEnabled && Config.options.appearance.fakeScreenRounding === 3
    readonly property bool barBot: BarPlacement.bottom
    readonly property bool barVert: BarPlacement.vertical
    readonly property bool wallpaperReady: !Config.options.background.enable
        || Array.from(Quickshell.screens).every(screen => StartupState.wallpaperScreens.indexOf(screen.name) !== -1)

    readonly property bool firstFramesReady: Config.ready && (!activeFamily || (
        root.wallpaperReady
        && (!GlobalStates.barOpen || GlobalStates.connectModeActive || Array.from(GlobalStates.allowedScreens).every(
            screen => StartupState.barScreens.indexOf(screen.name) !== -1))
        && (!IslandPolicy.enabled || StartupState.islandReady)))

    onFirstFramesReadyChanged: {
        if (firstFramesReady) StartupState.finish();
    }

    Component.onCompleted: {
        MaterialThemeLoader.reapplyTheme();
        Wallpapers.load();
        ConflictKiller.load();
        Qt.callLater(root.updateBarExtraCondition);
        if (firstFramesReady) StartupState.finish();
    }

    // A missing wallpaper, hidden output or failed bar must not prevent Settings,
    // notification handling and recovery controls from becoming available.
    Timer {
        interval: 8000
        running: Config.ready && !StartupState.desktopReady
        onTriggered: {
            console.warn("[Startup] First-frame wait timed out; loading recovery controls");
            StartupState.finish();
        }
    }

    onUsingWrappedFrameChanged: updateBarExtraCondition()
    onBarBotChanged: updateBarExtraCondition()
    onBarVertChanged: updateBarExtraCondition()

    function updateBarExtraCondition() {
        if (!usingWrappedFrame) return;
        barExtraCondition = false;
        Qt.callLater(() => barExtraCondition = true);
    }

    // At boot the bar waits for the island's first frame, then builds in one go. Built
    // asynchronously it gets only a few ms per rendered frame and takes over a second
    // longer; built in one go beside the island it holds the island's frame back.
    // Only the notch reports its first frame.
    readonly property bool barMayBuild: IslandPolicy.style !== "notch" || StartupState.islandReady
        || root.islandWaitOver || StartupState.desktopReady
    property bool islandWaitOver: false
    Timer {
        interval: 1500
        running: root.wallpaperReady && !root.barMayBuild
        onTriggered: root.islandWaitOver = true
    }

    BarPopupService {}

    // The lock screen is part of the first paint, not the "remaining panels" stage: with
    // launchOnStartup it has to cover the session before the bar and island show. It is
    // family-independent, so it lives here and the families no longer load it.
    PanelUrlLoader {
        panelUrl: Qt.resolvedUrl("modules/ii/lock/Lock.qml")
        priority: 6
    }
    PanelUrlLoader {
        extraCondition: root.activeFamily && Config.options.background.enable
        panelUrl: Qt.resolvedUrl("modules/ii/background/Background.qml")
        priority: 5
    }
    PanelUrlLoader {
        extraCondition: GlobalStates.barEnabled && root.activeFamily && (root.wallpaperReady || StartupState.desktopReady) && !BarPlacement.vertical && root.barMayBuild && root.barExtraCondition && !GlobalStates.connectModeActive
        asyncLoad: StartupState.desktopReady
        panelUrl: Qt.resolvedUrl("modules/ii/bar/Bar.qml")
        priority: 4
    }
    PanelUrlLoader {
        extraCondition: GlobalStates.barEnabled && root.activeFamily && (root.wallpaperReady || StartupState.desktopReady) && BarPlacement.vertical && root.barMayBuild && root.barExtraCondition && !GlobalStates.connectModeActive
        asyncLoad: StartupState.desktopReady
        panelUrl: Qt.resolvedUrl("modules/ii/verticalBar/VerticalBar.qml")
        priority: 4
    }
    PanelUrlLoader {
        extraCondition: root.activeFamily && (root.wallpaperReady || StartupState.desktopReady) && IslandPolicy.enabled
        panelUrl: Qt.resolvedUrl("modules/ii/dynamicIsland/DynamicIsland.qml")
        priority: 4
    }
}
