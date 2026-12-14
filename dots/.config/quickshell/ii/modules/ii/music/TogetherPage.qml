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

    property var controller: null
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

    readonly property bool named: nameField.text.trim().length > 0

    function start(op: string): void {
        MusicService.room(op, { name: nameField.text, code: codeBoxes.code,
            server: root.otherServer ? serverField.text : "" });
    }

    function set(key: string, value: var): void {
        MusicService.room("set", { key: key, value: value });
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

    component Setting: MusicToggle {
        property string key: ""
        checked: root.room[key] ?? false
        onToggled: checked => root.set(key, checked)
    }

    /// Plays this computer a touch earlier or later than the room says
    component Timing: Block {
        id: timing
        readonly property int offset: root.room.offset ?? 0
        topLeftRadius: AudioPlayerStyle.radiusBlock
        topRightRadius: AudioPlayerStyle.radiusBlock
        implicitHeight: timingColumn.implicitHeight + 28

        ColumnLayout {
            id: timingColumn
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: 16
            anchors.rightMargin: 12
            spacing: 8
            StyledText {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignLeft
                text: Translation.tr("Timing")
                font.pixelSize: 14
                font.weight: Font.Bold
                color: Appearance.colors.colOnSurface
            }
            Hint {
                text: Translation.tr("If you hear this computer behind the others, press Earlier. If it's ahead, press Later.")
            }
            Flow {
                Layout.fillWidth: true
                spacing: 8
                AudioPillButton {
                    label: Translation.tr("Later")
                    symbol: "remove"
                    onClicked: root.set("offset", timing.offset - 50)
                }
                StyledText {
                    width: 96
                    height: 44
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    text: (timing.offset > 0 ? "+" : "") + timing.offset + " ms"
                    font.family: Appearance.font.family.monospace
                    color: Appearance.colors.colOnSurface
                }
                AudioPillButton {
                    label: Translation.tr("Earlier")
                    symbol: "add"
                    onClicked: root.set("offset", timing.offset + 50)
                }
                AudioPillButton {
                    visible: timing.offset !== 0
                    label: Translation.tr("Reset")
                    onClicked: root.set("offset", 0)
                }
            }
        }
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

                Block {
                    implicitHeight: joinColumn.implicitHeight + 32

                    ColumnLayout {
                        id: joinColumn
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        anchors.margins: 16
                        spacing: 14
                        MusicHeading { Layout.fillWidth: true; text: Translation.tr("Join a room") }
                        CodeBoxes {
                            id: codeBoxes
                            Layout.fillWidth: true
                            onFilled: if ((root.room.join_on_code ?? true) && root.named && root.status === "off")
                                root.start("join")
                            onAccepted: if (joinButton.enabled) root.start("join")
                        }
                        Hint {
                            horizontalAlignment: Text.AlignHCenter
                            text: codeBoxes.complete && !root.named ? Translation.tr("Add your name above to join.")
                                : Translation.tr("Type the code, or paste it or an invite link.")
                        }
                        RowLayout {
                            Layout.alignment: Qt.AlignHCenter
                            spacing: 8
                            AudioPillButton {
                                symbol: "content_paste"
                                label: Translation.tr("Paste")
                                onClicked: codeBoxes.paste()
                            }
                            AudioPillButton {
                                id: joinButton
                                primary: true
                                symbol: "login"
                                label: Translation.tr("Join")
                                enabled: root.named && codeBoxes.complete
                                opacity: enabled ? 1 : 0.5
                                onClicked: root.start("join")
                            }
                        }
                    }
                }

                AudioPillButton {
                    Layout.alignment: Qt.AlignHCenter
                    symbol: "group_add"
                    label: Translation.tr("Start a room")
                    enabled: root.named
                    opacity: enabled ? 1 : 0.5
                    onClicked: root.start("create")
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: 6
                    spacing: 2
                    MusicHeading { Layout.fillWidth: true; Layout.leftMargin: 4; Layout.bottomMargin: 6; text: Translation.tr("When you join") }
                    Setting {
                        first: true
                        key: "join_on_code"
                        symbol: "bolt"
                        label: Translation.tr("Join as soon as the code is in")
                        hint: Translation.tr("No need to press Join")
                    }
                    Setting {
                        last: true
                        key: "sync_volume"
                        symbol: "volume_up"
                        label: Translation.tr("Follow the host's volume")
                        hint: Translation.tr("Yours comes back when you leave")
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2
                    MusicHeading { Layout.fillWidth: true; Layout.leftMargin: 4; Layout.bottomMargin: 6; text: Translation.tr("When you host") }
                    Setting {
                        first: true
                        key: "auto_approve"
                        symbol: "how_to_reg"
                        label: Translation.tr("Let people in without asking")
                        hint: Translation.tr("Anyone with the code joins at once")
                    }
                    Setting {
                        last: true
                        key: "auto_accept"
                        symbol: "playlist_add_check"
                        label: Translation.tr("Accept song suggestions")
                        hint: Translation.tr("Suggested songs go next in the queue without asking")
                    }
                }

                Timing {}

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
                    CodeBoxes {
                        Layout.fillWidth: true
                        readOnly: true
                        code: root.room.code ?? ""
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

            AudioPillButton {
                visible: root.inRoom && !root.hosting
                Layout.alignment: Qt.AlignHCenter
                primary: true
                symbol: "playlist_add"
                label: Translation.tr("Suggest a song")
                onClicked: root.controller?.selectTab("search")
            }

            ColumnLayout {
                visible: root.inRoom && !root.hosting && (root.room.mine?.length ?? 0) > 0
                Layout.fillWidth: true
                spacing: 6
                MusicHeading { Layout.fillWidth: true; Layout.leftMargin: 4; text: Translation.tr("Waiting for the host") }
                Repeater {
                    model: root.room.mine ?? []
                    delegate: Person {
                        required property var modelData
                        symbol: "hourglass_top"
                        title: modelData.title
                    }
                }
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

            ColumnLayout {
                visible: root.inRoom
                Layout.fillWidth: true
                Layout.topMargin: 6
                spacing: 2
                Setting {
                    visible: root.hosting
                    first: true
                    key: "auto_approve"
                    symbol: "how_to_reg"
                    label: Translation.tr("Let people in without asking")
                    hint: Translation.tr("Anyone with the code joins at once")
                }
                Setting {
                    visible: root.hosting
                    last: true
                    key: "auto_accept"
                    symbol: "playlist_add_check"
                    label: Translation.tr("Accept song suggestions")
                    hint: Translation.tr("Suggested songs go next in the queue without asking")
                }
                Setting {
                    visible: !root.hosting
                    first: true
                    last: true
                    key: "sync_volume"
                    symbol: "volume_up"
                    label: Translation.tr("Follow the host's volume")
                    hint: Translation.tr("Yours comes back when you leave")
                }
            }

            Timing { visible: root.inRoom }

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
            }
        }
    }
}
