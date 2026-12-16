import QtQuick
import qs.services
import qs.modules.common

/** The round close button at the right of an app window's top bar (as in Settings) */
RippleButton {
    id: root

    property real diameter: 56

    implicitWidth: root.diameter
    implicitHeight: root.diameter
    buttonRadius: Appearance.rounding.full

    colBackground: Appearance.colors.colLayer2
    colBackgroundHover: Appearance.colors.colLayer2Hover
    colRipple: Appearance.colors.colLayer2Active

    scale: root.down ? 0.92 : (root.hovered ? 1.06 : 1.0)
    Behavior on scale {
        NumberAnimation {
            duration: Appearance.dur(150)
            easing.type: Easing.OutBack
        }
    }

    contentItem: MaterialSymbol {
        anchors.centerIn: parent
        horizontalAlignment: Text.AlignHCenter
        text: "close"
        iconSize: 20
        color: Appearance.colors.colOnLayer2
    }
}
