// src/spell_engine.rs — Motor ortográfico integrado basado en Spellbook y diccionarios embebidos
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs;
use std::io::{self, BufRead, Write};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::SystemTime;

/// Diccionarios base embebidos en el binario (cero dependencias externas en tiempo de ejecución)
pub const EMBEDDED_DICTS: &[(&str, &str, &str)] = &[
    (
        "es_AR",
        include_str!("../assets/spellcheck/dicts/es_AR.aff"),
        include_str!("../assets/spellcheck/dicts/es_AR.dic"),
    ),
    (
        "es_ES",
        include_str!("../assets/spellcheck/dicts/es_ES.aff"),
        include_str!("../assets/spellcheck/dicts/es_ES.dic"),
    ),
    (
        "en_US",
        include_str!("../assets/spellcheck/dicts/en_US.aff"),
        include_str!("../assets/spellcheck/dicts/en_US.dic"),
    ),
];

pub fn embedded_languages() -> Vec<&'static str> {
    EMBEDDED_DICTS.iter().map(|(code, _, _)| *code).collect()
}

pub fn is_embedded(code: &str) -> bool {
    EMBEDDED_DICTS.iter().any(|(c, _, _)| {
        c.eq_ignore_ascii_case(code)
            || code.replace('-', "_").eq_ignore_ascii_case(c)
            || (code.eq_ignore_ascii_case("es") && *c == "es_ES")
            || (code.eq_ignore_ascii_case("en") && *c == "en_US")
    })
}

pub fn load_dictionary(code_or_path: &str) -> Result<spellbook::Dictionary, String> {
    let clean = code_or_path.trim();
    if clean.is_empty() {
        return Err("Código de idioma o ruta vacía".to_string());
    }

    // 1. Ruta directa al archivo (o base sin extensión)
    let p = Path::new(clean);
    if p.is_file() || clean.contains('/') || clean.ends_with(".dic") || clean.ends_with(".aff") {
        let base = if clean.ends_with(".dic") || clean.ends_with(".aff") {
            &clean[..clean.len() - 4]
        } else {
            clean
        };
        let aff_p = format!("{}.aff", base);
        let dic_p = format!("{}.dic", base);
        let aff = fs::read_to_string(&aff_p).map_err(|e| format!("No se pudo leer {}: {}", aff_p, e))?;
        let dic = fs::read_to_string(&dic_p).map_err(|e| format!("No se pudo leer {}: {}", dic_p, e))?;
        return spellbook::Dictionary::new(&aff, &dic).map_err(|e| format!("Error en diccionario {}: {:?}", base, e));
    }

    // 2. Directorio de usuario ($XDG_DATA_HOME/criperto-notes/dictionaries o ~/.local/share/criperto-notes/dictionaries)
    let mut user_dirs: Vec<PathBuf> = Vec::new();
    if let Ok(xdg_data) = std::env::var("XDG_DATA_HOME") {
        if !xdg_data.trim().is_empty() {
            user_dirs.push(PathBuf::from(xdg_data).join("criperto-notes/dictionaries"));
        }
    }
    let home = std::env::var("HOME").unwrap_or_default();
    if !home.is_empty() {
        user_dirs.push(PathBuf::from(&home).join(".local/share/criperto-notes/dictionaries"));
    }
    for dir in user_dirs {
        let user_aff = dir.join(format!("{}.aff", clean));
        let user_dic = dir.join(format!("{}.dic", clean));
        if user_aff.is_file() && user_dic.is_file() {
            let aff = fs::read_to_string(&user_aff).map_err(|e| format!("Error leyendo {}: {}", user_aff.display(), e))?;
            let dic = fs::read_to_string(&user_dic).map_err(|e| format!("Error leyendo {}: {}", user_dic.display(), e))?;
            return spellbook::Dictionary::new(&aff, &dic).map_err(|e| format!("Error parseando {}: {:?}", clean, e));
        }
    }

    // 3. Directorio del sistema (/app/share o /usr/share)
    for sys_dir in [
        PathBuf::from("/app/share/criperto-notes/dictionaries"),
        PathBuf::from("/usr/share/criperto-notes/dictionaries"),
    ] {
        let sys_aff = sys_dir.join(format!("{}.aff", clean));
        let sys_dic = sys_dir.join(format!("{}.dic", clean));
        if sys_aff.is_file() && sys_dic.is_file() {
            let aff = fs::read_to_string(&sys_aff).map_err(|e| format!("Error leyendo {}: {}", sys_aff.display(), e))?;
            let dic = fs::read_to_string(&sys_dic).map_err(|e| format!("Error leyendo {}: {}", sys_dic.display(), e))?;
            return spellbook::Dictionary::new(&aff, &dic).map_err(|e| format!("Error parseando {}: {:?}", clean, e));
        }
    }

    // 4. Diccionarios embebidos de alta velocidad
    for &(code, aff, dic) in EMBEDDED_DICTS {
        if code.eq_ignore_ascii_case(clean)
            || clean.replace('-', "_").eq_ignore_ascii_case(code)
            || (clean.eq_ignore_ascii_case("es") && code == "es_ES")
            || (clean.eq_ignore_ascii_case("en") && code == "en_US")
        {
            return spellbook::Dictionary::new(aff, dic).map_err(|e| format!("Error cargando diccionario embebido {}: {:?}", code, e));
        }
    }

    Err(format!("Diccionario no encontrado para código o ruta '{}'", clean))
}

