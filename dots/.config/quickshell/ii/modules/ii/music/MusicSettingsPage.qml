pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import QtQuick.Controls

import qs.services
import qs.modules.common
import qs.modules.common.widgets
import qs.modules.ii.audioPlayer.components
import "MusicFormat.js" as Fmt

/** How much the player keeps on disk, and whether it carries on by itself. */
Item {
    id: root

    readonly property var s: MusicService.settings
    readonly property var sizes: MusicService.cacheSizes
    readonly property var capChoices: [
        { mb: 0, label: Translation.tr("Off") }, { mb: 256, label: "256 MB" }, { mb: 512, label: "512 MB" },
        { mb: 1024, label: "1 GB" }, { mb: 2048, label: "2 GB" }, { mb: 5120, label: "5 GB" }
    ]

    /// A row of a group: the outer corners of the group are round, the ones between rows are tight
    component Block: Rectangle {
        property bool first: false
        property bool last: false
        Layout.fillWidth: true
        color: AudioPlayerStyle.colField
        topLeftRadius: first ? AudioPlayerStyle.radiusBlock : AudioPlayerStyle.radiusJoin
        topRightRadius: topLeftRadius
        bottomLeftRadius: last ? AudioPlayerStyle.radiusBlock : AudioPlayerStyle.radiusJoin
        bottomRightRadius: bottomLeftRadius
    }

    component Title: StyledText {
        Layout.fillWidth: true
        horizontalAlignment: Text.AlignLeft
        wrapMode: Text.Wrap
        color: Appearance.colors.colOnSurface
        font.pixelSize: 14
        font.weight: Font.Bold
    }

    component Hint: StyledText {
        Layout.fillWidth: true
        horizontalAlignment: Text.AlignLeft
        wrapMode: Text.Wrap
        color: Appearance.colors.colSubtext
        font.pixelSize: 12
    }

    component Cache: Block {
        id: row
        property string what: ""
        property string label: ""
        property string hint: ""
        implicitHeight: cacheRow.implicitHeight + 20

        RowLayout {
            id: cacheRow
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: 16
            anchors.rightMargin: 10
            spacing: 12
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 0
                Title { text: row.label }
                Hint { text: row.hint }
            }
            StyledText {
                text: Fmt.bytes(root.sizes[row.what])
                color: Appearance.colors.colSubtext
                font.pixelSize: 13
                font.variableAxes: AudioPlayerStyle.axesCondensed
            }
            AudioPillButton {
                label: Translation.tr("Clear")
                onClicked: MusicService.clearCache(row.what)
            }
        }
    }

    Flickable {
        id: flick
        anchors.fill: parent
        anchors.margins: 12
        contentWidth: width
        contentHeight: col.implicitHeight + 12
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: StyledScrollBar {}
        WheelScroll {}

        ColumnLayout {
            id: col
            width: Math.min(flick.width, 720)
            x: Math.max(0, (flick.width - width) / 2)
            spacing: 18

            Hint {
                visible: !(root.s.ytmusicapi ?? true)
                color: Appearance.colors.colError
                text: Translation.tr("python-ytmusicapi is not installed, so search will not work. Install it with: sudo pacman -S python-ytmusicapi")
            }
            Hint {
                visible: !(root.s.mpv ?? true) || !(root.s.yt_dlp ?? true)
                color: Appearance.colors.colError
                text: Translation.tr("mpv and yt-dlp are both needed to play music.")
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 2

                MusicToggle {
                    first: true
                    symbol: "radio"
                    label: Translation.tr("Keep playing similar songs")
                    hint: Translation.tr("When the queue runs out, continue with YouTube Music's radio")
                    checked: root.s.autoplay_radio ?? true
                    onToggled: checked => MusicService.saveSettings({ "autoplay_radio": checked })
                }
                MusicToggle {
                    last: true
                    symbol: "download"
                    label: Translation.tr("Download songs I like")
                    hint: Translation.tr("Liking a song also saves it for offline. Downloads use %1 now and are never removed by the limit below.").arg(Fmt.bytes(MusicService.dlBytes))
                    checked: root.s.auto_download_likes ?? false
                    onToggled: checked => MusicService.saveSettings({ "auto_download_likes": checked })
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 8
                MusicHeading { Layout.fillWidth: true; Layout.leftMargin: 4; text: Translation.tr("Keep played songs on disk") }
                Hint {
                    Layout.leftMargin: 4
                    text: Translation.tr("Saved songs start instantly and play offline. The oldest are removed when the limit is reached.")
                }
                Flow {
                    Layout.fillWidth: true
                    spacing: 8
                    Repeater {
                        model: root.capChoices
                        delegate: M3EChip {
                            required property var modelData
                            label: modelData.label
                            selected: (root.s.audio_cache_mb ?? 1024) === modelData.mb
                            onClicked: MusicService.saveSettings({ "audio_cache_mb": modelData.mb })
                        }
                    }
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 2
                MusicHeading {
                    Layout.fillWidth: true
                    Layout.leftMargin: 4
                    Layout.bottomMargin: 6
                    text: Translation.tr("Stored on this computer")
                }
                Cache { first: true; what: "audio"; label: Translation.tr("Songs"); hint: Translation.tr("Audio kept for instant and offline playback") }
                Cache { what: "art"; label: Translation.tr("Covers"); hint: Translation.tr("Album art, capped at %1 MB").arg(root.s.art_cache_mb ?? 200) }
                Cache { what: "lyrics"; label: Translation.tr("Lyrics"); hint: Translation.tr("Synced and plain lyrics") }
                Cache { last: true; what: "search"; label: Translation.tr("Searches"); hint: Translation.tr("Results are reused for an hour") }
            }

            Hint {
                text: Translation.tr("Settings are saved to %1").arg(root.s.path ?? "")
            }
            Hint {
                visible: MusicService.saveError !== ""
                text: MusicService.saveError
                color: Appearance.colors.colError
            }
        }
    }
}
