pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell

import qs.services
import qs.modules.common
import qs.modules.common.widgets
import qs.modules.ii.audioPlayer.components

/** Listen together: start or join a room, and see who is in it. Rooms work with Metrolist's. */
Item {
    id: root

    readonly property var room: MusicService.together
    readonly property string status: root.room.status ?? "off"
    readonly property bool inRoom: root.status === "in"
    readonly property bool hosting: root.inRoom && root.room.role === "host"
    property bool otherServer: false
    property string copied: ""
    // The fields bind to these, not to `room`: every player update replaces `room`,
    // which would overwrite what is being typed
    readonly property string savedName: root.room.name ?? ""
    readonly property string savedServer: root.room.custom ? root.room.server : ""

    function copy(what: string, text: string): void {
        Quickshell.clipboardText = text;
        root.copied = what;
        copiedTimer.restart();
    }

    function start(op: string): void {
        MusicService.room(op, { name: nameField.text, code: codeField.text,
            server: root.otherServer ? serverField.text : "" });
    }

    Timer {
        id: copiedTimer
        interval: 1800
        onTriggered: root.copied = ""
    }

    // Asks the player for the saved name and any room already open
    Component.onCompleted: MusicService.room("hello")

    component Block: Rectangle {
        Layout.fillWidth: true
        color: AudioPlayerStyle.colField
        radius: AudioPlayerStyle.radiusBlock
    }

    component Hint: StyledText {
        Layout.fillWidth: true
        horizontalAlignment: Text.AlignLeft
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
        color: Appearance.colors.colSubtext
        font.pixelSize: 12
    }

    /// Someone in the room, asking to be, or a song they suggest
    component Person: Block {
        id: person
        property string symbol: "person"
        property string title: ""
        property string detail: ""
        default property alias actions: actionRow.data
        implicitHeight: Math.max(60, personRow.implicitHeight + 18)

        RowLayout {
            id: personRow
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: 14
            anchors.rightMargin: 10
            spacing: 12
            MaterialShapeWrappedMaterialSymbol {
                text: person.symbol
                iconSize: 18
                padding: 9
                shape: MaterialShape.Shape.Circle
                color: Appearance.colors.colSecondaryContainer
                colSymbol: Appearance.colors.colOnSecondaryContainer
            }
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 0
                StyledText {
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignLeft
                    textFormat: Text.PlainText
                    text: person.title
                    elide: Text.ElideRight
                    font.pixelSize: 14
                    font.weight: Font.Bold
                    color: Appearance.colors.colOnSurface
                }
                Hint {
                    visible: text.length > 0
                    text: person.detail
                }
            }
            RowLayout {
                id: actionRow
                spacing: 4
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
            width: Math.min(flick.width, 620)
            x: Math.max(0, (flick.width - width) / 2)
            spacing: 14

            Hint {
                visible: text.length > 0
                Layout.leftMargin: 4
                color: Appearance.colors.colError
                font.pixelSize: 13
                text: root.room.error ? Translation.tr(root.room.error) : ""
            }

            // ── not in a room ──
            ColumnLayout {
                visible: root.status === "off"
                Layout.fillWidth: true
                spacing: 14

                Hint {
                    Layout.leftMargin: 4
                    font.pixelSize: 13
                    text: Translation.tr("Hear the same music at the same moment as your friends. Rooms work with Metrolist.")
                }

                MaterialTextField {
                    id: nameField
                    Layout.fillWidth: true
                    placeholderText: Translation.tr("Your name in the room")
                    maximumLength: 30
                    text: root.savedName
                }

                AudioPillButton {
                    primary: true
                    symbol: "group_add"
                    label: Translation.tr("Start a room")
                    enabled: nameField.text.trim().length > 0
                    opacity: enabled ? 1 : 0.5
                    onClicked: root.start("create")
                }

                MusicHeading {
                    Layout.fillWidth: true
                    Layout.topMargin: 6
                    Layout.leftMargin: 4
                    text: Translation.tr("Join a room")
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 10
                    MaterialTextField {
                        id: codeField
                        Layout.fillWidth: true
                        placeholderText: Translation.tr("Room code or invite link")
                        maximumLength: 300
                        font.capitalization: text.includes("/") ? Font.MixedCase : Font.AllUppercase
                        onAccepted: if (joinButton.enabled) root.start("join")
                    }
                    AudioPillButton {
                        id: joinButton
                        symbol: "login"
                        label: Translation.tr("Join")
                        enabled: nameField.text.trim().length > 0 && codeField.text.trim().length > 0
                        opacity: enabled ? 1 : 0.5
                        onClicked: root.start("join")
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: 6
                    spacing: 10
                    Hint {
                        Layout.leftMargin: 4
                        text: Translation.tr("The room server sees your name and what the room plays.")
                    }
                    M3EChip {
                        label: Translation.tr("Other server")
                        selected: root.otherServer
                        onClicked: root.otherServer = !root.otherServer
                    }
                }

                MaterialTextField {
                    id: serverField
                    visible: root.otherServer
                    Layout.fillWidth: true
                    placeholderText: "wss://…/ws"
                    text: root.savedServer
                }
                Component.onCompleted: root.otherServer = root.room.custom ?? false
            }

            // ── on the way in, or finding the way back ──
            Block {
                visible: ["connecting", "waiting", "reconnecting"].includes(root.status)
                implicitHeight: waiting.implicitHeight + 40

                ColumnLayout {
                    id: waiting
                    anchors.centerIn: parent
                    width: parent.width - 32
                    spacing: 14
                    MaterialLoadingIndicator {
                        Layout.alignment: Qt.AlignHCenter
                        loading: parent.visible
                    }
                    StyledText {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.Wrap
                        color: Appearance.colors.colOnSurface
                        text: root.status === "waiting" ? Translation.tr("Waiting for the host to let you in…")
                            : root.status === "reconnecting" ? Translation.tr("Reconnecting…")
                            : Translation.tr("Connecting…")
                    }
                    AudioPillButton {
                        Layout.alignment: Qt.AlignHCenter
                        label: root.status === "reconnecting" ? Translation.tr("Leave room") : Translation.tr("Cancel")
                        onClicked: MusicService.room("leave")
                    }
                }
            }

            // ── in a room ──
            Block {
                visible: root.inRoom
                implicitHeight: codeColumn.implicitHeight + 36

                ColumnLayout {
                    id: codeColumn
                    anchors.centerIn: parent
                    width: parent.width - 32
                    spacing: 10
                    StyledText {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        text: root.room.code ?? ""
                        font.family: Appearance.font.family.monospace
                        font.pixelSize: 34
                        font.letterSpacing: 4
                        font.weight: Font.Bold
                        color: Appearance.colors.colOnSurface
                    }
                    StyledText {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.Wrap
                        color: Appearance.colors.colSubtext
                        font.pixelSize: 12
                        text: root.hosting ? Translation.tr("Everyone in the room hears what you play.")
                            : root.room.held ? Translation.tr("Paused just for you. Press play to catch up.")
                            : Translation.tr("The host chooses the music. Play any song to suggest it.")
                    }
                    RowLayout {
                        Layout.alignment: Qt.AlignHCenter
                        spacing: 8
                        AudioPillButton {
                            symbol: "content_copy"
                            label: root.copied === "code" ? Translation.tr("Copied") : Translation.tr("Copy code")
                            onClicked: root.copy("code", root.room.code)
                        }
                        AudioPillButton {
                            symbol: "link"
                            label: root.copied === "link" ? Translation.tr("Copied") : Translation.tr("Copy invite link")
                            onClicked: root.copy("link", "https://metrolist.cc/listen?code=" + root.room.code)
                        }
                    }
                }
            }

            Hint {
                visible: root.inRoom && text.length > 0
                Layout.leftMargin: 4
                text: root.room.note ? Translation.tr(root.room.note) : ""
            }

            ColumnLayout {
                visible: root.hosting && (root.room.requests?.length ?? 0) > 0
                Layout.fillWidth: true
                spacing: 6
                MusicHeading { Layout.fillWidth: true; Layout.leftMargin: 4; text: Translation.tr("Asking to join") }
                Repeater {
                    model: root.room.requests ?? []
                    delegate: Person {
                        id: request
                        required property var modelData
                        symbol: "person_add"
                        title: request.modelData.name
                        AudioPillButton {
                            primary: true
                            label: Translation.tr("Let in")
                            onClicked: MusicService.room("approve", { user: request.modelData.id })
                        }
                        AudioIconButton {
                            symbol: "close"
                            tip: Translation.tr("Decline")
                            onClicked: MusicService.room("reject", { user: request.modelData.id })
                        }
                    }
                }
            }

            ColumnLayout {
                visible: root.hosting && (root.room.suggestions?.length ?? 0) > 0
                Layout.fillWidth: true
                spacing: 6
                MusicHeading { Layout.fillWidth: true; Layout.leftMargin: 4; text: Translation.tr("Suggested songs") }
                Repeater {
                    model: root.room.suggestions ?? []
                    delegate: Person {
                        id: suggestion
                        required property var modelData
                        symbol: "music_note"
                        title: suggestion.modelData.title
                        detail: [suggestion.modelData.artist, suggestion.modelData.from].filter(x => x).join(" · ")
                        AudioPillButton {
                            primary: true
                            label: Translation.tr("Play next")
                            onClicked: MusicService.room("accept", { suggestion: suggestion.modelData.id })
                        }
                        AudioIconButton {
                            symbol: "close"
                            tip: Translation.tr("Dismiss")
                            onClicked: MusicService.room("dismiss", { suggestion: suggestion.modelData.id })
                        }
                    }
                }
            }

            ColumnLayout {
                visible: root.inRoom
                Layout.fillWidth: true
                spacing: 6
                MusicHeading { Layout.fillWidth: true; Layout.leftMargin: 4; text: Translation.tr("In the room") }
                Repeater {
                    model: root.room.users ?? []
                    delegate: Person {
                        id: member
                        required property var modelData
                        readonly property bool me: member.modelData.id === root.room.me
                        symbol: member.modelData.host ? "star" : "person"
                        title: member.modelData.name
                        detail: [member.me ? Translation.tr("You") : "",
                            member.modelData.host ? Translation.tr("Host") : "",
                            member.modelData.connected ? "" : Translation.tr("Offline")].filter(x => x).join(" · ")
                        AudioIconButton {
                            visible: root.hosting && !member.me && member.modelData.connected
                            symbol: "star"
                            tip: Translation.tr("Make host")
                            onClicked: MusicService.room("host", { user: member.modelData.id })
                        }
                        AudioIconButton {
                            visible: root.hosting && !member.me
                            symbol: "person_remove"
                            tip: Translation.tr("Remove")
                            onClicked: MusicService.room("kick", { user: member.modelData.id })
                        }
                    }
                }
            }

            RowLayout {
                visible: root.inRoom
                Layout.fillWidth: true
                Layout.topMargin: 4
                spacing: 8
                AudioPillButton {
                    symbol: "logout"
                    label: Translation.tr("Leave room")
                    onClicked: MusicService.room("leave")
                }
                AudioPillButton {
                    visible: !root.hosting
                    symbol: "sync"
                    label: Translation.tr("Sync now")
                    onClicked: MusicService.room("resync")
                }
                Item { Layout.fillWidth: true }
                M3EChip {
                    visible: root.hosting
                    label: Translation.tr("Let people in without asking")
                    selected: root.room.auto ?? false
                    onClicked: MusicService.room("auto", { on: !root.room.auto })
                }
            }
        }
    }
}
