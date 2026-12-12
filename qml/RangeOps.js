.pragma library

// RangeOps.js — Fuente única de verdad (SSOT) para coordenadas display<->raw,
// expansión de bloques atómicos, extracción (texto plano y Markdown) y reemplazo
// multilínea/multi-ítem sobre arrays de bloques [{ bid, type, raw, sep }].
// Nota: sin `.import` para mantener compatibilidad con tests/run.js (Node vm).

var _BlockModel = null;
var _ListParser = null;
var _Selection = null;

function setDeps(deps) {
    if (!deps) return;
    if (deps.BlockModel) _BlockModel = deps.BlockModel;
    if (deps.ListParser) _ListParser = deps.ListParser;
    if (deps.Selection) _Selection = deps.Selection;
}

var ATOMIC_TYPES = {
    table: true,
    code: true,
    html: true,
    mermaid: true,
    math: true,
    image: true,
    hr: true
};

function isAtomicType(type) {
    return !!ATOMIC_TYPES[type || ""];
}

function _headingPrefixLen(raw) {
    if (!raw || typeof raw !== "string") return 0;
    var m = raw.match(/^[ \t]*#{1,6}[ \t]*/);
    return m ? m[0].length : 0;
}

function _isCalloutHeaderLine(line) {
    if (!line || typeof line !== "string") return false;
    return /^[ \t]*>[ \t]*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]([+-])?([ \t]+.*)?$/i.test(line);
}

function _quoteSpans(raw, readOnlyCalloutHeaderSkip) {
    var text = (typeof raw === "string") ? raw : "";
    var lines = text.split("\n");
    var spans = [];
    var rawOff = 0;
    var dispOff = 0;
    var isCallout = lines.length > 0 && _isCalloutHeaderLine(lines[0]);

    for (var i = 0; i < lines.length; i++) {
        var line = lines[i];
        var rawStart = rawOff;
        var rawEnd = rawStart + line.length;
        if (i === 0 && isCallout && readOnlyCalloutHeaderSkip) {
            rawOff = rawEnd + (i < lines.length - 1 ? 1 : 0);
            continue;
        }
        var m = line.match(/^([ \t]*>[ \t]?)/);
        var pLen = m ? m[1].length : 0;
        var dispLen = line.length - pLen;
        spans.push({
            lineIdx: i,
            rawStart: rawStart,
            textStart: rawStart + pLen,
            rawEnd: rawEnd,
            dispStart: dispOff,
            dispLen: dispLen,
            linePrefix: line.substring(0, pLen)
        });
        dispOff += dispLen + (i < lines.length - 1 ? 1 : 0);
        rawOff = rawEnd + (i < lines.length - 1 ? 1 : 0);
    }
    return spans;
}

// Calcula los spans exactos display <-> raw para cada ítem de un bloque "list",
// reflejando exactamente ListParser.parseList + BlockList (getCharPosAt/getTextLength).
function listItemSpans(raw) {
    var text = (typeof raw === "string") ? raw : "";
    var lines = text.split("\n");
    var spans = [];
    var rawOff = 0;

    for (var i = 0; i < lines.length; i++) {
        var line = lines[i];
        var lineStart = rawOff;
        var lineEnd = lineStart + line.length;
        var pLen = -1;
        var bodyLen = 0;

        var taskMatch = line.match(/^([ \t]*)([-*+]|\d+[.)])[ \t]*\[([ xX]?)\][ \t]*(.*)$/);
        if (taskMatch) {
            bodyLen = (taskMatch[4] || "").length;
            pLen = line.length - bodyLen;
        } else {
            var bulletMatch = line.match(/^([ \t]*)([-*+]|\d+[.)])([ \t]+)(.*)$/);
            if (bulletMatch) {
                bodyLen = (bulletMatch[4] || "").length;
                pLen = line.length - bodyLen;
            }
        }

        if (pLen >= 0) {
            spans.push({
                itemIdx: spans.length,
                rawStart: lineStart,
                textStart: lineStart + pLen,
                rawEnd: lineEnd,
                dispStart: 0,
                dispLen: bodyLen,
                linePrefix: line.substring(0, pLen)
            });
        } else if (spans.length > 0) {
            var prev = spans[spans.length - 1];
            prev.rawEnd = lineEnd;
            prev.dispLen += 1 + line.length;
        } else {
            spans.push({
                itemIdx: 0,
                rawStart: lineStart,
                textStart: lineStart,
                rawEnd: lineEnd,
                dispStart: 0,
                dispLen: line.length,
                linePrefix: ""
            });
        }
        rawOff = lineEnd + (i < lines.length - 1 ? 1 : 0);
    }

    var dispOff = 0;
    for (var k = 0; k < spans.length; k++) {
        spans[k].dispStart = dispOff;
        dispOff += spans[k].dispLen + (k < spans.length - 1 ? 1 : 0);
    }
    return spans;
}

