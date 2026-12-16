import QtQuick
import QtQuick.Layouts
import qs.services
import qs.modules.common
import qs.modules.common.functions
import qs.modules.common.widgets
import qs.modules.ii.panadoro.components

/**
 * Focus time per day, stacked by tag. Every segment keeps its tag's colour, so the
 * chart answers both "when did I focus?" and "on what?" without a second graph.
 */
Item {
    id: root

    property var series: []
    property real chartHeight: 150
    property bool showLabels: true
    property int labelEvery: 1
    property color colEmpty: PanadoroStyle.colField
    property color colFallback: PanadoroStyle.colPrimary

    readonly property real maxValue: {
        let max = 0;
        for (const day of Array.from(root.series ?? []))
            max = Math.max(max, Number(day?.total ?? 0));
        return Math.max(1, max);
    }

    implicitHeight: root.chartHeight + (root.showLabels ? 22 : 0)

    RowLayout {
        anchors.fill: parent
        spacing: 3

        Repeater {
            model: root.series

            Item {
                id: barColumn
                required property var modelData
                required property int index

                readonly property real total: Number(barColumn.modelData?.total ?? 0)
                readonly property real totalHeight: (barColumn.total / root.maxValue) * root.chartHeight
                readonly property var pieces: {
                    const segments = Array.from(barColumn.modelData?.segments ?? []);
                    const out = [];
                    let offset = 0;
                    for (const segment of segments) {
                        const seconds = Math.max(0, Number(segment.seconds ?? 0));
                        if (seconds <= 0)
                            continue;
                        const height = barColumn.totalHeight * seconds / Math.max(1, barColumn.total);
                        out.push({ segment: segment, height: height, offset: offset });
                        offset += height;
                    }
                    return out;
                }

                Layout.fillWidth: true
                Layout.fillHeight: true

                Rectangle {
                    id: track
                    anchors {
                        left: parent.left
                        right: parent.right
                        bottom: labels.top
                        bottomMargin: root.showLabels ? 6 : 0
                    }
                    height: root.chartHeight
                    radius: PanadoroStyle.radiusSmall
                    color: root.colEmpty
                    opacity: 0.3
                }

                Item {
                    id: stack
                    anchors {
                        left: parent.left
                        right: parent.right
                        bottom: labels.top
                        bottomMargin: root.showLabels ? 6 : 0
                    }
                    height: barColumn.totalHeight

                    Repeater {
                        model: barColumn.pieces

                        Rectangle {
                            id: piece
                            required property var modelData
                            required property int index
                            readonly property bool isTop: piece.index === barColumn.pieces.length - 1
                            readonly property bool isBottom: piece.index === 0
                            readonly property real edgeRadius: Math.min(stack.width / 2, Math.max(0, piece.height / 2))

                            width: stack.width
                            height: Math.max(0, piece.modelData.height)
                            y: stack.height - piece.modelData.offset - piece.modelData.height
                            topLeftRadius: piece.isTop ? piece.edgeRadius : 0
                            topRightRadius: piece.isTop ? piece.edgeRadius : 0
                            bottomLeftRadius: piece.isBottom ? piece.edgeRadius : 0
                            bottomRightRadius: piece.isBottom ? piece.edgeRadius : 0
                            color: piece.modelData.segment?.tag
                                ? PanadoroStyle.tagColor(piece.modelData.segment.tag)
                                : root.colFallback

                            Behavior on height {
                                enabled: !PanadoroStyle.reducedMotion
                                NumberAnimation {
                                    duration: PanadoroStyle.motionSpatial.duration
                                    easing.type: Easing.BezierSpline
                                    easing.bezierCurve: PanadoroStyle.motionSpatial.bezierCurve
                                }
                            }
                        }
                    }
                }

                MouseArea {
                    id: hover
                    anchors {
                        left: parent.left
                        right: parent.right
                        bottom: labels.top
                        top: parent.top
                    }
                    hoverEnabled: true
                }

                StyledToolTip {
                    text: {
                        const day = barColumn.modelData;
                        if (!day)
                            return "";
                        const parts = [String(day.label ?? day.date ?? "") + " · "
                            + PanadoroStyle.durationShort(Math.round(Number(day.total ?? 0) / 60))];
                        for (const segment of Array.from(day.segments ?? []))
                            if (Number(segment.seconds ?? 0) > 0)
                                parts.push(String(segment.tag?.name ?? Translation.tr("Untagged")) + " "
                                    + PanadoroStyle.durationShort(Math.round(Number(segment.seconds) / 60)));
                        return parts.join("\n");
                    }
                    extraVisibleCondition: hover.containsMouse
                }

                RowLayout {
                    id: labels
                    anchors {
                        left: parent.left
                        right: parent.right
                        bottom: parent.bottom
                    }
                    visible: root.showLabels
                    height: 16

                    StyledText {
                        Layout.fillWidth: true
                        text: (barColumn.index % Math.max(1, root.labelEvery) === 0)
                            ? String(barColumn.modelData?.label ?? "") : ""
                        horizontalAlignment: Text.AlignHCenter
                        font.pixelSize: Appearance.font.pixelSize.smallest
                        color: PanadoroStyle.colSubtext
                        elide: Text.ElideRight
                    }
                }
            }
        }
    }
}
