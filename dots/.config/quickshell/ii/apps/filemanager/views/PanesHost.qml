pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell.Widgets
import qs.services
import qs.modules.common
import qs.modules.common.widgets
import ".."

/**
 * Dual side-by-side split-pane host matching Expressive File Manager's Panes.tsx.
 *
 * Renders 1 or 2 PaneView containers (28px radius, surface-low, 12px gap).
 * In split mode: each pane displays a 48px header with morphing active-location pill
 * (12px active / 16px inactive), truncated full path, FOCUSED caption, and close button,
 * plus a centered floating swap_horiz button rotating +180deg on each swap.
 */
Item {
    id: root

    required property var store
    required property var menuHost
    required property var ui
    required property Item dragSurface

    signal trashMutated()

    readonly property var panesList: root.store?.activeTab?.panes ?? []
    readonly property int activePaneIndex: root.store?.activeTab?.active ?? 0
    readonly property bool split: root.panesList.length === 2

    property real _swapRotation: 0

    function activeFolderView() {
        const idx = root.activePaneIndex;
        const it = paneRepeater.itemAt(idx);
        return it ? it.folderViewItem : null;
    }

    function focusPaneView(index: int): void {
        const it = paneRepeater.itemAt(index);
        if (it?.folderViewItem)
            it.folderViewItem.forceActiveFocus();
    }

    function hitTestDrop(winX: real, winY: real): var {
        let hit = null;
        for (let i = 0; i < paneRepeater.count; i++) {
            const p = paneRepeater.itemAt(i);
            if (!p)
                continue;
            const res = p.updateDropHover(winX, winY);
            if (res && !hit)
                hit = res;
        }
        return hit;
    }

    function clearDropHover(): void {
        for (let i = 0; i < paneRepeater.count; i++) {
            const p = paneRepeater.itemAt(i);
            if (p)
                p.clearDropHover();
        }
    }

    RowLayout {
        anchors.fill: parent
        spacing: FileManagerStyle.paneGap

        Repeater {
            id: paneRepeater
            model: root.panesList.length

            delegate: ClippingRectangle {
                id: paneBox
                required property int index

                readonly property var paneData: {
                    const list = root.panesList ?? [];
                    return index < list.length ? list[index] : null;
                }
                readonly property string paneId: String(paneData?.id ?? "")
                readonly property string loc: {
                    const h = paneData?.history ?? [];
                    const i = Math.max(0, Math.min(paneData?.idx ?? 0, h.length - 1));
                    return h.length > 0 ? String(h[i] || "home") : "home";
                }
                readonly property bool isActive: root.activePaneIndex === index
                readonly property bool isSmartPage: loc.startsWith("smart:")
                readonly property bool isFolderPage: pageLoader.pageFile === "FolderView.qml"
                readonly property var folderViewItem: isSmartPage ? pageLoader.item?.folderViewItem ?? null
                    : isFolderPage ? pageLoader.item : null

                Layout.fillWidth: true
                Layout.fillHeight: true
                radius: FileManagerStyle.radiusPane
                color: FileManagerStyle.colSurfaceLow

                function updateDropHover(winX: real, winY: real): var {
                    return paneBox.isFolderPage ? pageLoader.item?.updateDropHover(winX, winY) ?? null : null;
                }

                function clearDropHover(): void {
                    if (paneBox.isFolderPage)
                        pageLoader.item?.clearDropHover();
                }

                // Focus inactive pane on any pointer press inside it
                TapHandler {
                    enabled: root.split && !paneBox.isActive
                    gesturePolicy: TapHandler.ReleaseWithinBounds
                    onPressedChanged: {
                        if (pressed && !paneBox.isActive)
                            root.store.focusPane(paneBox.index);
                    }
                }

                ColumnLayout {
                    anchors.fill: parent
                    spacing: 0

                    // ── Split Pane Header (48px, shown only in split mode) ─
                    Item {
                        visible: root.split
                        Layout.fillWidth: true
                        implicitHeight: 48

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: paneBox.index === 0 ? 8 : 32
                            anchors.rightMargin: paneBox.index === 0 ? 32 : 8
                            spacing: 8

                            // Morphing active-location pill (12px active / 16px inactive)
                            Rectangle {
                                id: locPill
                                Layout.maximumWidth: Math.max(120, Math.round(paneBox.width * 0.48))
                                implicitHeight: 32
                                implicitWidth: Math.min(Layout.maximumWidth, locPillRow.implicitWidth + 24)
                                radius: paneBox.isActive ? 12 : 16
                                color: paneBox.isActive
                                    ? FileManagerStyle.colPrimaryContainer
                                    : FileManagerStyle.colLayer2

                                Behavior on radius {
                                    enabled: !FileManagerStyle.reducedMotion
                                    animation: FileManagerStyle.motionDefault.numberAnimation.createObject(this)
                                }
                                Behavior on color {
                                    enabled: !FileManagerStyle.reducedMotion
                                    ColorAnimation { duration: 180; easing.type: Easing.OutCubic }
                                }

                                RowLayout {
                                    id: locPillRow
                                    anchors.fill: parent
                                    anchors.leftMargin: 12
                                    anchors.rightMargin: 12
                                    spacing: 6

                                    MaterialSymbol {
                                        text: root.store.locationIcon(paneBox.loc)
                                        iconSize: 17
                                        fill: 1
                                        color: paneBox.isActive
                                            ? FileManagerStyle.colOnPrimaryContainer
                                            : FileManagerStyle.colOnSurfaceVariant
                                    }

                                    StyledText {
                                        Layout.fillWidth: true
                                        elide: Text.ElideRight
                                        text: Translation.tr(root.store.locationLabel(paneBox.loc))
                                        font.pixelSize: 13
                                        font.weight: Font.Bold
                                        font.variableAxes: FileManagerStyle.axesRound
                                        color: paneBox.isActive
                                            ? FileManagerStyle.colOnPrimaryContainer
                                            : FileManagerStyle.colOnSurfaceVariant
                                    }
                                }
                            }

                            // Truncated full path (hidden for virtual views)
                            StyledText {
                                Layout.fillWidth: true
                                elide: Text.ElideMiddle
                                text: root.store.isVirtual(paneBox.loc) ? "" : paneBox.loc
                                font.pixelSize: 12
                                font.weight: Font.Medium
                                font.variableAxes: FileManagerStyle.axesCondensed
                                color: FileManagerStyle.colSubtext
                            }

                            // FOCUSED caption on active pane
                            StyledText {
                                visible: paneBox.isActive
                                text: Translation.tr("FOCUSED")
                                font.pixelSize: 10
                                font.weight: Font.Bold
                                font.variableAxes: FileManagerStyle.axesCaption
                                color: FileManagerStyle.colPrimary
                            }

                            // Close pane button
                            RippleButton {
                                implicitWidth: 32
                                implicitHeight: 32
                                buttonRadius: 16
                                padding: 0
                                colBackground: "transparent"
                                colBackgroundHover: Qt.alpha(FileManagerStyle.colOnSurface, 0.08)
                                onClicked: root.store.closePane(paneBox.index)

                                contentItem: MaterialSymbol {
                                    anchors.centerIn: parent
                                    text: "close"
                                    iconSize: 17
                                    color: FileManagerStyle.colOnSurfaceVariant
                                }

                                StyledToolTip {
                                    text: Translation.tr("Close pane")
                                }
                            }
                        }
                    }

                    Loader {
                        id: pageLoader
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        asynchronous: true
                        visible: status === Loader.Ready

                        readonly property string pageFile: paneBox.isSmartPage ? "../hubs/SmartView.qml" :
                            paneBox.loc.startsWith("space:") ? "../hubs/FolderSpaceView.qml" :
                            ({
                                home: "../home/HomeView.qml",
                                repos: "../git/ReposPane.qml",
                                settings: "SettingsView.qml",
                                spacelens: "../hubs/SpaceLensView.qml",
                                workspaces: "../hubs/WorkspacesView.qml",
                                rules: "../hubs/RulesView.qml",
                                games: "../hubs/GamesView.qml"
                            })[paneBox.loc] ?? "FolderView.qml"

                        function loadPage(): void {
                            const url = Qt.resolvedUrl(pageFile);
                            if (String(source) === String(url))
                                return;
                            const props = { store: root.store, paneIndex: paneBox.index };
                            if (pageFile === "FolderView.qml" || pageFile === "../hubs/SmartView.qml") {
                                props.ui = root.ui;
                                props.menuHost = root.menuHost;
                                props.dragSurface = root.dragSurface;
                                props.active = Qt.binding(() => paneBox.isActive);
                                props.split = Qt.binding(() => root.split);
                                props.otherIndex = Qt.binding(() => root.split ? 1 - paneBox.index : -1);
                            } else if (pageFile === "../git/ReposPane.qml") {
                                props.ui = root.ui;
                            } else if (["../hubs/WorkspacesView.qml", "../hubs/RulesView.qml", "../hubs/GamesView.qml"].includes(pageFile)) {
                                props.menuHost = root.menuHost;
                            }
                            setSource(url, props);
                        }

                        onPageFileChanged: loadPage()
                        Component.onCompleted: loadPage()
                        onStatusChanged: if (status === Loader.Error) console.warn("[FileManager] Failed to load pane view:", pageFile)
                    }

                    // A page that fails to load says so, instead of leaving the pane blank
                    ColumnLayout {
                        visible: pageLoader.status === Loader.Error
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        spacing: 10

                        Item { Layout.fillHeight: true }

                        MaterialSymbol {
                            Layout.alignment: Qt.AlignHCenter
                            text: "error_outline"
                            iconSize: 36
                            color: FileManagerStyle.colError
                        }

                        StyledText {
                            Layout.fillWidth: true
                            horizontalAlignment: Text.AlignHCenter
                            text: Translation.tr("Could not load this view")
                            font.pixelSize: 16
                            font.weight: Font.Bold
                            color: FileManagerStyle.colOnSurface
                        }

                        RippleButtonWithIcon {
                            Layout.alignment: Qt.AlignHCenter
                            implicitHeight: 40
                            buttonRadius: 20
                            horizontalPadding: 18
                            colBackground: FileManagerStyle.colSecondaryContainer
                            colBackgroundHover: FileManagerStyle.colSecondaryContainerHover
                            materialIcon: "refresh"
                            mainText: Translation.tr("Retry")
                            onClicked: {
                                pageLoader.source = "";
                                pageLoader.loadPage();
                            }
                        }

                        Item { Layout.fillHeight: true }
                    }

                    Connections {
                        target: pageLoader.item
                        ignoreUnknownSignals: true
                        function onTrashMutated() { root.trashMutated(); }
                    }
                }
            }
        }
    }

    // ── Centered floating Swap Panes button (split mode only) ───────────
    Rectangle {
        visible: root.split
        anchors.top: parent.top
        anchors.topMargin: 8
        anchors.horizontalCenter: parent.horizontalCenter
        width: 44
        height: 44
        radius: 22
        color: FileManagerStyle.colSurface
        z: 30

        RippleButton {
            anchors.centerIn: parent
            implicitWidth: 36
            implicitHeight: 36
            buttonRadius: 18
            padding: 0
            colBackground: FileManagerStyle.colTertiaryContainer
            colBackgroundHover: FileManagerStyle.colTertiaryContainerHover
            onClicked: {
                root._swapRotation += 180;
                root.store.swapPanes();
            }

            contentItem: MaterialSymbol {
                anchors.centerIn: parent
                text: "swap_horiz"
                iconSize: 20
                color: FileManagerStyle.colOnTertiaryContainer
                rotation: root._swapRotation

                Behavior on rotation {
                    enabled: !FileManagerStyle.reducedMotion
                    animation: FileManagerStyle.motionDefault.numberAnimation.createObject(this)
                }
            }

            StyledToolTip {
                text: Translation.tr("Swap panes")
            }
        }
    }
}
