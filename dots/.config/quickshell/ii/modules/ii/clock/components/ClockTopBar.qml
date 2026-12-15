import QtQuick
import QtQuick.Layouts
import qs.services
import qs.modules.common
import qs.modules.common.widgets

/**
 * The app bar, a pane of its own beside the sidebar: where you are in the expressive title
 * face, the actions for it, and close.
 */
Item {
    id: root

    property string title: ""
    property string subtitle: ""
    property bool showBack: false
    /// False when the window around the app brings its own close button.
    property bool showClose: true
    /// False where the bar is laid on a surface of its own.
    property bool pane: true
    /// A phone-width window keeps its room for the title and the actions.
    readonly property bool narrow: root.width < 560
    property real subtitleOpacity: 1
    default property alias actions: actionRow.data

    signal backRequested()
    signal closeRequested()

    implicitHeight: ClockStyle.topBarHeight
    /// Room kept at the right for the round close button, which sits outside the pane.
    readonly property real closeRoom: root.showClose ? root.implicitHeight + ClockStyle.paneGap : 0

    Rectangle {
        anchors.fill: parent
        anchors.rightMargin: root.closeRoom
        visible: root.pane
        radius: Math.round(26 * Appearance.rounding.scale)
        color: ClockStyle.colPane
    }

    RowLayout {
        anchors {
            fill: parent
            leftMargin: !root.pane ? ClockStyle.gapTiny
                : root.showBack ? (root.narrow ? 6 : 10) : (root.narrow ? 14 : 22)
            rightMargin: root.closeRoom + (!root.pane ? ClockStyle.gapTiny : root.narrow ? 6 : 10)
        }
        spacing: ClockStyle.gapSmall

        ClockIconButton {
            visible: root.showBack
            symbol: "arrow_back"
            tooltip: Translation.tr("Back")
            onClicked: root.backRequested()
        }

        ColumnLayout {
            Layout.fillWidth: true
            Layout.leftMargin: root.showBack || !root.pane ? ClockStyle.gapTiny : 0
            spacing: 0

            AnimatedStyledText {
                Layout.fillWidth: true
                text: root.title
                elide: Text.ElideRight
                font.family: ClockStyle.fontTitle
                font.variableAxes: ({ "wght": 740, "wdth": 112, "ROND": 100 })
                font.pixelSize: 20
                color: ClockStyle.colOnBackground
                animateChange: !ClockStyle.reducedMotion
            }

            StyledText {
                Layout.fillWidth: true
                visible: root.subtitle.length > 0
                opacity: root.subtitleOpacity
                text: root.subtitle
                elide: Text.ElideRight
                font.pixelSize: 12
                font.variableAxes: ({ "wght": 600, "wdth": 68, "ROND": 60 })
                color: ClockStyle.colSubtext
            }
        }

        RowLayout {
            id: actionRow
            spacing: ClockStyle.gapTiny
        }
    }

    WindowCloseButton {
        visible: root.showClose
        diameter: root.implicitHeight
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        onClicked: root.closeRequested()
    }
}
