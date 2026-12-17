// src/i18n.rs — Carga bajo demanda de catálogos i18n embebidos (evita compilar 14 idiomas en el heap JS de QML)
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

pub const META_JSON: &str = include_str!("../assets/i18n/meta.json");

pub fn catalog_json(code: &str) -> &'static str {
    match code.trim().to_ascii_lowercase().as_str() {
        "es_es" => include_str!("../assets/i18n/es_es/notes.json"),
        "es_ar" => include_str!("../assets/i18n/es_ar/notes.json"),
        "en" => include_str!("../assets/i18n/en/notes.json"),
        "en_ca" => include_str!("../assets/i18n/en_ca/notes.json"),
        "pt" => include_str!("../assets/i18n/pt/notes.json"),
        "ja" => include_str!("../assets/i18n/ja/notes.json"),
        "zh" => include_str!("../assets/i18n/zh/notes.json"),
        "de" => include_str!("../assets/i18n/de/notes.json"),
        "fr" => include_str!("../assets/i18n/fr/notes.json"),
        "ru" => include_str!("../assets/i18n/ru/notes.json"),
        "hi" => include_str!("../assets/i18n/hi/notes.json"),
        "ko" => include_str!("../assets/i18n/ko/notes.json"),
        "vi" => include_str!("../assets/i18n/vi/notes.json"),
        "th" => include_str!("../assets/i18n/th/notes.json"),
        _ => "{}",
    }
}

#[no_mangle]
pub extern "C" fn notas_i18n_meta_json() -> *mut c_char {
    CString::new(META_JSON)
        .map(|c| c.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn notas_i18n_catalog_json(code_ptr: *const c_char) -> *mut c_char {
    if code_ptr.is_null() {
        return CString::new("{}").map(|c| c.into_raw()).unwrap_or(std::ptr::null_mut());
    }
    let code = unsafe { CStr::from_ptr(code_ptr) }.to_string_lossy();
    let json = catalog_json(&code);
    CString::new(json)
        .map(|c| c.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_all_i18n_catalogs_valid() {
        let meta: serde_json::Value = serde_json::from_str(META_JSON).expect("meta.json valid");
        let langs = meta["languages"].as_array().expect("languages array");
        assert_eq!(langs.len(), 14);
        for lang in langs {
            let code = lang["code"].as_str().expect("lang code");
            let cat_str = catalog_json(code);
            let cat: serde_json::Value = serde_json::from_str(cat_str).expect("catalog valid json");
            assert!(cat.as_object().map(|m| !m.is_empty()).unwrap_or(false), "catalog {} non-empty", code);
        }
    }
}
