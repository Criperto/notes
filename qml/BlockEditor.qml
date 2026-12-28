import QtQuick
import QtQuick.Layouts
import QtQuick.Controls
import QtQuick.Effects
import Notas
import "."
import "MarkdownParser.js" as MD
import "BlockModel.js" as BlockModel
import "Inline.js" as Inline
import "History.js" as History
import "Anchors.js" as Anchors
import "ListParser.js" as LP
import "Selection.js" as Sel
import "MermaidTemplates.js" as MermaidTemplates
import "MathTemplates.js" as MathTemplates
import "ReferenceLogic.js" as ReferenceLogic
import "TableParser.js" as TP
import "ImageProbe.js" as ImageProbe
import "HtmlStyleParser.js" as HtmlStyleParser
import "HtmlTemplates.js" as HtmlTemplates
import "RangeOps.js" as RangeOps
import "HoverIntent.js" as HoverIntent

Flickable {
    id: root

    property bool readOnly: false
    property string markdown: ""
    signal markdownEdited(string md)
    signal contentModified()
    signal editorInputActivated()

    property bool _isDestroyed: false
    property bool _loadingDocument: false
    property var collapsedHeadingBids: ({})
    property var hiddenBlockBids: ({})

    function _recomputeHiddenBlocks() {
        var list = [];
        for (var i = 0; i < blocksModel.count; i++) {
            var it = blocksModel.get(i);
            list.push({ bid: it.bid, type: it.type, raw: it.raw });
        }
        hiddenBlockBids = BlockModel.computeHiddenBids(list, collapsedHeadingBids || ({}));
    }

    function toggleHeadingFold(bid) {
        if (!bid) return;
        var next = Object.assign({}, collapsedHeadingBids || ({}));
        if (next[bid]) delete next[bid];
        else next[bid] = true;
        collapsedHeadingBids = next;
        _recomputeHiddenBlocks();
    }

    function moveBlock(bid, delta) {
        if (root.readOnly || !bid || !delta) return false;
        var loader = _getDelegateItemForBid(bid);
        if (loader && loader.item && typeof loader.item.moveActiveLine === "function") {
            if (loader.item.moveActiveLine(delta)) {
                contentModified();
                debouncedMarkdownTimer.restart();
                return true;
            }
        }
        var idx = _findBlockIndex(bid);
        if (idx === -1) return false;
        var targetIdx = idx + delta;
        if (targetIdx < 0 || targetIdx >= blocksModel.count) return false;

        _saveSnapshot();
        blocksModel.move(idx, targetIdx, 1);
        for (var i = 0; i < blocksModel.count; i++) {
            var b = blocksModel.get(i);
            if (i < blocksModel.count - 1 && (!b.sep || b.sep === "")) {
                blocksModel.setProperty(i, "sep", "\n\n");
            }
        }
        root.activeBlockBid = bid;
        _saveSnapshot();
        _recomputeHiddenBlocks();
        contentModified();
        debouncedMarkdownTimer.restart();
        safeFocusDelegate(bid);
        return true;
    }

    Shortcut {
        sequence: "Alt+Up"
        enabled: !root.readOnly && root.activeBlockBid > 0
        onActivated: root.moveBlock(root.activeBlockBid, -1)
    }

    Shortcut {
        sequence: "Alt+Down"
        enabled: !root.readOnly && root.activeBlockBid > 0
        onActivated: root.moveBlock(root.activeBlockBid, 1)
    }
    Component.onCompleted: {
        RangeOps.setDeps({ BlockModel: BlockModel, ListParser: LP, Selection: Sel });
    }

    Component.onDestruction: {
        _isDestroyed = true;
        debouncedMarkdownTimer.stop();
        typingSnapshotTimer.stop();
        chunkWindowTimer.stop();
        if (typeof SpellService !== "undefined") {
            SpellService.cancelOwner(root);
        }
    }

    property bool isDirty: false
    readonly property bool hasPendingChanges: isDirty || (activeBlockBid !== -1 && _activeBlockDirty)
    onContentModified: root.isDirty = true
    onMarkdownEdited: (newMd) => root.isDirty = true

    property bool overwriteMode: false
    function toggleOverwriteMode() {
        root.overwriteMode = !root.overwriteMode;
    }

    // ── Congelamiento de layout para cierre fluido ──────────────
    property bool freezeLayout: false
    property real _frozenColumnWidth: 0
    onFreezeLayoutChanged: {
        if (freezeLayout && blocksColumn.width > 0) {
            _frozenColumnWidth = blocksColumn.width;
        } else if (!freezeLayout) {
            _frozenColumnWidth = 0;
        }
    }

    // ── Caché de alturas y ventana deslizante (viewport + overscan) ──
    property var _measuredHeights: ({})
    property var _imageDimensions: ({})
    readonly property real overscanPx: 1200
    property point visibleChunk: Qt.point(0, 30)
    readonly property int visibleChunkStart: visibleChunk.x
    readonly property int visibleChunkEnd: visibleChunk.y

    function _storeImageDimension(src, w, h) {
        if (!src || w <= 0 || h <= 0) return;
        if (!_imageDimensions) _imageDimensions = ({});
        if (!_imageDimensions[src] || _imageDimensions[src].w !== w || _imageDimensions[src].h !== h) {
            var copy = Object.assign({}, _imageDimensions);
            copy[src] = { w: w, h: h };
            _imageDimensions = copy;
        }
    }

    function compensateScroll(delta) {
        if (delta === 0 || !root) return;
        if (scrollAnim && scrollAnim.running) {
            scrollAnim.to = Math.max(0, scrollAnim.to + delta);
            return;
        }
        var maxScroll = Math.max(0, (blocksColumn.implicitHeight + 120) - root.height);
        var targetY = Math.max(0, Math.min(root.contentY + delta, maxScroll));
        if (root.contentY !== targetY) {
            root.contentY = targetY;
        }
    }

    function _ensureContentYRangeVisible(curY, curH, smooth) {
        if (!root || root._isDestroyed || root.height <= 0) return;
        var topMargin = 36;
        var bottomMargin = 56;
        var effContentY = (smooth && scrollAnim && scrollAnim.running) ? scrollAnim.to : root.contentY;
        var targetY = -1;

        if (curY < effContentY + topMargin) {
            targetY = Math.max(0, curY - topMargin);
        } else if (curY + curH > effContentY + root.height - bottomMargin) {
            var maxScroll = Math.max(0, Math.max(root.contentHeight, blocksColumn.implicitHeight + 120) - root.height);
            targetY = Math.min(maxScroll, curY + curH - root.height + bottomMargin);
        }
        if (targetY < 0 || Math.abs(targetY - root.contentY) < 1) return;

        if (smooth && Theme.animationsEnabled && !GamemodeService.gamemodeActive) {
            if (scrollAnim.running && Math.abs(scrollAnim.to - targetY) < 1) return;
            scrollAnim.stop();
            root._scrollFinishedCallback = null;
            scrollAnim.to = targetY;
            scrollAnim.duration = Math.min(200, Math.max(95, 80 + Math.abs(root.contentY - targetY) * 0.45));
            scrollAnim.restart();
        } else {
            if (scrollAnim && scrollAnim.running) scrollAnim.stop();
            root._programmaticScroll = true;
            root.contentY = targetY;
            root._programmaticScroll = false;
        }
    }

    function ensureBlockAndRectVisible(bid, localRect, smooth) {
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;
        var loader = blocksRepeater.itemAt(idx);
        if (!loader) return;

        var blockY = blocksColumn.y + loader.y;
        var curY = localRect ? (blockY + localRect.y) : blockY;
        var curH = localRect ? (localRect.height || 24) : 24;
        root._ensureContentYRangeVisible(curY, curH, smooth !== false);
    }

    readonly property Item _activeCursorInput: {
        var w = root.Window.window;
        var fi = w ? w.activeFocusItem : null;
        if (!fi || fi.cursorRectangle === undefined || typeof fi.mapToItem !== "function") return null;
        var p = fi;
        for (var hop = 0; hop < 16 && p; hop++) {
            if (p === root.contentItem) return fi;
            p = p.parent;
        }
        return null;
    }

    property bool _ensureCursorPending: false
    property bool _windowWasInactive: false
    property bool _suppressFocusReturnScroll: false
    property bool _allowCursorRectScroll: false
    property bool _programmaticScroll: false

    Timer {
        id: windowReactivateGuardTimer
        interval: 260
        repeat: false
        onTriggered: {
            root._suppressFocusReturnScroll = false;
        }
    }

    Connections {
        target: root.Window.window
        ignoreUnknownSignals: true
        function onActiveChanged() {
            var w = root.Window.window;
            if (!w) return;
            if (!w.active) {
                root._windowWasInactive = true;
                root._suppressFocusReturnScroll = true;
                root._allowCursorRectScroll = false;
                windowReactivateGuardTimer.stop();
            } else if (root._windowWasInactive) {
                root._windowWasInactive = false;
                root._suppressFocusReturnScroll = true;
                root._allowCursorRectScroll = false;
                windowReactivateGuardTimer.restart();
            }
        }
    }

    onMovingChanged: {
        if (moving) {
            root._allowCursorRectScroll = false;
        }
    }

    function scheduleEnsureCursorVisible(smooth) {
        if (!root || root._isDestroyed || root._applyingHistory || root._pointerDragActive || root.isDraggingSelection || root.hasBlockSelection) return;
        if (root._suppressFocusReturnScroll) return;
        var win = root.Window.window;
        if (win && !win.active) return;
        if (_ensureCursorPending) return;
        _ensureCursorPending = true;
        var useSmooth = (smooth !== false);
        Qt.callLater(() => {
            if (!root || root._isDestroyed) return;
            root._ensureCursorPending = false;
            if (root._applyingHistory || root._pointerDragActive || root.isDraggingSelection || root.hasBlockSelection || root.readOnly) return;
            if (root._suppressFocusReturnScroll) return;
            var w2 = root.Window.window;
            if (w2 && !w2.active) return;
            var fi = root._activeCursorInput;
            if (!fi || !fi.visible) return;
            var cr = fi.cursorRectangle;
            if (!cr || cr.height <= 0) return;
            var pt = fi.mapToItem(root.contentItem, 0, cr.y);
            root._ensureContentYRangeVisible(pt.y, cr.height, useSmooth);
        });
    }

    Connections {
        target: root._activeCursorInput
        ignoreUnknownSignals: true
        function onCursorPositionChanged() {
            if (root._suppressFocusReturnScroll) return;
            root._allowCursorRectScroll = true;
            root.scheduleEnsureCursorVisible(true);
        }
        function onTextChanged() {
            root._suppressFocusReturnScroll = false;
            root._allowCursorRectScroll = true;
            root.scheduleEnsureCursorVisible(true);
        }
        function onCursorRectangleChanged() {
            if (root._allowCursorRectScroll && !root._suppressFocusReturnScroll) {
                root.scheduleEnsureCursorVisible(true);
            }
        }
    }
    on_ActiveCursorInputChanged: {
        if (root._activeCursorInput && root._allowCursorRectScroll && !root._suppressFocusReturnScroll) {
            var win = root.Window.window;
            if (!win || win.active) {
                root.scheduleEnsureCursorVisible(true);
            }
        }
    }

    property var _scrollFinishedCallback: null

    function _smoothScrollTo(targetY, onFinished) {
        if (scrollAnim && scrollAnim.running) {
            scrollAnim.stop();
        }
        root._scrollFinishedCallback = (typeof onFinished === "function") ? onFinished : null;
        if (Theme.animationsEnabled && !GamemodeService.gamemodeActive) {
            scrollAnim.to = targetY;
            scrollAnim.duration = Math.min(320, Math.max(160, 140 + Math.abs(root.contentY - targetY) * 0.18));
            scrollAnim.restart();
        } else {
            root.contentY = targetY;
            if (blocksModel.count > 35) {
                root._recalcChunkWindow();
            }
            if (root._scrollFinishedCallback) {
                var cb = root._scrollFinishedCallback;
                root._scrollFinishedCallback = null;
                cb();
            }
        }
    }

    function goToDocumentStart() {
        if (blocksModel.count === 0) return;
        var firstBid = blocksModel.get(0).bid;
        _smoothScrollTo(0, function() {
            root.requestEditBlock(firstBid, 0);
        });
    }

    function goToDocumentEnd() {
        if (blocksModel.count === 0) return;
        var lastBid = blocksModel.get(blocksModel.count - 1).bid;
        var maxScroll = Math.max(0, (blocksColumn.implicitHeight + 120) - root.height);
        _smoothScrollTo(maxScroll, function() {
            root.requestEditBlock(lastBid, -1);
        });
    }

    function pageUp() {
        var pageStep = root.height * 0.75;
        var targetY = Math.max(0, root.contentY - pageStep);
        _smoothScrollTo(targetY, function() {
            var bid = root._findBlockNearY(root.contentY + 40);
            if (bid !== -1) {
                root.requestEditBlock(bid, { x: root.preferredCursorX, y: 0 });
            }
        });
    }

    function pageDown() {
        var pageStep = root.height * 0.75;
        var maxScroll = Math.max(0, (blocksColumn.implicitHeight + 120) - root.height);
        var targetY = Math.min(maxScroll, root.contentY + pageStep);
        _smoothScrollTo(targetY, function() {
            var bid = root._findBlockNearY(root.contentY + 40);
            if (bid !== -1) {
                root.requestEditBlock(bid, { x: root.preferredCursorX, y: 0 });
            }
        });
    }

    function _commitInlineFormattedSubEdit(bid, textEdit, newPlainText, newSelStart, newSelEnd) {
        var loader = root._getDelegateItemForBid(bid);
        if (loader && loader.item && typeof loader.item.commitInlineSubEdit === "function") {
            loader.item.commitInlineSubEdit(textEdit, newPlainText, newSelStart, newSelEnd);
        } else if (loader && loader.item && typeof loader.item.onRawEdited === "function") {
            loader.item.onRawEdited(newPlainText);
        } else {
            root.onBlockRawChanged(bid, newPlainText);
        }
        if (textEdit) {
            if (typeof newSelStart === "number" && typeof newSelEnd === "number") {
                textEdit.select(newSelStart, newSelEnd);
            }
        }
    }

    Timer {
        id: chunkWindowTimer
        interval: 32
        repeat: false
        onTriggered: root._recalcChunkWindow()
    }

    onContentYChanged: {
        if (!root._programmaticScroll && !(scrollAnim && scrollAnim.running)) {
            root._allowCursorRectScroll = false;
        }
        if (contextMenu && contextMenu.visible && !contextMenu.isClosing) {
            contextMenu.close();
        }
        if (slashMenu && slashMenu.isOpen) {
            slashMenu.close();
        }
        if (linkSuggestionMenu && linkSuggestionMenu.isOpen) {
            linkSuggestionMenu.close();
        }
        if (blocksModel.count > 35) {
            if (!chunkWindowTimer.running) {
                chunkWindowTimer.start();
            }
        }
    }

    onHeightChanged: {
        if (blocksModel.count > 35) {
            if (!chunkWindowTimer.running) {
                chunkWindowTimer.start();
            }
        }
    }

    onMovementEnded: {
        if (blocksModel.count > 35) {
            root._recalcChunkWindow();
        }
    }

    onFlickEnded: {
        if (blocksModel.count > 35) {
            root._recalcChunkWindow();
        }
    }

    function _recalcChunkWindow() {
        var total = blocksModel.count;
        if (total === 0) {
            if (root.visibleChunk.x !== 0 || root.visibleChunk.y !== 0) {
                root.visibleChunk = Qt.point(0, 0);
            }
            return;
        }
        if (total <= 35) {
            if (root.visibleChunk.x !== 0 || root.visibleChunk.y !== total - 1) {
                root.visibleChunk = Qt.point(0, total - 1);
            }
            return;
        }

        var topY = Math.max(0, root.contentY - root.overscanPx);
        var bottomY = root.contentY + Math.max(root.height, 600) + root.overscanPx;

        var startIdx = 0;
        var endIdx = total - 1;
        var foundStart = false;

        // Búsqueda binaria O(log N) aprovechando que ldr.y es monotónico en blocksColumn
        var lo = 0;
        var hi = total - 1;
        var firstHit = -1;
        while (lo <= hi) {
            var mid = (lo + hi) >> 1;
            var midLdr = blocksRepeater.itemAt(mid);
            if (!midLdr) {
                lo = mid + 1;
                continue;
            }
            var midBottom = blocksColumn.y + midLdr.y + midLdr.height;
            if (midBottom >= topY) {
                firstHit = mid;
                hi = mid - 1;
            } else {
                lo = mid + 1;
            }
        }

        if (firstHit !== -1) {
            startIdx = Math.max(0, firstHit - 6);
            foundStart = true;
            for (var i = firstHit; i < total; i++) {
                var ldr = blocksRepeater.itemAt(i);
                if (!ldr) continue;
                var ldrTop = blocksColumn.y + ldr.y;
                if (ldrTop > bottomY) {
                    endIdx = Math.min(total - 1, i + 6);
                    break;
                }
            }
        }

        if (!foundStart) {
            startIdx = 0;
            endIdx = Math.min(total - 1, 30);
        }

        if (root.visibleChunk.x !== startIdx || root.visibleChunk.y !== endIdx) {
            root.visibleChunk = Qt.point(startIdx, endIdx);
        }
    }


    property var contextMenu: null
    property var slashMenu: null
    property var linkSuggestionMenu: null

    function getActiveHeadings() {
        return ReferenceLogic.extractHeadingsFromBlocks(blocksModel);
    }

    function getNoteHeadings(noteTitleOrSlug) {
        if (!noteTitleOrSlug) return getActiveHeadings();
        var curSlug = NotesService.activeNote ? (NotesService.activeNote.slug || NotesService.activeNote.title || "") : "";
        if (curSlug && (curSlug.toLowerCase() === noteTitleOrSlug.toLowerCase() || (NotesService.activeNote.title && NotesService.activeNote.title.toLowerCase() === noteTitleOrSlug.toLowerCase()))) {
            return getActiveHeadings();
        }
        var targetNote = NotesService.getNote(noteTitleOrSlug);
        if (!targetNote && NotesService.notes) {
            var norm = ReferenceLogic.normalizeText(noteTitleOrSlug);
            for (var i = 0; i < NotesService.notes.length; i++) {
                var n = NotesService.notes[i];
                if (ReferenceLogic.normalizeText(n.title) === norm || ReferenceLogic.normalizeText(n.slug) === norm) {
                    targetNote = n;
                    break;
                }
            }
        }
        if (targetNote) {
            if (targetNote.blocks) {
                return ReferenceLogic.extractHeadingsFromBlocks(targetNote.blocks);
            }
            if (targetNote.body) {
                return ReferenceLogic.extractHeadingsFromMarkdown(targetNote.body);
            }
        }
        return [];
    }
    property bool manualSpellActive: true
    readonly property bool spellActive: {
        if (root.readOnly) return false;
        if (typeof SpellConfig === "undefined" || !SpellConfig.enabled) return false;
        var mode = (typeof NotesConfig !== "undefined" && NotesConfig.spellcheckMode) ? NotesConfig.spellcheckMode : "auto";
        if (mode === "off") return false;
        return manualSpellActive;
    }

    function toggleSpellCheck() {
        manualSpellActive = !manualSpellActive;
    }

    property int activeBlockBid: -1
    property string documentLead: ""
    property var docHistory: null
    property int _historyRevision: 0
    property bool _applyingHistory: false
    property bool _batchEditing: false
    readonly property bool canUndo: (_historyRevision >= 0) && History.canUndo(root.docHistory)
    readonly property bool canRedo: (_historyRevision >= 0) && History.canRedo(root.docHistory)
    property bool _internalChange: false
    property bool _activeBlockDirty: false
    property var tooltipLayer: null
    property var editorModal: null

    // ── Memoria de columna horizontal para navegación vertical con flechas (Up/Down) ──
    property real preferredCursorX: -1

    function getPreferredCursorX(curX) {
        if (preferredCursorX >= 0) return preferredCursorX;
        if (typeof curX === "number" && curX >= 0) {
            preferredCursorX = curX;
            return curX;
        }
        return -1;
    }

    function resetPreferredCursorX() {
        if (preferredCursorX !== -1) {
            preferredCursorX = -1;
        }
    }

    // ── Selección múltiple de bloques ───────────────────────────
    property var selectedBids: ({})
    property int selAnchorBid: -1
    property int selAnchorPos: -1
    property int selCurrentBid: -1
    property int selCurrentPos: -1
    readonly property bool hasBlockSelection: Sel.count(selectedBids) > 0

    // ── Resaltado de búsqueda en tiempo real ────────────────────────────────
    property string searchQuery: ""
    property int activeMatchBid: -1
    property int activeMatchUnit: -1
    property int activeMatchOrdinal: -1
    readonly property color searchHighlightColor: Qt.hsva(Theme.accent.hsvHue, Theme.accent.hsvSaturation, Theme.accent.hsvValue, 0.38)
    readonly property color searchActiveColor: Qt.hsva(Theme.accent.hsvHue, Theme.accent.hsvSaturation, Theme.accent.hsvValue, 0.85)

    // ── Coincidencia activa de búsqueda ───────────────────────────────
    // Helpers para que cada delegate resuelva fondo/ordinal/fg de su unidad sin
    // repetir condicionales. Unidad -1 o bid distinto → resaltado suave parejo.
    function _isSearchUnitActive(bid, unit) {
        return bid !== undefined && bid !== -1 && unit !== undefined && unit !== -1
            && root.activeMatchBid === bid && root.activeMatchUnit === unit && root.activeMatchOrdinal >= 0;
    }
    function searchActiveBg(bid, unit) {
        return root._isSearchUnitActive(bid, unit) ? ("" + root.searchActiveColor) : "";
    }
    function searchActiveOrdinal(bid, unit) {
        return root._isSearchUnitActive(bid, unit) ? root.activeMatchOrdinal : -1;
    }
    function searchActiveFg(bid, unit) {
        return root._isSearchUnitActive(bid, unit) ? ("" + Theme.textOn(Theme.accent)) : "";
    }

    // ── Imágenes inline: existencia para no pintar <img> inexistentes ──
    // Se pasa como imageExists a Inline.inlineToHtml junto a probeTick para
    // re-evaluar al completar el probe.
    function imageExistsFn(absPath) {
        return NotesService.imageExistsCached(absPath);
    }
    readonly property string imgBaseFolder: {
        var _ = NotesService.filesVersion;
        return NotesService.resolveNoteBaseDir(NotesService.activeNote);
    }

    // ── Estado de formatos activos para la toolbar ──────────────────────────
    property int formatStateSeq: 0
    // Contenedor JS mutable no-notificante para evitar binding loops al cachear desde bindings QML
    readonly property var _activeFormatCache: ({
        seq: -1,
        sig: "",
        actions: ({}),
        selListMap: ({}),
        hasSelDet: false,
        selDet: null,
        blockObj: undefined,
        blockListItems: undefined,
        inlineTeSig: "",
        inlineDet: null
    })
    property bool _syncingSelection: false

    function _resetActiveFormatCache() {
        var c = root._activeFormatCache;
        c.seq = -1;
        c.sig = "";
        c.actions = ({});
        c.selListMap = ({});
        c.hasSelDet = false;
        c.selDet = null;
        c.blockObj = undefined;
        c.blockListItems = undefined;
        c.inlineTeSig = "";
        c.inlineDet = null;
    }

    Timer {
        id: formatStateCoalesceTimer
        interval: 16
        repeat: false
        onTriggered: {
            root._resetActiveFormatCache();
            root.formatStateSeq++;
        }
    }

    function updateFormatState() {
        if (!formatStateCoalesceTimer.running) {
            formatStateCoalesceTimer.restart();
        }
    }

    function updateFormatStateImmediate() {
        formatStateCoalesceTimer.stop();
        root._resetActiveFormatCache();
        root.formatStateSeq++;
    }

    onActiveBlockBidChanged: {
        updateFormatState();
        if (contextMenu && contextMenu.visible && !contextMenu.isClosing) {
            contextMenu.close();
        }
        if (activeBlockBid !== -1) {
            root.editorInputActivated();
        }
    }
    onSelectedBidsChanged: updateFormatState()

    property int focusedSelectionBid: -1

    function clearBlockSelection() {
        root.resetPreferredCursorX();
        root.focusedSelectionBid = -1;
        if (hasBlockSelection) {
            root._syncingSelection = true;
            for (var bid in selectedBids) {
                var l = _getDelegateItemForBid(parseInt(bid, 10));
                if (l && l.item && typeof l.item.clearTextSelection === "function") {
                    l.item.clearTextSelection();
                }
            }
            selectedBids = ({});
            root._syncingSelection = false;
        }
        selAnchorBid = -1;
        selAnchorPos = -1;
        selCurrentBid = -1;
        selCurrentPos = -1;
        root.updateFormatState();
    }

    function clearAllSelections(exceptBid, exceptSubIdx) {
        if (exceptBid === undefined || exceptBid === -1) {
            root.focusedSelectionBid = -1;
        }
        root._syncingSelection = true;
        if (root.hasBlockSelection) {
            root.selectedBids = ({});
        }
        for (var i = 0; i < blocksRepeater.count; i++) {
            var ldr = blocksRepeater.itemAt(i);
            if (!ldr || !ldr.item) continue;
            var b = blocksModel.get(i);
            var bBid = b ? b.bid : -1;
            if (exceptBid !== undefined && bBid === exceptBid) {
                if (typeof ldr.item.clearOtherItemsSelection === "function") {
                    ldr.item.clearOtherItemsSelection(exceptSubIdx);
                }
            } else {
                if (typeof ldr.item.clearTextSelection === "function") {
                    ldr.item.clearTextSelection();
                }
            }
        }
        root._syncingSelection = false;
        root.updateFormatState();
    }

    function clearSelectionExcept(keepBid, keepSubIdx) {
        clearAllSelections(keepBid, keepSubIdx);
    }

    function notifySingleInputSelection(bid, subIdx) {
        if (root._syncingSelection || root.isDraggingSelection || root.hasBlockSelection) return;
        root.focusedSelectionBid = (typeof bid === "number") ? bid : -1;
        root.editorInputActivated();
        clearSelectionExcept(bid, subIdx);
    }

    function isSelectionStartBlock(bid) {
        if (!root.hasBlockSelection) return true;
        var anchorIdx = _findBlockIndex(root.selAnchorBid);
        var curIdx = _findBlockIndex(root.selCurrentBid);
        if (anchorIdx === -1 || curIdx === -1) return true;
        var startIdx = Math.min(anchorIdx, curIdx);
        var startB = blocksModel.get(startIdx);
        return startB ? (startB.bid === bid) : false;
    }

    function isSelectionEndBlock(bid) {
        if (!root.hasBlockSelection) return true;
        var anchorIdx = _findBlockIndex(root.selAnchorBid);
        var curIdx = _findBlockIndex(root.selCurrentBid);
        if (anchorIdx === -1 || curIdx === -1) return true;
        var endIdx = Math.max(anchorIdx, curIdx);
        var endB = blocksModel.get(endIdx);
        return endB ? (endB.bid === bid) : false;
    }

    function handleTeardropDrag(isStart, globalX, globalY) {
        var ptInContent = contentItem.mapFromItem(null, globalX, globalY);
        if (isStart) {
            var curEndBid = (root.selAnchorBid !== -1 && root.selCurrentBid !== -1)
                ? (root._findBlockIndex(root.selAnchorBid) > root._findBlockIndex(root.selCurrentBid) ? root.selAnchorBid : root.selCurrentBid)
                : root.selCurrentBid;
            root.handleCrossBlockDrag(curEndBid, ptInContent.y, ptInContent.x);
        } else {
            var curStartBid = (root.selAnchorBid !== -1 && root.selCurrentBid !== -1)
                ? (root._findBlockIndex(root.selAnchorBid) < root._findBlockIndex(root.selCurrentBid) ? root.selAnchorBid : root.selCurrentBid)
                : root.selAnchorBid;
            root.handleCrossBlockDrag(curStartBid, ptInContent.y, ptInContent.x);
        }
    }

    function _setBlockSelection(bids) {
        selectedBids = Sel.toMap(bids);
        root.updateFormatState();
    }

    property bool isDraggingSelection: false
    property bool _pointerDragActive: false
    property real _dragViewportX: -1
    property real _dragViewportY: -1
    property int _dragAnchorBid: -1
    property var _activeLocalDragCallback: null
    property double _autoScrollLastMs: 0
    readonly property real _edgeScrollZone: Math.min(72, Math.max(44, root.height * 0.12))
    readonly property bool _inAutoScrollEdge: root._pointerDragActive && root.height > 0 && (
        (root._dragViewportY < root._edgeScrollZone && root.contentY > 0)
        || (root._dragViewportY > (root.height - root._edgeScrollZone) && root.contentY < Math.max(0, root.contentHeight - root.height))
    )

    function _applyDragSelectionAtViewport(vx, vy) {
        if (!root || root._isDestroyed || !root._pointerDragActive) return;
        if (root._activeLocalDragCallback && !root.isDraggingSelection) {
            root._activeLocalDragCallback(vx, vy);
            return;
        }
        var contentXPos = vx + root.contentX;
        var contentYPos = vy + root.contentY;
        var anchor = (root.selAnchorBid !== -1) ? root.selAnchorBid : root._dragAnchorBid;
        if (anchor !== -1) {
            root.handleCrossBlockDrag(anchor, contentYPos, contentXPos);
        }
    }

    function handleLocalOrCrossDrag(srcItem, blockBid, editInput, anchorPos, vx, vy, yMargin, boundsItem) {
        if (!root || root._isDestroyed || !srcItem || !editInput || anchorPos < 0) return false;
        try {
            var bItem = boundsItem || srcItem;
            var ptBounds = bItem.mapFromItem(root, vx, vy);
            var margin = (typeof yMargin === "number") ? yMargin : 4;
            if (ptBounds.y < -margin || ptBounds.y > bItem.height + margin) {
                var ptInContent = root.contentItem.mapFromItem(root, vx, vy);
                root.handleCrossBlockDrag(blockBid, ptInContent.y, ptInContent.x);
                return true;
            }
            var ptLocal = srcItem.mapFromItem(root, vx, vy);
            root._pointerDragActive = true;
            root._dragAnchorBid = blockBid;
            root._dragViewportX = vx;
            root._dragViewportY = vy;
            root._activeLocalDragCallback = function(nvx, nvy) {
                return root.handleLocalOrCrossDrag(srcItem, blockBid, editInput, anchorPos, nvx, nvy, margin, boundsItem);
            };
            var ptEdit = srcItem.mapToItem(editInput, ptLocal.x, ptLocal.y);
            editInput.select(anchorPos, editInput.positionAt(ptEdit.x, ptEdit.y));
        } catch (e) {
            root.endLocalSelectionDrag();
        }
        return false;
    }

    function endLocalSelectionDrag() {
        root._activeLocalDragCallback = null;
        if (!root.isDraggingSelection) {
            root._pointerDragActive = false;
            root._dragAnchorBid = -1;
        }
    }

    Timer {
        id: selectionAutoScrollTimer
        interval: 16
        repeat: true
        running: root._inAutoScrollEdge
        onRunningChanged: {
            if (running) {
                root._autoScrollLastMs = Date.now();
            }
        }
        onTriggered: {
            if (!root || root._isDestroyed || !root._pointerDragActive) return;
            var now = Date.now();
            var dt = (root._autoScrollLastMs > 0) ? Math.min(48, Math.max(8, now - root._autoScrollLastMs)) : 16;
            root._autoScrollLastMs = now;

            var vy = root._dragViewportY;
            var h = root.height;
            var zone = root._edgeScrollZone;
            if (h <= 0 || zone <= 0) return;

            var speedPerTick = 0;
            if (vy < zone) {
                var proxTop = Math.min(2.2, Math.max(0, (zone - vy) / zone));
                speedPerTick = -(1.5 + 16.5 * Math.pow(Math.min(1.0, proxTop), 1.6) + Math.max(0, proxTop - 1.0) * 14.0);
            } else if (vy > h - zone) {
                var proxBot = Math.min(2.2, Math.max(0, (vy - (h - zone)) / zone));
                speedPerTick = (1.5 + 16.5 * Math.pow(Math.min(1.0, proxBot), 1.6) + Math.max(0, proxBot - 1.0) * 14.0);
            }
            if (speedPerTick === 0) return;

            var deltaY = speedPerTick * (dt / 16.0);
            var maxScroll = Math.max(0, root.contentHeight - root.height);
            var nextY = Math.max(0, Math.min(maxScroll, root.contentY + deltaY));
            if (Math.abs(nextY - root.contentY) > 0.01) {
                root.contentY = nextY;
                root._applyDragSelectionAtViewport(root._dragViewportX, root._dragViewportY);
            }
        }
    }

    function startCrossBlockDrag(anchorBid, anchorPos) {
        root.clearBlockSelection();
        root.selAnchorBid = anchorBid;
        root.selAnchorPos = (typeof anchorPos === "number") ? anchorPos : 0;
        root.selCurrentBid = anchorBid;
        root.selCurrentPos = root.selAnchorPos;
        root.isDraggingSelection = false;
    }

    function _findBlockAndCharNear(x, y) {
        var bid = _findBlockNearY(y);
        var charPos = 0;
        if (bid !== -1) {
            var loader = _getDelegateItemForBid(bid);
            if (loader && loader.item) {
                var lx = Math.max(0, Math.min(loader.width, x - blocksColumn.x));
                var ly = y - blocksColumn.y - loader.y;
                if (ly < 0) {
                    charPos = 0;
                } else if (ly > loader.height) {
                    charPos = (typeof loader.item.getTextLength === "function") ? loader.item.getTextLength() : 0;
                } else if (typeof loader.item.getCharPosAt === "function") {
                    charPos = loader.item.getCharPosAt(lx, ly);
                }
            } else if (loader) {
                var bidx = _findBlockIndex(bid);
                if (bidx !== -1) {
                    var bdata = blocksModel.get(bidx);
                    charPos = (y > blocksColumn.y + loader.y + loader.height / 2) ? (bdata.raw || "").length : 0;
                }
            }
        }
        return { bid: bid, pos: charPos };
    }

    function handleCrossBlockDrag(anchorBid, targetY, targetX) {
        if (root.selAnchorBid === -1) root.selAnchorBid = anchorBid;
        root.isDraggingSelection = true;
        root.interactive = false;
        var resolvedX = targetX !== undefined ? targetX : (blocksColumn.x + blocksColumn.width / 2);
        root._pointerDragActive = true;
        root._dragAnchorBid = root.selAnchorBid;
        root._dragViewportX = resolvedX - root.contentX;
        root._dragViewportY = targetY - root.contentY;
        root._activeLocalDragCallback = null;

        var targetInfo = root._findBlockAndCharNear(resolvedX, targetY);
        var curBid = targetInfo.bid;
        var curPos = targetInfo.pos;
        if (curBid === -1) return;

        root.selCurrentBid = curBid;
        root.selCurrentPos = curPos;

        var anchorIdx = root._findBlockIndex(root.selAnchorBid);
        var curIdx = root._findBlockIndex(curBid);
        if (anchorIdx === -1 || curIdx === -1) return;

        var startIdx = Math.min(anchorIdx, curIdx);
        var endIdx = Math.max(anchorIdx, curIdx);

        root._syncingSelection = true;
        if (startIdx === endIdx) {
            for (var k0 = 0; k0 < blocksRepeater.count; k0++) {
                if (k0 !== startIdx) {
                    var outLoader0 = blocksRepeater.itemAt(k0);
                    if (outLoader0 && outLoader0.item && typeof outLoader0.item.clearTextSelection === "function") {
                        outLoader0.item.clearTextSelection();
                    }
                }
            }
            var sLoader = blocksRepeater.itemAt(startIdx);
            if (sLoader && sLoader.item && typeof sLoader.item.selectRange === "function") {
                sLoader.item.selectRange(root.selAnchorPos, curPos);
            }
            var isMultiItem = (sLoader && sLoader.item && typeof sLoader.item.hasMultipleItemsSelected === "function")
                ? sLoader.item.hasMultipleItemsSelected() : false;
            if (isMultiItem) {
                var newSel = {};
                var bCur = blocksModel.get(startIdx);
                if (bCur) newSel[bCur.bid] = true;
                root.selectedBids = newSel;
            } else {
                if (root.hasBlockSelection) root.selectedBids = ({});
            }
            root._syncingSelection = false;
            root.updateFormatState();
            return;
        }

        var newSelectedBids = {};
        for (var i = startIdx; i <= endIdx; i++) {
            var b = blocksModel.get(i);
            if (b) newSelectedBids[b.bid] = true;
        }
        root.selectedBids = newSelectedBids;

        for (var k = 0; k < blocksRepeater.count; k++) {
            if (k < startIdx || k > endIdx) {
                var outLoader = blocksRepeater.itemAt(k);
                if (outLoader && outLoader.item && typeof outLoader.item.clearTextSelection === "function") {
                    outLoader.item.clearTextSelection();
                }
            }
        }

        if (anchorIdx < curIdx) {
            var startLoader = blocksRepeater.itemAt(anchorIdx);
            if (startLoader && startLoader.item && typeof startLoader.item.selectRange === "function") {
                startLoader.item.selectRange(root.selAnchorPos, startLoader.item.getTextLength());
            }
            for (var m = anchorIdx + 1; m < curIdx; m++) {
                var midLoader = blocksRepeater.itemAt(m);
                if (midLoader && midLoader.item && typeof midLoader.item.selectAllText === "function") {
                    midLoader.item.selectAllText();
                }
            }
            var endLoader = blocksRepeater.itemAt(curIdx);
            if (endLoader && endLoader.item && typeof endLoader.item.selectRange === "function") {
                endLoader.item.selectRange(0, curPos);
            }
        } else {
            var topLoader = blocksRepeater.itemAt(curIdx);
            if (topLoader && topLoader.item && typeof topLoader.item.selectRange === "function") {
                topLoader.item.selectRange(curPos, topLoader.item.getTextLength());
            }
            for (var n = curIdx + 1; n < anchorIdx; n++) {
                var midLoader2 = blocksRepeater.itemAt(n);
                if (midLoader2 && midLoader2.item && typeof midLoader2.item.selectAllText === "function") {
                    midLoader2.item.selectAllText();
                }
            }
            var botLoader = blocksRepeater.itemAt(anchorIdx);
            if (botLoader && botLoader.item && typeof botLoader.item.selectRange === "function") {
                botLoader.item.selectRange(0, root.selAnchorPos);
            }
        }
        root._syncingSelection = false;
        root.updateFormatState();
    }

    function endCrossBlockDrag() {
        root.isDraggingSelection = false;
        root._pointerDragActive = false;
        root._dragAnchorBid = -1;
        root._activeLocalDragCallback = null;
        root.interactive = true;
        var anchorIdx = root._findBlockIndex(root.selAnchorBid);
        var curIdx = root._findBlockIndex(root.selCurrentBid);
        if (anchorIdx !== -1 && curIdx !== -1 && anchorIdx === curIdx) {
            var sLoader = blocksRepeater.itemAt(anchorIdx);
            var isMultiItem = (sLoader && sLoader.item && typeof sLoader.item.hasMultipleItemsSelected === "function")
                ? sLoader.item.hasMultipleItemsSelected() : false;
            if (isMultiItem) {
                var newSel = {};
                var bCur = blocksModel.get(anchorIdx);
                if (bCur) newSel[bCur.bid] = true;
                root.selectedBids = newSel;
            }
        }
        if (root.hasBlockSelection) {
            root._syncingSelection = true;
            root._activeBlockDirty = false;
            root.forceActiveFocus();
            root._syncingSelection = false;
        }
        root.updateFormatStateImmediate();
    }

    function extendKeyboardSelectionDown(fromBid, fromPos) {
        var baseBid = (root.hasBlockSelection && root.selCurrentBid !== -1) ? root.selCurrentBid : fromBid;
        var fromIdx = _findBlockIndex(baseBid);
        if (fromIdx === -1 || fromIdx >= blocksModel.count - 1) return;
        var nextBlock = blocksModel.get(fromIdx + 1);
        if (!nextBlock) return;

        if (!root.hasBlockSelection) {
            root.selAnchorBid = fromBid;
            root.selAnchorPos = (typeof fromPos === "number") ? fromPos : 0;
            root.confirmActiveBlock();
            root.forceActiveFocus();
        }
        root.selCurrentBid = nextBlock.bid;
        var nextLoader = _getDelegateItemForBid(nextBlock.bid);
        var nextLen = (nextLoader && nextLoader.item && typeof nextLoader.item.getTextLength === "function") ? nextLoader.item.getTextLength() : (nextBlock.raw || "").length;
        root.selCurrentPos = nextLen;

        var anchorIdx = _findBlockIndex(root.selAnchorBid);
        var curIdx = fromIdx + 1;
        var newSelectedBids = {};
        var startIdx = Math.min(anchorIdx, curIdx);
        var endIdx = Math.max(anchorIdx, curIdx);
        for (var i = startIdx; i <= endIdx; i++) {
            var b = blocksModel.get(i);
            if (b) newSelectedBids[b.bid] = true;
        }
        root.selectedBids = newSelectedBids;

        root._syncingSelection = true;
        for (var m = startIdx; m <= endIdx; m++) {
            var ldr = blocksRepeater.itemAt(m);
            if (ldr && ldr.item && typeof ldr.item.selectAllText === "function") {
                ldr.item.selectAllText();
            }
        }
        root._syncingSelection = false;
        root.updateFormatState();
        root.scrollToBid(nextBlock.bid);
    }

    function extendKeyboardSelectionUp(fromBid, fromPos) {
        var baseBid = (root.hasBlockSelection && root.selCurrentBid !== -1) ? root.selCurrentBid : fromBid;
        var fromIdx = _findBlockIndex(baseBid);
        if (fromIdx <= 0) return;
        var prevBlock = blocksModel.get(fromIdx - 1);
        if (!prevBlock) return;

        if (!root.hasBlockSelection) {
            root.selAnchorBid = fromBid;
            root.selAnchorPos = (typeof fromPos === "number") ? fromPos : 0;
            root.confirmActiveBlock();
            root.forceActiveFocus();
        }
        root.selCurrentBid = prevBlock.bid;
        root.selCurrentPos = 0;

        var anchorIdx = _findBlockIndex(root.selAnchorBid);
        var curIdx = fromIdx - 1;
        var newSelectedBids = {};
        var startIdx = Math.min(anchorIdx, curIdx);
        var endIdx = Math.max(anchorIdx, curIdx);
        for (var i = startIdx; i <= endIdx; i++) {
            var b = blocksModel.get(i);
            if (b) newSelectedBids[b.bid] = true;
        }
        root.selectedBids = newSelectedBids;

        root._syncingSelection = true;
        for (var m = startIdx; m <= endIdx; m++) {
            var ldr = blocksRepeater.itemAt(m);
            if (ldr && ldr.item && typeof ldr.item.selectAllText === "function") {
                ldr.item.selectAllText();
            }
        }
        root._syncingSelection = false;
        root.updateFormatState();
        root.scrollToBid(prevBlock.bid);
    }

    function _getBlockListSnapshot() {
        var list = [];
        for (var i = 0; i < blocksModel.count; i++) {
            var b = blocksModel.get(i);
            list.push({
                bid: b.bid,
                type: b.type,
                raw: b.raw || "",
                sep: (b.sep !== undefined) ? b.sep : "\n\n"
            });
        }
        return list;
    }

    function selectAllBlocks() {
        confirmActiveBlock();
        if (blocksModel.count === 0) return;
        var list = _getBlockListSnapshot();
        _setBlockSelection(Sel.rangeBids(list, list[0].bid, list[list.length - 1].bid));
        for (var i = 0; i < blocksRepeater.count; i++) {
            var loader = blocksRepeater.itemAt(i);
            if (loader && loader.item && typeof loader.item.selectAllText === "function") {
                loader.item.selectAllText();
            }
        }
        root.forceActiveFocus();
    }

    function copyText(str) {
        if (str === undefined || str === null || str === "") return;
        if (typeof Quickshell.clipboardText !== "undefined") {
            Quickshell.clipboardText = str;
        }
        if (typeof Sys === "undefined" || typeof Sys.hasCommand !== "function" || Sys.hasCommand("wl-copy")) {
            copyTextProc.copy(str);
        }
    }

    Process {
        id: copyTextProc
        property string pendingText: ""
        command: ["wl-copy"]
        stdinEnabled: true
        onStarted: {
            write(pendingText);
            pendingText = "";
            stdinEnabled = false;
        }
        onExited: (exitCode, exitStatus) => {
            stdinEnabled = true;
            if (exitCode !== 0) {
                console.warn("[BlockEditor] wl-copy falló, código:", exitCode);
            }
        }

        function copy(txt) {
            pendingText = txt;
            stdinEnabled = true;
            running = true;
        }

        Component.onDestruction: { running = false; }
    }

    property string _localClipPlain: ""
    property string _localClipMarkdown: ""

    function _rawSystemClipboard() {
        var raw = (typeof Quickshell !== "undefined" && typeof Quickshell.clipboardText === "string")
            ? Quickshell.clipboardText
            : "";
        if (raw === "" && root._localClipPlain !== "" && typeof Quickshell === "undefined") {
            return root._localClipPlain;
        }
        return raw;
    }

    function _setClipboardData(plain, md) {
        var p = (typeof plain === "string") ? plain : "";
        var m = (typeof md === "string" && md !== "") ? md : p;
        root._localClipPlain = p;
        root._localClipMarkdown = m;
        if (typeof NotesService !== "undefined" && typeof NotesService.setInternalClipboard === "function") {
            NotesService.setInternalClipboard(p, m);
        }
        if (p !== "") {
            copyText(p);
        }
    }

    function _normalizeClipNewlines(str) {
        return (typeof str === "string")
            ? str.replace(/\r\n?/g, "\n").replace(/[\u2028\u2029]/g, "\n")
            : "";
    }

    function _hasInternalClipboardMarkdown(sysClip) {
        var normSys = _normalizeClipNewlines(sysClip);
        if (typeof NotesService !== "undefined" && typeof NotesService.getInternalClipboardMarkdown === "function") {
            var nsPlain = _normalizeClipNewlines(NotesService._clipPlain || "");
            if ((NotesService._clipMarkdown || "") !== "" && nsPlain !== "" && normSys === nsPlain) {
                return true;
            }
        }
        var locPlain = _normalizeClipNewlines(root._localClipPlain);
        return (root._localClipMarkdown !== "" && locPlain !== "" && normSys === locPlain);
    }

    function _getClipboardMarkdownForPaste(sysClip) {
        var normSys = _normalizeClipNewlines(sysClip);
        if (typeof NotesService !== "undefined" && typeof NotesService.getInternalClipboardMarkdown === "function") {
            var nsMd = NotesService.getInternalClipboardMarkdown(sysClip);
            var nsPlain = _normalizeClipNewlines(NotesService._clipPlain || "");
            if ((NotesService._clipMarkdown || "") !== "" && nsPlain !== "" && normSys === nsPlain) {
                return nsMd;
            }
        }
        var locPlain = _normalizeClipNewlines(root._localClipPlain);
        if (root._localClipMarkdown !== "" && locPlain !== "" && normSys === locPlain) {
            return root._localClipMarkdown;
        }
        return normSys;
    }

    function _flushActiveBlockRawToModel() {
        if (root.readOnly || root.activeBlockBid === -1) return;
        var idx = _findBlockIndex(root.activeBlockBid);
        if (idx === -1) return;
        var item = blocksModel.get(idx);
        var loader = _getDelegateItemForBid(root.activeBlockBid);
        if (!loader || !loader.item || !loader.item.blockData) return;
        if (loader.item.blockData.bid !== root.activeBlockBid || loader.item.blockData.type !== item.type) return;
        var curRaw = null;
        if (typeof loader.item.getRaw === "function") {
            curRaw = loader.item.getRaw();
        } else {
            var te = _getTextEditForBid(root.activeBlockBid);
            if (te) curRaw = Inline.plainText(te);
        }
        if (typeof curRaw !== "string") return;
        curRaw = _stripQtHtml(curRaw);
        if (curRaw !== (item.raw || "")) {
            var prevBatch = root._batchEditing;
            root._batchEditing = true;
            try {
                blocksModel.setProperty(idx, "raw", curRaw);
            } finally {
                root._batchEditing = prevBatch;
            }
        }
    }

    function _withUndoStep(fn) {
        if (root.readOnly || typeof fn !== "function") return false;
        _flushActiveBlockRawToModel();
        var beforeMd = root.getMarkdown();
        _saveSnapshot();
        var res = fn();
        if (root.getMarkdown() !== beforeMd) {
            _saveSnapshot();
            contentModified();
            debouncedMarkdownTimer.restart();
        }
        return res;
    }

    function _getActiveTextEditForBlock(delItem, preferredEdit) {
        if (preferredEdit && typeof preferredEdit.cursorPosition === "number") return preferredEdit;
        if (!delItem) return null;
        if (typeof delItem.getActiveTextEdit === "function") {
            var activeTe = delItem.getActiveTextEdit();
            if (activeTe) return activeTe;
        }
        if (typeof delItem.getTextEdit === "function") return delItem.getTextEdit();
        return null;
    }

    function _buildSelectionSpec(preferredEdit) {
        var list = _getBlockListSnapshot();
        if (list.length === 0) return null;

        if (root.hasBlockSelection) {
            var sBids = [];
            for (var k in root.selectedBids) {
                if (root.selectedBids[k] === true) {
                    var parsedBid = parseInt(k, 10);
                    if (!isNaN(parsedBid)) sBids.push(parsedBid);
                }
            }
            if (root.selAnchorBid !== -1 && root.selCurrentBid !== -1) {
                return {
                    list: list,
                    sel: {
                        startBid: root.selAnchorBid,
                        startPos: Math.max(0, root.selAnchorPos),
                        endBid: root.selCurrentBid,
                        endPos: Math.max(0, root.selCurrentPos),
                        selectedBids: sBids,
                        wholeBlocks: false
                    }
                };
            }
            if (sBids.length > 0) {
                return {
                    list: list,
                    sel: {
                        startBid: -1,
                        startPos: 0,
                        endBid: -1,
                        endPos: 0,
                        selectedBids: sBids,
                        wholeBlocks: true
                    }
                };
            }
        }

        var targetBid = root.activeBlockBid !== -1 ? root.activeBlockBid : root.focusedSelectionBid;
        if (targetBid === -1 && preferredEdit) {
            var prefOwner = _findOwnerForTextEdit(preferredEdit);
            if (prefOwner) targetBid = prefOwner.bid;
        }
        if (targetBid === -1) return null;

        var bIdx = _findBlockIndex(targetBid);
        if (bIdx === -1) return null;
        var blk = list[bIdx];
        var ldr = _getDelegateItemForBid(targetBid);
        var delItem = (ldr && ldr.item) ? ldr.item : null;
        if (!delItem) return null;

        if (blk.type === "list") {
            var isMultiList = Boolean(delItem.hasMultiItemSelection || (typeof delItem.hasMultipleItemsSelected === "function" && delItem.hasMultipleItemsSelected()));
            if (isMultiList) {
                if (typeof delItem.getSelectionDisplayBounds === "function") {
                    var bounds = delItem.getSelectionDisplayBounds();
                    if (bounds && bounds.end >= bounds.start) {
                        return {
                            list: list,
                            sel: {
                                startBid: targetBid,
                                startPos: bounds.start,
                                endBid: targetBid,
                                endPos: bounds.end,
                                selectedBids: [targetBid],
                                wholeBlocks: false
                            }
                        };
                    }
                }
                if (typeof delItem.selectedItemRange === "function") {
                    var rng = delItem.selectedItemRange();
                    var spans = RangeOps.listItemSpans(blk.raw || "");
                    if (rng && spans.length > 0) {
                        var fIdx = Math.max(0, Math.min(spans.length - 1, rng.from));
                        var tIdx = Math.max(fIdx, Math.min(spans.length - 1, rng.to));
                        return {
                            list: list,
                            sel: {
                                startBid: targetBid,
                                startPos: spans[fIdx].dispStart,
                                endBid: targetBid,
                                endPos: spans[tIdx].dispStart + spans[tIdx].dispLen,
                                selectedBids: [targetBid],
                                wholeBlocks: false
                            }
                        };
                    }
                }
            }
            var teList = _getActiveTextEditForBlock(delItem, preferredEdit);
            if (teList && teList.selectionStart !== teList.selectionEnd) {
                var ownerL = _findOwnerForTextEdit(teList);
                var itIdx = (ownerL && ownerL.itemIdx >= 0) ? ownerL.itemIdx : (typeof delItem.activeItemIndex === "number" ? delItem.activeItemIndex : 0);
                var spansSingle = RangeOps.listItemSpans(blk.raw || "");
                if (itIdx >= 0 && itIdx < spansSingle.length) {
                    var pLenL = 0;
                    if (typeof delItem.itemHeadingPrefixLen === "function") {
                        pLenL = delItem.itemHeadingPrefixLen(itIdx);
                    }
                    var lsMin = Math.min(teList.selectionStart, teList.selectionEnd);
                    var lsMax = Math.max(teList.selectionStart, teList.selectionEnd);
                    return {
                        list: list,
                        sel: {
                            startBid: targetBid,
                            startPos: spansSingle[itIdx].dispStart + pLenL + lsMin,
                            endBid: targetBid,
                            endPos: spansSingle[itIdx].dispStart + pLenL + lsMax,
                            wholeBlocks: false
                        }
                    };
                }
            }
            return null;
        }

        if (blk.type === "table") {
            var tblSel = (typeof delItem.getSelectedText === "function") ? delItem.getSelectedText() : "";
            if (tblSel !== "") return { directText: tblSel, bid: targetBid };
            return null;
        }

        var te = _getActiveTextEditForBlock(delItem, preferredEdit);
        if (te && te.selectionStart !== te.selectionEnd) {
            return {
                list: list,
                sel: {
                    startBid: targetBid,
                    startPos: Math.min(te.selectionStart, te.selectionEnd),
                    endBid: targetBid,
                    endPos: Math.max(te.selectionStart, te.selectionEnd),
                    wholeBlocks: false
                }
            };
        }

        var directTxt = (typeof delItem.getSelectedText === "function") ? delItem.getSelectedText() : "";
        if (directTxt !== "") return { directText: directTxt, bid: targetBid };
        return null;
    }

    function hasMultiItemSelectionActive() {
        if (root.hasBlockSelection) return true;
        var bid = root.activeBlockBid !== -1 ? root.activeBlockBid : root.focusedSelectionBid;
        if (bid === -1) return false;
        var ldr = _getDelegateItemForBid(bid);
        if (!ldr || !ldr.item) return false;
        return Boolean(ldr.item.hasMultiItemSelection || (typeof ldr.item.hasMultipleItemsSelected === "function" && ldr.item.hasMultipleItemsSelected()));
    }

    function getSelectedText() {
        if (!root.readOnly) _flushActiveBlockRawToModel();
        var spec = _buildSelectionSpec();
        if (!spec) return "";
        if (spec.directText !== undefined) return spec.directText;
        return RangeOps.extractPlain(spec.list, spec.sel, { readOnly: root.readOnly });
    }

    function _formatReplacementForTarget(startBlock, rawStart, suffix, replText) {
        var repl = _normalizeClipNewlines(replText);
        if (!startBlock || repl === "") return repl;
        var type = startBlock.type || "paragraph";
        var sRaw = startBlock.raw || "";
        var prefix = sRaw.substring(0, Math.max(0, Math.min(sRaw.length, rawStart)));

        if (type === "list") {
            var spans = RangeOps.listItemSpans(sRaw);
            var hitIdx = spans.length - 1;
            for (var si = 0; si < spans.length; si++) {
                if (rawStart <= spans[si].rawEnd) {
                    hitIdx = si;
                    break;
                }
            }
            var parsedItems = LP.parseList(sRaw);
            var baseIt = (hitIdx >= 0 && hitIdx < parsedItems.length) ? parsedItems[hitIdx] : { indent: "", marker: "-", spacing: " ", isTask: false, checked: false };
            var baseIndent = baseIt.indent || "";
            var baseMarker = baseIt.marker || "-";
            var baseSpacing = baseIt.spacing || " ";
            var baseIsTask = !!baseIt.isTask;
            var hitSpan = (hitIdx >= 0 && hitIdx < spans.length) ? spans[hitIdx] : null;
            var preInItem = hitSpan ? sRaw.substring(hitSpan.textStart, Math.max(hitSpan.textStart, rawStart)) : "";

            var hasNl = repl.indexOf("\n") !== -1;
            var lines = repl.split("\n");
            var markerRe = /^([ \t]*)([-*+]|\d+[.)])[ \t]+(?:\[([ xX])\][ \t]+)?(.*)$/;
            var allMarked = lines.length > 0;
            var parsedLines = [];
            var minIndentLen = -1;
            for (var li = 0; li < lines.length; li++) {
                var mm = lines[li].match(markerRe);
                if (!mm) allMarked = false;
                var indLen = mm ? mm[1].length : 0;
                if (mm && (minIndentLen === -1 || indLen < minIndentLen)) minIndentLen = indLen;
                parsedLines.push(mm ? {
                    indent: mm[1] || "",
                    marker: mm[2] || baseMarker,
                    hasTask: mm[3] !== undefined,
                    checked: (mm[3] || "").toLowerCase() === "x",
                    text: mm[4] || ""
                } : {
                    indent: "",
                    marker: baseMarker,
                    hasTask: baseIsTask,
                    checked: false,
                    text: lines[li]
                });
            }

            if (!hasNl && parsedLines.length === 1 && parsedLines[0].text !== lines[0]) {
                if (preInItem === "") {
                    return parsedLines[0].text;
                }
            }

            if (hasNl) {
                var outLines = [];
                for (var oi = 0; oi < lines.length; oi++) {
                    var pl = parsedLines[oi];
                    var stripped = allMarked ? pl.text : lines[oi].replace(/^[ \t]*(?:[-*+]|\d+[.)])[ \t]+(?:\[[ xX]\][ \t]+)?/, "");
                    if (oi === 0) {
                        outLines.push(stripped);
                    } else {
                        var relExtra = "";
                        if (allMarked && minIndentLen >= 0) {
                            var extraCnt = Math.max(0, pl.indent.length - minIndentLen);
                            for (var ec = 0; ec < extraCnt; ec++) relExtra += " ";
                        }
                        var mk = allMarked ? pl.marker : baseMarker;
                        var tStr = (allMarked ? pl.hasTask : baseIsTask)
                            ? (pl.checked ? "[x] " : "[ ] ")
                            : "";
                        outLines.push(baseIndent + relExtra + mk + baseSpacing + tStr + stripped);
                    }
                }
                return outLines.join("\n");
            }
            return repl;
        }

        if (type === "heading") {
            if (repl.indexOf("\n") !== -1) {
                var hLines = repl.split("\n");
                var firstH = hLines[0];
                var restH = hLines.slice(1).join("\n");
                return firstH + (restH !== "" ? "\n\n" + restH : "");
            }
            return repl;
        }

        if (type === "quote") {
            if (repl.indexOf("\n") !== -1) {
                var lastNl = prefix.lastIndexOf("\n");
                var curLinePref = prefix.substring(lastNl + 1);
                var qm = curLinePref.match(/^([ \t]*(?:>[ \t]?)+)/);
                var qPrefix = qm ? qm[1] : "> ";
                var qLines = repl.split("\n");
                var qOut = [qLines[0].replace(/^[ \t]*>[ \t]?/, "")];
                for (var qi = 1; qi < qLines.length; qi++) {
                    qOut.push(qPrefix + qLines[qi].replace(/^[ \t]*>[ \t]?/, ""));
                }
                return qOut.join("\n");
            }
            return repl;
        }

        if (type === "paragraph") {
            var resPara = repl;
            var startsBlock = /^(?:#{1,6}[ \t]|[-*+][ \t]|\d+[.)][ \t]|>[ \t]?|```|~~~|\$\$|\||(?:---|\*\*\*|___)[ \t]*$|<[a-zA-Z])/m.test(repl.split("\n")[0] || "");
            if (prefix.length > 0 && !/\n$/.test(prefix) && startsBlock) {
                resPara = "\n\n" + resPara;
            }
            var linesPara = repl.split("\n");
            var lastParaLine = linesPara[linesPara.length - 1] || "";
            var endsBlock = repl.indexOf("\n\n") !== -1 || /^(?:```|~~~|\$\$|\||#{1,6}[ \t]|[-*+][ \t]|\d+[.)][ \t]|>[ \t]?|(?:---|\*\*\*|___)[ \t]*$|<\/?[a-zA-Z])/.test(lastParaLine);
            if (suffix.length > 0 && !/^\n/.test(suffix) && endsBlock) {
                resPara = resPara + "\n\n";
            }
            return resPara;
        }

        return repl;
    }

    function _applyRangeResultToModel(res) {
        if (!res || !Array.isArray(res.blocks)) return;
        var sIdx = Math.max(0, res.startIdx);
        var eIdx = Math.max(sIdx, res.endIdx);
        var insCount = Math.max(0, res.insertedCount);
        var newSlice = res.blocks.slice(sIdx, sIdx + insCount);

        var origStartB = (sIdx < blocksModel.count) ? blocksModel.get(sIdx) : null;
        var origEndB = (eIdx < blocksModel.count) ? blocksModel.get(eIdx) : origStartB;
        var origEndSep = (origEndB && origEndB.sep !== undefined) ? origEndB.sep : "\n\n";
        var startBid = origStartB ? origStartB.bid : BlockModel.getNextBid();

        var createdBids = [];
        root._batchEditing = true;
        try {
            for (var rm = eIdx; rm > sIdx; rm--) {
                if (rm < blocksModel.count) blocksModel.remove(rm);
            }
            if (newSlice.length === 0) {
                newSlice = [{ type: "paragraph", raw: "", sep: origEndSep }];
            }
            for (var bi = 0; bi < newSlice.length; bi++) {
                var nb = newSlice[bi];
                var nbRaw = nb.raw || "";
                if (nb.type === "list") {
                    nbRaw = LP.serializeList(LP.parseList(nbRaw));
                }
                var nbType = nb.type || "paragraph";
                var nbSep = (bi === newSlice.length - 1) ? origEndSep : (nb.sep !== undefined ? nb.sep : "\n\n");
                if (bi === 0 && sIdx < blocksModel.count) {
                    blocksModel.setProperty(sIdx, "sep", nbSep);
                    blocksModel.setProperty(sIdx, "raw", nbRaw);
                    if (blocksModel.get(sIdx).type !== nbType) {
                        blocksModel.setProperty(sIdx, "type", nbType);
                    }
                    createdBids.push(startBid);
                } else {
                    var nextBid = BlockModel.getNextBid();
                    createdBids.push(nextBid);
                    blocksModel.insert(sIdx + bi, {
                        bid: nextBid,
                        type: nbType,
                        raw: nbRaw,
                        sep: nbSep
                    });
                }
            }
        } finally {
            root._batchEditing = false;
        }

        var localCursorIdx = Math.max(0, Math.min(createdBids.length - 1, res.cursorBlockIdx - sIdx));
        var targetBid = createdBids[localCursorIdx] || startBid;
        var targetDispPos = Math.max(0, res.cursorDispPos || 0);

        clearBlockSelection();
        root.activeBlockBid = targetBid;
        root._activeBlockDirty = false;
        _recomputeHiddenBlocks();
        _syncLoadedDelegates();
        safeFocusDelegate(targetBid, targetDispPos);
    }

    function deleteSelectedRange() {
        deleteSelection("");
    }

    function deleteSelection(replacementText, preferredEdit) {
        if (root.readOnly) return false;
        return replaceSelectedRange(typeof replacementText === "string" ? replacementText : "", preferredEdit);
    }

    function replaceSelectedRange(replacementText, preferredEdit) {
        if (root.readOnly) return false;
        var rep = (typeof replacementText === "string") ? replacementText : "";
        return _withUndoStep(function() {
            var spec = _buildSelectionSpec(preferredEdit);
            if (!spec) return false;

            if (spec.directText !== undefined) {
                var ldr = _getDelegateItemForBid(spec.bid);
                if (ldr && ldr.item) {
                    if (rep === "" && typeof ldr.item.deleteSelectedText === "function") {
                        ldr.item.deleteSelectedText();
                        return true;
                    }
                    if (typeof ldr.item.replaceSelectedText === "function") {
                        ldr.item.replaceSelectedText(rep);
                        return true;
                    }
                }
                return false;
            }

            var opts = { readOnly: root.readOnly };
            var nr = RangeOps.normalizeRange(spec.list, spec.sel, opts);
            if (!nr) return false;

            var startB = spec.list[nr.startIdx];
            var endB = spec.list[nr.endIdx];
            var eRaw = endB.raw || "";
            var suffix = eRaw.substring(Math.max(0, Math.min(eRaw.length, nr.rawEnd)));
            var formattedRep = _formatReplacementForTarget(startB, nr.rawStart, suffix, rep);
            var res = RangeOps.replaceRange(spec.list, spec.sel, formattedRep, opts);
            _applyRangeResultToModel(res);
            return true;
        });
    }

    function clipboardCopy(preferredEdit) {
        if (!root.readOnly) _flushActiveBlockRawToModel();
        var spec = _buildSelectionSpec(preferredEdit);
        if (!spec) return "";
        if (spec.directText !== undefined) {
            if (spec.directText !== "") _setClipboardData(spec.directText, spec.directText);
            return spec.directText;
        }
        var opts = { readOnly: root.readOnly };
        var plain = RangeOps.extractPlain(spec.list, spec.sel, opts);
        var md = RangeOps.extractMarkdown(spec.list, spec.sel, opts);
        if (plain !== "" || md !== "") {
            _setClipboardData(plain !== "" ? plain : md, md !== "" ? md : plain);
        }
        return plain;
    }

    function copySelectedText() {
        return clipboardCopy();
    }

    function clipboardCut(preferredEdit) {
        var copied = clipboardCopy(preferredEdit);
        if (!root.readOnly) {
            deleteSelection("", preferredEdit);
        }
        return copied;
    }

    // F23: punto único de pegado. Si hay texto en portapapeles gana el texto
    // (soporte síncrono y Markdown interno); si viene vacío se consulta imagen.
    function clipboardPaste(targetEdit) {
        if (root.readOnly) return false;

        var sysClip = _rawSystemClipboard();
        if (!sysClip || sysClip.trim() === "") {
            NotesService.checkClipboardForImage(
                function() {
                    if (root.editorModal && typeof root.editorModal.pasteClipboardImage === "function") {
                        root.editorModal.pasteClipboardImage();
                    } else if (NotesService.activeNote) {
                        var nKey = NotesService.activeNote.key || NotesService.activeNote.slug;
                        NotesService.attachImage(nKey, "clipboard", function(tag, err) {
                            if (!err && tag) root.insertImageBlock(tag, "imagen");
                        });
                    }
                },
                function() {
                    if (sysClip && sysClip !== "" && targetEdit && !targetEdit.readOnly) {
                        _withUndoStep(function() {
                            var sW = targetEdit.selectionStart;
                            var eW = targetEdit.selectionEnd;
                            root._batchEditing = true;
                            try {
                                if (sW !== eW) targetEdit.remove(sW, eW);
                                targetEdit.insert(targetEdit.cursorPosition, sysClip);
                            } finally {
                                root._batchEditing = false;
                            }
                            return true;
                        });
                    } else if (root.editorModal && typeof root.editorModal.pasteClipboardImage === "function") {
                        root.editorModal.pasteClipboardImage();
                    }
                }
            );
            return true;
        }

        var trimmed = sysClip.trim();
        if (/^(file:\/\/|\/).+\.(png|jpe?g|webp|gif|svg|bmp)$/i.test(trimmed) && typeof NotesService !== "undefined" && NotesService.activeNote) {
            var cleanPath = trimmed.startsWith("file://") ? decodeURIComponent(trimmed.substring(7)) : trimmed;
            var nKey2 = NotesService.activeNote.key || NotesService.activeNote.slug;
            NotesService.attachImage(nKey2, cleanPath, function(tag, err) {
                if (!err && tag) root.insertImageBlock(tag, "imagen");
            });
            return true;
        }

        var effClip = _getClipboardMarkdownForPaste(sysClip);
        var plainNorm = _normalizeClipNewlines(sysClip);

        if (root.hasBlockSelection || root.hasMultiItemSelectionActive()) {
            return replaceSelectedRange(effClip, targetEdit);
        }

        if (!targetEdit) {
            var fbBid = (root.activeBlockBid !== -1) ? root.activeBlockBid
                : ((blocksModel.count > 0) ? blocksModel.get(0).bid : -1);
            if (fbBid !== -1) {
                var fbLdr = _getDelegateItemForBid(fbBid);
                if (fbLdr && fbLdr.item) {
                    targetEdit = _getActiveTextEditForBlock(fbLdr.item, null);
                }
            }
        }
        if (!targetEdit) return false;
        if (targetEdit.readOnly) {
            activateTargetForEdit(targetEdit);
        }

        var owner = _findOwnerForTextEdit(targetEdit);
        var curBidP = owner ? owner.bid : root.activeBlockBid;
        var blockIdxP = _findBlockIndex(curBidP);
        var curBlockP = (blockIdxP !== -1) ? blocksModel.get(blockIdxP) : null;
        var bTypeP = curBlockP ? (curBlockP.type || "paragraph") : "paragraph";

        if (bTypeP === "code" || bTypeP === "mermaid" || bTypeP === "math" || bTypeP === "html") {
            return _withUndoStep(function() {
                var sc = targetEdit.selectionStart;
                var ec = targetEdit.selectionEnd;
                root._batchEditing = true;
                try {
                    if (sc !== ec) targetEdit.remove(sc, ec);
                    targetEdit.insert(targetEdit.cursorPosition, plainNorm);
                } finally {
                    root._batchEditing = false;
                }
                return true;
            });
        }

        if (bTypeP === "table") {
            var cellTxt = plainNorm.replace(/\n/g, "<br>");
            return _withUndoStep(function() {
                var st = targetEdit.selectionStart;
                var et = targetEdit.selectionEnd;
                root._batchEditing = true;
                try {
                    if (st !== et) targetEdit.remove(st, et);
                    targetEdit.insert(targetEdit.cursorPosition, cellTxt);
                } finally {
                    root._batchEditing = false;
                }
                return true;
            });
        }

        var s = targetEdit.selectionStart;
        var e = targetEdit.selectionEnd;
        var selMin = (s !== e) ? Math.min(s, e) : targetEdit.cursorPosition;
        var selMax = (s !== e) ? Math.max(s, e) : targetEdit.cursorPosition;
        var isUrl = /^https?:\/\/[^\s]+$/.test(trimmed);

        if (s !== e && isUrl) {
            return _withUndoStep(function() {
                var selTxt = targetEdit.selectedText;
                var mdLink = "[" + selTxt + "](" + trimmed + ")";
                root._batchEditing = true;
                try {
                    targetEdit.remove(selMin, selMax);
                    targetEdit.insert(selMin, mdLink);
                    targetEdit.select(selMin + mdLink.length, selMin + mdLink.length);
                } finally {
                    root._batchEditing = false;
                }
                return true;
            });
        }

        var pastedTable = TP.parseDelimitedText(plainNorm);
        if (pastedTable && curBlockP && bTypeP === "paragraph" && Inline.plainText(targetEdit).trim() === "") {
            return _withUndoStep(function() {
                var mdTable = TP.serializeTable(pastedTable);
                root.blocksModel.setProperty(blockIdxP, "type", "table");
                root.blocksModel.setProperty(blockIdxP, "raw", mdTable);
                root.activeBlockBid = curBidP;
                root.safeFocusDelegate(curBidP, "cell_0_0");
                return true;
            });
        }

        var hasMultiLine = effClip.indexOf("\n") !== -1;
        var isComposite = (effClip.indexOf("\n\n") !== -1 || /^(?:```|~~~|\$\$|\||#{1,6}[ \t]|[-*+][ \t]|\d+[.)][ \t]|>[ \t]?|(?:---|\*\*\*|___)[ \t]*$|<[a-zA-Z])/m.test(effClip));

        if (curBlockP && (hasMultiLine || isComposite || (bTypeP === "list" && /^[ \t]*(?:[-*+]|\d+[.)])[ \t]+/.test(effClip)))) {
            return _withUndoStep(function() {
                var list = _getBlockListSnapshot();
                var bSnap = list[blockIdxP];
                var dStart = selMin;
                var dEnd = selMax;
                if (bTypeP === "list") {
                    var ldrL = _getDelegateItemForBid(curBidP);
                    var itIdx = (owner && owner.itemIdx >= 0) ? owner.itemIdx
                        : ((ldrL && ldrL.item && typeof ldrL.item.activeItemIndex === "number") ? ldrL.item.activeItemIndex : 0);
                    var spansP = RangeOps.listItemSpans(bSnap.raw || "");
                    if (itIdx >= 0 && itIdx < spansP.length) {
                        var pLenP = (ldrL && ldrL.item && typeof ldrL.item.itemHeadingPrefixLen === "function")
                            ? ldrL.item.itemHeadingPrefixLen(itIdx) : 0;
                        dStart = spansP[itIdx].dispStart + pLenP + selMin;
                        dEnd = spansP[itIdx].dispStart + pLenP + selMax;
                    }
                }
                var selSingle = {
                    startBid: curBidP,
                    startPos: dStart,
                    endBid: curBidP,
                    endPos: dEnd,
                    wholeBlocks: false
                };
                var nrP = RangeOps.normalizeRange(list, selSingle, { readOnly: root.readOnly });
                if (!nrP) return false;
                var suffixP = (bSnap.raw || "").substring(nrP.rawEnd);
                var repFormatted = _formatReplacementForTarget(bSnap, nrP.rawStart, suffixP, effClip);
                var rangeRes = RangeOps.replaceRange(list, selSingle, repFormatted, { readOnly: root.readOnly });
                _applyRangeResultToModel(rangeRes);
                return true;
            });
        }

        return _withUndoStep(function() {
            root._batchEditing = true;
            try {
                if (s !== e) {
                    targetEdit.remove(selMin, selMax);
                }
                targetEdit.insert(targetEdit.cursorPosition, effClip);
            } finally {
                root._batchEditing = false;
            }
            return true;
        });
    }

    function handlePaste(targetEdit) {
        return clipboardPaste(targetEdit);
    }

    property var _tripleBacktickEdit: null
    property int _tripleBacktickPos: -1
    property bool _tripleBacktickConsumed: false

    function handleAutoPair(targetEdit, event) {
        if (typeof NotesConfig !== "undefined" && NotesConfig.autoClosePairs === false) return false;
        if (!targetEdit || !event || !event.text) return false;
        var ch = event.text;
        if (ch.length !== 1) return false;

        var s = targetEdit.selectionStart;
        var e = targetEdit.selectionEnd;

        // 1. Envolver selección si hay texto seleccionado
        if (s !== e) {
            root._tripleBacktickEdit = null;
            root._tripleBacktickPos = -1;
            root._tripleBacktickConsumed = false;
            var open = "";
            var close = "";
            if (ch === "(" || ch === ")") { open = "("; close = ")"; }
            else if (ch === "[" || ch === "]") { open = "["; close = "]"; }
            else if (ch === "{" || ch === "}") { open = "{"; close = "}"; }
            else if (ch === '"') { open = '"'; close = '"'; }
            else if (ch === "'") { open = "'"; close = "'"; }
            else if (ch === "`") { open = "`"; close = "`"; }
            else if (ch === "*") { open = "*"; close = "*"; }
            else if (ch === "_") { open = "_"; close = "_"; }
            else if (ch === "~") { open = "~"; close = "~"; }
            else if (ch === "=") { open = "="; close = "="; }

            if (open !== "") {
                var sel = targetEdit.selectedText;
                targetEdit.remove(s, e);
                targetEdit.insert(s, open + sel + close);
                targetEdit.select(s + open.length, s + open.length + sel.length);
                event.accepted = true;
                return true;
            }
            return false;
        }

        // 2. Autocierre o salto sobre cierre cuando no hay selección
        if (ch !== "`") {
            root._tripleBacktickEdit = null;
            root._tripleBacktickPos = -1;
            root._tripleBacktickConsumed = false;
        }

        var prevChar = s > 0 ? targetEdit.getText(s - 1, s) : "";
        var prev2 = s >= 2 ? targetEdit.getText(s - 2, s) : "";
        var nextChar = targetEdit.getText(s, s + 1);

        // Consumir el 3er backtick por memoria muscular si el 2do toque ya formó ```|
        if (ch === "`" && targetEdit === root._tripleBacktickEdit && s === root._tripleBacktickPos && !root._tripleBacktickConsumed && s >= 3 && targetEdit.getText(s - 3, s) === "```") {
            root._tripleBacktickConsumed = true;
            event.accepted = true;
            return true;
        }

        // Al 2do toque dentro de `|` convertir directamente a ```| listo para Enter -> bloque de código
        if (ch === "`" && prevChar === "`" && prev2 !== "``" && nextChar === "`") {
            targetEdit.insert(s, "`");
            targetEdit.cursorPosition = s + 2;
            root._tripleBacktickEdit = targetEdit;
            root._tripleBacktickPos = s + 2;
            root._tripleBacktickConsumed = false;
            event.accepted = true;
            return true;
        }

        // Salto sobre cierre existente
        if ((ch === ")" || ch === "]" || ch === "}" || ch === '"' || ch === "'" || ch === "`") && nextChar === ch) {
            targetEdit.cursorPosition = s + 1;
            event.accepted = true;
            return true;
        }

        // Autocierre de etiqueta HTML al presionar '>' sin selección (ej: <div align="center"> -> </div>)
        if (ch === ">") {
            var tailHtml = targetEdit.getText(Math.max(0, s - 160), s);
            var openHtmlM = tailHtml.match(/<([A-Za-z][A-Za-z0-9]*)([^<>]*)$/);
            if (openHtmlM && !/\/\s*$/.test(openHtmlM[2])) {
                var hTag = openHtmlM[1];
                var hTagLow = hTag.toLowerCase();
                var closableHtmlTags = /^(?:span|font|sup|sub|mark|kbd|u|ins|del|s|small|big|b|strong|i|em|code|div|center|p|details|summary|figure|figcaption|table|thead|tbody|tr|td|th|blockquote|abbr|a)$/;
                if (closableHtmlTags.test(hTagLow)) {
                    var afterClose = targetEdit.getText(s, Math.min(targetEdit.length, s + hTag.length + 3)).toLowerCase();
                    if (afterClose !== "</" + hTagLow + ">") {
                        targetEdit.insert(s, "></" + hTag + ">");
                        targetEdit.cursorPosition = s + 1;
                        event.accepted = true;
                        return true;
                    }
                }
            }
        }

        // Autocierre de pares solo si el siguiente carácter es espacio o fin de texto
        if (nextChar === "" || /\s/.test(nextChar)) {
            var pairClose = "";
            if (ch === "(") pairClose = ")";
            else if (ch === "[") pairClose = "]";
            else if (ch === "{") pairClose = "}";
            else if (ch === '"') pairClose = '"';
            else if (ch === "'") {
                if (prevChar === "" || !/[A-Za-z0-9_\u00C0-\u024F\u0400-\u04FF]/.test(prevChar)) {
                    pairClose = "'";
                }
            }
            else if (ch === "`") {
                if (prevChar !== "`") pairClose = "`";
            }

            if (pairClose !== "") {
                targetEdit.insert(s, ch + pairClose);
                targetEdit.cursorPosition = s + 1;
                event.accepted = true;
                return true;
            }
        }

        return false;
    }

    function handleBackspaceAutoPair(targetEdit) {
        if (typeof NotesConfig !== "undefined" && NotesConfig.autoClosePairs === false) return false;
        if (!targetEdit) return false;
        if (targetEdit.selectionStart !== targetEdit.selectionEnd) return false;
        var p = targetEdit.cursorPosition;
        if (p <= 0 || p >= targetEdit.length) return false;

        var prev1 = targetEdit.getText(p - 1, p);
        var next1 = targetEdit.getText(p, p + 1);

        // Pares de 1 carácter: (), [], {}, "", '', ``, **, ~~, ==
        if ((prev1 === "(" && next1 === ")") ||
            (prev1 === "[" && next1 === "]") ||
            (prev1 === "{" && next1 === "}") ||
            (prev1 === '"' && next1 === '"') ||
            (prev1 === "'" && next1 === "'") ||
            (prev1 === "`" && next1 === "`") ||
            (prev1 === "*" && next1 === "*") ||
            (prev1 === "~" && next1 === "~") ||
            (prev1 === "=" && next1 === "=")) {
            // Chequear si es par doble: **|**, ~~|~~, ==|==
            if (p >= 2 && p + 2 <= targetEdit.length) {
                var prev2 = targetEdit.getText(p - 2, p);
                var next2 = targetEdit.getText(p, p + 2);
                if ((prev2 === "**" && next2 === "**") ||
                    (prev2 === "~~" && next2 === "~~") ||
                    (prev2 === "==" && next2 === "==")) {
                    targetEdit.remove(p - 2, p + 2);
                    targetEdit.cursorPosition = p - 2;
                    return true;
                }
            }
            targetEdit.remove(p - 1, p + 1);
            targetEdit.cursorPosition = p - 1;
            return true;
        }

        // Par HTML corto: <u>|</u>, <sup>|</sup>, <sub>|</sub>, <kbd>|</kbd>, <mark>|</mark>, etc.
        var beforeTagSlice = targetEdit.getText(Math.max(0, p - 16), p);
        var afterTagSlice = targetEdit.getText(p, Math.min(targetEdit.length, p + 18));
        var openPairM = beforeTagSlice.match(/<(u|sup|sub|kbd|mark|ins|del|small|b|i|s|em|strong|code)>$/i);
        var closePairM = afterTagSlice.match(/^<\/(u|sup|sub|kbd|mark|ins|del|small|b|i|s|em|strong|code)>/i);
        if (openPairM && closePairM && openPairM[1].toLowerCase() === closePairM[1].toLowerCase()) {
            targetEdit.remove(p - openPairM[0].length, p + closePairM[0].length);
            targetEdit.cursorPosition = p - openPairM[0].length;
            return true;
        }
        return false;
    }

    function deleteSelectedBlocks(replacementText) {
        if (!hasBlockSelection) {
            if (root.activeBlockBid !== -1) {
                var curLoader = _getDelegateItemForBid(root.activeBlockBid);
                if (curLoader && curLoader.item && typeof curLoader.item.deleteSelectedText === "function") {
                    curLoader.item.deleteSelectedText();
                }
            }
            return;
        }
        _saveSnapshot();
        var list = _getBlockListSnapshot();
        var res = Sel.removeSelected(list, selectedBids, function() {
            return { bid: BlockModel.getNextBid(), type: "paragraph", raw: (typeof replacementText === "string" ? replacementText : ""), sep: "\n\n" };
        });
        root._batchEditing = true;
        try {
            blocksModel.clear();
            for (var k = 0; k < res.blocks.length; k++) {
                blocksModel.append({
                    bid: res.blocks[k].bid,
                    type: res.blocks[k].type,
                    raw: res.blocks[k].raw || "",
                    sep: (res.blocks[k].sep !== undefined) ? res.blocks[k].sep : "\n\n"
                });
            }
        } finally {
            root._batchEditing = false;
        }
        clearBlockSelection();
        root._activeBlockDirty = false;
        _syncLoadedDelegates();
        _saveSnapshot();
        contentModified();
        debouncedMarkdownTimer.restart();
        var f = blocksModel.get(Math.max(0, res.focusIndex));
        if (f) {
            root.activeBlockBid = f.bid;
            root.safeFocusDelegate(f.bid, (typeof replacementText === "string" ? replacementText.length : 0));
        }
    }

    property var _pendingPostFocusCallback: null

    function safeFocusDelegate(bid, cursorPos, onFocused) {
        root._pendingPostFocusCallback = (typeof onFocused === "function") ? onFocused : null;
        Qt.callLater(() => {
            try {
                if (root && !root._isDestroyed && typeof root._focusDelegateForBid === "function") {
                    root._focusDelegateForBid(bid, cursorPos);
                }
            } catch (e) {
                // Ignore if component is unmounted during evaluation
            }
        });
    }

    contentWidth: width
    contentHeight: Math.max(blocksColumn.implicitHeight + 120, root.height)
    clip: true
    boundsBehavior: Flickable.StopAtBounds

    // Barra de scroll vertical con el estilo global
    ScrollBar.vertical: CustomScrollBar {}

    WheelHandler {
        target: null
        acceptedDevices: PointerDevice.AllDevices
        acceptedModifiers: Qt.ControlModifier
        grabPermissions: PointerHandler.CanTakeOverFromItems | PointerHandler.CanTakeOverFromHandlersOfDifferentType | PointerHandler.ApprovesTakeOverByAnything
        onWheel: (event) => {
            if (event.modifiers & Qt.ControlModifier) {
                var delta = event.angleDelta ? event.angleDelta.y : 0;
                if (delta > 0) {
                    EditorMetrics.zoomIn();
                    event.accepted = true;
                } else if (delta < 0) {
                    EditorMetrics.zoomOut();
                    event.accepted = true;
                } else {
                    event.accepted = false;
                }
            } else {
                event.accepted = false;
            }
        }
    }

    // Permitir scroll con rueda/touchpad mientras se arrastra una selección de texto
    WheelHandler {
        id: selectionWheelHandler
        target: null
        enabled: root._pointerDragActive || root.isDraggingSelection
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        acceptedModifiers: Qt.NoModifier
        grabPermissions: PointerHandler.CanTakeOverFromItems | PointerHandler.CanTakeOverFromHandlersOfDifferentType | PointerHandler.ApprovesTakeOverByAnything
        onWheel: (event) => {
            if (event.modifiers & Qt.ControlModifier) {
                event.accepted = false;
                return;
            }
            if (!root._pointerDragActive && root.interactive) {
                event.accepted = false;
                return;
            }
            var dy = 0;
            if (event.pixelDelta && Math.abs(event.pixelDelta.y) > 0) {
                dy = -event.pixelDelta.y;
            } else if (event.angleDelta && event.angleDelta.y !== 0) {
                dy = -(event.angleDelta.y / 120.0) * 72;
            }
            if (dy === 0) {
                event.accepted = false;
                return;
            }
            var maxScroll = Math.max(0, root.contentHeight - root.height);
            var nextY = Math.max(0, Math.min(maxScroll, root.contentY + dy));
            if (Math.abs(nextY - root.contentY) > 0.01) {
                root.contentY = nextY;
            }
            if (root._pointerDragActive) {
                if (typeof event.x === "number" && typeof event.y === "number") {
                    root._dragViewportX = event.x;
                    root._dragViewportY = event.y;
                }
                root._applyDragSelectionAtViewport(root._dragViewportX, root._dragViewportY);
            }
            event.accepted = true;
        }
    }

    ListModel {
        id: blocksModel
        onCountChanged: {
            chunkWindowTimer.restart();
        }
    }

    readonly property int blocksCount: blocksModel.count
    function getBlockAt(index) {
        if (index >= 0 && index < blocksModel.count) {
            return blocksModel.get(index);
        }
        return null;
    }

    Timer {
        id: debouncedMarkdownTimer
        interval: 300
        repeat: false
        onTriggered: {
            root._internalChange = true;
            root.markdownEdited(root.getMarkdown());
            root._internalChange = false;
        }
    }

    Timer {
        id: typingSnapshotTimer
        interval: 600
        repeat: false
        onTriggered: root._saveSnapshot()
    }

    Shortcut {
        sequences: [ StandardKey.Undo ]
        enabled: root.visible && !root.readOnly && (root.activeFocus || root.hasBlockSelection)
        onActivated: root.undo()
    }

    Shortcut {
        sequences: [ StandardKey.Redo ]
        enabled: root.visible && !root.readOnly && (root.activeFocus || root.hasBlockSelection)
        onActivated: root.redo()
    }

    Shortcut {
        sequences: [ StandardKey.SelectAll ]
        enabled: root.activeBlockBid !== -1 || root.hasBlockSelection
        onActivated: {
            if (root.activeBlockBid !== -1) {
                var te = root._getTextEditForBid(root.activeBlockBid);
                if (te && (te.selectionEnd - te.selectionStart < te.length)) {
                    te.selectAll();
                    return;
                }
            }
            root.selectAllBlocks();
        }
    }

    Keys.onPressed: (event) => {
        var isCtrl = (event.modifiers & Qt.ControlModifier);
        var isShift = (event.modifiers & Qt.ShiftModifier);
        var isAlt = (event.modifiers & Qt.AltModifier);

        if (isCtrl && !isShift && !isAlt && event.key === Qt.Key_Home) {
            root.goToDocumentStart();
            event.accepted = true;
            return;
        }
        if (isCtrl && !isShift && !isAlt && event.key === Qt.Key_End) {
            root.goToDocumentEnd();
            event.accepted = true;
            return;
        }
        if (event.key === Qt.Key_PageUp) {
            root.pageUp();
            event.accepted = true;
            return;
        }
        if (event.key === Qt.Key_PageDown) {
            root.pageDown();
            event.accepted = true;
            return;
        }

        if (!isCtrl && !isShift && !isAlt && event.key === Qt.Key_Insert) {
            root.toggleOverwriteMode();
            event.accepted = true;
            return;
        }

        if (isCtrl && !isAlt && (event.key === Qt.Key_Z || event.key === Qt.Key_Y)) {
            if (!root.readOnly) {
                if (event.key === Qt.Key_Y || isShift) {
                    root.redo();
                } else {
                    root.undo();
                }
            }
            event.accepted = true;
            return;
        }

        if (!root.hasBlockSelection) return;

        if (isShift && !isAlt && (event.key === Qt.Key_Down || event.key === Qt.Key_Right)) {
            root.extendKeyboardSelectionDown(root.selCurrentBid, 0);
            event.accepted = true;
            return;
        }

        if (isShift && !isAlt && (event.key === Qt.Key_Up || event.key === Qt.Key_Left)) {
            root.extendKeyboardSelectionUp(root.selCurrentBid, 0);
            event.accepted = true;
            return;
        }

        if ((isCtrl && !isShift && !isAlt && event.key === Qt.Key_V) ||
            (isShift && !isCtrl && !isAlt && event.key === Qt.Key_Insert)) {
            if (!root.readOnly) root.clipboardPaste(null);
            event.accepted = true;
            return;
        }

        if ((isCtrl && !isShift && !isAlt && event.key === Qt.Key_C) ||
            (isCtrl && !isShift && !isAlt && event.key === Qt.Key_Insert)) {
            root.clipboardCopy();
            event.accepted = true;
            return;
        }

        if ((isCtrl && !isShift && !isAlt && event.key === Qt.Key_X) ||
            (isShift && !isCtrl && !isAlt && event.key === Qt.Key_Delete)) {
            root.clipboardCut();
            event.accepted = true;
            return;
        }

        if (event.key === Qt.Key_Delete || event.key === Qt.Key_Backspace) {
            if (!root.readOnly) root.deleteSelection("");
            event.accepted = true;
            return;
        }

        if (event.key === Qt.Key_Escape) {
            root.clearBlockSelection();
            event.accepted = true;
            return;
        }

        if (!isCtrl && !isAlt && (event.key === Qt.Key_Return || event.key === Qt.Key_Enter)) {
            if (!root.readOnly) root.deleteSelection("\n\n");
            event.accepted = true;
            return;
        }

        if (!isCtrl && !isAlt && event.text && event.text.length > 0 && event.key !== Qt.Key_Return && event.key !== Qt.Key_Enter) {
            if (!root.readOnly) root.deleteSelection(event.text);
            event.accepted = true;
            return;
        }

        if (event.key === Qt.Key_Up || event.key === Qt.Key_Left) {
            var firstBid = -1;
            for (var u = 0; u < blocksModel.count; u++) {
                var bU = blocksModel.get(u);
                if (root.selectedBids[bU.bid] === true) {
                    firstBid = bU.bid;
                    break;
                }
            }
            root.clearBlockSelection();
            if (firstBid !== -1) {
                root.requestEditBlock(firstBid, 0);
            }
            event.accepted = true;
            return;
        }

        if (event.key === Qt.Key_Down || event.key === Qt.Key_Right) {
            var lastBid = -1;
            for (var d = blocksModel.count - 1; d >= 0; d--) {
                var bD = blocksModel.get(d);
                if (root.selectedBids[bD.bid] === true) {
                    lastBid = bD.bid;
                    break;
                }
            }
            root.clearBlockSelection();
            if (lastBid !== -1) {
                root.requestEditBlock(lastBid);
            }
            event.accepted = true;
            return;
        }
    }

    onMarkdownChanged: {
        if (!root._internalChange) {
            root.loadMarkdown(root.markdown);
        }
    }

    function loadMarkdown(md) {
        collapsedHeadingBids = ({});
        hiddenBlockBids = ({});
        if (scrollAnim && scrollAnim.running) {
            scrollAnim.stop();
        }
        root.contentY = 0;
        var res = BlockModel.splitBlocks(md);
        root.documentLead = res.lead;
        root._loadingDocument = true;
        try {
            blocksModel.clear();
            root._measuredHeights = ({});
            root._imageDimensions = ({});
            if (res.blocks && res.blocks.length > 0) {
                blocksModel.append(res.blocks);
            }
            if (blocksModel.count === 0) {
                blocksModel.append({
                    bid: BlockModel.getNextBid(),
                    type: "paragraph",
                    raw: "",
                    sep: "\n\n"
                });
            }
            root.visibleChunk = Qt.point(0, Math.min(Math.max(0, blocksModel.count - 1), 30));
        } finally {
            root._loadingDocument = false;
        }
        if (blocksModel.count > 35) {
            chunkWindowTimer.restart();
        }
        root.docHistory = History.createHistory(md);
        root._historyRevision++;
        root.activeBlockBid = -1;
        root._activeBlockDirty = false;
        root.isDirty = false;
        Qt.callLater(() => {
            if (!root || root._isDestroyed) return;
            root.contentY = 0;
        });
    }

    function restoreMarkdown(newMd) {
        if (newMd === undefined || newMd === null) return;
        if (root.activeBlockBid !== -1) {
            root.confirmActiveBlock();
        }
        _saveSnapshot();
        var res = BlockModel.splitBlocks(newMd);
        root.documentLead = res.lead;
        root._loadingDocument = true;
        try {
            blocksModel.clear();
            root._measuredHeights = ({});
            root._imageDimensions = ({});
            if (res.blocks && res.blocks.length > 0) {
                blocksModel.append(res.blocks);
            }
            if (blocksModel.count === 0) {
                blocksModel.append({
                    bid: BlockModel.getNextBid(),
                    type: "paragraph",
                    raw: "",
                    sep: "\n\n"
                });
            }
        } finally {
            root._loadingDocument = false;
        }
        root.activeBlockBid = -1;
        root._activeBlockDirty = false;
        root.isDirty = true;
        _saveSnapshot();
        root.markdownEdited(newMd);
    }

    function persistUndoHistory(notePath) {
        if (!notePath || !root.docHistory) return;
        var serialized = History.serialize(root.docHistory, 2 * 1024 * 1024);
        if (!serialized) return;
        if (typeof Sys !== "undefined" && typeof Sys.saveHistoryUndo === "function") {
            Sys.saveHistoryUndo(notePath, serialized);
        }
    }

    function loadPersistedUndoHistory(notePath, currentMd) {
        if (!notePath || !root.docHistory) return;
        if (typeof Sys !== "undefined" && typeof Sys.loadHistoryUndo === "function") {
            var raw = Sys.loadHistoryUndo(notePath);
            if (raw && raw.trim().length > 0) {
                var ok = History.restore(root.docHistory, raw, currentMd);
                if (ok) {
                    root._historyRevision++;
                }
                if (ok && typeof NotesService !== "undefined" && NotesService.debug) {
                    console.log("[BlockEditor] Pila de undo restaurada de forma síncrona para:", notePath);
                }
            }
        }
    }

    function moveBlockUp(bid) {
        root.moveBlock(bid, -1);
    }

    function moveBlockDown(bid) {
        root.moveBlock(bid, 1);
    }

    function clearEditor() {
        if (scrollAnim && scrollAnim.running) {
            scrollAnim.stop();
        }
        root.contentY = 0;
        if (root.activeBlockBid !== -1) {
            root.confirmActiveBlock();
        }
        root.activeBlockBid = -1;
        root._activeBlockDirty = false;
        root.isDirty = false;
        root.clearBlockSelection();
        blocksModel.clear();
        root._measuredHeights = ({});
        root._imageDimensions = ({});
        root.visibleChunk = Qt.point(0, 30);
        root.markdown = "";
        root.documentLead = "";
        root._frozenColumnWidth = 0;
    }

    function getMarkdown() {
        if (blocksModel.count === 0 && !root.hasPendingChanges && typeof root.markdown === "string" && root.markdown !== "") {
            return root.markdown;
        }
        var activeRaw = null;
        var activeIdx = -1;
        if (root.activeBlockBid !== -1) {
            activeIdx = _findBlockIndex(root.activeBlockBid);
            if (activeIdx !== -1) {
                var activeBlock = blocksModel.get(activeIdx);
                var loader = _getDelegateItemForBid(root.activeBlockBid);
                var curRaw = null;
                if (loader && loader.item && loader.item.blockData) {
                    var delBid = loader.item.blockData.bid;
                    var delType = loader.item.blockData.type;
                    if (delBid === root.activeBlockBid && delType === activeBlock.type) {
                        if (typeof loader.item.getRaw === "function") {
                            curRaw = loader.item.getRaw();
                        } else {
                            var textEdit = _getTextEditForBid(root.activeBlockBid);
                            if (textEdit) {
                                curRaw = Inline.plainText(textEdit);
                            }
                        }
                    }
                }
                if (typeof curRaw === "string") {
                    activeRaw = _stripQtHtml(curRaw);
                } else {
                    activeRaw = (activeBlock ? activeBlock.raw : "") || "";
                }
            }
        }
        var blist = [];
        for (var i = 0; i < blocksModel.count; i++) {
            var b = blocksModel.get(i);
            if (i === activeIdx && activeRaw !== null) {
                blist.push({
                    bid: b.bid,
                    type: b.type,
                    raw: activeRaw,
                    sep: b.sep
                });
            } else {
                blist.push(b);
            }
        }
        return BlockModel.joinBlocks(blist, root.documentLead);
    }

    function requestEditBlock(bid, cursorPos) {
        if (root.readOnly) {
            root.clearBlockSelection();
            var bIdx = _findBlockIndex(bid);
            if (bIdx !== -1) {
                var blk = blocksModel.get(bIdx);
                if (blk && (blk.type === "hr" || blk.type === "image" || blk.type === "table" || blk.type === "mermaid" || blk.type === "math" || blk.type === "code")) {
                    return;
                }
            }
            if (root.activeBlockBid === bid) {
                if (cursorPos !== undefined) {
                    root.safeFocusDelegate(bid, cursorPos);
                }
                return;
            }
            root.activeBlockBid = bid;
            root._activeBlockDirty = false;
            root.safeFocusDelegate(bid, cursorPos);
            return;
        }
        root.clearBlockSelection();
        if (root.activeBlockBid === bid) {
            if (cursorPos !== undefined) {
                root.safeFocusDelegate(bid, cursorPos);
            }
            return;
        }
        root.confirmActiveBlock();
        root.activeBlockBid = bid;
        root._activeBlockDirty = false;
        root.safeFocusDelegate(bid, cursorPos);
    }

    function _getTextEditForBid(bid) {
        var loader = _getDelegateItemForBid(bid);
        if (loader && loader.item && typeof loader.item.getTextEdit === "function") {
            return loader.item.getTextEdit();
        }
        return null;
    }

    function _stripQtHtml(str) {
        return MD.sanitizeQtHtml(str);
    }

    function confirmActiveBlock() {
        if (root.activeBlockBid === -1) return;
        if (root.readOnly) {
            root.activeBlockBid = -1;
            return;
        }
        var idx = _findBlockIndex(root.activeBlockBid);
        if (idx === -1) {
            root.activeBlockBid = -1;
            return;
        }

        var item = blocksModel.get(idx);
        var loader = _getDelegateItemForBid(root.activeBlockBid);
        var curRaw = null;

        if (loader && loader.item && loader.item.blockData) {
            var delBid = loader.item.blockData.bid;
            var delType = loader.item.blockData.type;
            if (delBid === root.activeBlockBid && delType === item.type) {
                if (typeof loader.item.getRaw === "function") {
                    curRaw = loader.item.getRaw();
                } else {
                    var textEdit = _getTextEditForBid(root.activeBlockBid);
                    if (textEdit) {
                        curRaw = Inline.plainText(textEdit);
                    }
                }
            }
        }
        if (curRaw === null || typeof curRaw !== "string") {
            curRaw = (item ? item.raw : "") || "";
        }

        curRaw = _stripQtHtml(curRaw);
        var oldRaw = (item ? item.raw : "") || "";
        var hasTextChanged = (curRaw !== oldRaw);

        // Si no hubo cambios en este bloque, desactivar sin tocar modelo, sin guardar snapshot y sin emitir markdownEdited
        if (!root._activeBlockDirty && !hasTextChanged) {
            root.activeBlockBid = -1;
            if (!root._isDestroyed && root.visible && (!root.editorModal || !root.editorModal.isClosing)) {
                root.forceActiveFocus();
            }
            return;
        }

        root._activeBlockDirty = false;
        blocksModel.setProperty(idx, "raw", curRaw);

        var reparsed = BlockModel.reparseBlock(curRaw, item.bid);

        if (reparsed.length === 0) {
            if (blocksModel.count <= 1) {
                blocksModel.setProperty(idx, "type", "paragraph");
                blocksModel.setProperty(idx, "raw", "");
            } else {
                blocksModel.remove(idx);
            }
        } else if (reparsed.length === 1) {
            blocksModel.setProperty(idx, "type", reparsed[0].type);
            blocksModel.setProperty(idx, "raw", reparsed[0].raw);
            var s0 = (reparsed[0].sep !== undefined && reparsed[0].sep !== "") ? reparsed[0].sep : (item.sep || "\n\n");
            blocksModel.setProperty(idx, "sep", s0);
        } else {
            var origSep = item.sep || "\n\n";
            var lastRep = reparsed[reparsed.length - 1];
            if (!lastRep.sep || lastRep.sep.length < origSep.length) {
                lastRep.sep = origSep;
            }
            blocksModel.remove(idx);
            for (var k = 0; k < reparsed.length; k++) {
                blocksModel.insert(idx + k, reparsed[k]);
            }
        }

        if (blocksModel.count === 0) {
            blocksModel.append({
                bid: BlockModel.getNextBid(),
                type: "paragraph",
                raw: "",
                sep: "\n\n"
            });
        }

        root.activeBlockBid = -1;
        _saveSnapshot();
        debouncedMarkdownTimer.stop();
        root._internalChange = true;
        root.markdownEdited(root.getMarkdown());
        root._internalChange = false;
        if (!root._isDestroyed && root.visible && (!root.editorModal || !root.editorModal.isClosing)) {
            root.forceActiveFocus();
        }
    }

    function openImageZoom(srcUrl, srcItem, natW, natH) {
        if (root._isDestroyed || !srcUrl) return;
        if (root.editorModal && typeof root.editorModal.openImageZoom === "function") {
            root.editorModal.openImageZoom(srcUrl, srcItem, natW, natH);
        }
    }

    function convertBlockType(bid, newType, newRaw, cursorPos) {
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;
        _saveSnapshot();
        var newBid = BlockModel.getNextBid();
        root._batchEditing = true;
        try {
            root.activeBlockBid = newBid;
            blocksModel.setProperty(idx, "bid", newBid);
            blocksModel.setProperty(idx, "raw", newRaw);
            blocksModel.setProperty(idx, "type", newType);
        } finally {
            root._batchEditing = false;
        }
        root.onBlockRawChanged(newBid, newRaw);
        root._activeBlockDirty = false;
        _syncLoadedDelegates();
        _saveSnapshot();
        root.contentModified();
        debouncedMarkdownTimer.restart();
        root.safeFocusDelegate(newBid, (cursorPos === undefined) ? 0 : cursorPos);
    }

    function onBlockRawChanged(bid, newRaw) {
        if (root._applyingHistory) return;
        var idx = _findBlockIndex(bid);
        if (idx !== -1) {
            root._activeBlockDirty = true;
            if (!typingSnapshotTimer.running) {
                if (!root._batchEditing) {
                    root._saveSnapshot();
                }
            }
            blocksModel.setProperty(idx, "raw", newRaw);

            // Autoformato al vuelo si escribe prefijo de lista o cita seguido de espacio
            var item = blocksModel.get(idx);
            if (item && item.type === "paragraph") {
                var auto = BlockModel.detectAutoformat(newRaw);
                if (auto.matched && auto.type !== "code") {
                    var te = root._getTextEditForBid(bid);
                    var cur = te ? te.cursorPosition : newRaw.length;
                    root.convertBlockType(bid, auto.type, newRaw, BlockModel.cursorAfterAutoformat(auto, cur));
                    return;
                }
            } else if (item && item.type === "code") {
                var codeLines = newRaw.split("\n");
                var hasFence = /^[ \t]*(`{3,}|~{3,})/m.test(newRaw);
                var firstHasPartialFence = codeLines.length > 0 && /^[ \t]*(`{1,2}|~{1,2})[a-zA-Z0-9_-]*[ \t]*$/.test(codeLines[0]);
                var lastHasPartialFence = codeLines.length > 0 && /^[ \t]*(`{1,2}|~{1,2})[ \t]*$/.test(codeLines[codeLines.length - 1]);
                if (!hasFence && !firstHasPartialFence && !lastHasPartialFence) {
                    var teCode = root._getTextEditForBid(bid);
                    var rawCur = teCode ? teCode.cursorPosition : 0;
                    var paraRaw = newRaw;
                    var curPosOut = rawCur;
                    if (paraRaw.trim() === "") {
                        paraRaw = "";
                        curPosOut = 0;
                    } else {
                        var leadMatch = paraRaw.match(/^\n+/);
                        var leadCut = leadMatch ? leadMatch[0].length : 0;
                        paraRaw = paraRaw.replace(/^\n+|\n+$/g, "");
                        curPosOut = Math.max(0, Math.min(paraRaw.length, rawCur - leadCut));
                    }
                    root.convertBlockType(bid, "paragraph", paraRaw, curPosOut);
                    return;
                }
            }

            // Notificar cambio inmediato y diferir unión completa de markdown (P2-8)
            root.contentModified();
            debouncedMarkdownTimer.restart();
            if (!root._batchEditing) {
                typingSnapshotTimer.restart();
            }
        }
    }

    function handleBlockEnter(bid, cursorPos) {
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;
        _saveSnapshot();

        var item = blocksModel.get(idx);
        var raw = item.raw || "";

        // Si el bloque de lista, cita o encabezado está vacío, convertir a párrafo vacío
        var isEmptyHeading = (item.type === "heading" && raw.replace(/^[ \t]*#{1,6}[ \t]*/, "").trim() === "");
        var isEmptyQuote = (item.type === "quote" && raw.replace(/^[ \t]*>[ \t]?/gm, "").trim() === "");
        if (item.type !== "paragraph" && (raw.trim() === "" || isEmptyQuote || isEmptyHeading)) {
            root._batchEditing = true;
            try {
                blocksModel.setProperty(idx, "raw", "");
                blocksModel.setProperty(idx, "type", "paragraph");
            } finally {
                root._batchEditing = false;
            }
            root.activeBlockBid = item.bid;
            root._activeBlockDirty = false;
            _syncLoadedDelegates();
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(item.bid, 0);
            return;
        }

        var trimmedLine = raw.trim();

        // Si el párrafo sólo contiene una viñeta vacía (- , * , 1. , - [ ] ), vaciarlo en vez de crear nuevos bloques
        if (item.type === "paragraph" && /^\s*([-*+](\s*\[[ xX]\])?|\d+[.)])\s*$/.test(trimmedLine)) {
            root._batchEditing = true;
            try {
                blocksModel.setProperty(idx, "raw", "");
            } finally {
                root._batchEditing = false;
            }
            root.activeBlockBid = item.bid;
            root._activeBlockDirty = false;
            _syncLoadedDelegates();
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(item.bid, 0);
            return;
        }

        // Si el cursor está al inicio (cursorPos === 0) y el bloque de arriba es una viñeta vacía,
        // subir el texto a la viñeta de arriba en lugar de empujar hacia abajo
        if (cursorPos === 0 && idx > 0) {
            var prevBlock = blocksModel.get(idx - 1);
            if (prevBlock && prevBlock.type === "list") {
                var prevListItems = LP.parseList(prevBlock.raw || "");
                if (prevListItems && prevListItems.length > 0) {
                    var lastPIdx = prevListItems.length - 1;
                    if ((prevListItems[lastPIdx].text || "").trim() === "") {
                        prevListItems[lastPIdx].text = raw;
                        var mergedRaw = LP.serializeList(prevListItems);
                        var newBid = BlockModel.getNextBid();
                        root._batchEditing = true;
                        try {
                            root.activeBlockBid = newBid;
                            blocksModel.setProperty(idx - 1, "bid", newBid);
                            blocksModel.setProperty(idx - 1, "raw", mergedRaw);
                            blocksModel.remove(idx);
                        } finally {
                            root._batchEditing = false;
                        }
                        root._activeBlockDirty = false;
                        _syncLoadedDelegates();
                        _saveSnapshot();
                        root.contentModified();
                        debouncedMarkdownTimer.restart();
                        root.safeFocusDelegate(newBid, 0);
                        return;
                    }
                }
            }
        }

        // Detección de creación de bloque de código, mermaid o math: ``` o ```lang + Enter
        var codeAuto = BlockModel.detectAutoformat(trimmedLine);
        if (item.type === "paragraph" && codeAuto.matched && codeAuto.type === "code") {
            var fence = codeAuto.fence || "```";
            var lang = codeAuto.lang || "";
            var isMermaid = lang.toLowerCase() === "mermaid";
            var isMath = lang.toLowerCase() === "math" || lang.toLowerCase() === "latex";
            var codeRaw = isMermaid ? (fence + "mermaid\nflowchart TD\n    A[Inicio] --> B[Fin]\n" + fence)
                        : (isMath ? (fence + lang + "\n\\frac{a}{b}\n" + fence) : (fence + lang + "\n\n" + fence));
            root._batchEditing = true;
            try {
                blocksModel.setProperty(idx, "raw", codeRaw);
                blocksModel.setProperty(idx, "type", isMermaid ? "mermaid" : (isMath ? "math" : "code"));
            } finally {
                root._batchEditing = false;
            }
            root.activeBlockBid = item.bid;
            root._activeBlockDirty = false;
            _syncLoadedDelegates();
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            var innerPos = (isMermaid || isMath) ? 0 : (fence + lang + "\n").length;
            root.safeFocusDelegate(item.bid, innerPos);
            return;
        }

        if (item.type === "paragraph" && codeAuto.matched && codeAuto.type === "math") {
            var mathRaw = "$$\n\\frac{a}{b}\n$$";
            root._batchEditing = true;
            try {
                blocksModel.setProperty(idx, "raw", mathRaw);
                blocksModel.setProperty(idx, "type", "math");
            } finally {
                root._batchEditing = false;
            }
            root.activeBlockBid = item.bid;
            root._activeBlockDirty = false;
            _syncLoadedDelegates();
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(item.bid, 0);
            return;
        }

        // Detección de creación de tabla al estilo Typora: | col1 | col2 | col3 | + Enter
        if (item.type === "paragraph" && trimmedLine.startsWith("|") && trimmedLine.endsWith("|") && trimmedLine.length > 2) {
            var pipeCells = trimmedLine.substring(1, trimmedLine.length - 1).split("|").map(function(s) { return s.trim(); });
            if (pipeCells.length >= 2) {
                var colCount = pipeCells.length;
                var headerRow = "| " + pipeCells.join(" | ") + " |";
                var delimRow = "| " + Array(colCount).fill("---").join(" | ") + " |";
                var dataRow = "| " + Array(colCount).fill(" ").join(" | ") + " |";
                var tableRaw = headerRow + "\n" + delimRow + "\n" + dataRow;

                // Actualizar raw antes de type para que al instanciar BlockTable ya tenga el markdown completo
                blocksModel.setProperty(idx, "raw", tableRaw);
                blocksModel.setProperty(idx, "type", "table");
                root.activeBlockBid = item.bid;
                root.onBlockRawChanged(item.bid, tableRaw);
                root._activeBlockDirty = false;
                _saveSnapshot();
                root.safeFocusDelegate(item.bid, 0);
                return;
            }
        }

        var safePos = (typeof cursorPos === "number" && cursorPos >= 0) ? Math.min(raw.length, cursorPos) : raw.length;
        var firstPart = raw.substring(0, safePos);
        var secondPart = raw.substring(safePos);

        // Actualizar el primer bloque (raw antes de type)
        var repFirst = BlockModel.reparseBlock(firstPart, item.bid);
        var firstType = (repFirst.length > 0) ? repFirst[0].type : "paragraph";

        // Crear el bloque siguiente con el resto del contenido
        var nextBid = BlockModel.getNextBid();
        var nextType = "paragraph";
        var repSec = BlockModel.reparseBlock(secondPart, nextBid);
        if (repSec.length > 0) {
            nextType = repSec[0].type;
        }

        var origSep = item.sep || "\n\n";
        root._batchEditing = true;
        try {
            blocksModel.setProperty(idx, "sep", "\n\n");
            blocksModel.setProperty(idx, "raw", firstPart);
            if (blocksModel.get(idx).type !== firstType) {
                blocksModel.setProperty(idx, "type", firstType);
            }
            blocksModel.insert(idx + 1, {
                bid: nextBid,
                type: nextType,
                raw: secondPart,
                sep: origSep
            });
        } finally {
            root._batchEditing = false;
        }

        root.activeBlockBid = nextBid;
        root._activeBlockDirty = false;
        _syncLoadedDelegates();
        _saveSnapshot();
        root.contentModified();
        debouncedMarkdownTimer.restart();
        root.safeFocusDelegate(nextBid, 0);
    }

    function insertParagraphBefore(bid, keepCurrentFocus) {
        var curActive = root.activeBlockBid;
        if (curActive !== -1 && curActive !== bid) {
            root.confirmActiveBlock();
        }
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;
        _saveSnapshot();
        var pBid = BlockModel.getNextBid();
        root._batchEditing = true;
        try {
            blocksModel.insert(idx, {
                bid: pBid,
                type: "paragraph",
                raw: "",
                sep: "\n\n"
            });
        } finally {
            root._batchEditing = false;
        }
        var targetBid = keepCurrentFocus ? bid : pBid;
        root.activeBlockBid = targetBid;
        root._activeBlockDirty = false;
        _syncLoadedDelegates();
        _saveSnapshot();
        root.contentModified();
        debouncedMarkdownTimer.restart();
        root.safeFocusDelegate(targetBid, 0);
    }

    function insertParagraphAfter(bid) {
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;

        root.confirmActiveBlock();
        idx = _findBlockIndex(bid);
        if (idx === -1) return;
        var nextBid = BlockModel.getNextBid();
        var origSep = blocksModel.get(idx).sep || "\n\n";
        root._batchEditing = true;
        try {
            blocksModel.setProperty(idx, "sep", "\n\n");
            blocksModel.insert(idx + 1, {
                bid: nextBid,
                type: "paragraph",
                raw: "",
                sep: origSep
            });
        } finally {
            root._batchEditing = false;
        }

        root.activeBlockBid = nextBid;
        root._activeBlockDirty = false;
        _syncLoadedDelegates();
        _saveSnapshot();
        root.contentModified();
        debouncedMarkdownTimer.restart();
        root.safeFocusDelegate(nextBid, 0);
    }

    function exitFenceBlock(bid) {
        insertParagraphAfter(bid);
    }

    function splitListBlock(bid, itemIdx) {
        var optBeforeRaw = arguments[2];
        var optAfterRaw = arguments[3];
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;

        var bItem = blocksModel.get(idx);
        var origSep = (bItem && bItem.sep) ? bItem.sep : "\n\n";

        var beforeRaw = "";
        var afterRaw = "";

        if (typeof optBeforeRaw === "string" && typeof optAfterRaw === "string") {
            beforeRaw = optBeforeRaw;
            afterRaw = optAfterRaw;
        } else {
            var parsed = LP.parseList((bItem ? bItem.raw : "") || "");
            if (itemIdx < 0 || itemIdx >= parsed.length) return;
            var beforeItems = parsed.slice(0, itemIdx);
            var afterItems = parsed.slice(itemIdx + 1);
            beforeRaw = LP.serializeList(beforeItems);
            afterRaw = LP.serializeList(afterItems);
        }

        var hasBefore = beforeRaw.trim().length > 0;
        var hasAfter = afterRaw.trim().length > 0;

        debouncedMarkdownTimer.stop();
        typingSnapshotTimer.stop();

        if (!hasBefore && !hasAfter) {
            var pBid = BlockModel.getNextBid();
            blocksModel.setProperty(idx, "bid", pBid);
            blocksModel.setProperty(idx, "type", "paragraph");
            blocksModel.setProperty(idx, "raw", "");
            blocksModel.setProperty(idx, "sep", origSep);
            root.activeBlockBid = pBid;
            root._activeBlockDirty = true;
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(pBid, 0);
            return;
        }

        if (!hasBefore) {
            var pBid = BlockModel.getNextBid();
            blocksModel.setProperty(idx, "raw", afterRaw);
            blocksModel.insert(idx, {
                bid: pBid,
                type: "paragraph",
                raw: "",
                sep: "\n\n"
            });
            root.activeBlockBid = pBid;
            root._activeBlockDirty = true;
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(pBid, 0);
            return;
        }

        if (!hasAfter) {
            blocksModel.setProperty(idx, "raw", beforeRaw);
            blocksModel.setProperty(idx, "sep", "\n\n");
            var pBid = BlockModel.getNextBid();
            blocksModel.insert(idx + 1, {
                bid: pBid,
                type: "paragraph",
                raw: "",
                sep: origSep
            });
            root.activeBlockBid = pBid;
            root._activeBlockDirty = true;
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(pBid, 0);
            return;
        }

        var pBid = BlockModel.getNextBid();
        var afterBid = BlockModel.getNextBid();

        blocksModel.setProperty(idx, "raw", beforeRaw);
        blocksModel.setProperty(idx, "sep", "\n\n");

        blocksModel.insert(idx + 1, {
            bid: pBid,
            type: "paragraph",
            raw: "",
            sep: "\n\n"
        });

        blocksModel.insert(idx + 2, {
            bid: afterBid,
            type: "list",
            raw: afterRaw,
            sep: origSep
        });

        root.activeBlockBid = pBid;
        root._activeBlockDirty = true;
        _saveSnapshot();
        root.contentModified();
        debouncedMarkdownTimer.restart();
        root.safeFocusDelegate(pBid, 0);
    }

    function deleteBlock(bid) {
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;

        if (blocksModel.count <= 1) {
            var newBid = BlockModel.getNextBid();
            root.activeBlockBid = newBid;
            blocksModel.setProperty(0, "bid", newBid);
            blocksModel.setProperty(0, "type", "paragraph");
            blocksModel.setProperty(0, "raw", "");
            blocksModel.setProperty(0, "sep", "\n\n");
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(newBid, 0);
            return;
        }

        blocksModel.remove(idx);
        _saveSnapshot();
        root.contentModified();
        debouncedMarkdownTimer.restart();

        if (idx < blocksModel.count) {
            var next = blocksModel.get(idx);
            root.activeBlockBid = next.bid;
            root.safeFocusDelegate(next.bid, 0);
        } else if (idx > 0) {
            var prev = blocksModel.get(idx - 1);
            root.activeBlockBid = prev.bid;
            root.safeFocusDelegate(prev.bid, -1);
        } else {
            root.activeBlockBid = -1;
        }
    }

    function unbulletListItem(bid, itemIdx) {
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;

        var item = blocksModel.get(idx);
        var curRaw = item.raw || "";
        var listItems = LP.parseList(curRaw);
        if (!listItems || itemIdx < 0 || itemIdx >= listItems.length) return;

        var targetItem = listItems[itemIdx];
        var unbulletedText = targetItem.text !== undefined ? targetItem.text : "";

        if (listItems.length <= 1) {
            // Un solo ítem en la lista: convertir directamente el bloque a párrafo
            root.convertBlockType(bid, "paragraph", unbulletedText);
            return;
        }

        var itemsBefore = listItems.slice(0, itemIdx);
        var itemsAfter = listItems.slice(itemIdx + 1);

        var origSep = item.sep || "\n\n";
        var pBid = BlockModel.getNextBid();

        if (itemsBefore.length > 0 && itemsAfter.length > 0) {
            // Ítem en el medio: dividir en Lista -> Párrafo -> Lista
            var beforeRaw = LP.serializeList(itemsBefore);
            var afterRaw = LP.serializeList(itemsAfter);
            var nextListBid = BlockModel.getNextBid();

            blocksModel.setProperty(idx, "raw", beforeRaw);
            blocksModel.setProperty(idx, "sep", "\n\n");
            blocksModel.insert(idx + 1, {
                bid: pBid,
                type: "paragraph",
                raw: unbulletedText,
                sep: "\n\n"
            });
            blocksModel.insert(idx + 2, {
                bid: nextListBid,
                type: "list",
                raw: afterRaw,
                sep: origSep
            });
        } else if (itemsBefore.length === 0) {
            // Era el primer ítem: insertar Párrafo antes y actualizar la Lista existente después
            var afterRaw = LP.serializeList(itemsAfter);
            blocksModel.setProperty(idx, "raw", afterRaw);
            blocksModel.insert(idx, {
                bid: pBid,
                type: "paragraph",
                raw: unbulletedText,
                sep: "\n\n"
            });
        } else {
            // Era el último ítem: actualizar la Lista existente antes e insertar Párrafo después
            var beforeRaw = LP.serializeList(itemsBefore);
            blocksModel.setProperty(idx, "raw", beforeRaw);
            blocksModel.setProperty(idx, "sep", "\n\n");
            blocksModel.insert(idx + 1, {
                bid: pBid,
                type: "paragraph",
                raw: unbulletedText,
                sep: origSep
            });
        }

        root.activeBlockBid = pBid;
        _saveSnapshot();
        root.contentModified();
        debouncedMarkdownTimer.restart();
        root.safeFocusDelegate(pBid, 0);
    }

    function handleBlockBackspaceAtStart(bid) {
        var idx = _findBlockIndex(bid);
        if (idx === -1) return;

        var item = blocksModel.get(idx);
        if ((item.raw || "").trim() === "") {
            // Eliminar bloque vacío si hay más de uno
            if (blocksModel.count <= 1) return;
            blocksModel.remove(idx);
            if (idx > 0) {
                var prev = blocksModel.get(idx - 1);
                root.activeBlockBid = prev.bid;
                root.safeFocusDelegate(prev.bid, -1);
            } else if (blocksModel.count > 0) {
                var first = blocksModel.get(0);
                root.activeBlockBid = first.bid;
                root.safeFocusDelegate(first.bid, 0);
            } else {
                root.activeBlockBid = -1;
            }
            _saveSnapshot();
        } else if (idx > 0) {
            var prevBlock = blocksModel.get(idx - 1);
            if (!BlockModel.canMergeBlocks(item.type, prevBlock.type)) {
                // No fusionar tipos incompatibles (hr, code, table, image, html)
                root.activeBlockBid = prevBlock.bid;
                root.safeFocusDelegate(prevBlock.bid, -1);
                return;
            }

            if (prevBlock.type === "list") {
                var prevItems = LP.parseList(prevBlock.raw || "");
                if (prevItems && prevItems.length > 0) {
                    var lastIdx = prevItems.length - 1;
                    var lastIt = prevItems[lastIdx];
                    var prevCleanLen = (lastIt.text || "").length;
                    var isLastEmpty = (lastIt.text || "").trim() === "";

                    lastIt.text = (lastIt.text || "") + (item.raw || "");
                    var newMergedRaw = LP.serializeList(prevItems);

                    var newBid = BlockModel.getNextBid();
                    root.activeBlockBid = newBid;
                    blocksModel.setProperty(idx - 1, "bid", newBid);
                    blocksModel.setProperty(idx - 1, "raw", newMergedRaw);
                    blocksModel.remove(idx);
                    _saveSnapshot();
                    root.contentModified();
                    debouncedMarkdownTimer.restart();
                    var focusPos = isLastEmpty ? 0 : prevCleanLen;
                    root.safeFocusDelegate(newBid, focusPos);
                    return;
                }
            }

            // Unir con el bloque anterior
            var prevClean = (prevBlock.raw || "");
            if (prevBlock.type === "heading") {
                prevClean = prevClean.replace(/^[ \t]*#{1,6}[ \t]*/, "");
            }
            var prevCursorPos = prevClean.length;
            var merged = (prevBlock.raw || "") + item.raw;
            var newMergeBid = BlockModel.getNextBid();
            root.activeBlockBid = newMergeBid;
            blocksModel.setProperty(idx - 1, "bid", newMergeBid);
            blocksModel.setProperty(idx - 1, "raw", merged);
            var rep = BlockModel.reparseBlock(merged, newMergeBid);
            if (rep.length > 0) {
                blocksModel.setProperty(idx - 1, "type", rep[0].type);
            }
            blocksModel.remove(idx);
            _saveSnapshot();
            root.contentModified();
            debouncedMarkdownTimer.restart();
            root.safeFocusDelegate(newMergeBid, prevCursorPos);
        }
    }

    function handleBlockDeleteAtEnd(bid) {
        var idx = _findBlockIndex(bid);
        if (idx === -1 || idx >= blocksModel.count - 1) return;

        var currentItem = blocksModel.get(idx);
        var nextItem = blocksModel.get(idx + 1);

        if (!BlockModel.canMergeBlocks(currentItem.type, nextItem.type)) {
            // No fusionar tipos incompatibles
            root.activeBlockBid = nextItem.bid;
            root.safeFocusDelegate(nextItem.bid, 0);
            return;
        }

        var curLen = (currentItem.raw || "").length;
        var merged = (currentItem.raw || "") + (nextItem.raw || "");

        blocksModel.setProperty(idx, "raw", merged);
        var rep = BlockModel.reparseBlock(merged, currentItem.bid);
        if (rep.length > 0) {
            blocksModel.setProperty(idx, "type", rep[0].type);
        }
        blocksModel.remove(idx + 1);

        root.activeBlockBid = currentItem.bid;
        _saveSnapshot();
        root.safeFocusDelegate(currentItem.bid, curLen);
    }

    function focusPreviousBlock(bid, targetPos) {
        var idx = _findBlockIndex(bid);
        if (idx > 0) {
            root.confirmActiveBlock();
            var prev = blocksModel.get(idx - 1);
            root.activeBlockBid = prev.bid;
            var pos = (targetPos !== undefined) ? targetPos : -1;
            root.safeFocusDelegate(prev.bid, pos);
        } else if (idx === 0) {
            if (root.editorModal && typeof root.editorModal.focusTitleInput === "function") {
                root.confirmActiveBlock();
                root.editorModal.focusTitleInput();
            }
        }
    }

    function focusNextBlock(bid, targetPos) {
        var idx = _findBlockIndex(bid);
        if (idx !== -1 && idx < blocksModel.count - 1) {
            root.confirmActiveBlock();
            var next = blocksModel.get(idx + 1);
            root.activeBlockBid = next.bid;
            var pos = (targetPos !== undefined) ? targetPos : 0;
            root.safeFocusDelegate(next.bid, pos);
        }
    }

    // ── F78: Ejecución e inserción de comandos '/' estilo Notion ─────────────────
    function handleSlashCommandExecution(cmd, triggerInfo) {
        if (!cmd || root.activeBlockBid === -1) return;
        var textEdit = _getTextEditForBid(root.activeBlockBid);
        var idx = _findBlockIndex(root.activeBlockBid);
        if (idx === -1) return;

        var curItem = blocksModel.get(idx);
        var isBlockEmpty = true;
        if (textEdit && triggerInfo && typeof triggerInfo.slashIndex === "number" && typeof triggerInfo.endIndex === "number") {
            var s = Math.max(0, triggerInfo.slashIndex);
            var e = Math.min(textEdit.length, triggerInfo.endIndex);
            textEdit.remove(s, e);
            var remaining = Inline.plainText(textEdit);
            isBlockEmpty = (remaining.trim() === "");
        } else if (curItem) {
            isBlockEmpty = (!curItem.raw || curItem.raw.trim() === "" || curItem.raw.trim().startsWith("/"));
        }

        root.applySlashCommand(cmd.id, {
            consumeEmptyBlock: isBlockEmpty,
            calloutType: cmd.calloutType || "",
            blockBid: root.activeBlockBid
        });
    }

    function applySlashCommand(cmdId, opts) {
        if (!cmdId || root.activeBlockBid === -1) return;
        var idx = _findBlockIndex(root.activeBlockBid);
        if (idx === -1) return;

        var curItem = blocksModel.get(idx);
        var consume = opts ? Boolean(opts.consumeEmptyBlock) : false;

        // 1. Encabezados (h1..h6)
        if (cmdId === "h1" || cmdId === "h2" || cmdId === "h3" || cmdId === "h4" || cmdId === "h5" || cmdId === "h6") {
            var lvl = parseInt(cmdId.charAt(1), 10);
            var prefix = "#".repeat(lvl) + " ";
            if (consume && curItem) {
                blocksModel.setProperty(idx, "type", "heading");
                blocksModel.setProperty(idx, "raw", prefix);
                root.onBlockRawChanged(curItem.bid, prefix);
                root.safeFocusDelegate(curItem.bid, prefix.length);
            } else {
                root.applyAction(cmdId);
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 2. Listas (bullet, numbered, task)
        if (cmdId === "bullet_list" || cmdId === "numbered_list" || cmdId === "task_list") {
            if (consume && curItem) {
                var listPfx = "- ";
                if (cmdId === "numbered_list") listPfx = "1. ";
                else if (cmdId === "task_list") listPfx = "- [ ] ";

                blocksModel.setProperty(idx, "type", "list");
                blocksModel.setProperty(idx, "raw", listPfx);
                root.onBlockRawChanged(curItem.bid, listPfx);
                var ldr = _getDelegateItemForBid(curItem.bid);
                if (ldr && ldr.item && typeof ldr.item._reloadFromRaw === "function") {
                    ldr.item._reloadFromRaw();
                }
                root.safeFocusDelegate(curItem.bid, listPfx.length);
            } else {
                root.applyAction(cmdId);
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 3. Bloque de código
        if (cmdId === "code_block") {
            if (consume && curItem) {
                var codeRaw = "```\n\n```";
                blocksModel.setProperty(idx, "type", "code");
                blocksModel.setProperty(idx, "raw", codeRaw);
                root.onBlockRawChanged(curItem.bid, codeRaw);
                _saveSnapshot();
                root.safeFocusDelegate(curItem.bid, 4);
            } else {
                root.applyAction("code_block");
            }
            root.updateFormatState();
            return;
        }

        // 4. Cita estándar
        if (cmdId === "quote") {
            if (consume && curItem) {
                var qRaw = "> ";
                blocksModel.setProperty(idx, "type", "quote");
                blocksModel.setProperty(idx, "raw", qRaw);
                root.onBlockRawChanged(curItem.bid, qRaw);
                root.safeFocusDelegate(curItem.bid, 2);
            } else {
                root.applyAction("quote");
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 5. Callouts estilo GitHub
        if (cmdId.startsWith("callout_")) {
            var cType = (opts && opts.calloutType) ? opts.calloutType : cmdId.substring(8).toUpperCase();
            var cRaw = "> [!" + cType + "]\n> ";
            if (consume && curItem) {
                blocksModel.setProperty(idx, "type", "quote");
                blocksModel.setProperty(idx, "raw", cRaw);
                root.onBlockRawChanged(curItem.bid, cRaw);
                root.safeFocusDelegate(curItem.bid, cRaw.length);
            } else {
                var qBid = BlockModel.getNextBid();
                var insertPos = (idx !== -1) ? idx + 1 : blocksModel.count;
                blocksModel.insert(insertPos, { bid: qBid, type: "quote", raw: cRaw, sep: "\n\n" });
                root.activeBlockBid = qBid;
                root.safeFocusDelegate(qBid, cRaw.length);
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 6. Tabla
        if (cmdId === "table") {
            root.confirmActiveBlock();
            var col1 = (typeof I18n !== "undefined" && typeof I18n.t === "function") ? I18n.t("notes.table_col1", "Columna 1") : "Columna 1";
            var col2 = (typeof I18n !== "undefined" && typeof I18n.t === "function") ? I18n.t("notes.table_col2", "Columna 2") : "Columna 2";
            var tblTpl = "| " + col1 + " | " + col2 + " |\n| :--- | :--- |\n|  |  |\n|  |  |";

            if (consume && curItem) {
                blocksModel.setProperty(idx, "type", "table");
                blocksModel.setProperty(idx, "raw", tblTpl);
                root.onBlockRawChanged(curItem.bid, tblTpl);
                root.safeFocusDelegate(curItem.bid, 0);
            } else {
                var tblBid = BlockModel.getNextBid();
                var insertPos = (idx !== -1) ? idx + 1 : blocksModel.count;
                blocksModel.insert(insertPos, { bid: tblBid, type: "table", raw: tblTpl, sep: "\n\n" });
                root.activeBlockBid = tblBid;
                root.safeFocusDelegate(tblBid, 0);
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 7. Diagrama Mermaid
        if (cmdId === "mermaid") {
            root.confirmActiveBlock();
            var mermaidTpl = "```mermaid\nflowchart TD\n    A[Inicio] --> B[Fin]\n```";
            if (consume && curItem) {
                blocksModel.setProperty(idx, "type", "mermaid");
                blocksModel.setProperty(idx, "raw", mermaidTpl);
                root.onBlockRawChanged(curItem.bid, mermaidTpl);
                root.safeFocusDelegate(curItem.bid, 0);
            } else {
                var mBid = BlockModel.getNextBid();
                var insertPos = (idx !== -1) ? idx + 1 : blocksModel.count;
                blocksModel.insert(insertPos, { bid: mBid, type: "mermaid", raw: mermaidTpl, sep: "\n\n" });
                root.activeBlockBid = mBid;
                root.safeFocusDelegate(mBid, 0);
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 7b. Fórmula Matemática LaTeX
        if (cmdId === "math" || cmdId === "latex") {
            root.confirmActiveBlock();
            var mathTpl = "$$\n\\frac{a}{b}\n$$";
            if (consume && curItem) {
                blocksModel.setProperty(idx, "type", "math");
                blocksModel.setProperty(idx, "raw", mathTpl);
                root.onBlockRawChanged(curItem.bid, mathTpl);
                root.safeFocusDelegate(curItem.bid, 0);
            } else {
                var mathBid = BlockModel.getNextBid();
                var mathInsertPos = (idx !== -1) ? idx + 1 : blocksModel.count;
                blocksModel.insert(mathInsertPos, { bid: mathBid, type: "math", raw: mathTpl, sep: "\n\n" });
                root.activeBlockBid = mathBid;
                root.safeFocusDelegate(mathBid, 0);
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 8. Línea divisoria (hr)
        if (cmdId === "hr") {
            root.confirmActiveBlock();
            if (consume && curItem) {
                blocksModel.setProperty(idx, "type", "hr");
                blocksModel.setProperty(idx, "raw", "---");
                root.onBlockRawChanged(curItem.bid, "---");
                var nextP = { bid: BlockModel.getNextBid(), type: "paragraph", raw: "", sep: "\n\n" };
                blocksModel.insert(idx + 1, nextP);
                root.activeBlockBid = nextP.bid;
                root.safeFocusDelegate(nextP.bid, 0);
            } else {
                root.applyAction("hr");
            }
            _saveSnapshot();
            root.updateFormatState();
            return;
        }

        // 9. Enlace estándar markdown / web
        if (cmdId === "link") {
            root.applyAction("link");
            return;
        }

        // 10. Ancla a sección
        if (cmdId === "anchor") {
            if (root.editorModal && typeof root.editorModal.openAnchorSuggestions === "function") {
                root.editorModal.openAnchorSuggestions();
            }
            return;
        }

        // 11. Referencia a otra nota (Wikilink)
        if (cmdId === "wikilink") {
            if (root.editorModal && typeof root.editorModal.openWikilinkSuggestions === "function") {
                root.editorModal.openWikilinkSuggestions();
            }
            return;
        }

        // 12. HTML & CSS (centrar, alinear, desplegable, bloque HTML, color, kbd, sup/sub)
        if (cmdId === "center_block" || cmdId === "right_block") {
            var targetAl = (cmdId === "center_block") ? "center" : "right";
            if (consume && curItem) {
                var tplAl = (targetAl === "center")
                    ? HtmlTemplates.getTemplate("center")
                    : "<div align=\"right\">\n\nTexto alineado a la derecha\n\n</div>";
                root._insertHtmlBlock(tplAl, true, idx, curItem);
            } else {
                var liveTxtAl = (curItem && curItem.type === "paragraph") ? _getPlainTextIfPresent(curItem.bid) : undefined;
                root._applyBlockAlignSingle(idx, curItem, targetAl, liveTxtAl);
            }
            return;
        }
        if (cmdId === "details_block" || cmdId === "html_block" || (typeof cmdId === "string" && cmdId.startsWith("html:"))) {
            if (!consume) root.confirmActiveBlock();
            var curIdxHtml = consume ? idx : _findBlockIndex(root.activeBlockBid);
            var curItemHtml = (curIdxHtml !== -1) ? blocksModel.get(curIdxHtml) : null;
            var hKey = (typeof cmdId === "string" && cmdId.startsWith("html:"))
                ? cmdId.substring(5)
                : (cmdId === "details_block" ? "details" : "card");
            root._insertHtmlBlock(HtmlTemplates.getTemplate(hKey), consume, curIdxHtml, curItemHtml);
            return;
        }
        if (cmdId === "text_color" || cmdId === "kbd" || cmdId === "sup" || cmdId === "sub") {
            root.applyAction(cmdId);
            return;
        }
    }

    function _getPlainTextIfPresent(bid) {
        var te = _getTextEditForBid(bid);
        return te ? Inline.plainText(te) : undefined;
    }

    function _resolveInlineMarker(actionId) {
        if (!actionId || typeof actionId !== "string") return "";
        if (actionId === "bold") return "**";
        if (actionId === "italic") return "*";
        if (actionId === "underline") return "<u>";
        if (actionId === "strike") return "~~";
        if (actionId === "inline_code") return "`";
        if (actionId === "highlight") return "==";
        if (actionId === "sup") return "<sup>";
        if (actionId === "sub") return "<sub>";
        if (actionId === "kbd") return "<kbd>";
        if (actionId === "mark") return "<mark>";
        if (actionId === "ins") return "<ins>";
        if (actionId === "small") return "<small>";
        if (actionId === "text_color") {
            var accentHex = (typeof Theme !== "undefined" && Theme.accent) ? String(Theme.accent) : "#8ab4f8";
            return "<color:" + accentHex + ">";
        }
        if (actionId === "bg_color") return "<bg:rgba(138, 180, 248, 0.22)>";
        if (actionId.startsWith("color:")) return "<color:" + actionId.substring(6) + ">";
        if (actionId.startsWith("bg_color:")) return "<bg:" + actionId.substring(9) + ">";
        if (actionId.startsWith("bg:")) return "<bg:" + actionId.substring(3) + ">";
        return "";
    }

    function _toggleInlineAction(text, s, e, actionId) {
        if (actionId === "clear_color") {
            var r1 = Inline.toggleWrap(text, s, e, "<color:>");
            return Inline.toggleWrap(r1.text, r1.newSelStart, r1.newSelEnd, "<bg:>");
        }
        var marker = root._resolveInlineMarker(actionId);
        if (marker === "") return null;
        return Inline.toggleWrap(text, s, e, marker);
    }

    function _targetAlignFromAction(actionId) {
        if (actionId === "align_left") return "left";
        if (actionId === "align_center") return "center";
        if (actionId === "align_right") return "right";
        if (actionId === "align_justify") return "justify";
        return "";
    }

    function _replaceBlocksAtRange(startIdx, removeCount, replacementList, focusBid, focusPos) {
        if (startIdx < 0 || startIdx >= blocksModel.count) return;
        for (var r = 0; r < removeCount; r++) {
            if (startIdx < blocksModel.count) blocksModel.remove(startIdx);
        }
        for (var i = 0; i < replacementList.length; i++) {
            blocksModel.insert(startIdx + i, replacementList[i]);
        }
        if (blocksModel.count === 0) {
            var emptyBid = BlockModel.getNextBid();
            blocksModel.append({ bid: emptyBid, type: "paragraph", raw: "", sep: "\n\n" });
            focusBid = emptyBid;
            focusPos = 0;
        }
        if (focusBid !== undefined && focusBid !== -1) {
            root.activeBlockBid = focusBid;
            root.safeFocusDelegate(focusBid, focusPos !== undefined ? focusPos : 0);
        }
        debouncedMarkdownTimer.restart();
        _saveSnapshot();
        root.updateFormatState();
    }

    function _insertHtmlBlock(tplRaw, consume, idx, curItem) {
        if (consume && curItem && idx >= 0) {
            blocksModel.setProperty(idx, "type", "html");
            blocksModel.setProperty(idx, "raw", tplRaw);
            root.onBlockRawChanged(curItem.bid, tplRaw);
            root.activeBlockBid = curItem.bid;
            root.safeFocusDelegate(curItem.bid, 0);
        } else {
            var hBid = BlockModel.getNextBid();
            var insertPos = (idx !== -1 && idx !== undefined) ? idx + 1 : blocksModel.count;
            blocksModel.insert(insertPos, { bid: hBid, type: "html", raw: tplRaw, sep: "\n\n" });
            root.activeBlockBid = hBid;
            root.safeFocusDelegate(hBid, 0);
            debouncedMarkdownTimer.restart();
        }
        _saveSnapshot();
        root.updateFormatState();
    }

    function _applyBlockAlignSingle(idx, curItem, targetAlign, plainTextOverride) {
        if (!curItem || idx < 0 || idx >= blocksModel.count) return;
        var baseRaw = (typeof plainTextOverride === "string") ? plainTextOverride : (curItem.raw || "");
        var res = HtmlTemplates.applyAlignContainer(baseRaw, targetAlign);
        var origSep = curItem.sep || "\n\n";

        if (res.unwrapped) {
            var rep = BlockModel.reparseBlock(res.raw, BlockModel.getNextBid());
            if (rep.length > 0) {
                rep[rep.length - 1].sep = origSep;
                root._replaceBlocksAtRange(idx, 1, rep, rep[0].bid, 0);
            } else {
                var pBid = BlockModel.getNextBid();
                root._replaceBlocksAtRange(idx, 1, [{ bid: pBid, type: "paragraph", raw: "", sep: origSep }], pBid, 0);
            }
            return;
        }

        if (res.raw === baseRaw) {
            root.updateFormatState();
            return;
        }

        if (curItem.type === "html") {
            blocksModel.setProperty(idx, "raw", res.raw);
            root.onBlockRawChanged(curItem.bid, res.raw);
            var hLdr = _getDelegateItemForBid(curItem.bid);
            if (hLdr && hLdr.item && typeof hLdr.item._syncTextFromModel === "function") {
                hLdr.item._syncTextFromModel();
            }
            _saveSnapshot();
            root.updateFormatState();
        } else {
            root.convertBlockType(curItem.bid, "html", res.raw, 0);
            root.updateFormatState();
        }
    }

    function applyAction(actionId) {
        if (actionId === "wikilink") {
            if (root.editorModal && typeof root.editorModal.openWikilinkSuggestions === "function") {
                root.editorModal.openWikilinkSuggestions();
            }
            return;
        }
        if (actionId === "anchor") {
            if (root.editorModal && typeof root.editorModal.openAnchorSuggestions === "function") {
                root.editorModal.openAnchorSuggestions();
            }
            return;
        }
        // ── Caso A: Múltiples bloques seleccionados ─────────────────────────
        if (root.hasBlockSelection) {
            var selBidsList = [];
            for (var k = 0; k < blocksModel.count; k++) {
                var bItem = blocksModel.get(k);
                if (bItem && root.selectedBids && root.selectedBids[bItem.bid] === true) {
                    selBidsList.push({ idx: k, item: bItem });
                }
            }
            if (selBidsList.length > 0) {
                // Formatos inline sobre todos los bloques seleccionados
                if (root._resolveInlineMarker(actionId) !== "" || actionId === "clear_color") {
                    for (var sIdx = 0; sIdx < selBidsList.length; sIdx++) {
                        var selB = selBidsList[sIdx];
                        var bType = selB.item.type;
                        if (bType !== "paragraph" && bType !== "heading" && bType !== "quote" && bType !== "list") {
                            continue;
                        }
                        var bRaw = selB.item.raw || "";
                        var te = _getTextEditForBid(selB.item.bid);
                        var newRaw = bRaw;

                        if (bType === "paragraph") {
                            var pTxt = te ? Inline.plainText(te) : bRaw;
                            var sPos = te ? te.selectionStart : 0;
                            var ePos = te ? te.selectionEnd : pTxt.length;
                            if (sPos === ePos) { sPos = 0; ePos = pTxt.length; }
                            var wrapRes = root._toggleInlineAction(pTxt, sPos, ePos, actionId);
                            newRaw = wrapRes.text;
                            if (te) {
                                if (te.textFormat === TextEdit.RichText) te.text = Inline.formatForLiveEditing(wrapRes.text, { cursorPos: te.cursorPosition, selStart: wrapRes.newSelStart, selEnd: wrapRes.newSelEnd });
                                else te.text = wrapRes.text;
                                te.select(wrapRes.newSelStart, wrapRes.newSelEnd);
                            }
                        } else if (bType === "heading") {
                            var hMatch = bRaw.match(/^([ \t]*#{1,6}[ \t]+)([\s\S]*)$/);
                            var hPrefix = hMatch ? hMatch[1] : "# ";
                            var hBody = hMatch ? hMatch[2] : bRaw;
                            var sPos = 0;
                            var ePos = hBody.length;
                            if (te) {
                                sPos = te.selectionStart;
                                ePos = te.selectionEnd;
                                if (sPos === ePos) { sPos = 0; ePos = hBody.length; }
                            }
                            var wrapRes = root._toggleInlineAction(hBody, sPos, ePos, actionId);
                            newRaw = hPrefix + wrapRes.text;
                            if (te) {
                                if (te.textFormat === TextEdit.RichText) te.text = Inline.formatForLiveEditing(wrapRes.text, { cursorPos: te.cursorPosition, selStart: wrapRes.newSelStart, selEnd: wrapRes.newSelEnd });
                                else te.text = wrapRes.text;
                                te.select(wrapRes.newSelStart, wrapRes.newSelEnd);
                            }
                        } else if (bType === "quote") {
                            var qLines = bRaw.split("\n");
                            var wrappedLines = qLines.map(function(qLine) {
                                var qm = qLine.match(/^([ \t]*>[ \t]?)(.*)$/);
                                if (qm) {
                                    var w = root._toggleInlineAction(qm[2], 0, qm[2].length, actionId);
                                    return qm[1] + w.text;
                                } else {
                                    var w = root._toggleInlineAction(qLine, 0, qLine.length, actionId);
                                    return w.text;
                                }
                            });
                            newRaw = wrappedLines.join("\n");
                            if (te) {
                                var cleanQ = newRaw.replace(/^[ \t]*>[ \t]?/gm, "");
                                if (te.textFormat === TextEdit.RichText) te.text = Inline.formatForLiveEditing(cleanQ, { cursorPos: te.cursorPosition, selStart: te.selectionStart, selEnd: te.selectionEnd });
                                else te.text = cleanQ;
                            }
                        } else if (bType === "list") {
                            var parsedItems = LP.parseList(bRaw);
                            for (var pi = 0; pi < parsedItems.length; pi++) {
                                var it = parsedItems[pi];
                                var w = root._toggleInlineAction(it.text, 0, it.text.length, actionId);
                                it.text = w.text;
                            }
                            newRaw = LP.serializeList(parsedItems);
                        }

                        blocksModel.setProperty(selB.idx, "raw", newRaw);
                        root.onBlockRawChanged(selB.item.bid, newRaw);
                        var loader = _getDelegateItemForBid(selB.item.bid);
                        if (loader && loader.item && typeof loader.item._syncTextFromModel === "function") {
                            loader.item._syncTextFromModel();
                        } else if (loader && loader.item && typeof loader.item._reloadFromRaw === "function") {
                            loader.item._reloadFromRaw();
                        }
                    }
                    _saveSnapshot();
                    root.updateFormatState();
                    return;
                }

                // Acciones de listas / tareas sobre múltiples bloques
                if (actionId === "task_list" || actionId === "bullet_list" || actionId === "ordered_list") {
                    _saveSnapshot();
                    var allAlreadyTarget = true;
                    for (var t = 0; t < selBidsList.length; t++) {
                        var bi = selBidsList[t].item;
                        if (bi.type !== "list") { allAlreadyTarget = false; break; }
                        var pList = LP.parseList(bi.raw || "");
                        if (!pList || pList.length === 0) { allAlreadyTarget = false; break; }
                        if (actionId === "task_list" && !pList.every(function(it) { return it.isTask; })) { allAlreadyTarget = false; break; }
                        if (actionId === "bullet_list" && !pList.every(function(it) { return !it.isTask && (it.marker === "-" || it.marker === "*" || it.marker === "+"); })) { allAlreadyTarget = false; break; }
                        if (actionId === "ordered_list" && !pList.every(function(it) { return !it.isTask && (it.marker.indexOf(".") !== -1 || it.marker.indexOf(")") !== -1); })) { allAlreadyTarget = false; break; }
                    }

                    root._batchEditing = true;
                    try {
                        if (allAlreadyTarget) {
                            // TOGGLE OFF: Quitar lista y convertir todos a párrafos
                            for (var u = 0; u < selBidsList.length; u++) {
                                var uItem = selBidsList[u].item;
                                var uIdx = selBidsList[u].idx;
                                var uParsed = LP.parseList(uItem.raw || "");
                                var uText = (uParsed && uParsed.length > 0) ? uParsed.map(function(it) { return it.text; }).join("\n") : (uItem.raw || "");
                                uText = uText.replace(/^(\s*[-*+]\s*(\[[ xX]\])?\s*|\s*\d+[\.\)]\s*)/gm, "");
                                blocksModel.setProperty(uIdx, "raw", uText);
                                if (blocksModel.get(uIdx).type !== "paragraph") {
                                    blocksModel.setProperty(uIdx, "type", "paragraph");
                                }
                            }
                        } else {
                            // APLICAR A TODOS: Preservar sangría, estado checked y numeración por nivel
                            var ordCounters = {};
                            for (var a = 0; a < selBidsList.length; a++) {
                                var aItem = selBidsList[a].item;
                                var aIdx = selBidsList[a].idx;
                                var aParsed = (aItem.type === "list") ? LP.parseList(aItem.raw || "") : null;
                                var nextItems = [];
                                if (aParsed && aParsed.length > 0) {
                                    for (var ai = 0; ai < aParsed.length; ai++) {
                                        var ait = aParsed[ai];
                                        var ind = ait.indent || "";
                                        if (actionId === "ordered_list") {
                                            for (var ck in ordCounters) {
                                                if (ck.length > ind.length) delete ordCounters[ck];
                                            }
                                            ordCounters[ind] = (ordCounters[ind] || 0) + 1;
                                            nextItems.push({
                                                indent: ind,
                                                marker: ordCounters[ind] + ".",
                                                spacing: ait.spacing || " ",
                                                isTask: false,
                                                checked: false,
                                                text: ait.text
                                            });
                                        } else if (actionId === "task_list") {
                                            nextItems.push({
                                                indent: ind,
                                                marker: "-",
                                                spacing: ait.spacing || " ",
                                                isTask: true,
                                                checked: !!ait.checked,
                                                text: ait.text
                                            });
                                        } else {
                                            nextItems.push({
                                                indent: ind,
                                                marker: "-",
                                                spacing: ait.spacing || " ",
                                                isTask: false,
                                                checked: false,
                                                text: ait.text
                                            });
                                        }
                                    }
                                } else {
                                    var rawSrcLines = (aItem.raw || "").split("\n");
                                    for (var al = 0; al < rawSrcLines.length; al++) {
                                        var cleanLine = rawSrcLines[al].replace(/^(\s*[-*+]\s*(\[[ xX]\])?\s*|\s*\d+[\.\)]\s*|\s*>[ \t]?|\s*#{1,6}[ \t]+)/, "");
                                        if (actionId === "ordered_list") {
                                            ordCounters[""] = (ordCounters[""] || 0) + 1;
                                            nextItems.push({ indent: "", marker: ordCounters[""] + ".", spacing: " ", isTask: false, checked: false, text: cleanLine });
                                        } else if (actionId === "task_list") {
                                            nextItems.push({ indent: "", marker: "-", spacing: " ", isTask: true, checked: false, text: cleanLine });
                                        } else {
                                            nextItems.push({ indent: "", marker: "-", spacing: " ", isTask: false, checked: false, text: cleanLine });
                                        }
                                    }
                                }
                                var aRaw = LP.serializeList(nextItems);
                                blocksModel.setProperty(aIdx, "raw", aRaw);
                                if (blocksModel.get(aIdx).type !== "list") {
                                    blocksModel.setProperty(aIdx, "type", "list");
                                }
                            }
                        }
                    } finally {
                        root._batchEditing = false;
                    }
                    root._activeBlockDirty = false;
                    _syncLoadedDelegates();
                    _saveSnapshot();
                    root.contentModified();
                    debouncedMarkdownTimer.restart();
                    root.updateFormatState();
                    return;
                }

                // Cita (quote) sobre múltiples bloques
                if (actionId === "quote") {
                    _saveSnapshot();
                    var allQuotes = selBidsList.every(function(s) { return s.item.type === "quote"; });
                    root._batchEditing = true;
                    try {
                        for (var q = 0; q < selBidsList.length; q++) {
                            var qItem = selBidsList[q].item;
                            var qIdx = selBidsList[q].idx;
                            if (allQuotes) {
                                var unq = (qItem.raw || "").replace(/^[ \t]*>[ \t]?/gm, "");
                                blocksModel.setProperty(qIdx, "raw", unq);
                                if (blocksModel.get(qIdx).type !== "paragraph") {
                                    blocksModel.setProperty(qIdx, "type", "paragraph");
                                }
                            } else {
                                var cleanQ = (qItem.raw || "").replace(/^[ \t]*>[ \t]?/gm, "");
                                var newQ = "> " + cleanQ;
                                blocksModel.setProperty(qIdx, "raw", newQ);
                                if (blocksModel.get(qIdx).type !== "quote") {
                                    blocksModel.setProperty(qIdx, "type", "quote");
                                }
                            }
                        }
                    } finally {
                        root._batchEditing = false;
                    }
                    root._activeBlockDirty = false;
                    _syncLoadedDelegates();
                    _saveSnapshot();
                    root.contentModified();
                    debouncedMarkdownTimer.restart();
                    root.updateFormatState();
                    return;
                }

                // Alineación HTML (<div align="...">) sobre múltiples bloques seleccionados
                var multiAlign = root._targetAlignFromAction(actionId);
                if (multiAlign !== "") {
                    var isContiguous = true;
                    for (var cIdx = 1; cIdx < selBidsList.length; cIdx++) {
                        if (selBidsList[cIdx].idx !== selBidsList[cIdx - 1].idx + 1) {
                            isContiguous = false;
                            break;
                        }
                    }
                    var allMatchAlign = selBidsList.every(function(sb) {
                        if (sb.item.type !== "html") return false;
                        var curAl = HtmlTemplates.detectAlign(sb.item.raw || "");
                        return (multiAlign === "left") ? (curAl !== "") : (curAl === multiAlign);
                    });
                    root.clearAllSelections();
                    if (allMatchAlign || multiAlign === "left" || !isContiguous || selBidsList.length === 1) {
                        for (var rIdx = selBidsList.length - 1; rIdx >= 0; rIdx--) {
                            root._applyBlockAlignSingle(selBidsList[rIdx].idx, selBidsList[rIdx].item, multiAlign);
                        }
                    } else {
                        var parts = [];
                        for (var pIdx = 0; pIdx < selBidsList.length; pIdx++) {
                            parts.push(selBidsList[pIdx].item.raw || "");
                        }
                        var combined = HtmlTemplates.applyAlignContainer(parts.join("\n\n"), multiAlign);
                        var lastSep = selBidsList[selBidsList.length - 1].item.sep || "\n\n";
                        var newHtmlBid = BlockModel.getNextBid();
                        root._replaceBlocksAtRange(
                            selBidsList[0].idx,
                            selBidsList.length,
                            [{ bid: newHtmlBid, type: "html", raw: combined.raw, sep: lastSep }],
                            newHtmlBid,
                            0
                        );
                    }
                    return;
                }

                // Encabezados (h1..h6) sobre múltiples bloques
                // F22: coherente con isFormatActive — vale para heading y para ítems de lista.
                if (actionId.startsWith("h") && actionId.length === 2) {
                    var lvl = parseInt(actionId[1], 10);
                    var hpfx = "#".repeat(lvl) + " ";
                    var allH = selBidsList.every(function(s) {
                        if (s.item.type === "heading") return (s.item.raw || "").startsWith(hpfx);
                        if (s.item.type === "list") {
                            var li = LP.parseList(s.item.raw || "");
                            return li && li.length > 0 && LP.allItemsMatchHeading(li, 0, li.length - 1, lvl);
                        }
                        return false;
                    });
                    for (var h = 0; h < selBidsList.length; h++) {
                        var hItem = selBidsList[h].item;
                        var hIdx = selBidsList[h].idx;
                        if (hItem.type === "list") {
                            var lParsed = LP.parseList(hItem.raw || "");
                            if (!lParsed || lParsed.length === 0) continue;
                            for (var li2 = 0; li2 < lParsed.length; li2++) {
                                var curT = lParsed[li2].text || "";
                                var stripped = LP.stripHeadingPrefix(curT);
                                lParsed[li2].text = allH ? stripped : (hpfx + stripped);
                            }
                            var lRaw = LP.serializeList(lParsed);
                            blocksModel.setProperty(hIdx, "raw", lRaw);
                            root.onBlockRawChanged(hItem.bid, lRaw);
                            var lLoader = _getDelegateItemForBid(hItem.bid);
                            if (lLoader && lLoader.item && typeof lLoader.item._reloadFromRaw === "function") {
                                lLoader.item._reloadFromRaw();
                            }
                            continue;
                        }
                        if (hItem.type === "quote") continue; // F22: no destruir citas acá (lo cubre F25)
                        var cleanH = (hItem.raw || "").replace(/^[ \t]*#{1,6}[ \t]*/gm, "");
                        if (allH) {
                            blocksModel.setProperty(hIdx, "type", "paragraph");
                            blocksModel.setProperty(hIdx, "raw", cleanH);
                            root.onBlockRawChanged(hItem.bid, cleanH);
                        } else {
                            var newH = hpfx + cleanH;
                            blocksModel.setProperty(hIdx, "type", "heading");
                            blocksModel.setProperty(hIdx, "raw", newH);
                            root.onBlockRawChanged(hItem.bid, newH);
                        }
                    }
                    _saveSnapshot();
                    root.updateFormatState();
                    return;
                }
            }
        }

        // ── Caso B: Bloque activo individual ────────────────────────────────
        if (root.activeBlockBid === -1) {
            if (blocksModel.count === 0) {
                var newB = { bid: BlockModel.getNextBid(), type: "paragraph", raw: "", sep: "\n\n" };
                blocksModel.append(newB);
                root.activeBlockBid = newB.bid;
            } else {
                root.activeBlockBid = blocksModel.get(blocksModel.count - 1).bid;
            }
        }

        var textEdit = _getTextEditForBid(root.activeBlockBid);
        var idx = _findBlockIndex(root.activeBlockBid);

        function _getPlainText(te) {
            return Inline.plainText(te);
        }

        if (root._resolveInlineMarker(actionId) !== "" || actionId === "clear_color") {
            if (textEdit) {
                var s = textEdit.selectionStart;
                var e = textEdit.selectionEnd;
                var plainTxt = _getPlainText(textEdit);
                var res = root._toggleInlineAction(plainTxt, s, e, actionId);
                if (res) {
                    if (textEdit.textFormat === TextEdit.RichText) {
                        textEdit.text = Inline.formatForLiveEditing(res.text, {
                            cursorPos: textEdit.cursorPosition,
                            selStart: res.newSelStart,
                            selEnd: res.newSelEnd
                        });
                    } else {
                        textEdit.text = res.text;
                    }
                    textEdit.select(res.newSelStart, res.newSelEnd);
                    root._commitInlineFormattedSubEdit(root.activeBlockBid, textEdit, res.text, res.newSelStart, res.newSelEnd);
                }
            }
            root.updateFormatState();
        } else if (actionId === "align_left" || actionId === "align_center" || actionId === "align_right" || actionId === "align_justify") {
            var singleAlign = root._targetAlignFromAction(actionId);
            var alItem = (idx !== -1) ? blocksModel.get(idx) : null;
            if (alItem && singleAlign !== "") {
                var liveTxtSingle = (alItem.type === "paragraph" && textEdit) ? _getPlainText(textEdit) : undefined;
                root._applyBlockAlignSingle(idx, alItem, singleAlign, liveTxtSingle);
            }
        } else if (actionId === "h1" || actionId === "h2" || actionId === "h3" || actionId === "h4" || actionId === "h5" || actionId === "h6") {
            var targetLevel = 1;
            if (actionId === "h2") targetLevel = 2;
            else if (actionId === "h3") targetLevel = 3;
            else if (actionId === "h4") targetLevel = 4;
            else if (actionId === "h5") targetLevel = 5;
            else if (actionId === "h6") targetLevel = 6;

            var curItem = (idx !== -1) ? blocksModel.get(idx) : null;
            // F22: aplicar/alternar encabezado sobre ítems de lista (rango seleccionado).
            if (curItem && curItem.type === "list") {
                var lParsedB = LP.parseList(curItem.raw || "");
                if (lParsedB && lParsedB.length > 0) {
                    var bFrom = 0;
                    var bTo = lParsedB.length - 1;
                    var bLoader = _getDelegateItemForBid(root.activeBlockBid);
                    if (bLoader && bLoader.item && typeof bLoader.item.selectedItemRange === "function") {
                        try {
                            var bRg = bLoader.item.selectedItemRange();
                            if (bRg && typeof bRg.from === "number" && typeof bRg.to === "number") {
                                bFrom = Math.max(0, Math.min(bRg.from, bRg.to));
                                bTo = Math.min(lParsedB.length - 1, Math.max(bRg.from, bRg.to));
                            }
                        } catch (e) {}
                    } else if (bLoader && bLoader.item && typeof bLoader.item.activeItemIndex === "number") {
                        var bAi = bLoader.item.activeItemIndex;
                        if (bAi >= 0 && bAi < lParsedB.length) { bFrom = bAi; bTo = bAi; }
                    }
                    var bAll = LP.allItemsMatchHeading(lParsedB, bFrom, bTo, targetLevel);
                    var bPfx = "#".repeat(targetLevel) + " ";
                    for (var bi = bFrom; bi <= bTo; bi++) {
                        var bCur = lParsedB[bi].text || "";
                        var bStrip = LP.stripHeadingPrefix(bCur);
                        lParsedB[bi].text = bAll ? bStrip : (bPfx + bStrip);
                    }
                    var bRaw = LP.serializeList(lParsedB);
                    blocksModel.setProperty(idx, "raw", bRaw);
                    root.onBlockRawChanged(root.activeBlockBid, bRaw);
                    var bLdr = _getDelegateItemForBid(root.activeBlockBid);
                    if (bLdr && bLdr.item && typeof bLdr.item._reloadFromRaw === "function") {
                        bLdr.item._reloadFromRaw();
                    }
                    root.safeFocusDelegate(root.activeBlockBid, 0);
                    _saveSnapshot();
                    root.updateFormatState();
                    return;
                }
            }
            var clean = (curItem ? (curItem.raw || "") : _getPlainText(textEdit)).replace(/^[ \t]*#{1,6}[ \t]*/, "");
            var isSameHeading = (curItem && curItem.type === "heading" && curItem.raw && curItem.raw.startsWith("#".repeat(targetLevel) + " "));

            if (isSameHeading) {
                // Alternar: quitar encabezado y volver a párrafo
                if (idx !== -1) {
                    blocksModel.setProperty(idx, "type", "paragraph");
                    blocksModel.setProperty(idx, "raw", clean);
                }
                root.onBlockRawChanged(root.activeBlockBid, clean);
                root.safeFocusDelegate(root.activeBlockBid, 0);
            } else {
                var prefix = "#".repeat(targetLevel) + " ";
                var newRaw = prefix + clean;
                if (idx !== -1) {
                    blocksModel.setProperty(idx, "type", "heading");
                    blocksModel.setProperty(idx, "raw", newRaw);
                }
                root.onBlockRawChanged(root.activeBlockBid, newRaw);
                root.safeFocusDelegate(root.activeBlockBid, 0);
            }
            _saveSnapshot();
            root.updateFormatState();
        } else if (actionId === "bullet_list" || actionId === "ordered_list" || actionId === "task_list") {
            var curItem = (idx !== -1) ? blocksModel.get(idx) : null;
            if (!curItem) return;

            if (curItem.type === "list") {
                var curParsed = LP.parseList(curItem.raw || "");
                var isTaskNow = curParsed.length > 0 && curParsed.every(function(it) { return it.isTask; });
                var isBulletNow = curParsed.length > 0 && curParsed.every(function(it) { return !it.isTask && (it.marker === "-" || it.marker === "*" || it.marker === "+"); });
                var isOrderedNow = curParsed.length > 0 && curParsed.every(function(it) { return !it.isTask && (it.marker.indexOf(".") !== -1 || it.marker.indexOf(")") !== -1); });

                var isSame = (actionId === "task_list" && isTaskNow) ||
                             (actionId === "bullet_list" && isBulletNow) ||
                             (actionId === "ordered_list" && isOrderedNow);

                if (isSame) {
                    // TOGGLE OFF: Quitar lista y convertir a párrafo
                    var unlisted = curParsed.map(function(it) { return it.text; }).join("\n");
                    root.convertBlockType(curItem.bid, "paragraph", unlisted, 0);
                } else {
                    // Cambiar tipo de lista (ej: de viñeta a checklist, o viceversa) preservando indent y numeración
                    _saveSnapshot();
                    var singleOrdCounters = {};
                    for (var li = 0; li < curParsed.length; li++) {
                        var slInd = curParsed[li].indent || "";
                        if (actionId === "task_list") {
                            curParsed[li].isTask = true;
                            curParsed[li].marker = "-";
                        } else if (actionId === "bullet_list") {
                            curParsed[li].isTask = false;
                            curParsed[li].marker = "-";
                        } else if (actionId === "ordered_list") {
                            for (var sck in singleOrdCounters) {
                                if (sck.length > slInd.length) delete singleOrdCounters[sck];
                            }
                            singleOrdCounters[slInd] = (singleOrdCounters[slInd] || 0) + 1;
                            curParsed[li].isTask = false;
                            curParsed[li].marker = singleOrdCounters[slInd] + ".";
                        }
                    }
                    var newSerialized = LP.serializeList(curParsed);
                    root._batchEditing = true;
                    try {
                        blocksModel.setProperty(idx, "raw", newSerialized);
                    } finally {
                        root._batchEditing = false;
                    }
                    root._activeBlockDirty = false;
                    _syncLoadedDelegates();
                    _saveSnapshot();
                    root.contentModified();
                    debouncedMarkdownTimer.restart();
                    root.safeFocusDelegate(curItem.bid, 0);
                }
            } else {
                // Convertir párrafo / otro bloque a lista
                var baseText = _getPlainText(textEdit);
                if (!baseText && curItem.raw) baseText = curItem.raw;
                var rawLines = baseText.split("\n").map(function(l) {
                    return l.replace(/^(\s*[-*+]\s*(\[[ xX]\])?\s*|\s*\d+[\.\)]\s*|\s*>[ \t]?|\s*#{1,6}[ \t]+)/, "");
                });
                var listLines = rawLines.map(function(l, i) {
                    if (actionId === "task_list") return "- [ ] " + l;
                    if (actionId === "bullet_list") return "- " + l;
                    if (actionId === "ordered_list") return (i + 1) + ". " + l;
                    return l;
                });
                var newRawList = listLines.join("\n");
                root.convertBlockType(curItem.bid, "list", newRawList, 0);
            }
            _saveSnapshot();
            root.updateFormatState();
        } else if (actionId === "quote") {
            var curItem = (idx !== -1) ? blocksModel.get(idx) : null;
            if (curItem && curItem.type === "quote") {
                // TOGGLE OFF
                var unquoted = (curItem.raw || "").replace(/^[ \t]*>[ \t]?/gm, "");
                root.convertBlockType(curItem.bid, "paragraph", unquoted, 0);
            } else {
                var text = (curItem && curItem.raw) ? curItem.raw : _getPlainText(textEdit);
                var clean = text.replace(/^[ \t]*>[ \t]?/gm, "");
                var newRaw = "> " + clean;
                root.convertBlockType(curItem.bid, "quote", newRaw, 2);
            }
            _saveSnapshot();
            root.updateFormatState();
        } else if (actionId === "code_block") {
            var curItem = (idx !== -1) ? blocksModel.get(idx) : null;
            if (curItem && (curItem.type === "code" || curItem.type === "mermaid")) {
                // Desenvolver bloque de código/mermaid a párrafo
                var codeLines = (curItem.raw || "").split("\n");
                if (codeLines.length >= 2 && /^[ \t]*(`{3,}|~{3,})/.test(codeLines[0])) {
                    codeLines.shift();
                    if (codeLines.length > 0 && /^[ \t]*(`{3,}|~{3,})[ \t]*$/.test(codeLines[codeLines.length - 1])) {
                        codeLines.pop();
                    }
                }
                var unwrapped = codeLines.join("\n");
                blocksModel.setProperty(idx, "type", "paragraph");
                blocksModel.setProperty(idx, "raw", unwrapped);
                root.onBlockRawChanged(curItem.bid, unwrapped);
                _saveSnapshot();
                root.safeFocusDelegate(curItem.bid, 0);
            } else if (curItem) {
                // Envolver bloque activo en bloque de código
                var plain = "";
                if (curItem.type === "paragraph") {
                    plain = textEdit ? _getPlainText(textEdit) : (curItem.raw || "");
                } else if (curItem.type === "heading") {
                    plain = (curItem.raw || "").replace(/^[ \t]*#{1,6}[ \t]*/, "");
                } else if (curItem.type === "quote") {
                    plain = (curItem.raw || "").replace(/^[ \t]*>[ \t]?/gm, "");
                } else if (curItem.type === "list") {
                    var listItems = LP.parseList(curItem.raw || "");
                    if (listItems && listItems.length > 0) {
                        plain = listItems.map(function(it) { return it.text; }).join("\n");
                    } else {
                        plain = curItem.raw || "";
                    }
                } else {
                    plain = curItem.raw || "";
                }
                var codeRaw = plain.trim() === "" ? "```\n\n```" : "```\n" + plain + "\n```";
                blocksModel.setProperty(idx, "type", "code");
                blocksModel.setProperty(idx, "raw", codeRaw);
                root.onBlockRawChanged(curItem.bid, codeRaw);
                _saveSnapshot();
                root.safeFocusDelegate(curItem.bid, 4);
            } else {
                // Insertar nuevo bloque de código
                var codeBid = BlockModel.getNextBid();
                var newCodeBlock = { bid: codeBid, type: "code", raw: "```\n\n```", sep: "\n\n" };
                blocksModel.append(newCodeBlock);
                root.activeBlockBid = codeBid;
                _saveSnapshot();
                root.safeFocusDelegate(codeBid, 4);
            }
            root.updateFormatState();
        } else if (actionId === "mermaid" || (typeof actionId === "string" && actionId.startsWith("mermaid:"))) {
            root.confirmActiveBlock();
            var mermaidTpl = "```mermaid\nflowchart TD\n    A[Inicio] --> B[Fin]\n```";
            if (typeof actionId === "string" && actionId.startsWith("mermaid:")) {
                var tplKey = actionId.substring(8);
                mermaidTpl = MermaidTemplates.getTemplate(tplKey);
            }
            var mBid = BlockModel.getNextBid();
            var insertPos = (idx !== -1) ? idx + 1 : blocksModel.count;
            blocksModel.insert(insertPos, { bid: mBid, type: "mermaid", raw: mermaidTpl, sep: "\n\n" });
            root.activeBlockBid = mBid;
            root.safeFocusDelegate(mBid, 0);
            _saveSnapshot();
            root.updateFormatState();
        } else if (actionId === "math" || (typeof actionId === "string" && actionId.startsWith("math:"))) {
            root.confirmActiveBlock();
            var mathTpl = "$$\n\\frac{a}{b}\n$$";
            if (typeof actionId === "string" && actionId.startsWith("math:")) {
                var mKey = actionId.substring(5);
                mathTpl = MathTemplates.getTemplate(mKey);
            }
            var mathBid = BlockModel.getNextBid();
            var insertPos = (idx !== -1) ? idx + 1 : blocksModel.count;
            blocksModel.insert(insertPos, { bid: mathBid, type: "math", raw: mathTpl, sep: "\n\n" });
            root.activeBlockBid = mathBid;
            root.safeFocusDelegate(mathBid, 0);
            _saveSnapshot();
            root.updateFormatState();
        } else if (actionId === "hr") {
            root.confirmActiveBlock();
            var curIdx = _findBlockIndex(root.activeBlockBid);
            var insertPos = (curIdx !== -1) ? curIdx + 1 : blocksModel.count;
            var hrBid = BlockModel.getNextBid();
            blocksModel.insert(insertPos, { bid: hrBid, type: "hr", raw: "---", sep: "\n\n" });
            if (insertPos === blocksModel.count - 1) {
                var nextP = { bid: BlockModel.getNextBid(), type: "paragraph", raw: "", sep: "\n\n" };
                blocksModel.append(nextP);
                root.activeBlockBid = nextP.bid;
                root.safeFocusDelegate(nextP.bid, 0);
            }
            _saveSnapshot();
            root.updateFormatState();
        } else if (actionId === "table") {
            root.confirmActiveBlock();
            var tblBid = BlockModel.getNextBid();
            var col1 = I18n.t("notes.table_col1", "Columna 1");
            var col2 = I18n.t("notes.table_col2", "Columna 2");
            var tblTpl = "| " + col1 + " | " + col2 + " |\n| :--- | :--- |\n|  |  |\n|  |  |";
            var insertPos = (idx !== -1) ? idx + 1 : blocksModel.count;
            blocksModel.insert(insertPos, { bid: tblBid, type: "table", raw: tblTpl, sep: "\n\n" });
            root.activeBlockBid = tblBid;
            root.safeFocusDelegate(tblBid, 0);
            _saveSnapshot();
            root.updateFormatState();
        } else if (actionId === "link") {
            if (textEdit) {
                var selText = textEdit.selectedText;
                var isUrl = /^https?:\/\//i.test(selText);
                var linkPlaceholder = I18n.t("notes.editor.link_text", "texto");
                if (isUrl) {
                    var sPos = textEdit.selectionStart;
                    var ePos = textEdit.selectionEnd;
                    textEdit.remove(sPos, ePos);
                    textEdit.insert(sPos, "[" + linkPlaceholder + "](" + selText + ")");
                    textEdit.select(sPos + 1, sPos + 1 + linkPlaceholder.length);
                } else if (selText) {
                    var sPos2 = textEdit.selectionStart;
                    var ePos2 = textEdit.selectionEnd;
                    textEdit.remove(sPos2, ePos2);
                    textEdit.insert(sPos2, "[" + selText + "](url)");
                    textEdit.select(sPos2 + selText.length + 3, sPos2 + selText.length + 6);
                } else {
                    var cPos = textEdit.cursorPosition;
                    textEdit.insert(cPos, "[" + linkPlaceholder + "](url)");
                    textEdit.select(cPos + 1, cPos + 1 + linkPlaceholder.length);
                }
                var updatedRaw = _getPlainText(textEdit);
                root._commitInlineFormattedSubEdit(root.activeBlockBid, textEdit, updatedRaw, textEdit.selectionStart, textEdit.selectionEnd);
            }
            root.updateFormatState();
        } else if (actionId === "html_block" || actionId === "details_block" || (typeof actionId === "string" && actionId.startsWith("html:"))) {
            root.confirmActiveBlock();
            var htmlIdxAfterConfirm = _findBlockIndex(root.activeBlockBid);
            var htmlTplKey = (typeof actionId === "string" && actionId.startsWith("html:"))
                ? actionId.substring(5)
                : (actionId === "details_block" ? "details" : "card");
            var targetInsertIdx = (idx !== -1 && idx < blocksModel.count) ? idx : htmlIdxAfterConfirm;
            root._insertHtmlBlock(HtmlTemplates.getTemplate(htmlTplKey), false, targetInsertIdx, null);
        }
    }

    function isFormatActive(actionId) {
        if (root.readOnly) return false;
        var _ = root.formatStateSeq;

        var cache = root._activeFormatCache;
        var selKeys = (root.hasBlockSelection && root.selectedBids) ? Object.keys(root.selectedBids) : null;
        var selCount = selKeys ? selKeys.length : 0;
        var sig = root.formatStateSeq + ":" + (root.hasBlockSelection ? 1 : 0) + ":" + selCount + ":" + root.activeBlockBid;
        if (cache.seq !== root.formatStateSeq || cache.sig !== sig) {
            cache.seq = root.formatStateSeq;
            cache.sig = sig;
            cache.actions = ({});
            cache.selListMap = ({});
            cache.hasSelDet = false;
            cache.selDet = null;
            cache.blockObj = undefined;
            cache.blockListItems = undefined;
            cache.inlineTeSig = "";
            cache.inlineDet = null;
        }

        // Caso A: Múltiples bloques seleccionados
        if (root.hasBlockSelection) {
            if (cache.actions[actionId] !== undefined) return cache.actions[actionId];
            var resA = false;
            var bids = selKeys || [];
            if (bids.length > 0) {
                if (actionId === "h1" || actionId === "h2" || actionId === "h3" ||
                    actionId === "h4" || actionId === "h5" || actionId === "h6" ||
                    actionId === "bullet_list" || actionId === "ordered_list" || actionId === "task_list" ||
                    actionId === "quote" || actionId === "code_block" || actionId === "table" ||
                    actionId === "mermaid" || actionId === "math" ||
                    actionId === "html_block" || actionId === "details_block" ||
                    actionId === "align_center" || actionId === "align_right" || actionId === "align_justify") {
                    var allMatch = true;
                    for (var i = 0; i < bids.length; i++) {
                        var bidNum = parseInt(bids[i], 10);
                        var bIdx = _findBlockIndex(bidNum);
                        if (bIdx === -1) { allMatch = false; break; }
                        var bItem = blocksModel.get(bIdx);
                        if (!bItem) { allMatch = false; break; }
                        // F22: h1..h6 también valen dentro de ítems de lista (y líneas de cita).
                        if (actionId === "h1" || actionId === "h2" || actionId === "h3" ||
                            actionId === "h4" || actionId === "h5" || actionId === "h6") {
                            var wantLvl = parseInt(actionId.substring(1), 10);
                            var wantPfx = "#".repeat(wantLvl) + " ";
                            if (bItem.type === "heading") {
                                if (!((bItem.raw || "").startsWith(wantPfx))) { allMatch = false; break; }
                            } else if (bItem.type === "list") {
                                var hItems = cache.selListMap[bidNum];
                                if (hItems === undefined) {
                                    hItems = LP.parseList(bItem.raw || "");
                                    cache.selListMap[bidNum] = hItems;
                                }
                                if (!hItems || hItems.length === 0 || !LP.allItemsMatchHeading(hItems, 0, hItems.length - 1, wantLvl)) { allMatch = false; break; }
                            } else if (bItem.type === "quote") {
                                var qLines = (bItem.raw || "").split("\n");
                                var nonEmpty = 0;
                                var qOk = true;
                                for (var ql = 0; ql < qLines.length; ql++) {
                                    var qc = qLines[ql].replace(/^[ \t]*>[ \t]?/, "");
                                    if (qc.trim() === "") continue;
                                    nonEmpty++;
                                    if (LP.headingLevelOf(qc) !== wantLvl) { qOk = false; break; }
                                }
                                if (nonEmpty === 0 || !qOk) { allMatch = false; break; }
                            } else { allMatch = false; break; }
                            continue;
                        }
                        if (actionId === "quote" && bItem.type !== "quote") { allMatch = false; break; }
                        if (actionId === "code_block" && bItem.type !== "code") { allMatch = false; break; }
                        if (actionId === "mermaid" && bItem.type !== "mermaid") { allMatch = false; break; }
                        if (actionId === "math" && bItem.type !== "math") { allMatch = false; break; }
                        if (actionId === "table" && bItem.type !== "table") { allMatch = false; break; }
                        if (actionId === "html_block" && bItem.type !== "html") { allMatch = false; break; }
                        if (actionId === "details_block" && (bItem.type !== "html" || !/<details\b/i.test(bItem.raw || ""))) { allMatch = false; break; }
                        if ((actionId === "align_center" || actionId === "align_right" || actionId === "align_justify") &&
                            (bItem.type !== "html" || HtmlTemplates.detectAlign(bItem.raw || "") !== actionId.substring(6))) { allMatch = false; break; }
                        if (actionId === "task_list" || actionId === "bullet_list" || actionId === "ordered_list") {
                            if (bItem.type !== "list") { allMatch = false; break; }
                            var sItems = cache.selListMap[bidNum];
                            if (sItems === undefined) {
                                sItems = LP.parseList(bItem.raw || "");
                                cache.selListMap[bidNum] = sItems;
                            }
                            if (!sItems || sItems.length === 0) { allMatch = false; break; }
                            if (actionId === "task_list" && !sItems.every(function(it) { return it.isTask; })) { allMatch = false; break; }
                            if (actionId === "bullet_list" && !sItems.every(function(it) { return !it.isTask && (it.marker === "-" || it.marker === "*" || it.marker === "+"); })) { allMatch = false; break; }
                            if (actionId === "ordered_list" && !sItems.every(function(it) { return !it.isTask && (it.marker.indexOf(".") !== -1 || it.marker.indexOf(")") !== -1); })) { allMatch = false; break; }
                        }
                    }
                    resA = allMatch;
                    cache.actions[actionId] = resA;
                    return resA;
                }

                // Inline format sobre bloques seleccionados
                if (!cache.hasSelDet) {
                    var selTxt = getSelectedText();
                    cache.selDet = selTxt ? Inline.detectFormats(selTxt) : ({});
                    cache.hasSelDet = true;
                }
                resA = !!cache.selDet[actionId];
                cache.actions[actionId] = resA;
                return resA;
            }
            cache.actions[actionId] = false;
            return false;
        }

        // Caso B: Bloque activo individual
        if (root.activeBlockBid !== -1) {
            var b = cache.blockObj;
            if (b === undefined) {
                var idx = _findBlockIndex(root.activeBlockBid);
                b = (idx !== -1) ? blocksModel.get(idx) : null;
                cache.blockObj = b;
            }
            if (!b) return false;

            var isBlockAction = (actionId === "h1" || actionId === "h2" || actionId === "h3" ||
                actionId === "h4" || actionId === "h5" || actionId === "h6" ||
                actionId === "quote" || actionId === "code_block" || actionId === "mermaid" ||
                actionId === "math" || actionId === "table" ||
                actionId === "html_block" || actionId === "details_block" ||
                actionId === "align_center" || actionId === "align_right" || actionId === "align_justify" ||
                actionId === "task_list" || actionId === "bullet_list" || actionId === "ordered_list");

            if (isBlockAction && cache.actions[actionId] !== undefined) {
                return cache.actions[actionId];
            }

            // F22: h1..h6 valen para encabezados sueltos Y para ítems de lista
            // (bullet_list y h2 pueden estar activos a la vez; no son excluyentes).
            if (actionId === "h1" || actionId === "h2" || actionId === "h3" ||
                actionId === "h4" || actionId === "h5" || actionId === "h6") {
                var wantLvlB = parseInt(actionId.substring(1), 10);
                var resH = false;
                if (b.type === "heading") {
                    var wantPfxB = "#".repeat(wantLvlB) + " ";
                    resH = (b.raw || "").startsWith(wantPfxB);
                } else if (b.type === "list") {
                    var hItemsB = cache.blockListItems;
                    if (hItemsB === undefined) {
                        hItemsB = LP.parseList(b.raw || "");
                        cache.blockListItems = hItemsB;
                    }
                    if (hItemsB && hItemsB.length > 0) {
                        var loaderH = _getDelegateItemForBid(root.activeBlockBid);
                        var rFrom = 0;
                        var rTo = hItemsB.length - 1;
                        if (loaderH && loaderH.item && typeof loaderH.item.selectedItemRange === "function") {
                            try {
                                var rg = loaderH.item.selectedItemRange();
                                if (rg && typeof rg.from === "number" && typeof rg.to === "number") {
                                    rFrom = Math.max(0, Math.min(rg.from, rg.to));
                                    rTo = Math.min(hItemsB.length - 1, Math.max(rg.from, rg.to));
                                }
                            } catch (e) {}
                        } else if (loaderH && loaderH.item && typeof loaderH.item.activeItemIndex === "number") {
                            var ai = loaderH.item.activeItemIndex;
                            if (ai >= 0 && ai < hItemsB.length) { rFrom = ai; rTo = ai; }
                        }
                        resH = LP.allItemsMatchHeading(hItemsB, rFrom, rTo, wantLvlB);
                    }
                } else if (b.type === "quote") {
                    var qbLines = (b.raw || "").split("\n");
                    var qbCount = 0;
                    var qbOk = true;
                    for (var qb = 0; qb < qbLines.length; qb++) {
                        var qbClean = qbLines[qb].replace(/^[ \t]*>[ \t]?/, "");
                        if (qbClean.trim() === "") continue;
                        qbCount++;
                        if (LP.headingLevelOf(qbClean) !== wantLvlB) { qbOk = false; break; }
                    }
                    resH = (qbCount > 0 && qbOk);
                }
                cache.actions[actionId] = resH;
                return resH;
            }
            if (actionId === "quote") { cache.actions[actionId] = (b.type === "quote"); return cache.actions[actionId]; }
            if (actionId === "code_block") { cache.actions[actionId] = (b.type === "code"); return cache.actions[actionId]; }
            if (actionId === "mermaid") { cache.actions[actionId] = (b.type === "mermaid"); return cache.actions[actionId]; }
            if (actionId === "math") { cache.actions[actionId] = (b.type === "math"); return cache.actions[actionId]; }
            if (actionId === "table") { cache.actions[actionId] = (b.type === "table"); return cache.actions[actionId]; }
            if (actionId === "html_block") { cache.actions[actionId] = (b.type === "html"); return cache.actions[actionId]; }
            if (actionId === "details_block") { cache.actions[actionId] = (b.type === "html" && /<details\b/i.test(b.raw || "")); return cache.actions[actionId]; }
            if (actionId === "align_center" || actionId === "align_right" || actionId === "align_justify") {
                cache.actions[actionId] = (b.type === "html" && HtmlTemplates.detectAlign(b.raw || "") === actionId.substring(6));
                return cache.actions[actionId];
            }

            if (actionId === "task_list" || actionId === "bullet_list" || actionId === "ordered_list") {
                var resL = false;
                if (b.type === "list") {
                    var listItems = cache.blockListItems;
                    if (listItems === undefined) {
                        listItems = LP.parseList(b.raw || "");
                        cache.blockListItems = listItems;
                    }
                    if (listItems && listItems.length > 0) {
                        var loader = _getDelegateItemForBid(root.activeBlockBid);
                        var itemIdx = (loader && loader.item && typeof loader.item.activeItemIndex === "number") ? loader.item.activeItemIndex : 0;
                        var curListItem = (itemIdx >= 0 && itemIdx < listItems.length) ? listItems[itemIdx] : listItems[0];
                        if (actionId === "task_list") resL = !!curListItem.isTask;
                        else if (actionId === "bullet_list") resL = !curListItem.isTask && (curListItem.marker === "-" || curListItem.marker === "*" || curListItem.marker === "+");
                        else if (actionId === "ordered_list") resL = !curListItem.isTask && (curListItem.marker.indexOf(".") !== -1 || curListItem.marker.indexOf(")") !== -1);
                    }
                }
                cache.actions[actionId] = resL;
                return resL;
            }

            var te = _getTextEditForBid(root.activeBlockBid);
            if (te) {
                var s = te.selectionStart;
                var e = te.selectionEnd;
                var cur = te.cursorPosition;
                var lenGuess = te.length !== undefined ? te.length : -1;
                var teSig = root.activeBlockBid + ":" + lenGuess + ":" + s + ":" + e + ":" + cur;
                if (cache.inlineDet === null || cache.inlineTeSig !== teSig) {
                    var rawText = Inline.plainText(te);
                    cache.inlineTeSig = teSig;
                    cache.inlineDet = Inline.detectFormats(rawText, s, e, cur);
                }
                return !!cache.inlineDet[actionId];
            }
        }

        return false;
    }

    function insertImageBlock(src, alt) {
        if (root.readOnly) return;
        root.clearAllSelections();
        var prevBid = root.activeBlockBid;
        if (prevBid === -1 && root._activeCursorInput) {
            var cursorParent = root._activeCursorInput;
            for (var hop = 0; hop < 16 && cursorParent; hop++) {
                if (cursorParent.blockItemData && cursorParent.blockItemData.bid !== undefined) {
                    prevBid = cursorParent.blockItemData.bid;
                    break;
                }
                cursorParent = cursorParent.parent;
            }
        }
        var prevListSubIdx = -1;
        if (prevBid !== -1) {
            var prevLoader = _getDelegateItemForBid(prevBid);
            if (prevLoader && prevLoader.item && typeof prevLoader.item.activeItemIndex === "number") {
                prevListSubIdx = prevLoader.item.activeItemIndex;
            }
        }
        var prevIdxBeforeConfirm = _findBlockIndex(prevBid);
        root.confirmActiveBlock();

        var imgBid = BlockModel.getNextBid();
        var raw = "![" + (alt || "imagen") + "](" + src + ")";
        var curIdx = _findBlockIndex(prevBid);
        var imgIdx = -1;
        var origSep = "\n\n";
        var trailingListBlock = null;
        var replaceWithImageAt = function(targetIdx) {
            blocksModel.setProperty(targetIdx, "bid", imgBid);
            blocksModel.setProperty(targetIdx, "type", "image");
            blocksModel.setProperty(targetIdx, "raw", raw);
            blocksModel.setProperty(targetIdx, "sep", "\n\n");
            imgIdx = targetIdx;
        };

        // Si el bloque donde estaba el cursor era un párrafo vacío o una lista, reemplazar/dividir en el punto activo
        if (curIdx !== -1 && curIdx < blocksModel.count) {
            var curBlock = blocksModel.get(curIdx);
            if (curBlock && curBlock.type === "paragraph" && (curBlock.raw || "").trim() === "") {
                origSep = curBlock.sep || "\n\n";
                replaceWithImageAt(curIdx);
            } else if (curBlock && curBlock.type === "list") {
                var listItems = LP.parseList(curBlock.raw || "");
                if (listItems.length > 0) {
                    var k = (prevListSubIdx >= 0 && prevListSubIdx < listItems.length)
                            ? prevListSubIdx
                            : (listItems.length - 1);
                    var isEmptyItem = ((listItems[k].text || "").trim() === "");
                    origSep = curBlock.sep || "\n\n";

                    if (listItems.length === 1 && isEmptyItem) {
                        // Viñeta única vacía: reemplazar la lista directamente por la imagen
                        replaceWithImageAt(curIdx);
                    } else if (k === 0 && isEmptyItem) {
                        // Primer ítem vacío con más ítems debajo: insertar imagen arriba y conservar el resto debajo
                        trailingListBlock = {
                            bid: BlockModel.getNextBid(),
                            type: "list",
                            raw: LP.serializeList(listItems.slice(1)),
                            sep: origSep
                        };
                        replaceWithImageAt(curIdx);
                    } else {
                        var keepCount = isEmptyItem ? k : (k + 1);
                        var beforeItems = listItems.slice(0, keepCount);
                        var afterItems = listItems.slice(k + 1);
                        if (beforeItems.length > 0) {
                            blocksModel.setProperty(curIdx, "raw", LP.serializeList(beforeItems));
                            blocksModel.setProperty(curIdx, "sep", "\n\n");
                            imgIdx = curIdx + 1;
                            blocksModel.insert(imgIdx, {
                                bid: imgBid,
                                type: "image",
                                raw: raw,
                                sep: "\n\n"
                            });
                        } else {
                            replaceWithImageAt(curIdx);
                        }
                        if (afterItems.length > 0) {
                            trailingListBlock = {
                                bid: BlockModel.getNextBid(),
                                type: "list",
                                raw: LP.serializeList(afterItems),
                                sep: origSep
                            };
                        }
                    }
                }
            }
        }

        if (imgIdx === -1) {
            if (curIdx === -1 && prevIdxBeforeConfirm !== -1) {
                // El bloque anterior era un párrafo vacío dirty eliminado por confirmActiveBlock()
                imgIdx = Math.min(prevIdxBeforeConfirm, blocksModel.count);
            } else {
                imgIdx = (curIdx !== -1) ? (curIdx + 1) : blocksModel.count;
                if (curIdx !== -1 && curIdx < blocksModel.count) {
                    var prevBlock = blocksModel.get(curIdx);
                    origSep = (prevBlock && prevBlock.sep) ? prevBlock.sep : "\n\n";
                    blocksModel.setProperty(curIdx, "sep", "\n\n");
                }
            }
            blocksModel.insert(imgIdx, {
                bid: imgBid,
                type: "image",
                raw: raw,
                sep: "\n\n"
            });
        }

        // Dejar el cursor de texto en un párrafo vacío debajo de la imagen para seguir escribiendo fluido
        var afterIdx = imgIdx + 1;
        var nextBid = -1;
        if (!trailingListBlock && afterIdx < blocksModel.count) {
            var afterBlock = blocksModel.get(afterIdx);
            if (afterBlock && afterBlock.type === "paragraph" && (afterBlock.raw || "").trim() === "") {
                nextBid = afterBlock.bid;
            }
        }
        if (nextBid === -1) {
            nextBid = BlockModel.getNextBid();
            blocksModel.insert(afterIdx, {
                bid: nextBid,
                type: "paragraph",
                raw: "",
                sep: trailingListBlock ? "\n\n" : origSep
            });
        }
        if (trailingListBlock) {
            blocksModel.insert(afterIdx + 1, trailingListBlock);
        }

        root.activeBlockBid = nextBid;
        root._activeBlockDirty = false;
        root.contentModified();
        _saveSnapshot();
        root.updateFormatState();
        root.safeFocusDelegate(nextBid, 0);
        Qt.callLater(() => {
            if (root && !root._isDestroyed) {
                root.ensureBlockAndRectVisible(nextBid);
            }
        });
    }

    function undo() {
        if (typingSnapshotTimer.running) {
            root._saveSnapshot();
        }
        typingSnapshotTimer.stop();
        debouncedMarkdownTimer.stop();
        if (History.canUndo(root.docHistory)) {
            var prevSnapshot = History.undo(root.docHistory);
            root._historyRevision++;
            if (prevSnapshot !== null) {
                root._applySnapshot(prevSnapshot);
            }
        }
    }

    function redo() {
        typingSnapshotTimer.stop();
        debouncedMarkdownTimer.stop();
        if (History.canRedo(root.docHistory)) {
            var nextSnapshot = History.redo(root.docHistory);
            root._historyRevision++;
            if (nextSnapshot !== null) {
                root._applySnapshot(nextSnapshot);
            }
        }
    }

    function handleLink(link) {
        if (!link) return;
        if (link.startsWith("http://") || link.startsWith("https://") || link.startsWith("mailto:") || link.startsWith("file://")) {
            Quickshell.execDetached(["xdg-open", link]);
            return;
        }

        if (!link.startsWith("#")) {
            var cleanLink = link.replace(/[?#].*$/, "");
            var baseDir = (NotesService.activeNote && NotesService.activeNote.baseFolder) ? NotesService.activeNote.baseFolder : NotesService.notesDir;
            var resolvedFile = ImageProbe.resolveLocal(baseDir, link);
            var hasExplicitFilePattern = link.startsWith("./") || link.startsWith("../") || link.startsWith("/")
                || /\.(pdf|png|jpe?g|webp|gif|svg|txt|md|sh|py|js|ts|rs|qml|json|toml|ya?ml|ini|conf|lock|log|csv|html?|css|xml|zip|tar|gz)$/i.test(cleanLink);
            var existsOnDisk = resolvedFile !== "" && typeof Sys !== "undefined" && typeof Sys.fileExists === "function" && Sys.fileExists(resolvedFile);
            if (hasExplicitFilePattern || existsOnDisk) {
                var targetFile = resolvedFile !== "" ? resolvedFile : (link.startsWith("/") ? cleanLink : (baseDir + "/" + cleanLink));
                Quickshell.execDetached(["xdg-open", targetFile]);
                return;
            }
        }

        var curSlug = NotesService.activeNote ? (NotesService.activeNote.slug || NotesService.activeNote.id || "") : "";
        var parsed = Anchors.parseInternalLink(link, curSlug);
        if (!parsed) return;

        if (parsed.isSameNote) {
            if (parsed.anchor) scrollToAnchor(parsed.anchor);
            return;
        }

        if (parsed.slug) {
            var targetNote = NotesService.getNote(parsed.slug);
            if (targetNote) {
                NotesService.openNote(targetNote);
                if (parsed.anchor) {
                    Qt.callLater(() => {
                        if (!root || root._isDestroyed) return;
                        scrollToAnchor(parsed.anchor);
                    });
                }
            } else {
                console.warn("[BlockEditor] Nota no encontrada para enlace:", link, "slug:", parsed.slug);
                if (root.editorModal && typeof root.editorModal.showToast === "function") {
                    var targetSlug = parsed.slug;
                    root.editorModal.showToast(
                        I18n.t("notes.link.not_found", "Nota no encontrada: ") + targetSlug,
                        I18n.t("notes.create", "Crear"),
                        function() {
                            NotesService.createNote("text", targetSlug);
                        }
                    );
                }
            }
        }
    }

    function scrollToBid(bid) {
        if (bid === -1 || bid === undefined) return;
        var del = _getDelegateItemForBid(bid);
        if (!del) return;

        var targetY = blocksColumn.y + del.y;
        var maxScroll = Math.max(0, contentHeight - height);
        var clampedY = Math.max(0, Math.min(targetY - 10, maxScroll));

        if (scrollAnim && scrollAnim.running) {
            scrollAnim.stop();
        }

        if (Theme.animationsEnabled && !GamemodeService.gamemodeActive) {
            scrollAnim.to = clampedY;
            scrollAnim.duration = Math.min(520, Math.max(220, 180 + Math.abs(contentY - clampedY) * 0.25));
            scrollAnim.restart();
        } else {
            contentY = clampedY;
            if (blocksModel.count > 35) {
                root._recalcChunkWindow();
            }
        }
    }

    function scrollToAnchor(id) {
        if (!id) return;
        var rawList = [];
        for (var i = 0; i < blocksModel.count; i++) rawList.push(blocksModel.get(i));
        var idx = Anchors.buildAnchorIndex(rawList);
        var target = idx[id.toLowerCase()];
        if (!target) return;
        scrollToBid(target.bid);
    }

    NumberAnimation {
        id: scrollAnim
        target: root
        property: "contentY"
        easing.type: Easing.InOutCubic
        onFinished: {
            if (blocksModel.count > 35) {
                root._recalcChunkWindow();
            }
            if (root._scrollFinishedCallback) {
                var cb = root._scrollFinishedCallback;
                root._scrollFinishedCallback = null;
                cb();
            }
        }
    }

    function focusEnd() {
        if (blocksModel.count === 0) {
            var newB = { bid: BlockModel.getNextBid(), type: "paragraph", raw: "", sep: "\n\n" };
            blocksModel.append(newB);
            root.activeBlockBid = newB.bid;
            root.safeFocusDelegate(newB.bid, 0);
        } else {
            var last = blocksModel.get(blocksModel.count - 1);
            root.requestEditBlock(last.bid);
        }
    }

    function _findBlockIndex(bid) {
        if (bid === undefined || bid === -1) return -1;
        for (var i = 0; i < blocksModel.count; i++) {
            var b = blocksModel.get(i);
            if (b && b.bid === bid) return i;
        }
        return -1;
    }

    function _saveSnapshot() {
        typingSnapshotTimer.stop();
        var cur = root.getMarkdown();
        var cursorPos = 0;
        var selStart = -1;
        var selEnd = -1;
        var textEdit = _getTextEditForBid(root.activeBlockBid);
        if (textEdit) {
            cursorPos = textEdit.cursorPosition;
            selStart = textEdit.selectionStart;
            selEnd = textEdit.selectionEnd;
        }
        var activeIdx = _findBlockIndex(root.activeBlockBid);
        var subIdx = -1;
        var cRow = -1;
        var cCol = -1;
        var ldr = root._getDelegateItemForBid(root.activeBlockBid);
        var item = ldr ? ldr.item : null;
        if (item) {
            if (typeof item.activeItemIndex === "number") subIdx = item.activeItemIndex;
            if (typeof item.focusedRow === "number") cRow = item.focusedRow;
            if (typeof item.focusedCol === "number") cCol = item.focusedCol;
        }
        var state = {
            md: cur,
            activeBid: root.activeBlockBid,
            activeIndex: activeIdx,
            cursorPos: cursorPos,
            selStart: selStart,
            selEnd: selEnd,
            subIndex: subIdx,
            cellRow: cRow,
            cellCol: cCol,
            contentY: root.contentY
        };
        History.pushState(root.docHistory, state);
        root._historyRevision++;
        root._internalChange = true;
        root.markdownEdited(cur);
        root._internalChange = false;
    }

    function _syncLoadedDelegates() {
        for (var i = 0; i < blocksRepeater.count; i++) {
            var ldr = blocksRepeater.itemAt(i);
            if (!ldr || !ldr.item) continue;
            if (typeof ldr.item.syncFromModel === "function") {
                ldr.item.syncFromModel();
            } else if (typeof ldr.item._reloadFromRaw === "function") {
                ldr.item._reloadFromRaw();
            } else if (typeof ldr.item._syncFromRaw === "function") {
                ldr.item._syncFromRaw();
            } else if (typeof ldr.item._syncTextFromModel === "function") {
                ldr.item._syncTextFromModel();
            }
        }
    }

    function _findOwnerForTextEdit(targetEdit) {
        if (!targetEdit) return null;
        var ownerBlock = null;
        var ownerItemIdx = -1;
        var p = targetEdit;
        for (var hop = 0; hop < 14 && p; hop++) {
            if (ownerItemIdx === -1 && typeof p.index === "number" && typeof p.rawPrefixLen === "function") {
                ownerItemIdx = p.index;
            }
            if (p.blockData && typeof p.blockData.bid === "number") {
                ownerBlock = p;
                break;
            }
            p = p.parent;
        }
        if (!ownerBlock || !ownerBlock.blockData) return null;
        return { block: ownerBlock, itemIdx: ownerItemIdx, bid: ownerBlock.blockData.bid };
    }

    function activateTargetForEdit(targetEdit) {
        if (!targetEdit || root.readOnly) return false;
        if (!targetEdit.readOnly) return true;
        var owner = _findOwnerForTextEdit(targetEdit);
        if (!owner) return false;
        var cPos = (typeof targetEdit.cursorPosition === "number") ? targetEdit.cursorPosition : 0;
        var sStart = targetEdit.selectionStart;
        var sEnd = targetEdit.selectionEnd;
        if (owner.block.blockData.type === "list" && owner.itemIdx >= 0 && typeof owner.block.activeItemIndex === "number") {
            owner.block.activeItemIndex = owner.itemIdx;
        }
        root.activeBlockBid = owner.bid;
        if (!targetEdit.readOnly) {
            targetEdit.forceActiveFocus();
            if (sStart !== sEnd) {
                targetEdit.select(sStart, sEnd);
            } else {
                targetEdit.cursorPosition = Math.max(0, Math.min(targetEdit.length, cPos));
            }
            return true;
        }
        return false;
    }

    function commitTargetSelectionEdit(targetEdit, isCut) {
        if (!targetEdit || root.readOnly) return false;
        var s = targetEdit.selectionStart;
        var e = targetEdit.selectionEnd;
        if (s === e) return false;
        if (isCut) {
            clipboardCut(targetEdit);
        } else {
            deleteSelection("", targetEdit);
        }
        return true;
    }

    function _applySnapshot(snapshot) {
        if (!snapshot) return;
        typingSnapshotTimer.stop();
        debouncedMarkdownTimer.stop();
        root.clearBlockSelection();
        root._activeBlockDirty = false;
        root._applyingHistory = true;
        var targetMd = (typeof snapshot === "object" && snapshot !== null) ? (snapshot.md || "") : snapshot;
        try {
            var res = BlockModel.splitBlocks(targetMd);
            root.documentLead = res.lead;

            var newBlocks = res.blocks;
            if (newBlocks.length === 0) {
                newBlocks.push({
                    bid: BlockModel.getNextBid(),
                    type: "paragraph",
                    raw: "",
                    sep: "\n\n"
                });
            }

            var commonLen = Math.min(blocksModel.count, newBlocks.length);
            for (var i = 0; i < commonLen; i++) {
                var cur = blocksModel.get(i);
                var nb = newBlocks[i];
                if (cur.raw !== nb.raw) blocksModel.setProperty(i, "raw", nb.raw);
                if (cur.sep !== nb.sep) blocksModel.setProperty(i, "sep", nb.sep);
                if (cur.type !== nb.type) blocksModel.setProperty(i, "type", nb.type);
                nb.bid = cur.bid;
            }

            if (blocksModel.count > newBlocks.length) {
                while (blocksModel.count > newBlocks.length) {
                    blocksModel.remove(blocksModel.count - 1);
                }
            } else if (newBlocks.length > blocksModel.count) {
                blocksModel.append(newBlocks.slice(blocksModel.count));
            }

            root._syncLoadedDelegates();

            if (typeof snapshot === "object" && snapshot !== null) {
                if (snapshot.contentY !== undefined) {
                    root.contentY = snapshot.contentY;
                }
                var targetBid = -1;
                if (snapshot.activeIndex !== undefined && snapshot.activeIndex >= 0 && snapshot.activeIndex < blocksModel.count) {
                    targetBid = blocksModel.get(snapshot.activeIndex).bid;
                } else if (snapshot.activeBid !== undefined && snapshot.activeBid !== -1) {
                    var foundIdx = _findBlockIndex(snapshot.activeBid);
                    if (foundIdx !== -1) {
                        targetBid = snapshot.activeBid;
                    }
                }
                if (targetBid !== -1) {
                    root.activeBlockBid = targetBid;
                    root.safeFocusDelegate(targetBid, snapshot.cursorPos, function(item2) {
                        if (!root || root._isDestroyed || !item2) return;
                        if (typeof snapshot.cellRow === "number" && typeof snapshot.cellCol === "number" && typeof item2.focusCell === "function" && snapshot.cellCol >= 0) {
                            item2.focusCell(snapshot.cellRow, snapshot.cellCol, snapshot.cursorPos);
                        } else if (typeof snapshot.subIndex === "number" && snapshot.subIndex >= 0 && typeof item2.focusItemAt === "function") {
                            item2.focusItemAt(snapshot.subIndex, snapshot.cursorPos);
                        }
                        if (typeof snapshot.selStart === "number" && typeof snapshot.selEnd === "number" && snapshot.selStart !== snapshot.selEnd && snapshot.selStart >= 0) {
                            var te2 = root._getTextEditForBid(targetBid);
                            if (te2) {
                                var s2 = Math.min(te2.length, snapshot.selStart);
                                var e2 = Math.min(te2.length, snapshot.selEnd);
                                if (snapshot.cursorPos === snapshot.selStart) {
                                    te2.select(e2, s2);
                                } else {
                                    te2.select(s2, e2);
                                }
                            }
                        }
                    });
                } else {
                    root.activeBlockBid = -1;
                }
            } else {
                root.activeBlockBid = -1;
            }
        } finally {
            root._applyingHistory = false;
        }

        root._internalChange = true;
        root.markdownEdited(targetMd);
        root._internalChange = false;
    }

    function _getDelegateItemForBid(bid) {
        var idx = _findBlockIndex(bid);
        if (idx !== -1 && idx < blocksRepeater.count) {
            var cand = blocksRepeater.itemAt(idx);
            if (cand && cand.blockItemData && cand.blockItemData.bid === bid) {
                return cand;
            }
        }
        for (var i = 0; i < blocksRepeater.count; i++) {
            var loader = blocksRepeater.itemAt(i);
            if (loader && loader.blockItemData && loader.blockItemData.bid === bid) {
                return loader;
            }
        }
        return null;
    }

    function _focusDelegateForBid(bid, cursorPos) {
        if (!root || root._isDestroyed) return;
        var attempts = 0;
        var attemptFocus = function() {
            if (!root || root._isDestroyed) return;
            var loader = _getDelegateItemForBid(bid);
            if (!loader || !loader.item || loader.status !== Loader.Ready || typeof loader.item.focusInput !== "function") {
                attempts++;
                if (attempts < 25) {
                    Qt.callLater(attemptFocus);
                }
                return;
            }
            if (!root._isDestroyed && loader.item && typeof loader.item.focusInput === "function") {
                loader.item.focusInput(cursorPos);
                var cb = root._pendingPostFocusCallback;
                root._pendingPostFocusCallback = null;
                if (typeof cb === "function") {
                    cb(loader.item);
                }
                root._suppressFocusReturnScroll = false;
                root._allowCursorRectScroll = true;
                root.scheduleEnsureCursorVisible(true);
            }
        };
        attemptFocus();
    }

    // ── Renderizado en columna virtualizada por chunks ────────────────────────
    Column {
        id: blocksColumn
        readonly property real pageMaxWidth: EditorMetrics.pageWidth
        readonly property real naturalPageW: Math.min(root.width - 24, pageMaxWidth)
        readonly property real pageW: (root.freezeLayout && root._frozenColumnWidth > 0) ? root._frozenColumnWidth : naturalPageW
        width: pageW
        x: Math.round((root.width - pageW) / 2)
        y: 12
        spacing: 6

        Repeater {
            id: blocksRepeater
            model: blocksModel

            delegate: Loader {
                id: blockLoader
                width: blocksColumn.width
                z: blockIsEditing ? 40 : 0

                readonly property var blockItemData: model
                readonly property bool blockIsEditing: root.activeBlockBid === model.bid
                readonly property bool isSelected: !!(root.selectedBids && root.selectedBids[model.bid] === true)
                readonly property bool isSearchTarget: root.activeMatchBid === model.bid
                readonly property bool isFoldedHidden: !!(root.hiddenBlockBids && root.hiddenBlockBids[model.bid] === true)
                visible: !isFoldedHidden

                // Intersección con la ventana visible por rango atómico (evita binding loops)
                readonly property bool inViewportChunk: (blocksModel.count <= 35) || (index >= root.visibleChunk.x && index <= root.visibleChunk.y)

                property bool isLoaded: false
                readonly property bool mustBeActive: inViewportChunk || blockIsEditing || isSelected || isSearchTarget
                active: !isFoldedHidden && (isLoaded || mustBeActive)

                onMustBeActiveChanged: {
                    if (mustBeActive && (blocksModel.count <= 150 || model.type === "image")) {
                        isLoaded = true;
                    }
                }

                height: {
                    if (isFoldedHidden) return 0;
                    if (item && item.implicitHeight > 0) {
                        if (model.type === "image" && item.isLayoutReady === false) {
                            var cachedImg = root._measuredHeights ? root._measuredHeights[model.bid] : 0;
                            if (cachedImg && cachedImg > 0) return cachedImg;
                        }
                        return item.implicitHeight;
                    }
                    var cached = root._measuredHeights ? root._measuredHeights[model.bid] : 0;
                    if (cached && cached > 0) return cached;
                    return BlockModel.estimateBlockHeight(model.type, model.raw, blocksColumn.width);
                }

                property real _liveHeight: (item && item.implicitHeight > 0) ? item.implicitHeight : 0
                on_LiveHeightChanged: {
                    if (_liveHeight > 0 && root._measuredHeights) {
                        if (model.type === "image" && item && item.isLayoutReady === false) {
                            return;
                        }
                        root._measuredHeights[model.bid] = _liveHeight;
                    }
                }

                // Scroll Anchoring: Si la altura cambia en un bloque estrictamente superior al viewport,
                // compensar root.contentY para que los elementos en pantalla no salten ni se desplacen.
                property real _lastReportedHeight: 0
                Component.onCompleted: {
                    _lastReportedHeight = height;
                }
                onHeightChanged: {
                    if (!root._loadingDocument && root.contentY > 0 && _lastReportedHeight > 0 && height > 0) {
                        var delta = height - _lastReportedHeight;
                        if (delta !== 0) {
                            var blockTopInFlickable = blocksColumn.y + y;
                            if (blockTopInFlickable + _lastReportedHeight <= root.contentY) {
                                root.compensateScroll(delta);
                            }
                        }
                    }
                    _lastReportedHeight = height;
                }

                onLoaded: {
                    if (blockIsEditing && item && typeof item.focusInput === "function") {
                        item.focusInput();
                    }
                }

                sourceComponent: {
                    switch (model.type) {
                        case "heading": return headingComp;
                        case "paragraph": return paragraphComp;
                        case "list": return listComp;
                        case "table": return tableComp;
                        case "image": return imageComp;
                        case "quote": return quoteComp;
                        case "hr": return hrComp;
                        case "code": return codeComp;
                        case "mermaid": return mermaidComp;
                        case "math": return mathComp;
                        case "html": return htmlComp;
                        default: return rawComp;
                    }
                }

                Binding {
                    target: blockLoader.item
                    property: "blockData"
                    value: blockLoader.blockItemData
                    when: blockLoader.status === Loader.Ready
                }

                Binding {
                    target: blockLoader.item
                    property: "isEditing"
                    value: blockLoader.blockIsEditing
                    when: blockLoader.status === Loader.Ready
                }

                Binding {
                    target: blockLoader.item
                    property: "editor"
                    value: root
                    when: blockLoader.status === Loader.Ready
                }

                Binding {
                    target: blockLoader.item
                    property: "isSelected"
                    value: blockLoader.isSelected
                    when: blockLoader.status === Loader.Ready
                }

                Binding {
                    target: blockLoader.item
                    property: "inViewportChunk"
                    value: blockLoader.inViewportChunk
                    when: blockLoader.status === Loader.Ready
                    restoreMode: Binding.RestoreNone
                }
            }
        }
    }

    // Overlay único compartido para moveLinePill / moveLineProximityZone (1 instancia en lugar de N)
    Loader {
        id: moveLineOverlayLoader
        x: blocksColumn.x
        y: blocksColumn.y
        width: blocksColumn.width
        height: blocksColumn.height
        z: 80
        active: !root.readOnly && root.activeBlockBid !== -1
        sourceComponent: moveLineOverlayComp
    }

    Component {
        id: moveLineOverlayComp
        Item {
            id: overlayHost
            readonly property int activeIdx: root._findBlockIndex(root.activeBlockBid)
            readonly property var activeLoader: (activeIdx >= 0 && activeIdx < blocksRepeater.count) ? blocksRepeater.itemAt(activeIdx) : null
            readonly property bool activeHidden: activeLoader ? Boolean(activeLoader.isFoldedHidden) : true
            visible: activeLoader !== null && !activeHidden

            Item {
                id: activeFrame
                width: overlayHost.width
                y: overlayHost.activeLoader ? overlayHost.activeLoader.y : 0
                height: overlayHost.activeLoader ? overlayHost.activeLoader.height : 0

                // Zona de proximidad derecha para mostrar moveLinePill solo cuando el cursor del mouse se acerca
                Item {
                    id: moveLineProximityZone
                    visible: !root.readOnly && overlayHost.visible && (moveLinePill.canMoveUp || moveLinePill.canMoveDown)
                    anchors.right: parent.right
                    y: Math.max(0, Math.min(Math.max(0, parent.height - height), moveLinePill.y - 24))
                    width: Math.max(88, moveLinePill.btnSize * 4.5)
                    height: Math.max(80, moveLinePill.height + 48)
                    z: 79

                    HoverHandler {
                        id: moveLineProximityHover
                        acceptedDevices: PointerDevice.Mouse
                        enabled: moveLineProximityZone.visible
                        property bool _wasHovered: false
                        onHoveredChanged: {
                            if (_wasHovered && !hovered) {
                                moveLineGraceTimer.restart();
                            }
                            _wasHovered = hovered;
                        }
                    }

                    Timer {
                        id: moveLineGraceTimer
                        interval: 180
                        repeat: false
                    }
                }

                // Botones flotantes ↑/↓ transparentes sobre el extremo derecho de la línea/bloque activo (escalables con zoom)
                // Se ocultan suavemente cuando el cursor está lejos para no tapar la lectura del texto.
                Item {
                    id: moveLinePill
                    readonly property var activeItem: (overlayHost.activeLoader && overlayHost.activeLoader.item) ? overlayHost.activeLoader.item : null
                    readonly property bool itemCanMoveUp: (activeItem && activeItem.canMoveLineUp === true)
                    readonly property bool itemCanMoveDown: (activeItem && activeItem.canMoveLineDown === true)
                    readonly property bool canMoveUp: overlayHost.activeIdx > 0 || itemCanMoveUp
                    readonly property bool canMoveDown: (overlayHost.activeIdx >= 0 && overlayHost.activeIdx < blocksModel.count - 1) || itemCanMoveDown
                    readonly property real activeLineOffsetY: (activeItem && typeof activeItem.activeLineY === "number")
                        ? activeItem.activeLineY : 0
                    readonly property real zScale: (typeof EditorMetrics !== "undefined" && EditorMetrics.zoom) ? EditorMetrics.zoom : 1.0
                    readonly property int btnSize: Math.max(14, Math.min(36, Math.round(18 * zScale)))
                    readonly property int iconSize: Math.max(10, Math.min(26, Math.round(13 * zScale)))
                    readonly property int btnRadius: Math.max(4, Math.round(5 * zScale))
                    readonly property int btnSpacing: Math.max(2, Math.round(2 * zScale))
                    readonly property bool isNearCursor: moveLineProximityHover.hovered || upBlkMa.containsMouse || downBlkMa.containsMouse || moveLineGraceTimer.running

                    opacity: isNearCursor ? 1.0 : 0.0
                    visible: !root.readOnly && overlayHost.visible && (canMoveUp || canMoveDown) && opacity > 0.01
                    anchors.right: parent.right
                    anchors.rightMargin: 4
                    y: Math.max(0, Math.min(Math.max(0, parent.height - height), activeLineOffsetY))
                    width: btnSize
                    height: btnSize * 2 + btnSpacing
                    z: 80

                    Behavior on opacity {
                        enabled: Theme.animationsEnabled && !GamemodeService.gamemodeActive
                        NumberAnimation { duration: 150; easing.type: Easing.OutCubic }
                    }

                    Column {
                        anchors.centerIn: parent
                        spacing: moveLinePill.btnSpacing

                        ClippingRectangle {
                            id: upMoveBtn
                            width: moveLinePill.btnSize
                            height: moveLinePill.btnSize
                            radius: moveLinePill.btnRadius
                            opacity: moveLinePill.canMoveUp ? 1.0 : 0.32
                            color: "transparent"

                            Item {
                                id: upBlurClip
                                anchors.fill: parent
                                visible: !GamemodeService.gamemodeActive && moveLinePill.activeItem !== null && moveLinePill.activeItem.width > 0 && moveLinePill.activeItem.height > 0
                                readonly property real bx: moveLinePill.x + upMoveBtn.x
                                readonly property real by: moveLinePill.y + upMoveBtn.y
                                readonly property real sx: Math.max(0, Math.round(bx - 18))
                                readonly property real sy: Math.max(0, Math.round(by - 18))
                                readonly property real sw: Math.max(1, Math.round(Math.min(moveLinePill.activeItem ? moveLinePill.activeItem.width : 1, bx + upMoveBtn.width + 18) - sx))
                                readonly property real sh: Math.max(1, Math.round(Math.min(moveLinePill.activeItem ? moveLinePill.activeItem.height : 1, by + upMoveBtn.height + 18) - sy))
                                ShaderEffectSource {
                                    x: upBlurClip.sx - upBlurClip.bx
                                    y: upBlurClip.sy - upBlurClip.by
                                    width: upBlurClip.sw
                                    height: upBlurClip.sh
                                    sourceItem: moveLinePill.activeItem
                                    sourceRect: Qt.rect(upBlurClip.sx, upBlurClip.sy, upBlurClip.sw, upBlurClip.sh)
                                    live: moveLinePill.visible && !GamemodeService.gamemodeActive
                                    hideSource: false
                                    layer.enabled: upBlurClip.visible
                                    layer.smooth: true
                                    layer.effect: MultiEffect {
                                        autoPaddingEnabled: false
                                        blurEnabled: !GamemodeService.gamemodeActive
                                        blur: 1.0
                                        blurMax: 64
                                        saturation: 0.15
                                    }
                                }
                            }

                            Rectangle {
                                anchors.fill: parent
                                radius: moveLinePill.btnRadius
                                color: (moveLinePill.canMoveUp && upBlkMa.containsMouse)
                                    ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.32)
                                    : Qt.rgba(Theme.surface.r, Theme.surface.g, Theme.surface.b, GamemodeService.gamemodeActive ? 0.96 : 0.76)
                                border.color: (moveLinePill.canMoveUp && upBlkMa.containsMouse)
                                    ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.55)
                                    : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.10)
                                border.width: 1
                            }

                            Image {
                                anchors.centerIn: parent
                                width: moveLinePill.iconSize
                                height: moveLinePill.iconSize
                                source: Theme.iconsPath + "chevron-down.svg"
                                sourceSize: Qt.size(moveLinePill.iconSize, moveLinePill.iconSize)
                                rotation: 180
                                layer.enabled: visible && !GamemodeService.gamemodeActive
                                layer.effect: MultiEffect {
                                    colorization: 1.0
                                    colorizationColor: (moveLinePill.canMoveUp && upBlkMa.containsMouse) ? Theme.accent : Theme.muted
                                }
                            }
                            MouseArea {
                                id: upBlkMa
                                anchors.fill: parent
                                enabled: moveLinePill.canMoveUp
                                hoverEnabled: true
                                cursorShape: moveLinePill.canMoveUp ? Qt.PointingHandCursor : Qt.ArrowCursor
                                onClicked: root.moveBlock(root.activeBlockBid, -1)
                            }
                        }

                        ClippingRectangle {
                            id: downMoveBtn
                            width: moveLinePill.btnSize
                            height: moveLinePill.btnSize
                            radius: moveLinePill.btnRadius
                            opacity: moveLinePill.canMoveDown ? 1.0 : 0.32
                            color: "transparent"

                            Item {
                                id: downBlurClip
                                anchors.fill: parent
                                visible: !GamemodeService.gamemodeActive && moveLinePill.activeItem !== null && moveLinePill.activeItem.width > 0 && moveLinePill.activeItem.height > 0
                                readonly property real bx: moveLinePill.x + downMoveBtn.x
                                readonly property real by: moveLinePill.y + downMoveBtn.y
                                readonly property real sx: Math.max(0, Math.round(bx - 18))
                                readonly property real sy: Math.max(0, Math.round(by - 18))
                                readonly property real sw: Math.max(1, Math.round(Math.min(moveLinePill.activeItem ? moveLinePill.activeItem.width : 1, bx + downMoveBtn.width + 18) - sx))
                                readonly property real sh: Math.max(1, Math.round(Math.min(moveLinePill.activeItem ? moveLinePill.activeItem.height : 1, by + downMoveBtn.height + 18) - sy))
                                ShaderEffectSource {
                                    x: downBlurClip.sx - downBlurClip.bx
                                    y: downBlurClip.sy - downBlurClip.by
                                    width: downBlurClip.sw
                                    height: downBlurClip.sh
                                    sourceItem: moveLinePill.activeItem
                                    sourceRect: Qt.rect(downBlurClip.sx, downBlurClip.sy, downBlurClip.sw, downBlurClip.sh)
                                    live: moveLinePill.visible && !GamemodeService.gamemodeActive
                                    hideSource: false
                                    layer.enabled: downBlurClip.visible
                                    layer.smooth: true
                                    layer.effect: MultiEffect {
                                        autoPaddingEnabled: false
                                        blurEnabled: !GamemodeService.gamemodeActive
                                        blur: 1.0
                                        blurMax: 64
                                        saturation: 0.15
                                    }
                                }
                            }

                            Rectangle {
                                anchors.fill: parent
                                radius: moveLinePill.btnRadius
                                color: (moveLinePill.canMoveDown && downBlkMa.containsMouse)
                                    ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.32)
                                    : Qt.rgba(Theme.surface.r, Theme.surface.g, Theme.surface.b, GamemodeService.gamemodeActive ? 0.96 : 0.76)
                                border.color: (moveLinePill.canMoveDown && downBlkMa.containsMouse)
                                    ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.55)
                                    : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.10)
                                border.width: 1
                            }

                            Image {
                                anchors.centerIn: parent
                                width: moveLinePill.iconSize
                                height: moveLinePill.iconSize
                                source: Theme.iconsPath + "chevron-down.svg"
                                sourceSize: Qt.size(moveLinePill.iconSize, moveLinePill.iconSize)
                                layer.enabled: visible && !GamemodeService.gamemodeActive
                                layer.effect: MultiEffect {
                                    colorization: 1.0
                                    colorizationColor: (moveLinePill.canMoveDown && downBlkMa.containsMouse) ? Theme.accent : Theme.muted
                                }
                            }
                            MouseArea {
                                id: downBlkMa
                                anchors.fill: parent
                                enabled: moveLinePill.canMoveDown
                                hoverEnabled: true
                                cursorShape: moveLinePill.canMoveDown ? Qt.PointingHandCursor : Qt.ArrowCursor
                                onClicked: root.moveBlock(root.activeBlockBid, 1)
                            }
                        }
                    }
                }
            }
        }
    }

    Component { id: paragraphComp; BlockParagraph {} }
    Component { id: headingComp; BlockHeading {} }
    Component { id: listComp; BlockList {} }
    Component { id: tableComp; BlockTable {} }
    Component { id: imageComp; BlockImage {} }
    Component { id: quoteComp; BlockQuote {} }
    Component { id: hrComp; BlockHr {} }
    Component { id: codeComp; BlockCode {} }
    Component { id: mermaidComp; BlockMermaid {} }
    Component { id: mathComp; BlockMath {} }
    Component { id: htmlComp; BlockHtml {} }
    Component { id: rawComp; BlockRaw {} }

    function _findBlockNearY(y) {
        if (blocksModel.count === 0) return -1;
        var relY = y - blocksColumn.y;
        var bestBid = -1;
        var minDiff = 999999;
        for (var i = 0; i < blocksRepeater.count; i++) {
            var loader = blocksRepeater.itemAt(i);
            if (loader) {
                var lTop = loader.y;
                var lBottom = loader.y + loader.height;
                if (relY >= lTop && relY <= lBottom) {
                    return blocksModel.get(i).bid;
                }
                var diff = Math.min(Math.abs(relY - lTop), Math.abs(relY - lBottom));
                if (diff < minDiff) {
                    minDiff = diff;
                    bestBid = blocksModel.get(i).bid;
                }
            }
        }
        return bestBid !== -1 ? bestBid : blocksModel.get(blocksModel.count - 1).bid;
    }

    function _focusFromEmptyArea(cx, cy) {
        if (blocksModel.count === 0) { root.focusEnd(); return; }

        var lastIdx = blocksModel.count - 1;
        var last = blocksModel.get(lastIdx);
        var lastLoader = blocksRepeater.itemAt(lastIdx);
        var belowLast = lastLoader && cy > (blocksColumn.y + lastLoader.y + lastLoader.height);

        if (belowLast) {
            // Click debajo de todo el contenido
            var needsNewParagraph = (last.type === "table" || last.type === "code" || last.type === "image"
                                  || last.type === "hr"    || last.type === "html" || last.type === "raw"
                                  || last.type === "mermaid" || last.type === "math");
            if (needsNewParagraph) root.insertParagraphAfter(last.bid);
            else root.requestEditBlock(last.bid, -1);
            return;
        }

        // Click en un margen lateral o entre bloques: cursor en la línea más cercana del bloque más cercano
        var bid = root._findBlockNearY(cy);
        var idx = root._findBlockIndex(bid);
        var loader = (idx !== -1) ? blocksRepeater.itemAt(idx) : null;
        if (loader) {
            var bType = blocksModel.get(idx).type;
            if (bType === "table" || bType === "image" || bType === "hr" || bType === "mermaid" || bType === "math") {
                root.requestEditBlock(bid);
            } else {
                var lx = Math.max(0, Math.min(loader.width - 1, cx - blocksColumn.x));
                var ly = Math.max(0, Math.min(loader.height - 1, cy - blocksColumn.y - loader.y));
                root.requestEditBlock(bid, { x: lx, y: ly });
            }
        } else {
            root.requestEditBlock(bid);
        }
    }

    // Activación y selección desde cualquier área vacía o márgenes del lienzo
    MouseArea {
        id: emptyAreaMa
        anchors.fill: parent
        z: -1
        cursorShape: Qt.IBeamCursor

        property bool selecting: false
        property real startY: 0
        property real lastMouseY: 0
        preventStealing: selecting

        onPressed: (mouse) => {
            root.clearAllSelections();
            root.clearBlockSelection();
            startY = mouse.y;
            lastMouseY = mouse.y;
            var anchor = root._findBlockAndCharNear(mouse.x, mouse.y);
            root.selAnchorBid = anchor.bid;
            root.selAnchorPos = anchor.pos;
            selecting = false;
        }

        onPositionChanged: (mouse) => {
            lastMouseY = mouse.y;
            if (!(mouse.buttons & Qt.LeftButton)) return;
            if (!selecting && Math.abs(mouse.y - startY) < 4) return;
            if (!selecting) {
                selecting = true;
                if (!root.readOnly) {
                    root.confirmActiveBlock();
                } else {
                    root.activeBlockBid = -1;
                }
                root.forceActiveFocus();
                root.interactive = false;
            }
            root.handleCrossBlockDrag(root.selAnchorBid, mouse.y, mouse.x);
        }

        onReleased: (mouse) => {
            root.interactive = true;
            if (!selecting) {
                root.endLocalSelectionDrag();
                if (!root.readOnly) {
                    root._focusFromEmptyArea(mouse.x, mouse.y);
                }
            } else {
                root.endCrossBlockDrag();
            }
            selecting = false;
        }

        onCanceled: {
            root.interactive = true;
            selecting = false;
            root.endCrossBlockDrag();
        }
    }
}