pub fn load_personal_words(path: &Path) -> HashSet<String> {
    let mut words = HashSet::new();
    if let Ok(content) = fs::read_to_string(path) {
        for line in content.lines() {
            let w = line.trim();
            if !w.is_empty() {
                words.insert(w.to_lowercase());
            }
        }
    }
    words
}

/// Ejecuta el proceso de corrección interactivo por tubería (emulando el protocolo Ispell/Hunspell -a)
pub fn run_pipe_cli(args: &[String]) {
    let mut dict_code = "es_AR".to_string();
    let mut personal_dic: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-d" => {
                if i + 1 < args.len() {
                    dict_code = args[i + 1].clone();
                    i += 1;
                }
            }
            "-p" => {
                if i + 1 < args.len() {
                    personal_dic = Some(PathBuf::from(&args[i + 1]));
                    i += 1;
                }
            }
            "-a" => {
                // Compatible con invocaciones de estilo hunspell -a
            }
            other if !other.starts_with('-') && dict_code.is_empty() => {
                dict_code = other.to_string();
            }
            _ => {}
        }
        i += 1;
    }

    let dict = match load_dictionary(&dict_code) {
        Ok(d) => d,
        Err(e) => {
            eprintln!("[SpellPipe] {}", e);
            std::process::exit(1);
        }
    };

    let personal_words = personal_dic
        .as_ref()
        .map(|p| load_personal_words(p))
        .unwrap_or_default();

    let stdout = io::stdout();
    let mut out = stdout.lock();

    // Banner de identificación del protocolo
    let _ = writeln!(out, "@(#) International Ispell Version 3.2.06 (but really Spellbook)");
    let _ = out.flush();

    let stdin = io::stdin();
    for line_res in stdin.lock().lines() {
        let line = match line_res {
            Ok(l) => l,
            Err(_) => break,
        };

        let raw = line.trim();
        if raw.is_empty() {
            let _ = writeln!(out);
            let _ = out.flush();
            continue;
        }

        let word = if raw.starts_with('^') {
            &raw[1..]
        } else {
            raw
        };

        if word.is_empty() {
            let _ = writeln!(out);
            let _ = out.flush();
            continue;
        }

        // Chequeo en palabras personales del usuario
        if personal_words.contains(&word.to_lowercase()) {
            let _ = writeln!(out, "*\n");
            let _ = out.flush();
            continue;
        }

        // Chequeo con Spellbook
        if dict.check(word) {
            let _ = writeln!(out, "*\n");
            let _ = out.flush();
        } else {
            let mut sugs = Vec::new();
            dict.suggest(word, &mut sugs);
            sugs.truncate(5);
            if !sugs.is_empty() {
                let _ = writeln!(out, "& {} {} 0: {}\n", word, sugs.len(), sugs.join(", "));
            } else {
                let _ = writeln!(out, "# {} 0\n", word);
            }
            let _ = out.flush();
        }
    }
}