function getDisplayLength(block, opts) {
    if (!block) return 0;
    var raw = (typeof block.raw === "string") ? block.raw : "";
    var type = block.type || "paragraph";

    if (type === "heading") {
        return Math.max(0, raw.length - _headingPrefixLen(raw));
    }
    if (type === "list") {
        var spans = listItemSpans(raw);
        if (spans.length === 0) return 0;
        var last = spans[spans.length - 1];
        return last.dispStart + last.dispLen;
    }
    if (type === "quote") {
        var roCallout = !!(opts && opts.readOnly);
        var qSpans = _quoteSpans(raw, roCallout);
        if (qSpans.length === 0) return 0;
        var qLast = qSpans[qSpans.length - 1];
        return qLast.dispStart + qLast.dispLen;
    }
    return raw.length;
}

function rawPosFromDisplay(block, dPos, opts) {
    if (!block) return 0;
    var raw = (typeof block.raw === "string") ? block.raw : "";
    var type = block.type || "paragraph";
    var want = Math.max(0, typeof dPos === "number" ? dPos : 0);

    if (type === "heading") {
        return Math.min(raw.length, _headingPrefixLen(raw) + want);
    }
    if (type === "list") {
        var spans = listItemSpans(raw);
        if (spans.length === 0) return 0;
        for (var i = 0; i < spans.length; i++) {
            var sp = spans[i];
            if (want <= sp.dispStart + sp.dispLen) {
                var local = Math.max(0, want - sp.dispStart);
                return Math.min(sp.rawEnd, sp.textStart + local);
            }
            if (i + 1 < spans.length && want < spans[i + 1].dispStart) {
                return sp.rawEnd;
            }
        }
        return spans[spans.length - 1].rawEnd;
    }
    if (type === "quote") {
        var roCallout = !!(opts && opts.readOnly);
        var qSpans = _quoteSpans(raw, roCallout);
        if (qSpans.length === 0) return raw.length;
        for (var q = 0; q < qSpans.length; q++) {
            var qs = qSpans[q];
            if (want <= qs.dispStart + qs.dispLen) {
                var qLocal = Math.max(0, want - qs.dispStart);
                return Math.min(qs.rawEnd, qs.textStart + qLocal);
            }
            if (q + 1 < qSpans.length && want < qSpans[q + 1].dispStart) {
                return qs.rawEnd;
            }
        }
        return qSpans[qSpans.length - 1].rawEnd;
    }
    return Math.min(raw.length, want);
}

function displayPosFromRaw(block, rPos, opts) {
    if (!block) return 0;
    var raw = (typeof block.raw === "string") ? block.raw : "";
    var type = block.type || "paragraph";
    var want = Math.max(0, Math.min(raw.length, typeof rPos === "number" ? rPos : 0));

    if (type === "heading") {
        return Math.max(0, want - _headingPrefixLen(raw));
    }
    if (type === "list") {
        var spans = listItemSpans(raw);
        if (spans.length === 0) return 0;
        for (var i = 0; i < spans.length; i++) {
            var sp = spans[i];
            if (want <= sp.rawEnd) {
                if (want < sp.textStart) return sp.dispStart;
                return sp.dispStart + (want - sp.textStart);
            }
        }
        var last = spans[spans.length - 1];
        return last.dispStart + last.dispLen;
    }
    if (type === "quote") {
        var roCallout = !!(opts && opts.readOnly);
        var qSpans = _quoteSpans(raw, roCallout);
        if (qSpans.length === 0) return 0;
        for (var q = 0; q < qSpans.length; q++) {
            var qs = qSpans[q];
            if (want <= qs.rawEnd) {
                if (want < qs.textStart) return qs.dispStart;
                return qs.dispStart + (want - qs.textStart);
            }
        }
        var qLast = qSpans[qSpans.length - 1];
        return qLast.dispStart + qLast.dispLen;
    }
    return want;
}

function _listItemIndexAtDisplay(spans, dPos) {
    if (!spans || spans.length === 0) return -1;
    var want = Math.max(0, dPos || 0);
    for (var i = 0; i < spans.length; i++) {
        var sp = spans[i];
        if (want <= sp.dispStart + sp.dispLen) return i;
        if (i + 1 < spans.length && want < spans[i + 1].dispStart) return i;
    }
    return spans.length - 1;
}

