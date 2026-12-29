import QtQuick
import QtQuick.Layouts
import Notas
import "."
import "PreviewLogic.js" as PreviewLogic
import "Inline.js" as Inline
import "ImageProbe.js" as ImageProbe

Item {
    id: root

    property var blockData: null
    property bool isEditing: false
    property var editor: null
    property bool showRawSource: false
    property bool isSelected: false
    property bool inViewportChunk: true

    function selectRange(start, end) {}
    function selectAllText() {}
    function clearTextSelection() {}
    function getCharPosAt(lx, ly) { return 0; }
    function getTextLength() { return root.blockData ? (root.blockData.raw || "").length : 0; }
    function getSelectedText() { return root.blockData ? (root.blockData.raw || "") : ""; }
    function getTextContent() { return root.blockData ? (root.blockData.raw || "") : ""; }
    function deleteSelectedText() {}

    property int _cardsReadySeq: 0
    property int _dragImgIndex: -1
    property real _dragImgWidth: -1
    function notifyCardReady() {
        _cardsReadySeq++;
    }

    readonly property bool isRawActive: root.showRawSource || root.imagesList.length === 0
    readonly property bool isLayoutReady: {
        var _ = _cardsReadySeq;
        if (isRawActive || imagesList.length === 0) return true;
        for (var i = 0; i < imagesList.length; i++) {
            var src = imagesList[i].src;
            var cachedDim = (root.editor && root.editor._imageDimensions) ? root.editor._imageDimensions[src] : null;
            if (cachedDim && cachedDim.w > 0 && cachedDim.h > 0) continue;
            var card = imagesRepeater ? imagesRepeater.itemAt(i) : null;
            if (!card || !card.isCardReady) return false;
        }
        return true;
    }

    onIsEditingChanged: {
        if (!root.isEditing) {
            root.showRawSource = false;
        } else {
            if (!root.isRawActive && imageFocusProxy) {
                imageFocusProxy.forceActiveFocus();
            }
        }
    }

    readonly property var imagesList: {
        if (!blockData || !blockData.raw) return [];
        var res = [];
        var regex = /(?:\[!\[([^\]]*)\]\(([^)]+)\)\]\(([^)]+)\)|!\[([^\]]*)\]\(([^)]+)\))/g;
        var m;
        while ((m = regex.exec(blockData.raw)) !== null) {
            res.push({
                alt: m[1] || m[4] || "",
                src: m[2] || m[5] || "",
                link: m[3] || ""
            });
        }
        return res;
    }

    readonly property string imgBaseDir: {
        var _ = NotesService.filesVersion;
        return NotesService.resolveNoteBaseDir(NotesService.activeNote);
    }

    implicitWidth: parent ? parent.width : 400
    implicitHeight: isRawActive ? (rawEditor.paintedHeight + 16) : (imagesFlow.implicitHeight + 12)

    function getTextEdit() {
        return rawEditor;
    }

    function commitInlineSubEdit(textEdit, newPlain, selStart, selEnd) {
        if (root.editor && root.blockData) {
            root.editor.onBlockRawChanged(root.blockData.bid, newPlain);
        }
        if (textEdit && typeof selStart === "number" && typeof selEnd === "number") {
            textEdit.select(selStart, selEnd);
        }
    }

    function focusInput(cursorPos) {
        if (root.isRawActive) {
            if (rawEditor) {
                rawEditor.forceActiveFocus();
                if (typeof cursorPos === "number") {
                    rawEditor.cursorPosition = Math.max(0, Math.min(rawEditor.text.length, cursorPos));
                } else {
                    rawEditor.cursorPosition = rawEditor.text.length;
                }
            }
        } else {
            if (imageFocusProxy) {
                imageFocusProxy.forceActiveFocus();
            }
        }
    }

    property var _probedDimPaths: ({})

    function _localImagePath(src) {
        return ImageProbe.resolveLocal(root.imgBaseDir, src);
    }

    function _probeImageDimensions(src) {
        if (!src) return null;
        var cache = (root.editor && root.editor._imageDimensions) ? root.editor._imageDimensions : null;
        if (cache && cache[src] && cache[src].w > 0 && cache[src].h > 0) {
            return cache[src];
        }
        if (root._probedDimPaths[src]) return null;
        root._probedDimPaths[src] = true;
        var lp = root._localImagePath(src);
        if (lp !== "" && typeof Sys !== "undefined" && typeof Sys.imageDimensions === "function") {
            var dim = Sys.imageDimensions(lp);
            if (dim && dim.valid && dim.width > 0 && dim.height > 0) {
                var entry = { w: dim.width, h: dim.height };
                if (root.editor) {
                    if (!root.editor._imageDimensions) root.editor._imageDimensions = ({});
                    root.editor._imageDimensions[src] = entry;
                }
                return entry;
            }
        }
        return null;
    }

    function resolveSource(src) {
        return ImageProbe.toFileUrl(root.imgBaseDir, src);
    }

    // Proxy de foco para navegación fluida con flechas cuando la imagen está renderizada
    Item {
        id: imageFocusProxy
        anchors.fill: parent
        visible: !root.isRawActive && root.imagesList.length > 0
        focus: root.isEditing && !root.isRawActive

        Keys.onUpPressed: (event) => {
            if (root.editor && root.blockData) {
                root.editor.focusPreviousBlock(root.blockData.bid);
                event.accepted = true;
            }
        }

        Keys.onDownPressed: (event) => {
            if (root.editor && root.blockData) {
                root.editor.focusNextBlock(root.blockData.bid);
                event.accepted = true;
            }
        }

        Keys.onLeftPressed: (event) => {
            if (root.editor && root.blockData) {
                root.editor.focusPreviousBlock(root.blockData.bid);
                event.accepted = true;
            }
        }

        Keys.onRightPressed: (event) => {
            if (root.editor && root.blockData) {
                root.editor.focusNextBlock(root.blockData.bid);
                event.accepted = true;
            }
        }

        Keys.onReturnPressed: (event) => {
            if (root.editor && root.blockData) {
                root.editor.insertParagraphAfter(root.blockData.bid);
                event.accepted = true;
            }
        }
        Keys.onEnterPressed: (event) => Keys.onReturnPressed(event)

        Keys.onEscapePressed: (event) => {
            if (root.editor) {
                root.editor.confirmActiveBlock();
                event.accepted = true;
            }
        }

        Keys.onDeletePressed: (event) => {
            if (root.editor && root.blockData) {
                root.editor.handleBlockDeleteAtEnd(root.blockData.bid);
                event.accepted = true;
            }
        }

        Keys.onPressed: (event) => {
            if (event.key === Qt.Key_F2 || event.key === Qt.Key_E) {
                if (root.editor && root.editor.readOnly) return;
                root.showRawSource = true;
                Qt.callLater(() => {
                    if (rawEditor) {
                        rawEditor.forceActiveFocus();
                        rawEditor.cursorPosition = rawEditor.text.length;
                    }
                });
                event.accepted = true;
                return;
            }
            if (event.key === Qt.Key_Backspace) {
                if (root.editor && root.blockData) {
                    root.editor.handleBlockBackspaceAtStart(root.blockData.bid);
                    event.accepted = true;
                    return;
                }
            }
            if ((event.modifiers & Qt.ControlModifier) && !event.isAutoRepeat) {
                if (event.key === Qt.Key_Z && !(event.modifiers & Qt.ShiftModifier)) {
                    if (root.editor && typeof root.editor.undo === "function") { root.editor.undo(); event.accepted = true; return; }
                } else if (event.key === Qt.Key_Y || (event.key === Qt.Key_Z && (event.modifiers & Qt.ShiftModifier))) {
                    if (root.editor && typeof root.editor.redo === "function") { root.editor.redo(); event.accepted = true; return; }
                }
            }
        }
    }

    // Vista renderizada de imágenes con relación de aspecto completa
    Flow {
        id: imagesFlow
        visible: !root.isRawActive && root.imagesList.length > 0
        width: (root.imagesList.length === 1 && imagesRepeater.count > 0 && imagesRepeater.itemAt(0) && !imagesRepeater.itemAt(0).isBadge)
            ? Math.min(parent.width, imagesRepeater.itemAt(0).width)
            : parent.width
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: 6

        Repeater {
            id: imagesRepeater
            model: root.imagesList

            delegate: Item {
                id: imgCard
                readonly property int imgIndex: index
                // No se setea source hasta saber que existe (o remota).
                // imageStateFor lee imageProbeReady/_imageExists: re-evalúa solo.
                readonly property string imgState: NotesService.imageStateFor(modelData.src, root.imgBaseDir)
                readonly property bool loadable: imgState === "yes" || imgState === "remote"
                readonly property bool isCardReady: {
                    if (!loadable) return true;
                    if (imgItem.status === Image.Ready || imgItem.status === Image.Error) return true;
                    var cachedDim = (root.editor && root.editor._imageDimensions) ? root.editor._imageDimensions[modelData.src] : null;
                    if (cachedDim && cachedDim.w > 0 && cachedDim.h > 0) return true;
                    return false;
                }
                onIsCardReadyChanged: {
                    if (isCardReady) root.notifyCardReady();
                }
                Component.onCompleted: {
                    if (isCardReady) root.notifyCardReady();
                }

                readonly property bool isBadge: {
                    if (PreviewLogic.isBadgeLike(modelData.src, modelData.alt)) return true;
                    var cachedDim = (root.editor && root.editor._imageDimensions) ? root.editor._imageDimensions[modelData.src] : null;
                    if (cachedDim && cachedDim.h > 0 && cachedDim.h <= 36) return true;
                    if (imgItem.implicitHeight > 0 && imgItem.implicitHeight <= 36) return true;
                    return false;
                }

                readonly property bool isGif: Boolean(modelData && modelData.src && /\.gif([?#].*)?$/i.test(modelData.src))
                readonly property var _headerDim: root._probeImageDimensions(modelData ? modelData.src : "")
                readonly property int _decodeCapW: (_headerDim && _headerDim.w > 1400 && !isGif) ? 1400 : 0
                readonly property real availW: (root.width > 0) ? root.width : (parent ? parent.width : 400)
                readonly property real zoomFactor: (typeof EditorMetrics !== "undefined" && EditorMetrics.zoom) ? EditorMetrics.zoom : 1.0
                readonly property real maxH: Math.round(560 * zoomFactor)
                readonly property int obsidianWidth: modelData ? Inline.parseImageAlt(modelData.alt).width : 0
                readonly property bool isActivelyDragging: root._dragImgIndex === imgCard.imgIndex && root._dragImgWidth > 0
                readonly property real activeDragWidth: isActivelyDragging ? root._dragImgWidth : -1
                readonly property real effectiveMaxH: (isActivelyDragging || obsidianWidth > 0) ? Math.max(maxH, Math.round(availW * 1.85)) : maxH
                readonly property real naturalW: {
                    if (_headerDim && _headerDim.w > 0) return _headerDim.w;
                    if (imgItem.implicitWidth > 0) return imgItem.implicitWidth;
                    return 0;
                }
                readonly property real naturalH: {
                    if (_headerDim && _headerDim.h > 0) return _headerDim.h;
                    if (imgItem.implicitHeight > 0) return imgItem.implicitHeight;
                    return 0;
                }

                readonly property real targetW: {
                    if (activeDragWidth > 0) {
                        var dw = Math.min(availW, Math.max(48, Math.round(activeDragWidth)));
                        if (naturalW > 0 && naturalH > 0 && dw * (naturalH / naturalW) > effectiveMaxH) {
                            dw = Math.max(48, Math.round(effectiveMaxH * (naturalW / naturalH)));
                        }
                        return dw;
                    }
                    if (obsidianWidth > 0) {
                        var ow = Math.min(availW, Math.max(48, Math.round(obsidianWidth * zoomFactor)));
                        if (naturalW > 0 && naturalH > 0 && ow * (naturalH / naturalW) > effectiveMaxH) {
                            ow = Math.max(48, Math.round(effectiveMaxH * (naturalW / naturalH)));
                        }
                        return ow;
                    }
                    if (isBadge) {
                        return naturalW > 0 ? Math.min(availW, Math.round(naturalW * zoomFactor)) : 120;
                    }
                    if (naturalW > 0 && naturalH > 0) {
                        var maxCardW = (root.imagesList.length > 1 && naturalW >= availW * 0.45)
                            ? Math.min((availW - 10) / 2, availW) : availW;
                        var w = Math.min(maxCardW, Math.round(naturalW * zoomFactor));
                        var h = Math.round(w * (naturalH / naturalW));
                        if (h > maxH) {
                            h = maxH;
                            w = Math.round(h * (naturalW / naturalH));
                        }
                        return Math.max(24, w);
                    }
                    return root.imagesList.length > 1 ? Math.min((availW - 10) / 2, 400) : Math.min(availW, 600);
                }
                readonly property real targetH: {
                    if (isBadge) return naturalH > 0 ? Math.round(naturalH * zoomFactor) : 24;
                    if (naturalW > 0 && naturalH > 0) {
                        var h = Math.round(targetW * (naturalH / naturalW));
                        return Math.max(24, Math.min(effectiveMaxH, h));
                    }
                    return 180;
                }

                width: targetW
                height: targetH

                Rectangle {
                    anchors.fill: parent
                    radius: imgCard.isBadge ? 4 : 8
                    color: imgCard.isBadge ? "transparent" : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.04)
                    border.color: (root.isEditing && !root.isRawActive)
                        ? Theme.accent
                        : (imgCard.isBadge ? "transparent" : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.08))
                    border.width: (root.isEditing && !root.isRawActive) ? 1.5 : (imgCard.isBadge ? 0 : 1)
                    clip: true

                    AnimatedImage {
                        id: imgItem
                        anchors.fill: parent
                        asynchronous: true
                        cache: false
                        fillMode: Image.PreserveAspectFit
                        sourceSize: imgCard._decodeCapW > 0 ? Qt.size(imgCard._decodeCapW, 0) : undefined
                        playing: Theme.animationsEnabled && !GamemodeService.gamemodeActive && root.visible && root.inViewportChunk && Qt.application.active
                        paused: GamemodeService.gamemodeActive || !playing
                        source: imgCard.loadable ? root.resolveSource(modelData.src) : ""

                        onStatusChanged: {
                            if (status === Image.Ready && implicitWidth > 0 && implicitHeight > 0) {
                                var storeW = (imgCard._headerDim && imgCard._headerDim.w > 0) ? imgCard._headerDim.w : implicitWidth;
                                var storeH = (imgCard._headerDim && imgCard._headerDim.h > 0) ? imgCard._headerDim.h : implicitHeight;
                                if (root.editor && typeof root.editor._storeImageDimension === "function") {
                                    root.editor._storeImageDimension(modelData.src, storeW, storeH);
                                }
                            }
                        }
                    }

                    // Estado de error si la imagen no existe o falla (F7: con
                    // source vacío por faltante conocido también se muestra)
                    Column {
                        anchors.centerIn: parent
                        spacing: 4
                        visible: imgItem.status === Image.Error || imgCard.imgState === "no"

                        Image {
                            anchors.horizontalCenter: parent.horizontalCenter
                            width: 24; height: 24
                            source: Theme.tintedIcon("broken-image.svg", Theme.danger)
                            sourceSize: Qt.size(24, 24)
                        }

                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter
                            text: I18n.t("notes.image_load_error", "No se pudo cargar la imagen")
                            color: Theme.muted
                            font.family: Theme.fontFamily
                            font.pixelSize: EditorMetrics.caption
                        }
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    cursorShape: modelData.link ? Qt.PointingHandCursor : Qt.PointingHandCursor
                    onClicked: {
                        if (modelData.link) {
                            Qt.openUrlExternally(modelData.link);
                        } else if (!root.editor || !root.editor.readOnly) {
                            root.showRawSource = true;
                            if (root.editor && root.blockData) {
                                root.editor.requestEditBlock(root.blockData.bid);
                            }
                            Qt.callLater(() => {
                                if (rawEditor) {
                                    rawEditor.forceActiveFocus();
                                }
                            });
                        }
                    }
                }

                HoverHandler {
                    id: cardHover
                    enabled: imgCard.loadable && imgItem.status === Image.Ready && !imgCard.isBadge
                }

                ImageCopyButton {
                    id: imgCopyBtn
                    z: 10
                    available: imgCard.loadable && imgItem.status === Image.Ready && !imgCard.isBadge
                    showZoomButton: true
                    hoveredOutside: cardHover.hovered
                    triggerItem: imgCard
                    boundsItem: root.editor
                    localPath: modelData ? root._localImagePath(modelData.src) : ""
                    targetImageItem: imgItem
                    onZoomRequested: {
                        if (root.editor && typeof root.editor.openImageZoom === "function") {
                            root.editor.openImageZoom(imgItem.source.toString(), imgCard, imgCard.naturalW, imgCard.naturalH);
                        }
                    }
                }

                // Tirador de redimensionamiento estilo Obsidian (![alt|ancho](url))
                Rectangle {
                    id: resizeHandle
                    z: 12
                    visible: imgCard.loadable && imgItem.status === Image.Ready && !imgCard.isBadge && (!root.editor || !root.editor.readOnly)
                    anchors.right: parent.right
                    anchors.rightMargin: 3
                    anchors.verticalCenter: parent.verticalCenter
                    width: 6
                    height: Math.min(48, Math.max(20, imgCard.height * 0.35))
                    radius: 3
                    color: resizeMa.pressed || resizeMa.containsMouse ? Theme.accent : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.55)
                    opacity: (cardHover.hovered || resizeMa.containsMouse || resizeMa.pressed) ? 0.92 : 0.0

                    Behavior on opacity {
                        enabled: Theme.animationsEnabled && !GamemodeService.gamemodeActive
                        NumberAnimation { duration: 120 }
                    }

                    MouseArea {
                        id: resizeMa
                        anchors.fill: parent
                        anchors.margins: -6
                        hoverEnabled: true
                        preventStealing: true
                        cursorShape: Qt.SizeHorCursor
                        property real startGlobalX: 0
                        property real startWidth: 0
                        readonly property real dragFactor: (root.imagesList.length === 1 && !imgCard.isBadge) ? 2.0 : 1.0
                        onPressed: (mouse) => {
                            mouse.accepted = true;
                            startGlobalX = mapToGlobal(mouse.x, mouse.y).x;
                            startWidth = imgCard.width;
                            root._dragImgIndex = imgCard.imgIndex;
                            root._dragImgWidth = startWidth;
                        }
                        onPositionChanged: (mouse) => {
                            if (!pressed) return;
                            var gx = mapToGlobal(mouse.x, mouse.y).x;
                            var nextW = Math.max(60, Math.min(imgCard.availW, startWidth + (gx - startGlobalX) * dragFactor));
                            root._dragImgWidth = nextW;
                        }
                        onReleased: {
                            var targetIdx = imgCard.imgIndex;
                            var finalW = imgCard.width > 0 ? imgCard.width : root._dragImgWidth;
                            var zoomZ = Math.max(0.25, imgCard.zoomFactor);
                            var ed = root.editor;
                            var bData = root.blockData;
                            if (root._dragImgWidth > 0 && ed && bData) {
                                var logicalW = Math.max(48, Math.round(finalW / zoomZ));
                                var updated = Inline.setImageWidthInRaw(bData.raw, targetIdx, logicalW);
                                root._dragImgIndex = -1;
                                root._dragImgWidth = -1;
                                if (updated !== bData.raw) {
                                    if (typeof ed._saveSnapshot === "function") ed._saveSnapshot();
                                    ed.onBlockRawChanged(bData.bid, updated);
                                    if (typeof ed._saveSnapshot === "function") ed._saveSnapshot();
                                }
                            } else {
                                root._dragImgIndex = -1;
                                root._dragImgWidth = -1;
                            }
                        }
                        onCanceled: {
                            root._dragImgIndex = -1;
                            root._dragImgWidth = -1;
                        }
                    }
                }

                // Indicador flotante de ancho durante el arrastre
                Rectangle {
                    z: 13
                    visible: imgCard.isActivelyDragging
                    anchors.bottom: parent.bottom
                    anchors.right: parent.right
                    anchors.margins: 8
                    width: widthBadgeTxt.implicitWidth + 12
                    height: 22
                    radius: 6
                    color: Qt.rgba(0, 0, 0, 0.72)
                    Text {
                        id: widthBadgeTxt
                        anchors.centerIn: parent
                        text: Math.max(48, Math.round(imgCard.width / Math.max(0.25, imgCard.zoomFactor))) + "px"
                        color: "#ffffff"
                        font.family: Theme.fontFamilyMonospace || "monospace"
                        font.pixelSize: 10
                        font.bold: true
                    }
                }
            }
        }
    }

    // Modo de edición cruda de imagen (solo visible con confirmación o si no hay imagen válida)
    TextEdit {
        id: rawEditor
        Keys.onShortcutOverride: (event) => { if ((!root.editor || !root.editor.readOnly) && (event.matches(StandardKey.Undo) || event.matches(StandardKey.Redo))) event.accepted = true; }
        visible: root.isRawActive
        readOnly: !root.isEditing || (root.editor && root.editor.readOnly)
        cursorVisible: activeFocus && root.isEditing && (!root.editor || !root.editor.readOnly)
        width: parent.width
        textFormat: TextEdit.PlainText
        text: (root.blockData && typeof root.blockData.raw === "string") ? root.blockData.raw : ""
        color: Theme.text
        font.family: "monospace"
        font.pixelSize: EditorMetrics.fs(Theme.fontSizeCaption + 1)
        wrapMode: TextEdit.Wrap
        selectByMouse: true
        activeFocusOnTab: false
        CustomTextCursor {}

        onTextChanged: {
            if (root.editor && root.editor.readOnly) return;
            if (root.isEditing && root.editor && root.blockData) {
                root.editor.onBlockRawChanged(root.blockData.bid, rawEditor.text);
            }
        }

        Keys.onReturnPressed: (event) => {
            if (event.modifiers & Qt.ControlModifier) {
                root.showRawSource = false;
                if (root.editor) {
                    root.editor.confirmActiveBlock();
                    event.accepted = true;
                }
            } else {
                rawEditor.insert(rawEditor.cursorPosition, "\n");
                event.accepted = true;
            }
        }

        Keys.onEnterPressed: (event) => {
            Keys.onReturnPressed(event);
        }

        Keys.onUpPressed: (event) => {
            if (event.modifiers & Qt.ShiftModifier) {
                event.accepted = false;
                return;
            }
            var pos = rawEditor.cursorPosition;
            var txt = rawEditor.text;
            var lineStart = txt.lastIndexOf("\n", pos - 1);
            if (lineStart === -1) {
                root.showRawSource = false;
                if (root.editor && root.blockData) {
                    root.editor.focusPreviousBlock(root.blockData.bid);
                    event.accepted = true;
                } else {
                    event.accepted = false;
                }
            } else {
                event.accepted = false;
            }
        }

        Keys.onDownPressed: (event) => {
            if (event.modifiers & Qt.ShiftModifier) {
                event.accepted = false;
                return;
            }
            var pos = rawEditor.cursorPosition;
            var txt = rawEditor.text;
            var lineEnd = txt.indexOf("\n", pos);
            if (lineEnd === -1) {
                root.showRawSource = false;
                if (root.editor && root.blockData) {
                    root.editor.focusNextBlock(root.blockData.bid);
                    event.accepted = true;
                } else {
                    event.accepted = false;
                }
            } else {
                event.accepted = false;
            }
        }

        Keys.onLeftPressed: (event) => {
            if (event.modifiers & Qt.ShiftModifier) {
                event.accepted = false;
                return;
            }
            if (rawEditor.cursorPosition === 0 && rawEditor.selectionStart === rawEditor.selectionEnd) {
                root.showRawSource = false;
                if (root.editor && root.blockData) {
                    root.editor.focusPreviousBlock(root.blockData.bid);
                    event.accepted = true;
                } else {
                    event.accepted = false;
                }
            } else {
                event.accepted = false;
            }
        }

        Keys.onRightPressed: (event) => {
            if (event.modifiers & Qt.ShiftModifier) {
                event.accepted = false;
                return;
            }
            if (rawEditor.cursorPosition === rawEditor.text.length && rawEditor.selectionStart === rawEditor.selectionEnd) {
                root.showRawSource = false;
                if (root.editor && root.blockData) {
                    root.editor.focusNextBlock(root.blockData.bid);
                    event.accepted = true;
                } else {
                    event.accepted = false;
                }
            } else {
                event.accepted = false;
            }
        }

        Keys.onEscapePressed: (event) => {
            root.showRawSource = false;
            if (root.editor) {
                root.editor.confirmActiveBlock();
                event.accepted = true;
            }
        }

        // F23: Ctrl+V / Shift+Insert con imagen → misma vía que el botón.
        Keys.onPressed: (event) => {
            if ((event.modifiers & Qt.ControlModifier) && !(event.modifiers & Qt.AltModifier)) {
                if (event.key === Qt.Key_Z && !(event.modifiers & Qt.ShiftModifier)) {
                    if (root.editor && !root.editor.readOnly && typeof root.editor.undo === "function") { root.editor.undo(); }
                    event.accepted = true;
                    return;
                }
                if (event.key === Qt.Key_Y || (event.key === Qt.Key_Z && (event.modifiers & Qt.ShiftModifier))) {
                    if (root.editor && !root.editor.readOnly && typeof root.editor.redo === "function") { root.editor.redo(); }
                    event.accepted = true;
                    return;
                }
            }
            if ((event.modifiers & Qt.ControlModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_V) {
                if (root.editor && root.editor.editorModal && typeof root.editor.editorModal.pasteClipboardImage === "function") {
                    root.editor.editorModal.pasteClipboardImage();
                    event.accepted = true;
                    return;
                }
            }

            if (((event.modifiers & Qt.ControlModifier) && !(event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_V) ||
                ((event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Insert)) {
                if (root.editor && typeof root.editor.handlePaste === "function") {
                    if (root.editor.handlePaste(rawEditor)) {
                        event.accepted = true;
                        return;
                    }
                }
            }
        }

        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.RightButton
            propagateComposedEvents: true
            onClicked: (mouse) => {
                if (mouse.button === Qt.RightButton && root.editor && root.editor.contextMenu) {
                    rawEditor.forceActiveFocus();
                    root.editor.contextMenu.open(rawEditor);
                }
            }
        }
    }
}
