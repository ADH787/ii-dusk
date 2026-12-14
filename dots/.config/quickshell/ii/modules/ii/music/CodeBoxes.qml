pragma ComponentBehavior: Bound

import QtQuick

import qs.modules.common
import qs.modules.common.widgets

/**
 * A room code, one box per character, in two halves. One unseen field takes the keys, so
 * typing, deleting and pasting a code or an invite link work as in any field.
 */
Item {
    id: root

    readonly property int length: 8
    property bool readOnly: false
    property string code: ""
    readonly property bool complete: root.code.length === root.length
    /// The last box was just filled by typing or pasting
    signal filled()
    signal accepted()

    readonly property real gap: 6
    readonly property real halfGap: 14
    readonly property real cell: Math.max(24, Math.min(52,
        Math.floor((root.width - root.gap * (root.length - 2) - root.halfGap) / root.length)))

    implicitWidth: 52 * root.length + root.gap * (root.length - 2) + root.halfGap
    implicitHeight: Math.round(root.cell * 1.2)

    /// The code out of what was typed or pasted; the player reads it the same way
    function clean(text: string): string {
        const link = text.match(/(?:[?&](?:code|r)=|listen-together\/)([A-Za-z0-9]+)/);
        // Codes never use O or I, so those can only mean the digits
        return (link ? link[1] : text).toUpperCase().replace(/O/g, "0").replace(/I/g, "1")
            .replace(/[^A-Z0-9]/g, "").slice(0, root.length);
    }

    function paste(): void {
        input.selectAll();
        input.paste();
        input.forceActiveFocus();
    }

    onCodeChanged: if (input.text !== root.code) input.text = root.code

    TextInput {
        id: input
        width: 1
        height: 1
        opacity: 0
        readOnly: root.readOnly
        activeFocusOnTab: !root.readOnly
        inputMethodHints: Qt.ImhNoPredictiveText | Qt.ImhUppercaseOnly
        onTextEdited: {
            const was = root.complete;
            const next = root.clean(input.text);
            input.text = next;
            root.code = next;
            if (root.complete && !was)
                root.filled();
        }
        onAccepted: root.accepted()
    }

    Row {
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: root.gap

        Repeater {
            model: root.length
            delegate: Item {
                id: slot
                required property int index
                readonly property bool current: !root.readOnly && input.activeFocus
                    && slot.index === Math.min(root.code.length, root.length - 1)
                // The first box of the second half stands further off
                width: root.cell + (slot.index === root.length / 2 ? root.halfGap - root.gap : 0)
                height: root.implicitHeight

                Rectangle {
                    anchors.right: parent.right
                    width: root.cell
                    height: parent.height
                    radius: Appearance.rounding.small
                    color: slot.current ? Appearance.colors.colSecondaryContainer
                        : Appearance.m3colors.m3surfaceContainerHighest

                    StyledText {
                        anchors.centerIn: parent
                        text: root.code.charAt(slot.index)
                        textFormat: Text.PlainText
                        font.family: Appearance.font.family.monospace
                        font.pixelSize: Math.round(root.cell * 0.55)
                        font.weight: Font.Bold
                        color: slot.current ? Appearance.colors.colOnSecondaryContainer : Appearance.colors.colOnSurface
                    }
                    // Where the next character goes
                    Rectangle {
                        anchors.horizontalCenter: parent.horizontalCenter
                        anchors.bottom: parent.bottom
                        anchors.bottomMargin: 8
                        visible: slot.current && !root.complete
                        width: parent.width * 0.45
                        height: 2
                        radius: 1
                        color: Appearance.colors.colOnSecondaryContainer
                    }
                }
            }
        }
    }

    // Focus on release: the window hands the keys back on every press
    MouseArea {
        anchors.fill: parent
        enabled: !root.readOnly
        cursorShape: Qt.IBeamCursor
        acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
        onClicked: mouse => {
            if (mouse.button === Qt.LeftButton)
                input.forceActiveFocus();
            else
                root.paste();
        }
    }
}
