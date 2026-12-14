pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts

import qs.modules.common
import qs.modules.common.widgets
import qs.modules.ii.audioPlayer.components

/** A switch row of a group: the outer corners of the group are round, the ones between rows are tight */
Rectangle {
    id: root

    property bool first: false
    property bool last: false
    property string symbol: ""
    property string label: ""
    property string hint: ""
    property bool checked: false
    signal toggled(bool checked)

    Layout.fillWidth: true
    implicitHeight: row.implicitHeight + 24
    color: AudioPlayerStyle.colField
    topLeftRadius: first ? AudioPlayerStyle.radiusBlock : AudioPlayerStyle.radiusJoin
    topRightRadius: topLeftRadius
    bottomLeftRadius: last ? AudioPlayerStyle.radiusBlock : AudioPlayerStyle.radiusJoin
    bottomRightRadius: bottomLeftRadius

    MouseArea {
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onClicked: root.toggled(!root.checked)
    }
    RowLayout {
        id: row
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.leftMargin: 14
        anchors.rightMargin: 16
        spacing: 14
        MaterialShapeWrappedMaterialSymbol {
            text: root.symbol
            iconSize: 18
            padding: 9
            shape: root.checked ? MaterialShape.Shape.Cookie9Sided : MaterialShape.Shape.Circle
            color: Appearance.colors.colSecondaryContainer
            colSymbol: Appearance.colors.colOnSecondaryContainer
        }
        ColumnLayout {
            Layout.fillWidth: true
            spacing: 0
            StyledText {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignLeft
                wrapMode: Text.Wrap
                color: Appearance.colors.colOnSurface
                font.pixelSize: 14
                font.weight: Font.Bold
                text: root.label
            }
            StyledText {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignLeft
                wrapMode: Text.Wrap
                color: Appearance.colors.colSubtext
                font.pixelSize: 12
                text: root.hint
            }
        }
        StyledSwitch {
            checked: root.checked
            checkable: false
            onClicked: root.toggled(!root.checked)
        }
    }
}
