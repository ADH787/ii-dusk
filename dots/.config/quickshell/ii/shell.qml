//@ pragma UseQApplication
//@ pragma Env QS_NO_RELOAD_POPUP=1
// Qt's compiled-QML cache, written to ~/.cache/quickshell/qmlcache. It only applies to types
// served as file: URLs, which the patched Quickshell (file-url-compile-cache.patch in
// ~/Projects/quickshell-fast) does; with a stock build it does nothing. Startup compiles
// ~2300 files otherwise, ~13 s of the QML loader thread.
//@ pragma Env QML_DISK_CACHE=qmlc-read,qmlc-write
//@ pragma Env QT_QUICK_CONTROLS_STYLE=Basic
//@ pragma Env QT_QUICK_FLICKABLE_WHEEL_DECELERATION=10000
// Qt allocates a depth-stencil renderbuffer per window (and per layer) for 2D opaque batching. The rendered
// output is identical without it; it only trades a little GPU time on heavy overdraw for ~20 MB per
// fullscreen window on HiDPI.
//@ pragma Env QSG_NO_DEPTH_BUFFER=1
// Qt sizes each window's texture atlas to the next power of two over the window, so every
// full-screen layer (background, desktop widgets, island, overview transition) got a
// 2048x2048 RGBA atlas (16 MB of VRAM) the moment it showed its first small image. The atlas
// only batches small icons/shapes; 512x512 holds everything up to 256 px and costs 1 MB
// instead of 4-16 MB per GL window across the shell.
//@ pragma Env QSG_ATLAS_WIDTH=512
//@ pragma Env QSG_ATLAS_HEIGHT=512
// No MALLOC_CONF pragma: jemalloc reads its options at the first allocation, before any pragma is
// applied, so it never reached the shell's own allocator; it only replaced the launcher's narenas:1
// for a crash-relaunched shell. The patched Quickshell compiles narenas:1 in (quickshell-build 0006).
// FFmpeg's hardware decoders on NVIDIA create a CUDA context on the first sound of a session
// (~40 MB that is never released). The shell only plays short sounds and two optional videos
// (lock screen wallpaper, video editor preview), so software decoding is enough.
//@ pragma Env QT_FFMPEG_DECODING_HW_DEVICE_TYPES=
//@ pragma Env QT_FFMPEG_ENCODING_HW_DEVICE_TYPES=
// Qt falls back to the basic render loop on NVIDIA's Wayland EGL, which renders every window in
// turn on the GUI thread. When the GPU has clocked down after a while idle, the driver spin-waits
// there for 50-200 ms and every GUI-driven animation (the overview's opening zoom first) jumps.
// This is applied conditionally in hyprland/env.lua when the active compositor GPU is NVIDIA and
// QSG_RENDER_LOOP is unset — `//@ pragma Env` calls qputenv() unconditionally and would force it on
// non-NVIDIA / hybrid-iGPU sessions and override `QSG_RENDER_LOOP=basic` from custom/env.lua.

// Remove two slashes below and adjust the value to change the UI scale
////@ pragma Env QT_SCALE_FACTOR=1

import QtQuick
import Quickshell
import Quickshell.Hyprland
import "modules/common"
// The scanner needs these directories for the generated qs.* modules. Their
// types are resolved by URL when each startup stage is actually needed.
import "services"
import "panelFamilies"
// Modules that are only loaded by URL (Qt.resolvedUrl panels, settings pages, welcome).
// Nothing imports them statically, so the scanner would never generate their qmldir.
import qs.modules.common.widgets.bluetooth.budslink
import qs.modules.ii.qanun
import qs.modules.ii.qanun.components
import qs.modules.ii.qanun.tabs
import qs.modules.settings.configs.ai
import qs.modules.settings.configs.apis
import qs.modules.settings.configs.background
import qs.modules.settings.configs.cheatsheet
import qs.modules.settings.configs.contextMenus
import qs.modules.settings.configs.devices
import qs.modules.settings.configs.dictation
import qs.modules.settings.configs.dock
import qs.modules.settings.configs.dockUtilities
import qs.modules.settings.configs.hyprland
import qs.modules.settings.configs.interface
import qs.modules.settings.configs.island
import qs.modules.settings.configs.language
import qs.modules.settings.configs.network
import qs.modules.settings.configs.overlays
import qs.modules.settings.configs.power
import qs.modules.settings.configs.presets
import qs.modules.settings.configs.sidebars
import qs.modules.settings.configs.startup
import qs.modules.settings.configs.widgets
import qs.modules.settings.configs.windows
import qs.modules.settings.configs.workspaces
import qs.modules.welcome
import qs.modules.welcome.tutorials

ShellRoot {
    id: root
    property bool runtimeWanted: false

    Component.onCompleted: {
        if (Qt.application) {
            Qt.application.applicationName = "quickshell";
            Qt.application.organizationName = "Unknown Organization";
            Qt.application.organizationDomain = "unknown.organization";
        }
        console.info("[Startup] Loading wallpaper, bar and Dynamic Island first");
    }

    LazyLoader {
        source: Qt.resolvedUrl("CoreDesktop.qml")
        active: source !== ""
    }

    // A real painted frame releases this stage. The short event-loop break
    // lets Wayland present it before compiling optional panels and services.
    Timer {
        interval: 120
        running: StartupState.desktopReady
        onTriggered: root.runtimeWanted = true
    }
    LazyLoader {
        id: remaining
        source: root.runtimeWanted ? Qt.resolvedUrl("ShellRuntime.qml") : ""
        active: root.runtimeWanted && source !== ""
        onActiveChanged: {
            if (active) console.info("[Startup] Loading remaining panels and services");
        }
    }

    // Every open right-click menu closes on a workspace switch (Super+number,
    // a touchpad swipe, a special workspace): ContextMenus.dismissAll.
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (event.name === "activespecialv2") {
                ContextMenus.dismissAll();
                return;
            }
            if (event.name !== "workspacev2")
                return;
            // Focus moving to a monitor whose workspace is already on screen
            // (the click that opened a menu there) is not a switch. Read before
            // HyprlandData refreshes: its update is an async hyprctl call.
            const id = parseInt(String(event.data).split(",")[0]);
            const onScreen = (HyprlandData.monitors ?? []).some(m => m?.activeWorkspace?.id === id);
            if (!onScreen)
                ContextMenus.dismissAll();
        }
    }
}