function _findBlockIdx(blocks, bid) {
    if (!Array.isArray(blocks)) return -1;
    for (var i = 0; i < blocks.length; i++) {
        if (blocks[i] && blocks[i].bid === bid) return i;
    }
    return -1;
}

// Normaliza una selección { startBid, startPos, endBid, endPos, wholeBlocks }
// en coords display -> coordenadas raw canónicas y metadatos de límites.
function normalizeRange(blocks, sel, opts) {
    if (!Array.isArray(blocks) || blocks.length === 0 || !sel) return null;

    var startIdx = -1;
    var endIdx = -1;
    var startDisp = 0;
    var endDisp = 0;
    var wholeBlocks = false;

    if (Array.isArray(sel.selectedBids) && sel.selectedBids.length > 0 && (sel.startBid === undefined || sel.startBid === null || sel.startBid < 0)) {
        var bidSet = {};
        for (var bi = 0; bi < sel.selectedBids.length; bi++) bidSet[sel.selectedBids[bi]] = true;
        for (var j = 0; j < blocks.length; j++) {
            if (bidSet[blocks[j].bid]) {
                if (startIdx === -1) startIdx = j;
                endIdx = j;
            }
        }
        if (startIdx === -1) return null;
        startDisp = 0;
        endDisp = getDisplayLength(blocks[endIdx], opts);
        wholeBlocks = true;
    } else {
        var i1 = _findBlockIdx(blocks, sel.startBid);
        var i2 = _findBlockIdx(blocks, sel.endBid);
        if (i1 === -1 || i2 === -1) return null;
        var p1 = Math.max(0, typeof sel.startPos === "number" ? sel.startPos : 0);
        var p2 = Math.max(0, typeof sel.endPos === "number" ? sel.endPos : 0);
        if (i1 < i2) {
            startIdx = i1; endIdx = i2; startDisp = p1; endDisp = p2;
        } else if (i1 > i2) {
            startIdx = i2; endIdx = i1; startDisp = p2; endDisp = p1;
        } else {
            startIdx = i1; endIdx = i1;
            startDisp = Math.min(p1, p2);
            endDisp = Math.max(p1, p2);
        }
        wholeBlocks = !!sel.wholeBlocks;
    }

    var startBlock = blocks[startIdx];
    var endBlock = blocks[endIdx];
    var startMaxDisp = getDisplayLength(startBlock, opts);
    var endMaxDisp = getDisplayLength(endBlock, opts);
    startDisp = Math.max(0, Math.min(startMaxDisp, startDisp));
    endDisp = Math.max(0, Math.min(endMaxDisp, endDisp));

    var rawStart = rawPosFromDisplay(startBlock, startDisp, opts);
    var rawEnd = rawPosFromDisplay(endBlock, endDisp, opts);
    var mdStart = rawStart;
    var mdEnd = rawEnd;

    var isMultiBlock = (startIdx < endIdx);
    var isCrossListItems = false;

    if (!isMultiBlock && startBlock.type === "list") {
        var lSpans = listItemSpans(startBlock.raw || "");
        var li1 = _listItemIndexAtDisplay(lSpans, startDisp);
        var li2 = _listItemIndexAtDisplay(lSpans, endDisp);
        if (li1 !== -1 && li2 !== -1 && li1 < li2) {
            isCrossListItems = true;
            if (startDisp <= lSpans[li1].dispStart) {
                mdStart = lSpans[li1].rawStart;
            }
        }
    }

    // Bloques atómicos tocados en una selección multi-bloque o de bloque completo
    // se expanden al bloque entero para no romper fences ni tablas.
    if (isMultiBlock || wholeBlocks) {
        if (wholeBlocks || isAtomicType(startBlock.type)) {
            rawStart = 0;
            mdStart = 0;
            startDisp = 0;
        }
        if (wholeBlocks || isAtomicType(endBlock.type)) {
            var eRaw = endBlock.raw || "";
            rawEnd = eRaw.length;
            mdEnd = eRaw.length;
            endDisp = endMaxDisp;
        }
        // Para extractMarkdown al inicio del bloque/ítem de inicio, conservar sintaxis Markdown
        if (startDisp === 0) {
            mdStart = 0;
        } else if (startBlock.type === "list") {
            var mSpans = listItemSpans(startBlock.raw || "");
            var mIdx = _listItemIndexAtDisplay(mSpans, startDisp);
            if (mIdx !== -1 && startDisp <= mSpans[mIdx].dispStart) {
                mdStart = mSpans[mIdx].rawStart;
            }
        }
    }

    return {
        startIdx: startIdx,
        endIdx: endIdx,
        startBid: startBlock.bid,
        endBid: endBlock.bid,
        startDisp: startDisp,
        endDisp: endDisp,
        rawStart: rawStart,
        rawEnd: rawEnd,
        mdStart: mdStart,
        mdEnd: mdEnd,
        isMultiBlock: isMultiBlock,
        isCrossListItems: isCrossListItems,
        wholeBlocks: wholeBlocks
    };
}

