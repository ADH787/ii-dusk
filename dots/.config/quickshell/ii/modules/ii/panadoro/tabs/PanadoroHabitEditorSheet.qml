import QtQuick
import QtQuick.Layouts
import qs
import qs.services
import qs.modules.common
import qs.modules.common.functions
import qs.modules.common.widgets
import qs.modules.ii.clock.components
import qs.modules.ii.panadoro.components

/** Create or edit a habit: its face, its days, and what counts as done. */
ClockSheet {
    id: root

    property string habitId: ""
    property ClockSidePanel panels: null

    readonly property var existing: PanadoroService.habitById(root.habitId)
    readonly property bool editing: root.existing !== null
    readonly property color colAccent: PanadoroStyle.categoryColor(PanadoroService.categoryById(root.categoryId))

    property string name: ""
    property string icon: "check_circle"
    property string categoryId: ""
    property var dayFlags: [true, true, true, true, true, true, true]
    property int targetValue: 1
    property int weeklyTimes: 0
    property string unit: Translation.tr("times")
    property string time: ""
    property string note: ""

    title: root.editing ? Translation.tr("Edit habit") : Translation.tr("New habit")
    subtitle: Translation.tr("Small enough to keep, visible enough to remember")
    scrollable: true

    function load(): void {
        const habit = root.existing;
        if (!habit) {
            root.categoryId = PanadoroService.activeCategories[0]?.id ?? "";
            return;
        }
        root.name = String(habit.name ?? "");
        root.icon = String(habit.icon ?? "check_circle");
        root.categoryId = String(habit.categoryId ?? "");
        root.targetValue = Math.max(1, Number(habit.target ?? 1));
        root.weeklyTimes = Math.max(0, Math.min(7, Number(habit.weeklyTimes ?? 0)));
        root.unit = String(habit.unit ?? Translation.tr("times"));
        root.time = String(habit.time ?? "");
        root.note = String(habit.note ?? "");
        const scheduled = Array.from(habit.days ?? [0, 1, 2, 3, 4, 5, 6]).map(Number);
        root.dayFlags = [0, 1, 2, 3, 4, 5, 6].map(day => scheduled.includes(day));
    }

    function toggleDay(day): void {
        const next = Array.from(root.dayFlags);
        next[day] = !next[day];
        if (!next.some(Boolean))
            next[day] = true;
        root.dayFlags = next;
    }

    function save(): void {
        const days = root.dayFlags.map((on, index) => on ? index : -1).filter(index => index >= 0);
        const weekly = root.weeklyTimes > 0;
        const draft = {
            name: root.name.trim().length > 0 ? root.name.trim() : Translation.tr("New habit"),
            icon: root.icon,
            categoryId: root.categoryId,
            days: days.length > 0 ? days : [0, 1, 2, 3, 4, 5, 6],
            target: weekly ? 1 : Math.max(1, root.targetValue),
            unit: weekly ? "times" : (root.unit.trim().length > 0 ? root.unit.trim() : Translation.tr("times")),
            weeklyTimes: weekly ? Math.max(1, Math.min(7, root.weeklyTimes)) : 0,
            time: root.time.trim(),
            note: root.note.trim()
        };
        if (root.editing)
            PanadoroService.updateHabit(root.habitId, draft);
        else
            PanadoroService.createHabit(draft);
        root.close();
    }

    Component.onCompleted: root.load()

    ClockFormField {
        symbol: "edit_note"
        shapeKind: MaterialShape.Shape.Cookie7Sided
        caption: Translation.tr("Habit")
        placeholder: Translation.tr("Read ten pages")
        text: root.name
        onTextChanged: root.name = text
        onAccepted: root.save()
    }

    StyledText {
        Layout.leftMargin: 4
        text: Translation.tr("Icon")
        font.pixelSize: PanadoroStyle.textSmall
        font.weight: Font.DemiBold
        color: PanadoroStyle.colOnSurfaceVariant
    }

    PanadoroIconPicker {
        Layout.fillWidth: true
        Layout.preferredHeight: implicitHeight
        selected: root.icon
        colAccent: root.colAccent
        onPicked: icon => root.icon = icon
    }

    StyledText {
        Layout.leftMargin: 4
        Layout.topMargin: 4
        text: Translation.tr("Category")
        font.pixelSize: PanadoroStyle.textSmall
        font.weight: Font.DemiBold
        color: PanadoroStyle.colOnSurfaceVariant
    }

    Flow {
        Layout.fillWidth: true
        spacing: PanadoroStyle.gapSmall

        Repeater {
            model: PanadoroService.activeCategories

            PanadoroChoiceChip {
                required property var modelData
                label: String(modelData?.name ?? "")
                selected: root.categoryId === String(modelData?.id ?? "")
                onTriggered: root.categoryId = String(modelData?.id ?? "")
            }
        }
    }

    StyledText {
        Layout.leftMargin: 4
        Layout.topMargin: 4
        text: Translation.tr("Schedule")
        font.pixelSize: PanadoroStyle.textSmall
        font.weight: Font.DemiBold
        color: PanadoroStyle.colOnSurfaceVariant
    }

    Flow {
        Layout.fillWidth: true
        spacing: PanadoroStyle.gapSmall

        PanadoroChoiceChip {
            label: Translation.tr("Certain days")
            selected: root.weeklyTimes === 0
            onTriggered: root.weeklyTimes = 0
        }

        PanadoroChoiceChip {
            label: Translation.tr("Times a week")
            selected: root.weeklyTimes > 0
            onTriggered: root.weeklyTimes = root.weeklyTimes > 0 ? root.weeklyTimes : 3
        }
    }

    StyledText {
        Layout.leftMargin: 4
        Layout.topMargin: 4
        visible: root.weeklyTimes === 0
        text: Translation.tr("Days")
        font.pixelSize: PanadoroStyle.textSmall
        font.weight: Font.DemiBold
        color: PanadoroStyle.colOnSurfaceVariant
    }

    ClockDayChips {
        Layout.fillWidth: true
        visible: root.weeklyTimes === 0
        days: root.dayFlags
        onToggled: day => root.toggleDay(day)
    }

    Rectangle {
        Layout.fillWidth: true
        visible: root.weeklyTimes > 0
        implicitHeight: weeklyRow.implicitHeight + 20
        radius: PanadoroStyle.radiusSmall
        color: PanadoroStyle.colField

        RowLayout {
            id: weeklyRow
            anchors {
                fill: parent
                leftMargin: 12
                rightMargin: 10
            }
            spacing: PanadoroStyle.gap

            MaterialShapeWrappedMaterialSymbol {
                text: "date_range"
                iconSize: 18
                padding: 8
                shape: "Cookie4Sided"
                color: PanadoroStyle.colPrimaryContainer
                colSymbol: PanadoroStyle.colOnPrimaryContainer
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 0

                StyledText {
                    text: Translation.tr("Days a week")
                    font.pixelSize: PanadoroStyle.textNormal
                    font.weight: Font.DemiBold
                    color: PanadoroStyle.colOnSurface
                }

                StyledText {
                    text: Translation.tr("Any days you like — one tick marks a day done")
                    font.pixelSize: PanadoroStyle.textSmall
                    color: PanadoroStyle.colSubtext
                }
            }

            ClockStepper {
                value: Math.max(1, root.weeklyTimes)
                from: 1
                to: 7
                onMoved: value => root.weeklyTimes = value
            }
        }
    }

    Rectangle {
        Layout.fillWidth: true
        visible: root.weeklyTimes === 0
        implicitHeight: targetRow.implicitHeight + 20
        radius: PanadoroStyle.radiusSmall
        color: PanadoroStyle.colField

        RowLayout {
            id: targetRow
            anchors {
                fill: parent
                leftMargin: 12
                rightMargin: 10
            }
            spacing: PanadoroStyle.gap

            MaterialShapeWrappedMaterialSymbol {
                text: "flag"
                iconSize: 18
                padding: 8
                shape: "Cookie4Sided"
                color: PanadoroStyle.colPrimaryContainer
                colSymbol: PanadoroStyle.colOnPrimaryContainer
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 0

                StyledText {
                    text: Translation.tr("Daily target")
                    font.pixelSize: PanadoroStyle.textNormal
                    font.weight: Font.DemiBold
                    color: PanadoroStyle.colOnSurface
                }

                StyledText {
                    text: Translation.tr("How many times before the habit is done")
                    font.pixelSize: PanadoroStyle.textSmall
                    color: PanadoroStyle.colSubtext
                }
            }

            ClockStepper {
                value: root.targetValue
                from: 1
                to: 100
                onMoved: value => root.targetValue = value
            }
        }
    }

    ClockFormField {
        symbol: "straighten"
        visible: root.weeklyTimes === 0
        shapeKind: MaterialShape.Shape.Cookie4Sided
        caption: Translation.tr("Unit")
        placeholder: Translation.tr("times")
        text: root.unit
        onTextChanged: root.unit = text
    }

    ClockFormField {
        symbol: "schedule"
        shapeKind: MaterialShape.Shape.Cookie9Sided
        caption: Translation.tr("Preferred time")
        placeholder: "07:00"
        text: root.time
        onTextChanged: root.time = text
    }

    ClockFormField {
        symbol: "notes"
        shapeKind: MaterialShape.Shape.Cookie7Sided
        caption: Translation.tr("Why this habit")
        placeholder: Translation.tr("A sentence to your future self")
        text: root.note
        onTextChanged: root.note = text
    }

    actions: ColumnLayout {
        Layout.fillWidth: true
        spacing: PanadoroStyle.gapSmall

        ClockButton {
            Layout.fillWidth: true
            variant: "filled"
            symbol: "check"
            label: root.editing ? Translation.tr("Save habit") : Translation.tr("Create habit")
            onClicked: root.save()
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: PanadoroStyle.gapSmall

            ClockButton {
                Layout.fillWidth: true
                symbol: "close"
                label: Translation.tr("Cancel")
                onClicked: root.close()
            }

            ClockButton {
                visible: root.editing
                Layout.fillWidth: true
                danger: true
                symbol: "delete"
                label: Translation.tr("Delete")
                onClicked: {
                    PanadoroService.deleteHabit(root.habitId);
                    root.close();
                }
            }
        }
    }
}
