pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.modules.common

/** The translation of the lyrics the media view is showing */
Singleton {
    id: root

    readonly property var options: Config.options.background.mediaMode
    readonly property string language: options.lyricsTranslationLanguage
    readonly property bool useSyncedLyrics: LyricsService.hasSyncedLines
    readonly property alias translations: translator.translations
    readonly property alias hasTranslations: translator.hasTranslations
    readonly property alias failed: translator.failed

    function forLine(text: string): string {
        return translator.forLine(text);
    }

    function retry() {
        translator.retry();
    }

    LyricsTranslator {
        id: translator
        language: root.language
        source: !root.options.showLyrics || LyricsService.mediaModeOpenCount === 0 ? []
            : root.useSyncedLyrics ? LyricsService.syncedLines.map(line => line.text)
            : LyricsService.plainLyrics.split("\n")
    }
}