function _blockDisplayText(block, opts) {
    if (!block) return "";
    var raw = (typeof block.raw === "string") ? block.raw : "";
    var type = block.type || "paragraph";

    if (type === "heading") {
        return raw.substring(_headingPrefixLen(raw));
    }
    if (type === "list") {
        var spans = listItemSpans(raw);
        var parts = [];
        for (var i = 0; i < spans.length; i++) {
            parts.push(raw.substring(spans[i].textStart, spans[i].rawEnd));
        }
        return parts.join("\n");
    }
    if (type === "quote") {
        var roCallout = !!(opts && opts.readOnly);
        var qSpans = _quoteSpans(raw, roCallout);
        var qParts = [];
        for (var q = 0; q < qSpans.length; q++) {
            qParts.push(raw.substring(qSpans[q].textStart, qSpans[q].rawEnd));
        }
        return qParts.join("\n");
    }
    return raw;
}

function extractPlain(blocks, sel, opts) {
    var nr = normalizeRange(blocks, sel, opts);
    if (!nr) return "";
    if (!nr.isMultiBlock) {
        var dt = _blockDisplayText(blocks[nr.startIdx], opts);
        return dt.substring(nr.startDisp, nr.endDisp);
    }
    var parts = [];
    for (var i = nr.startIdx; i <= nr.endIdx; i++) {
        var d = _blockDisplayText(blocks[i], opts);
        if (i === nr.startIdx) {
            parts.push(d.substring(nr.startDisp));
        } else if (i === nr.endIdx) {
            parts.push(d.substring(0, nr.endDisp));
        } else {
            parts.push(d);
        }
    }
    return parts.join("\n\n");
}

function extractMarkdown(blocks, sel, opts) {
    var nr = normalizeRange(blocks, sel, opts);
    if (!nr) return "";
    if (!nr.isMultiBlock) {
        var sRaw = blocks[nr.startIdx].raw || "";
        return sRaw.substring(nr.mdStart, nr.mdEnd);
    }
    var parts = [];
    for (var i = nr.startIdx; i <= nr.endIdx; i++) {
        var bRaw = blocks[i].raw || "";
        if (i === nr.startIdx) {
            parts.push(bRaw.substring(nr.mdStart));
        } else if (i === nr.endIdx) {
            parts.push(bRaw.substring(0, nr.mdEnd));
        } else {
            parts.push(bRaw);
        }
    }
    return parts.join("\n\n");
}

function _fallbackSplitBlocks(rawText) {
    var txt = (typeof rawText === "string") ? rawText : "";
    if (txt === "") return [];
    var chunks = txt.split(/\n{2,}/);
    var out = [];
    for (var i = 0; i < chunks.length; i++) {
        var c = chunks[i];
        var type = "paragraph";
        if (/^[ \t]*#{1,6}(?:[ \t]+|$)/.test(c)) type = "heading";
        else if (/^[ \t]*>/.test(c)) type = "quote";
        else if (/^[ \t]*(?:[-*+]|\d+[.)])[ \t]+/.test(c)) type = "list";
        out.push({ type: type, raw: c, sep: "\n\n" });
    }
    return out;
}

function _splitMerged(merged) {
    if (_BlockModel && typeof _BlockModel.splitBlocks === "function") {
        var res = _BlockModel.splitBlocks(merged);
        return (res && Array.isArray(res.blocks)) ? res.blocks : [];
    }
    return _fallbackSplitBlocks(merged);
}

