pragma Singleton
import QtQuick
import Notas
import "SpellLogic.js" as SpellLogic
import "LangDetect.js" as LangDetect

QtObject {
    id: root

    property bool available: false
    property var installedDicts: []
    property var installedLanguages: []
    property int cacheRevision: 0

    readonly property var personalWords: (typeof SpellBackend !== "undefined") ? SpellBackend.personalWords : []

    readonly property string notasBin: (typeof Sys !== "undefined" && Sys.appExecutable) ? Sys.appExecutable : "criperto-notes"
    readonly property string _xdgDataHome: (typeof Sys !== "undefined" && typeof Sys.env === "function") ? Sys.env("XDG_DATA_HOME", "") : ""
    readonly property string _xdgConfigHome: (typeof Sys !== "undefined" && typeof Sys.env === "function") ? Sys.env("XDG_CONFIG_HOME", "") : ""
    readonly property string dictsDir: _xdgDataHome.length > 0
        ? (_xdgDataHome + "/criperto-notes/dictionaries")
        : (((typeof Sys !== "undefined" && Sys.homeDir) ? Sys.homeDir : "") + "/.local/share/criperto-notes/dictionaries")
    readonly property string dictsStampPath: dictsDir + "/.dicts_stamp"
    readonly property string personalDictPath: _xdgConfigHome.length > 0
        ? (_xdgConfigHome + "/criperto-notes/personal.dic")
        : (((typeof Sys !== "undefined" && Sys.homeDir) ? Sys.homeDir : "") + "/.config/criperto-notes/personal.dic")

    signal personalWordAdded(string word)
    signal personalWordsCleared()

    // Vigilancia reactiva de cambios en diccionarios instalados/eliminados
    property var _dictsStampWatcher: FileView {
        id: dictsStampWatcher
        path: root.dictsStampPath
        watchChanges: true
        preload: true
        printErrors: false
        onFileChanged: {
            root.refreshDicts();
        }
    }

    // ── Cache de palabras y sesión ───────────────────────────────────────
    property var _wordCache: ({})
    property var _sessionIgnored: ({})
    property var _activeBatches: []
    property var _pendingRequests: ({})
    property int _batchSeq: 0
    property int _reqSeq: 0

    function cancelOwner(owner) {
        if (!owner) return;
        var remaining = [];
        for (var i = 0; i < root._activeBatches.length; i++) {
            var b = root._activeBatches[i];
            if (b && b.owner === owner) {
                b.cancelled = true;
                b.callback = null;
            } else if (b && !b.cancelled && b.callback) {
                remaining.push(b);
            }
        }
        root._activeBatches = remaining;
    }

    function cancelAll() {
        for (var i = 0; i < root._activeBatches.length; i++) {
            var b = root._activeBatches[i];
            if (b) {
                b.cancelled = true;
                b.callback = null;
            }
        }
        root._activeBatches = [];
        for (var rid in root._pendingRequests) {
            var r = root._pendingRequests[rid];
            if (r && r.q) {
                r.q.cancelled = true;
                r.q.callback = null;
            }
        }
        root._pendingRequests = ({});
    }

    function _isOwnerValid(owner) {
        if (!owner) return false;
        try {
            if (owner._isDestroyed) return false;
            return true;
        } catch (e) {
            return false;
        }
    }

    // ── Detección de diccionarios instalados (en proceso vía Rust FFI) ───
    function refreshDicts() {
        if (typeof SpellBackend !== "undefined") {
            if (typeof SpellBackend.refreshDictionaries === "function") {
                SpellBackend.refreshDictionaries();
            }
            if (typeof SpellBackend.listDictionariesJson === "function") {
                try {
                    var data = JSON.parse(SpellBackend.listDictionariesJson());
                    if (Array.isArray(data)) {
                        root.installedDicts = data;
                        var langs = [];
                        for (var i = 0; i < data.length; i++) {
                            if (data[i].installed && data[i].code) {
                                langs.push(data[i].code);
                            }
                        }
                        root.installedLanguages = langs;
                        root._updateHunspellProcess();
                        return;
                    }
                } catch (e) {
                    console.warn("[SpellService] Error listando diccionarios:", e);
                }
            }
        }
    }

    function refreshDictionaries() {
        refreshDicts();
    }

    Component.onCompleted: {
        refreshDicts();
    }

    Component.onDestruction: {
        cancelAll();
        releaseMemory();
    }

    function releaseMemory() {
        cancelAll();
        root._wordCache = ({});
        if (typeof SpellBackend !== "undefined" && typeof SpellBackend.unloadDictionaries === "function") {
            SpellBackend.unloadDictionaries();
        }
    }

    // ── Gestión de idiomas efectivos (carga diferida en Spellbook) ───────
    property var _activeEffectiveLangs: []

    property var _spellConfigConn: Connections {
        target: (typeof SpellConfig !== "undefined") ? SpellConfig : null
        function onEffectiveLanguagesChanged() {
            root._updateHunspellProcess();
        }
        function onEnabledChanged() {
            root._updateHunspellProcess();
        }
        function onPrimaryLanguageChanged() {
            root._updateHunspellProcess();
        }
        function onIgnoreUppercaseChanged() {
            root.cacheRevision++;
        }
        function onIgnoreWithDigitsChanged() {
            root.cacheRevision++;
        }
    }

    property var _spellBackendConn: Connections {
        target: (typeof SpellBackend !== "undefined") ? SpellBackend : null
        function onBatchChecked(requestId, results) {
            root._handleBatchChecked(requestId, results);
        }
    }

    function _resolveSingleDictPath(code) {
        if (!code) return "";
        for (var j = 0; j < root.installedDicts.length; j++) {
            if (root.installedDicts[j].code === code && root.installedDicts[j].installed) {
                return root.installedDicts[j].path;
            }
        }
        if (code === "es_AR" || code === "es_ES" || code === "en_US") {
            return code;
        }
        return root.dictsDir + "/" + code;
    }

    function getEffectiveLanguages() {
        var sys = (typeof SpellConfig !== "undefined" && SpellConfig.systemLocale) ? SpellConfig.systemLocale : "es_AR";
        var dis = (typeof SpellConfig !== "undefined" && SpellConfig.disabledLanguages) ? SpellConfig.disabledLanguages : "";
        var prim = (typeof SpellConfig !== "undefined" && SpellConfig.primaryLanguage) ? SpellConfig.primaryLanguage : "";
        return SpellLogic.resolveEffectiveLanguages(sys, {
            disabledLanguages: dis,
            primaryLanguage: prim
        }, root.installedLanguages);
    }

    function _updateHunspellProcess() {
        if (typeof SpellConfig !== "undefined" && !SpellConfig.enabled) {
            root._activeEffectiveLangs = [];
            root.available = false;
            root.releaseMemory();
            return;
        }

        var langs = root.getEffectiveLanguages();
        if (JSON.stringify(root._activeEffectiveLangs) !== JSON.stringify(langs)) {
            root._activeEffectiveLangs = langs;
            root._wordCache = ({});
            root.cacheRevision++;
        }
        root.available = (langs.length > 0);
    }

    function _restartWorkers() {
        root._wordCache = ({});
        root.cacheRevision++;
    }

    function _buildLangSpecs(targetLangs) {
        var effective = root._activeEffectiveLangs || [];
        if (effective.length === 0) return [];
        var chosen = [];
        if (Array.isArray(targetLangs) && targetLangs.length > 0) {
            for (var i = 0; i < effective.length; i++) {
                if (targetLangs.indexOf(effective[i]) !== -1) {
                    chosen.push(effective[i]);
                }
            }
        }
        if (chosen.length === 0) {
            chosen = effective;
        }
        var specs = [];
        for (var j = 0; j < chosen.length; j++) {
            var code = chosen[j];
            var p = root._resolveSingleDictPath(code);
            if (p !== "") {
                specs.push({ code: code, path: p });
            }
        }
        return specs;
    }

    function _handleBatchChecked(requestId, results) {
        var req = root._pendingRequests[requestId];
        if (!req) return;
        delete root._pendingRequests[requestId];

        var resObj = results || ({});
        var words = req.words || [];
        var langKey = req.langKey;
        var primaryLang = req.primaryLang;
        var outMap = {};

        for (var i = 0; i < words.length; i++) {
            var w = words[i];
            var entry = resObj[w];
            var finalEntry;
            if (!entry || entry.ok) {
                finalEntry = { ok: true, suggestions: [] };
            } else {
                var sugsMap = entry.sugsByLang || ({});
                var merged = SpellLogic.mergeMultiLangSuggestions(sugsMap, w, primaryLang);
                finalEntry = { ok: false, suggestions: merged };
            }
            root._wordCache[langKey + ":" + w] = finalEntry;
            outMap[w] = finalEntry;
        }

        var q = req.q;
        if (q && !q.cancelled && typeof q.callback === "function") {
            try {
                q.callback(outMap);
            } catch (e) {
                var msg = (e && e.message) ? String(e.message) : String(e);
                if (msg.indexOf("null") === -1 && msg.indexOf("context") === -1) {
                    console.warn("[SpellService] Error en callback de batch:", e);
                }
            }
        }
    }

    // ── API Pública ──────────────────────────────────────────────────────

    function checkWord(word, callback, targetLangs) {
        if (!word || typeof word !== "string") {
            if (typeof callback === "function") callback({ ok: true, suggestions: [] });
            return;
        }

        var w = word.trim();
        if (w === "" || root._sessionIgnored[w] === true) {
            if (typeof callback === "function") callback({ ok: true, suggestions: [] });
            return;
        }

        var langsToCheck = (Array.isArray(targetLangs) && targetLangs.length > 0) ? targetLangs : null;
        var langKey = langsToCheck ? langsToCheck.join(",") : "all";
        var cacheKey = langKey + ":" + w;

        if (root._wordCache[cacheKey] !== undefined) {
            if (typeof callback === "function") callback(root._wordCache[cacheKey]);
            return;
        }

        if (typeof SpellConfig !== "undefined" && !SpellConfig.enabled) {
            if (typeof callback === "function") callback({ ok: true, suggestions: [] });
            return;
        }

        var specs = root._buildLangSpecs(langsToCheck);
        if (specs.length === 0 || typeof SpellBackend === "undefined" || typeof SpellBackend.checkWordsBatchAsync !== "function") {
            if (typeof callback === "function") callback({ ok: true, suggestions: [] });
            return;
        }

        var reqId = ++root._reqSeq;
        var primaryLang = specs[0].code || "";
        root._pendingRequests[reqId] = {
            words: [w],
            langKey: langKey,
            primaryLang: primaryLang,
            q: {
                cancelled: false,
                callback: function(outMap) {
                    if (typeof callback === "function") {
                        callback(outMap[w] || { ok: true, suggestions: [] });
                    }
                }
            }
        };
        SpellBackend.checkWordsBatchAsync(reqId, specs, [w]);
    }

    function checkWordsBatch(words, callback, owner, options) {
        if (!Array.isArray(words) || words.length === 0) {
            if (typeof callback === "function") callback({});
            return;
        }

        if (typeof SpellConfig !== "undefined" && !SpellConfig.enabled) {
            if (typeof callback === "function") callback({});
            return;
        }

        var uniqueWords = [];
        for (var i = 0; i < words.length; i++) {
            var w = words[i];
            if (w && uniqueWords.indexOf(w) === -1) {
                uniqueWords.push(w);
            }
        }

        if (uniqueWords.length === 0) {
            if (typeof callback === "function") callback({});
            return;
        }

        // Resolución de idioma de destino por párrafo
        var targetLangs = null;
        var autoDetect = (typeof SpellConfig === "undefined" || SpellConfig.autoDetectParagraphLanguage !== false);
        if (options) {
            if (Array.isArray(options.langs) && options.langs.length > 0) {
                targetLangs = options.langs;
            } else if (autoDetect && options.text) {
                var detected = LangDetect.detect(options.text);
                if (detected) {
                    targetLangs = SpellLogic.filterLanguagesByDetected(detected, root._activeEffectiveLangs);
                }
            } else if (options.lang) {
                targetLangs = SpellLogic.filterLanguagesByDetected(options.lang, root._activeEffectiveLangs);
            }
        }

        var langKey = (targetLangs && targetLangs.length > 0) ? targetLangs.join(",") : "all";

        var batch = {
            id: ++root._batchSeq,
            owner: owner || null,
            callback: callback,
            cancelled: false,
            results: {}
        };
        root._activeBatches.push(batch);

        var finishBatch = function() {
            if (batch.cancelled || !batch.callback) return;
            var cb = batch.callback;
            batch.callback = null;
            var bIdx = root._activeBatches.indexOf(batch);
            if (bIdx !== -1) root._activeBatches.splice(bIdx, 1);

            if (batch.owner && !root._isOwnerValid(batch.owner)) {
                return;
            }
            if (typeof cb === "function") {
                try {
                    cb(batch.results);
                } catch (err) {
                    var msg = (err && err.message) ? String(err.message) : String(err);
                    if (msg.indexOf("null") === -1 && msg.indexOf("context") === -1) {
                        console.warn("[SpellService] Error en callback de batch:", err);
                    }
                }
            }
        };

        var missingWords = [];
        for (var j = 0; j < uniqueWords.length; j++) {
            var word = uniqueWords[j];
            if (root._sessionIgnored[word] === true) {
                batch.results[word] = { ok: true, suggestions: [] };
                continue;
            }
            var cacheKey = langKey + ":" + word;
            if (root._wordCache[cacheKey] !== undefined) {
                batch.results[word] = root._wordCache[cacheKey];
                continue;
            }
            missingWords.push(word);
        }

        if (missingWords.length === 0) {
            finishBatch();
            return;
        }

        var specs = root._buildLangSpecs(targetLangs);
        if (specs.length === 0 || typeof SpellBackend === "undefined" || typeof SpellBackend.checkWordsBatchAsync !== "function") {
            for (var m = 0; m < missingWords.length; m++) {
                batch.results[missingWords[m]] = { ok: true, suggestions: [] };
            }
            finishBatch();
            return;
        }

        var reqId = ++root._reqSeq;
        var primaryLang = specs[0].code || "";
        root._pendingRequests[reqId] = {
            words: missingWords,
            langKey: langKey,
            primaryLang: primaryLang,
            q: {
                cancelled: false,
                callback: function(outMap) {
                    if (batch.cancelled) return;
                    for (var k = 0; k < missingWords.length; k++) {
                        var mw = missingWords[k];
                        batch.results[mw] = outMap[mw] || { ok: true, suggestions: [] };
                    }
                    finishBatch();
                }
            }
        };
        SpellBackend.checkWordsBatchAsync(reqId, specs, missingWords);
    }

    function ignoreWord(word) {
        if (!word) return;
        var w = word.trim();
        root._sessionIgnored[w] = true;
        for (var k in root._wordCache) {
            if (k.endsWith(":" + w) || k === w) {
                root._wordCache[k] = { ok: true, suggestions: [] };
            }
        }
        root.cacheRevision++;
    }

    function addToDictionary(word) {
        if (!word) return;
        var w = word.trim();
        if (!w) return;
        root._sessionIgnored[w] = true;
        for (var k in root._wordCache) {
            if (k.endsWith(":" + w) || k === w) {
                root._wordCache[k] = { ok: true, suggestions: [] };
            }
        }
        if (typeof SpellBackend !== "undefined" && typeof SpellBackend.addPersonalWord === "function") {
            SpellBackend.addPersonalWord(w);
        }
        root.personalWordAdded(w);
        root._restartWorkers();
    }

    function removePersonalWord(word) {
        if (!word) return;
        var w = word.trim();
        if (!w) return;
        delete root._sessionIgnored[w];
        if (typeof SpellBackend !== "undefined" && typeof SpellBackend.removePersonalWord === "function") {
            SpellBackend.removePersonalWord(w);
        }
        root._restartWorkers();
    }

    function clearPersonalWords() {
        root._sessionIgnored = ({});
        if (typeof SpellBackend !== "undefined" && typeof SpellBackend.clearPersonalWords === "function") {
            SpellBackend.clearPersonalWords();
        }
        root.personalWordsCleared();
        root._restartWorkers();
    }
}
