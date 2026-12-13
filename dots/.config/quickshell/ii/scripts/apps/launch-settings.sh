#!/usr/bin/env bash
# Fast launcher for the standalone Settings app (apps/settingsApp/settings.qml).
# Uses a pre-generated local-QML module cache (QS_NO_FILE_VFS=1) for ~500 ms opens
# and falls back to apps/settingsApp/settings.qml if the cache cannot be built.
#
# Usage:
#   launch-settings.sh toggle
#   launch-settings.sh open [page] [subPage] [section]
#   launch-settings.sh quit
#   launch-settings.sh prewarm   (the shell, after start: compile changed QML ahead of an open)

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
SRC_APP_DIR="$REPO_ROOT/apps/settingsApp"
FALLBACK_ENTRY="$SRC_APP_DIR/settings.qml"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/quickshell/ii-settings-qml"
CACHE_ENTRY="$CACHE_DIR/runtime/settings.qml"

ACTION="${1:-open}"
PAGE="${2:-}"
SUBPAGE="${3:-}"
SECTION="${4:-}"

# Find any currently running standalone Settings entry (cached or fallback).
find_running_entry() {
    # One /proc scan for both: each pgrep costs 5-10 ms on every Super+S.
    local running
    running="$(pgrep -af -- "$CACHE_ENTRY|$FALLBACK_ENTRY" 2>/dev/null)" || return 1
    if [[ "$running" == *"$CACHE_ENTRY"* ]]; then
        printf '%s\n' "$CACHE_ENTRY"
    else
        printf '%s\n' "$FALLBACK_ENTRY"
    fi
}

if [[ "$ACTION" == "quit" ]]; then
    if RUNNING="$(find_running_entry)"; then
        qs -p "$RUNNING" ipc call settings quit >/dev/null 2>&1 || true
    fi
    exit 0
fi

if [[ "$ACTION" == "toggle" ]]; then
    if RUNNING="$(find_running_entry)"; then
        if qs -p "$RUNNING" ipc call settings quit >/dev/null 2>&1; then
            exit 0
        fi
    fi
fi

# Never beside a running Settings: a cache rebuild would swap files under it.
if [[ "$ACTION" == "prewarm" ]] && find_running_entry >/dev/null; then
    exit 0
fi

if [[ "$ACTION" == "open" ]]; then
    if RUNNING="$(find_running_entry)"; then
        if qs -p "$RUNNING" ipc call settings openTarget "$PAGE" "$SUBPAGE" "$SECTION" >/dev/null 2>&1; then
            exit 0
        fi
    fi
fi

# QML bodies are symlinks, but the file list and qmldir descriptors are
# snapshots. Follow the two source roots without descending into nested links.
module_index_current() {
    local changed
    changed="$(find -H "$SRC_APP_DIR/modules" "$SRC_APP_DIR/services" \
        -name '.*' -prune -o \( -type d -o -name qmldir \) \
        -newer "$STAMP_FILE" -print -quit)" || return 1
    [[ -z "$changed" ]]
}

STAMP_FILE="$CACHE_DIR/.stamp"
VERSION_FILE="$CACHE_DIR/.version"
EXPECTED_CACHE_VERSION="3"
ENTRY="$FALLBACK_ENTRY"
if [[ -f "$CACHE_ENTRY" && -f "$STAMP_FILE" && -f "$VERSION_FILE" \
      && "$(<"$VERSION_FILE")" == "$EXPECTED_CACHE_VERSION" \
      && ! "$SRC_APP_DIR/settings.qml" -nt "$STAMP_FILE" \
      && ! "$SRC_APP_DIR/SettingsSession.qml" -nt "$STAMP_FILE" \
      && ! "$SRC_APP_DIR/GlobalStates.qml" -nt "$STAMP_FILE" \
      && ! "$SCRIPT_DIR/ensure-settings-qml-cache.py" -nt "$STAMP_FILE" ]] && module_index_current; then
    ENTRY="$CACHE_ENTRY"
else
    if BUILT="$(python3 "$SCRIPT_DIR/ensure-settings-qml-cache.py" "$SRC_APP_DIR" "$CACHE_DIR" 2>/dev/null)" && [[ -f "$BUILT" ]]; then
        ENTRY="$BUILT"
    fi
fi

# After a shell update the first open compiled ~430 files (~3 s) behind an empty
# window. A prewarm loads Settings' code without showing it, once something it
# loads has changed since the last prewarm.
if [[ "$ACTION" == "prewarm" ]]; then
    [[ "$ENTRY" == "$CACHE_ENTRY" ]] || exit 0
    PREWARM_STAMP="$CACHE_DIR/.prewarmed"
    if [[ -f "$PREWARM_STAMP" && ! "$CACHE_ENTRY" -nt "$PREWARM_STAMP" ]]; then
        changed="$(find -L "$CACHE_DIR/qml" \( -path "$CACHE_DIR/qml/qs/scripts" -o -path "$CACHE_DIR/qml/qs/assets" \
            -o -path "$CACHE_DIR/qml/qs/defaults" -o -path "$CACHE_DIR/qml/qs/translations" \) -prune \
            -o -name '*.qml' -newer "$PREWARM_STAMP" -print -quit 2>/dev/null)" || true
        [[ -n "$changed" ]] || exit 0
    fi
    # Stamped with the start time, so a file changed during the run counts next time.
    started="$(mktemp "$CACHE_DIR/.prewarm.XXXXXX")"
    # On the real display, window hidden: offscreen has no layer-shell, and a service
    # that declares a PanelWindow then fails to load, taking the whole session with it.
    if II_SETTINGS_PREWARM=1 timeout 120 qs -p "$ENTRY" >/dev/null 2>&1 </dev/null; then
        mv -f "$started" "$PREWARM_STAMP"
    else
        rm -f "$started"
    fi
    exit 0
fi

II_SETTINGS_INITIAL_PAGE="$PAGE" \
II_SETTINGS_INITIAL_SUBPAGE="$SUBPAGE" \
II_SETTINGS_INITIAL_SECTION="$SECTION" \
setsid -f qs -p "$ENTRY" >/dev/null 2>&1 </dev/null