#[derive(Deserialize)]
struct LangSpec {
    code: String,
    path: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct BatchWordResult {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    sugs_by_lang: Option<HashMap<String, Vec<String>>>,
}

struct SpellEngineCache {
    dicts: HashMap<String, spellbook::Dictionary>,
    personal_path: Option<PathBuf>,
    personal_mtime: Option<SystemTime>,
    personal_words: HashSet<String>,
}

impl Default for SpellEngineCache {
    fn default() -> Self {
        Self {
            dicts: HashMap::new(),
            personal_path: None,
            personal_mtime: None,
            personal_words: HashSet::new(),
        }
    }
}

static SPELL_CACHE: OnceLock<Mutex<SpellEngineCache>> = OnceLock::new();

fn spell_cache() -> &'static Mutex<SpellEngineCache> {
    SPELL_CACHE.get_or_init(|| Mutex::new(SpellEngineCache::default()))
}

fn into_c_string_ptr(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(cs) => cs.into_raw(),
        Err(e) => {
            let cleaned = String::from_utf8_lossy(&e.into_vec()).replace('\0', "");
            CString::new(cleaned).map(|c| c.into_raw()).unwrap_or(std::ptr::null_mut())
        }
    }
}

fn ensure_personal_words(cache: &mut SpellEngineCache, path_str: &str) {
    let trimmed = path_str.trim();
    if trimmed.is_empty() {
        cache.personal_path = None;
        cache.personal_mtime = None;
        cache.personal_words.clear();
        return;
    }
    let p = PathBuf::from(trimmed);
    let mtime = fs::metadata(&p).and_then(|m| m.modified()).ok();
    if cache.personal_path.as_ref() == Some(&p) && cache.personal_mtime == mtime {
        return;
    }
    cache.personal_words = load_personal_words(&p);
    cache.personal_path = Some(p);
    cache.personal_mtime = mtime;
}

pub fn check_words_batch_in_process(langs_json: &str, words_json: &str, personal_path: &str) -> String {
    let specs: Vec<LangSpec> = match serde_json::from_str(langs_json) {
        Ok(v) => v,
        Err(_) => return "{}".to_string(),
    };
    let words: Vec<String> = match serde_json::from_str(words_json) {
        Ok(v) => v,
        Err(_) => return "{}".to_string(),
    };
    if specs.is_empty() || words.is_empty() {
        return "{}".to_string();
    }

    let mut guard = match spell_cache().lock() {
        Ok(g) => g,
        Err(p) => p.into_inner(),
    };
    ensure_personal_words(&mut guard, personal_path);

    let mut active_specs: Vec<(String, String)> = Vec::with_capacity(specs.len());
    for s in specs {
        let lookup_key = if s.path.trim().is_empty() {
            s.code.trim().to_string()
        } else {
            s.path.trim().to_string()
        };
        if lookup_key.is_empty() {
            continue;
        }
        if !guard.dicts.contains_key(&lookup_key) {
            if let Ok(dict) = load_dictionary(&lookup_key) {
                guard.dicts.insert(lookup_key.clone(), dict);
            }
        }
        if guard.dicts.contains_key(&lookup_key) {
            active_specs.push((s.code, lookup_key));
        }
    }

    if active_specs.is_empty() {
        return "{}".to_string();
    }

    let mut out: HashMap<String, BatchWordResult> = HashMap::with_capacity(words.len());
    for raw_w in words {
        let w = raw_w.trim();
        if w.is_empty() {
            continue;
        }
        if guard.personal_words.contains(&w.to_lowercase()) {
            out.insert(
                raw_w,
                BatchWordResult {
                    ok: true,
                    sugs_by_lang: None,
                },
            );
            continue;
        }

        let mut any_ok = false;
        for (_, key) in &active_specs {
            if let Some(d) = guard.dicts.get(key) {
                if d.check(w) {
                    any_ok = true;
                    break;
                }
            }
        }

        if any_ok {
            out.insert(
                raw_w,
                BatchWordResult {
                    ok: true,
                    sugs_by_lang: None,
                },
            );
        } else {
            let mut sugs_map: HashMap<String, Vec<String>> = HashMap::with_capacity(active_specs.len());
            for (code, key) in &active_specs {
                if let Some(d) = guard.dicts.get(key) {
                    let mut sugs = Vec::new();
                    d.suggest(w, &mut sugs);
                    sugs.truncate(5);
                    sugs_map.insert(code.clone(), sugs);
                }
            }
            out.insert(
                raw_w,
                BatchWordResult {
                    ok: false,
                    sugs_by_lang: Some(sugs_map),
                },
            );
        }
    }

    serde_json::to_string(&out).unwrap_or_else(|_| "{}".to_string())
}

