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

    /// For apps with no toggle on their sidebar (upstream's Vitals and Weather).
    property bool showRailToggle: false
    property bool railExpanded: true

    signal backRequested()
    signal railToggled()
    signal closeRequested()

    implicitHeight: ClockStyle.topBarHeight

    Rectangle {
        anchors.fill: parent
        visible: root.pane
        radius: Math.round(26 * Appearance.rounding.scale)
        color: ClockStyle.colPane
    }

    RowLayout {
        anchors {
            fill: parent
            leftMargin: !root.pane ? ClockStyle.gapTiny
                : root.showBack ? (root.narrow ? 6 : 10) : (root.narrow ? 14 : 22)
            rightMargin: !root.pane ? ClockStyle.gapTiny : root.narrow ? 6 : 10
        }
        spacing: ClockStyle.gapSmall

        ClockIconButton {
            visible: root.showBack
            symbol: "arrow_back"
            tooltip: Translation.tr("Back")
            onClicked: root.backRequested()
        }

        ClockIconButton {
            visible: root.showRailToggle && !root.showBack
            symbol: root.railExpanded ? "menu_open" : "menu"
            tooltip: root.railExpanded ? Translation.tr("Collapse") : Translation.tr("Expand")
            onClicked: root.railToggled()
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

        ClockIconButton {
            id: closeButton
            visible: root.showClose
            symbol: "close"
            tooltip: Translation.tr("Close")
            onClicked: root.closeRequested()
        }
    }
}
