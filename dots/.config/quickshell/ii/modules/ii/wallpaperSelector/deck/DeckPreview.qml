import QtQuick
import Quickshell

/**
 * The deck's full-screen preview: the picture itself, decoded off the UI thread at the screen's
 * own size and crossfaded over the last one, so the screen never blanks between two.
 *
 * Only one picture is decoded at a time. While a key is held each decode that lands is shown and
 * the newest wanted one starts next, so nothing queues up behind the cards.
 */
Item {
    id: root

    /// The picture to show; "" for none (a video, or an empty list).
    property string wanted: ""
    /// Pictures likely to be next, decoded ahead. Keep an entry in the same place while it stays.
    property var ahead: []
    property int fadeMs: 200
    /// The source on screen now, "" before the first one.
    readonly property string shown: root.front ? root.front.key : ""
    signal failed(string source)

    readonly property real ratio: (QsWindow.window as QsWindow)?.devicePixelRatio ?? 1
    readonly property size pixels: Qt.size(Math.ceil(width * ratio), Math.ceil(height * ratio))
    property var front: null

    component Picture: Image {
        // What was asked for, as written: `source` reads back with its escapes undone.
        property string key: ""
        source: root.pixels.width > 0 ? key : ""
        asynchronous: true
        // Shared through Qt's pixmap cache, so a picture decoded ahead is ready at once.
        cache: true
        autoTransform: true
        fillMode: Image.PreserveAspectCrop
        sourceSize: root.pixels
    }

    function load() {
        if (root.wanted === "") {
            fade.stop();
            root.front = null;
            for (const layer of [first, second]) { layer.opacity = 0; layer.key = ""; }
            return;
        }
        if (root.width <= 0 || root.height <= 0 || root.shown === root.wanted) return;
        const back = root.front === first ? second : first;
        if (back.status === Image.Loading) return; // it calls back here when it lands
        back.key = root.wanted;
        // Already decoded: it is ready now, and `status` may not have changed to say so.
        if (back !== root.front && back.status === Image.Ready && back.key === root.wanted) root.raise(back);
    }

    function raise(layer) {
        fade.stop();
        const under = root.front;
        if (under) { under.opacity = 1; under.z = 0; }
        layer.z = 1;
        layer.opacity = 0;
        root.front = layer;
        fade.target = layer;
        fade.start();
    }

    function settle(layer) {
        if (layer === root.front) return;
        // A late one must not cover the wanted picture when that is already up.
        if (layer.status === Image.Ready) { if (layer.key === root.wanted || root.shown !== root.wanted) root.raise(layer); }
        else if (layer.status === Image.Error) root.failed(layer.key);
        else return;
        if (layer.key !== root.wanted) root.load();
    }

    onWantedChanged: {
        root.load();
        // Decodes not started yet would only delay the one now wanted.
        const next = root.ahead.slice();
        for (let i = 0; i < preload.count; i++) {
            const item = preload.itemAt(i);
            if (item && item.status === Image.Loading && item.key !== root.wanted)
                next[i] = "";
        }
        if (next.join("\n") !== root.ahead.join("\n")) root.ahead = next;
    }
    onPixelsChanged: root.load()

    NumberAnimation {
        id: fade
        property: "opacity"
        from: 0
        to: 1
        duration: root.fadeMs
        easing.type: Easing.OutCubic
        // The one underneath is fully covered now; stop drawing it.
        onFinished: (root.front === first ? second : first).opacity = 0
    }

    Picture {
        id: first
        anchors.fill: parent
        opacity: 0
        visible: opacity > 0
        onStatusChanged: root.settle(first)
    }
    Picture {
        id: second
        anchors.fill: parent
        opacity: 0
        visible: opacity > 0
        onStatusChanged: root.settle(second)
    }

    Repeater {
        id: preload
        model: root.ahead.length
        delegate: Picture {
            required property int index
            visible: false
            key: root.ahead[index] ?? ""
        }
    }
}