#[no_mangle]
pub extern "C" fn notas_spell_list_json() -> *mut c_char {
    into_c_string_ptr(crate::spell_cli::build_list_json())
}

#[no_mangle]
pub extern "C" fn notas_spell_check_batch(
    langs_json_ptr: *const c_char,
    words_json_ptr: *const c_char,
    personal_path_ptr: *const c_char,
) -> *mut c_char {
    if langs_json_ptr.is_null() || words_json_ptr.is_null() {
        return into_c_string_ptr("{}".to_string());
    }
    let langs_json = unsafe { CStr::from_ptr(langs_json_ptr) }.to_string_lossy();
    let words_json = unsafe { CStr::from_ptr(words_json_ptr) }.to_string_lossy();
    let personal_path = if personal_path_ptr.is_null() {
        std::borrow::Cow::Borrowed("")
    } else {
        unsafe { CStr::from_ptr(personal_path_ptr) }.to_string_lossy()
    };
    into_c_string_ptr(check_words_batch_in_process(&langs_json, &words_json, &personal_path))
}

#[no_mangle]
pub extern "C" fn notas_spell_unload() {
    if let Ok(mut guard) = spell_cache().lock() {
        guard.dicts.clear();
        guard.dicts.shrink_to_fit();
        guard.personal_words.clear();
        guard.personal_words.shrink_to_fit();
        guard.personal_path = None;
        guard.personal_mtime = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_embedded_dictionaries() {
        let es_ar = load_dictionary("es_AR").expect("Cargar es_AR embebido");
        assert!(es_ar.check("casa"));
        assert!(es_ar.check("árbol"));
        assert!(!es_ar.check("arbol"));
        assert!(!es_ar.check("holaa"));

        let mut sugs = Vec::new();
        es_ar.suggest("holaa", &mut sugs);
        assert!(!sugs.is_empty());
        assert!(sugs.contains(&"hola".to_string()));

        let en_us = load_dictionary("en_US").expect("Cargar en_US embebido");
        assert!(en_us.check("world"));
        assert!(!en_us.check("wrold"));
    }

    #[test]
    fn test_in_process_batch_and_unload() {
        let langs = r#"[{"code":"es_AR","path":"es_AR"},{"code":"en_US","path":"en_US"}]"#;
        let words = r#"["casa","world","holaa"]"#;
        let res_json = check_words_batch_in_process(langs, words, "");
        let parsed: serde_json::Value = serde_json::from_str(&res_json).expect("valid json");
        assert_eq!(parsed["casa"]["ok"], serde_json::json!(true));
        assert_eq!(parsed["world"]["ok"], serde_json::json!(true));
        assert_eq!(parsed["holaa"]["ok"], serde_json::json!(false));
        assert!(parsed["holaa"]["sugsByLang"]["es_AR"].as_array().map(|a| !a.is_empty()).unwrap_or(false));
        notas_spell_unload();
        let guard = spell_cache().lock().unwrap();
        assert!(guard.dicts.is_empty());
    }
}