// Reemplaza un rango en blocks usando coordenadas display y BlockModel.splitBlocks.
// Devuelve { blocks, startIdx, insertedCount, cursorBlockIdx, cursorDispPos, cursorRawPos }.
function replaceRange(blocks, sel, replacementMd, opts) {
    var list = Array.isArray(blocks) ? blocks : [];
    var nr = normalizeRange(list, sel, opts);
    if (!nr) {
        return {
            blocks: list.slice(),
            startIdx: -1,
            insertedCount: 0,
            cursorBlockIdx: 0,
            cursorDispPos: 0,
            cursorRawPos: 0
        };
    }

    var repl = (typeof replacementMd === "string") ? replacementMd : "";
    var startBlock = list[nr.startIdx];
    var endBlock = list[nr.endIdx];
    var sRaw = startBlock.raw || "";
    var eRaw = endBlock.raw || "";

    var prefix = sRaw.substring(0, Math.max(0, Math.min(sRaw.length, nr.rawStart)));
    var suffix = eRaw.substring(Math.max(0, Math.min(eRaw.length, nr.rawEnd)));
    var merged = prefix + repl + suffix;
    var cursorInMerged = prefix.length + repl.length;

    var parsed = [];
    if (merged === "" && prefix === "" && suffix === "") {
        parsed = [{
            type: "paragraph",
            raw: "",
            sep: "\n\n"
        }];
    } else if (!nr.isMultiBlock && isAtomicType(startBlock.type) && !nr.wholeBlocks) {
        parsed = [{
            type: startBlock.type,
            raw: merged,
            sep: startBlock.sep !== undefined ? startBlock.sep : "\n\n"
        }];
    } else {
        parsed = _splitMerged(merged);
        if (parsed.length === 0) {
            // Preservar un bloque vacío si merged era solo espacios/saltos
            parsed = [{
                type: (merged.match(/^[ \t]*#{1,6}[ \t]*$/) ? "heading"
                    : (merged.match(/^[ \t]*(?:[-*+]|\d+[.)])[ \t]*(?:\[[ xX]\][ \t]*)?$/) ? "list"
                    : (merged.match(/^[ \t]*>[ \t]*$/) ? "quote" : "paragraph"))),
                raw: merged,
                sep: "\n\n"
            }];
        }
    }

    var outBlocks = [];
    for (var b0 = 0; b0 < nr.startIdx; b0++) {
        outBlocks.push(list[b0]);
    }
    var insertStart = outBlocks.length;
    for (var pi = 0; pi < parsed.length; pi++) {
        var pb = parsed[pi];
        outBlocks.push({
            bid: pb.bid,
            type: pb.type || "paragraph",
            raw: (pb.raw !== undefined) ? pb.raw : "",
            sep: pb.sep !== undefined ? pb.sep : "\n\n"
        });
    }
    for (var b1 = nr.endIdx + 1; b1 < list.length; b1++) {
        outBlocks.push(list[b1]);
    }

    // Mapear cursorInMerged al bloque resultante exacto y su posición display
    var cursorBlockIdx = insertStart;
    var cursorRawPos = 0;
    var cursorDispPos = 0;

    if (parsed.length === 1) {
        cursorBlockIdx = insertStart;
        var singleRaw = outBlocks[insertStart].raw || "";
        cursorRawPos = Math.max(0, Math.min(singleRaw.length, cursorInMerged));
        cursorDispPos = displayPosFromRaw(outBlocks[insertStart], cursorRawPos, opts);
    } else {
        // Localizar en qué bloque de `parsed` cae cursorInMerged acumulando longitudes
        var off = 0;
        var found = false;
        for (var k = 0; k < parsed.length; k++) {
            var bRaw = parsed[k].raw || "";
            var bSep = (k < parsed.length - 1) ? (parsed[k].sep !== undefined ? parsed[k].sep : "\n\n") : "";
            var idxInMerged = merged.indexOf(bRaw, off);
            if (idxInMerged < 0) idxInMerged = off;
            var bEnd = idxInMerged + bRaw.length;
            if (cursorInMerged <= bEnd) {
                cursorBlockIdx = insertStart + k;
                cursorRawPos = Math.max(0, Math.min(bRaw.length, cursorInMerged - idxInMerged));
                cursorDispPos = displayPosFromRaw(outBlocks[cursorBlockIdx], cursorRawPos, opts);
                found = true;
                break;
            }
            off = bEnd + bSep.length;
        }
        if (!found) {
            cursorBlockIdx = insertStart + parsed.length - 1;
            var lastBlk = outBlocks[cursorBlockIdx];
            cursorRawPos = (lastBlk.raw || "").length;
            cursorDispPos = getDisplayLength(lastBlk, opts);
        }
    }

    return {
        blocks: outBlocks,
        startIdx: nr.startIdx,
        endIdx: nr.endIdx,
        insertedCount: parsed.length,
        cursorBlockIdx: cursorBlockIdx,
        cursorDispPos: cursorDispPos,
        cursorRawPos: cursorRawPos
    };
}
