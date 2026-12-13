pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import qs.modules.common
import qs.modules.common.widgets

/**
 * Material 3 Expressive multi-group stacked context / dropdown menu.
 *
 * Groups stack with a 3px gap; outer group corners use 22px radius and inner
 * joins use 8px radius (matching Expressive File Manager's menu.tsx). Row
 * corners that meet a group corner are concentric with it (radius − 6px pad).
 * Lazily mounted via an internal Loader so it keeps 0 scene-graph overhead when closed.
 * A row with `submenu` (groups again) opens a second stack beside it, one level deep.
 * A stack taller than the window scrolls.
 * Zero shell-service dependencies (safe for standalone apps/ processes).
 */
Item {
    id: root

    property bool opened: false
    property real anchorX: 0
    property real anchorY: 0
    property string align: "left"     // "left" | "right"
    property real menuWidth: 240
    // The group surface. Hosts that open the menu over a surface of the same
    // colour (a side sheet on surfaceContainerHigh) raise it one step.
    property color surfaceColor: Appearance.m3colors.m3surfaceContainerHigh
    property real subWidth: 240
    property var groups: []           // array of arrays: [[{ icon, themeIcon, label, shortcut, checked, danger, disabled, onClick, submenu }]]
    property var subGroups: []
    property string subOwner: ""      // label of the row the second stack belongs to
    property real subAnchorY: 0
    property bool mirrored: false     // right to left: submenus open towards the left
    property var _onCloseCallback: null

    signal closed()

    anchors.fill: parent
    z: 100
    visible: opened

    function openAtPoint(x: real, y: real, menuGroups, opts): void {
        if (root._onCloseCallback) {
            const prev = root._onCloseCallback;
            root._onCloseCallback = null;
            prev();
        }
        root.subGroups = [];
        root.subOwner = "";
        root.anchorX = x;
        root.anchorY = y;
        root.groups = Array.isArray(menuGroups) ? menuGroups : [];
        root.align = (opts && opts.align) ? String(opts.align) : "left";
        root.menuWidth = (opts && opts.width) ? Number(opts.width) : 240;
        root.subWidth = (opts && opts.subWidth) ? Number(opts.subWidth) : root.menuWidth;
        root._onCloseCallback = (opts && opts.onClose) ? opts.onClose : null;
        root.opened = true;
    }

    function openAtItem(targetItem, menuGroups, opts): void {
        if (!targetItem)
            return;
        const alignMode = (opts && opts.align) ? String(opts.align) : "left";
        const pt = targetItem.mapToItem(root, alignMode === "right" ? targetItem.width : 0, targetItem.height + 6);
        root.openAtPoint(pt.x, pt.y, menuGroups, opts);
    }

    function close(): void {
        if (!root.opened)
            return;
        root.opened = false;
        root.subGroups = [];
        root.subOwner = "";
        const cb = root._onCloseCallback;
        root._onCloseCallback = null;
        if (cb)
            cb();
        root.closed();
    }

    /// Closes and runs the entry once the click is over: closing destroys the row, and its
    /// button is still handling the release
    function choose(fn): void {
        Qt.callLater(() => {
            root.close();
            if (fn)
                fn();
        });
    }

    component MenuColumn: Flickable {
        id: column

        property var groups: []
        property real maxHeight: 0
        property string openLabel: ""
        property bool mirrored: false
        property color surfaceColor: Appearance.m3colors.m3surfaceContainerHigh
        readonly property bool hasIcons: column.groups.some(g => g.some(r => String(r.icon ?? "").length > 0 || !!r.checked))

        signal rowEntered(var row, Item item)
        signal rowChosen(var row, Item item)

        height: Math.min(contentHeight, maxHeight)
        contentWidth: width
        contentHeight: stack.implicitHeight
        interactive: false
        clip: contentHeight > height

        WheelScroll { wheelOnly: true }

        Column {
            id: stack
            width: column.width
            spacing: 3

            Repeater {
                model: column.groups

                delegate: Rectangle {
                    id: groupBox
                    required property var modelData
                    required property int index

                    readonly property bool isFirst: index === 0
                    readonly property bool isLast: index === (column.groups.length - 1)
                    readonly property real rOuter: Math.round(22 * Appearance.rounding.scale)
                    readonly property real rInner: Math.round(8 * Appearance.rounding.scale)
                    // Rows sit `pad` inside the group, so a row corner that meets a group corner
                    // is concentric with it (group radius − pad); corners between rows have no
                    // container corner to follow and keep a medium radius.
                    readonly property real pad: 6
                    readonly property real rRowMin: Math.round(4 * Appearance.rounding.scale)
                    readonly property real rRowTop: Math.max(rRowMin, (isFirst ? rOuter : rInner) - pad)
                    readonly property real rRowBottom: Math.max(rRowMin, (isLast ? rOuter : rInner) - pad)
                    readonly property real rRowMid: Math.round(12 * Appearance.rounding.scale)

                    width: stack.width
                    height: groupCol.implicitHeight + 12
                    color: column.surfaceColor
                    topLeftRadius: isFirst ? rOuter : rInner
                    topRightRadius: isFirst ? rOuter : rInner
                    bottomLeftRadius: isLast ? rOuter : rInner
                    bottomRightRadius: isLast ? rOuter : rInner

                    StyledRectangularShadow {
                        target: groupBox
                    }

                    // Swallow clicks inside the group background so it doesn't dismiss prematurely.
                    MouseArea {
                        anchors.fill: parent
                        acceptedButtons: Qt.AllButtons
                        onPressed: mouse => mouse.accepted = true
                    }

                    ColumnLayout {
                        id: groupCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: groupBox.pad
                        spacing: 2

                        Repeater {
                            model: groupBox.modelData

                            delegate: RippleButton {
                                id: rowBtn
                                required property var modelData
                                required property int index
                                readonly property bool firstRow: index === 0
                                readonly property bool lastRow: index === groupBox.modelData.length - 1
                                readonly property bool isDanger: !!modelData.danger
                                readonly property bool isChecked: !!modelData.checked
                                readonly property bool hasSubmenu: (modelData.submenu?.length ?? 0) > 0
                                readonly property bool isOpen: hasSubmenu && column.openLabel === String(modelData.label ?? "")
                                readonly property bool isDisabled: !!modelData.disabled

                                Layout.fillWidth: true
                                implicitHeight: 40
                                padding: 0
                                enabled: !isDisabled
                                opacity: isDisabled ? 0.35 : 1.0
                                buttonRadius: groupBox.rRowMid
                                topLeftRadius: firstRow ? groupBox.rRowTop : groupBox.rRowMid
                                topRightRadius: firstRow ? groupBox.rRowTop : groupBox.rRowMid
                                bottomLeftRadius: lastRow ? groupBox.rRowBottom : groupBox.rRowMid
                                bottomRightRadius: lastRow ? groupBox.rRowBottom : groupBox.rRowMid

                                colBackground: isChecked
                                    ? Appearance.colors.colSecondaryContainer
                                    : (isOpen ? Qt.alpha(Appearance.colors.colOnSurface, 0.08) : "transparent")
                                colBackgroundHover: isDanger
                                    ? Appearance.colors.colErrorContainer
                                    : (isChecked
                                        ? Appearance.colors.colSecondaryContainerHover
                                        : Qt.alpha(Appearance.colors.colOnSurface, 0.08))
                                colRipple: isDanger
                                    ? Appearance.colors.colErrorContainer
                                    : Qt.alpha(Appearance.colors.colOnSurface, 0.14)

                                Accessible.name: String(rowBtn.modelData.label ?? "")
                                onClicked: column.rowChosen(rowBtn.modelData, rowBtn)
                                onHoveredChanged: if (hovered) column.rowEntered(rowBtn.modelData, rowBtn)

                                readonly property color fgColor: (isDanger && rowBtn.hovered)
                                    ? Appearance.colors.colOnErrorContainer
                                    : (isChecked
                                        ? Appearance.colors.colOnSecondaryContainer
                                        : Appearance.colors.colOnSurface)

                                contentItem: RowLayout {
                                    anchors.fill: parent
                                    anchors.leftMargin: 12
                                    anchors.rightMargin: 12
                                    spacing: 12

                                    Item {
                                        id: iconBox
                                        visible: column.hasIcons
                                        Layout.preferredWidth: 20
                                        Layout.preferredHeight: 20
                                        // A theme icon (a custom action's own) wins; one the theme lacks falls back to the symbol
                                        readonly property string themed: rowBtn.isChecked || !rowBtn.modelData.themeIcon
                                            ? "" : Quickshell.iconPath(rowBtn.modelData.themeIcon, true)

                                        Image {
                                            anchors.fill: parent
                                            visible: iconBox.themed.length > 0
                                            source: iconBox.themed
                                            sourceSize: Qt.size(40, 40)
                                            fillMode: Image.PreserveAspectFit
                                            asynchronous: true
                                        }

                                        MaterialSymbol {
                                            anchors.centerIn: parent
                                            visible: iconBox.themed.length === 0
                                            text: rowBtn.isChecked ? "check" : String(rowBtn.modelData.icon ?? "")
                                            iconSize: 20
                                            fill: 1
                                            color: (rowBtn.isChecked || (rowBtn.isDanger && rowBtn.hovered))
                                                ? rowBtn.fgColor
                                                : Appearance.colors.colOnSurfaceVariant
                                        }
                                    }

                                    StyledText {
                                        Layout.fillWidth: true
                                        text: String(rowBtn.modelData.label ?? "")
                                        elide: Text.ElideRight
                                        font.pixelSize: 14
                                        font.weight: Font.Medium
                                        color: rowBtn.fgColor
                                    }

                                    StyledText {
                                        visible: String(rowBtn.modelData.shortcut ?? "").length > 0
                                        text: String(rowBtn.modelData.shortcut ?? "")
                                        font.pixelSize: 12
                                        font.weight: Font.DemiBold
                                        color: (rowBtn.isDanger && rowBtn.hovered)
                                            ? Appearance.colors.colOnErrorContainer
                                            : Appearance.colors.colSubtext
                                    }

                                    MaterialSymbol {
                                        visible: rowBtn.hasSubmenu
                                        text: column.mirrored ? "chevron_left" : "chevron_right"
                                        iconSize: 18
                                        color: Appearance.colors.colSubtext
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    Loader {
        id: menuLoader
        anchors.fill: parent
        active: root.opened

        sourceComponent: FocusScope {
            id: overlay
            anchors.fill: parent
            focus: true

            Keys.onEscapePressed: root.close()

            // Click or wheel anywhere outside closes the menu.
            MouseArea {
                anchors.fill: parent
                acceptedButtons: Qt.AllButtons
                onPressed: root.close()
                onWheel: wheel => {
                    wheel.accepted = false;
                    root.close();
                }
            }

            readonly property real clampedX: {
                const raw = root.align === "right" ? (root.anchorX - root.menuWidth) : root.anchorX;
                return Math.max(12, Math.min(raw, overlay.width - root.menuWidth - 12));
            }

            function openSubmenu(row, item): void {
                hoverDelay.stop();
                const has = (row.submenu?.length ?? 0) > 0;
                if (has)
                    root.subAnchorY = item.mapToItem(overlay, 0, 0).y;
                root.subOwner = has ? String(row.label ?? "") : "";
                root.subGroups = has ? row.submenu : [];
            }

            // A short wait, so the pointer can cross other rows on its way to the submenu
            Timer {
                id: hoverDelay
                property var row: null
                property Item item: null
                interval: 140
                onTriggered: if (item) overlay.openSubmenu(row, item)
            }

            MenuColumn {
                id: menuCol
                surfaceColor: root.surfaceColor
                x: overlay.clampedX
                y: Math.max(12, Math.min(root.anchorY, overlay.height - height - 12))
                width: root.menuWidth
                maxHeight: overlay.height - 24
                groups: root.groups
                openLabel: root.subOwner
                mirrored: root.mirrored
                opacity: 0
                transform: Translate { id: menuSlide; y: -6 }
                onRowEntered: (row, item) => {
                    hoverDelay.row = row;
                    hoverDelay.item = item;
                    hoverDelay.restart();
                }
                onRowChosen: (row, item) => {
                    if ((row.submenu?.length ?? 0) > 0)
                        overlay.openSubmenu(row, item);
                    else
                        root.choose(row.onClick);
                }

                Component.onCompleted: {
                    overlay.forceActiveFocus();
                    if (Appearance.reducedMotion) {
                        menuCol.opacity = 1;
                        menuSlide.y = 0;
                    } else {
                        enterAnim.start();
                    }
                }

                ParallelAnimation {
                    id: enterAnim
                    NumberAnimation {
                        target: menuCol
                        property: "opacity"
                        from: 0.25
                        to: 1.0
                        duration: 220
                        easing.type: Easing.OutCubic
                    }
                    NumberAnimation {
                        target: menuSlide
                        property: "y"
                        from: -6
                        to: 0
                        duration: 260
                        easing.type: Easing.OutCubic
                    }
                }
            }

            MenuColumn {
                id: subCol
                surfaceColor: root.surfaceColor
                readonly property real after: menuCol.x + menuCol.width + 4
                readonly property real before: menuCol.x - width - 4
                readonly property bool fitsAfter: after + width <= overlay.width - 8
                readonly property bool fitsBefore: before >= 8
                visible: root.subGroups.length > 0
                x: (root.mirrored ? (fitsBefore || !fitsAfter) : (!fitsAfter && fitsBefore)) ? Math.max(8, before) : Math.min(after, overlay.width - width - 8)
                y: Math.max(12, Math.min(root.subAnchorY - 6, overlay.height - height - 12))
                width: root.subWidth
                maxHeight: overlay.height - 24
                groups: root.subGroups
                mirrored: root.mirrored
                onRowEntered: hoverDelay.stop()
                onRowChosen: row => root.choose(row.onClick)
            }
        }
    }
}
