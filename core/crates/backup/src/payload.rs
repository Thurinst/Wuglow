//! `settings/settings.json` and `history/history.json` payloads
//! (BACKUP_FORMAT_SPEC §3.2/§3.3, §7.3/§7.4), mirroring the Mac shell's
//! `BackupSettings` allowlist and `mergeHistory` exactly. The core has
//! no UserDefaults: shells pass their current settings map in and
//! persist the returned map; the allowlist/validation/merge semantics
//! are identical so a backup moves between Mac and core shells.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use wuglow_types::{uuid_v7, CoreError, Result};

/// One settings entry as stored in `settings.json`: `{"type","value"}`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SettingValue {
    #[serde(rename = "type")]
    pub kind: String, // bool | string | double
    pub value: serde_json::Value,
}

impl SettingValue {
    pub fn bool(v: bool) -> Self {
        Self {
            kind: "bool".into(),
            value: v.into(),
        }
    }
    pub fn string(v: impl Into<String>) -> Self {
        Self {
            kind: "string".into(),
            value: v.into().into(),
        }
    }
    pub fn as_bool(&self) -> Option<bool> {
        self.value.as_bool()
    }
    pub fn as_str(&self) -> Option<&str> {
        self.value.as_str()
    }
}

pub type SettingsMap = BTreeMap<String, SettingValue>;

pub struct KeySpec {
    pub name: &'static str,
    pub kind: &'static str,
    pub allowed: Option<&'static [&'static str]>,
}

const fn k(name: &'static str, kind: &'static str) -> KeySpec {
    KeySpec {
        name,
        kind,
        allowed: None,
    }
}
const fn e(name: &'static str, allowed: &'static [&'static str]) -> KeySpec {
    KeySpec {
        name,
        kind: "string",
        allowed: Some(allowed),
    }
}

/// Single allowlist table shared by export and import, fail-closed:
/// keys not listed here never enter a backup. Byte-identical to the
/// Mac `BackupSettings.allowlist` (LocalBackup.swift).
pub const SETTINGS_ALLOWLIST: &[KeySpec] = &[
    e("engine", &["googleFree", "openAI", "deepL"]),
    k("apiBaseURL", "string"),
    k("model", "string"),
    k("engineEnabled_googleFree", "bool"),
    k("engineEnabled_openAI", "bool"),
    k("engineEnabled_deepL", "bool"),
    k("autoDetect", "bool"),
    e("fixedSource", &["auto", "zh", "en", "zh-CN"]),
    e("fixedTarget", &["auto", "zh", "en", "zh-CN"]),
    k("autoTranslateOnSelect", "bool"),
    k("dragSelectEnabled", "bool"),
    k("doubleClickSelectEnabled", "bool"),
    k("showOriginal", "bool"),
    k("popupShowExplanation", "bool"),
    k("showPopButton", "bool"),
    k("recordSelectionHistory", "bool"),
    k("clipboardWatch", "bool"),
    k("clipboardFallback", "bool"),
    k("autoSpeak", "bool"),
    e("speechEngine", &["system", "deepseek", "edge", "api"]),
    k("voiceSelectionID", "string"),
    k("discoveredAPIVoicesJSON", "string"),
    k("discoveredVoicesBaseURL", "string"),
    k("speechVoice_zh", "string"),
    k("speechVoice_en", "string"),
    e("englishAccent", &["en-US", "en-GB"]),
    e("deepSeekVoice", &["stella", "tide"]),
    k("launchAtLogin", "bool"),
    k("showStatusBarName", "bool"),
    k("autoCheckForUpdates", "bool"),
    k("hotkey_selection", "string"),
    k("hotkey_input", "string"),
    k("hotkey_screenshot", "string"),
    k("hotkey_silentOCR", "string"),
    k("soul_accuracy_first", "bool"),
    k("soul_keep_terminology", "bool"),
    k("soul_show_alternatives", "bool"),
    k("soul_formal_style", "bool"),
    k("soul_explain_when_needed", "bool"),
    k("soul_use_memory", "bool"),
];

/// Secret key names that must never appear in a backup; finding one on
/// import rejects the whole package (a normal export never produces
/// them, so presence means tampering or a third-party forgery).
pub fn is_secret_key(name: &str) -> bool {
    matches!(name, "apiKey" | "deepLKey" | "deepSeekTTSKey")
        || name.starts_with("secretConfigured_")
}

fn spec_for(name: &str) -> Option<&'static KeySpec> {
    SETTINGS_ALLOWLIST.iter().find(|s| s.name == name)
}

/// Validate one entry against its spec; returns a warning when skipped.
fn check_entry(spec: &KeySpec, entry: &SettingValue) -> Option<String> {
    if entry.kind != spec.kind {
        return Some(format!("跳过格式不符的设置键 {}", spec.name));
    }
    match spec.kind {
        "bool" => {
            if !entry.value.is_boolean() {
                return Some(format!("跳过类型不符的设置键 {}", spec.name));
            }
        }
        "double" => {
            if !entry.value.is_number() {
                return Some(format!("跳过类型不符的设置键 {}", spec.name));
            }
        }
        _ => {
            let Some(s) = entry.value.as_str() else {
                return Some(format!("跳过类型不符的设置键 {}", spec.name));
            };
            if let Some(allowed) = spec.allowed {
                if !allowed.contains(&s) {
                    return Some(format!("跳过取值非法的设置键 {}={s}", spec.name));
                }
            }
            if spec.name.starts_with("hotkey_") {
                let parts: Vec<&str> = s.split(',').collect();
                let ok = parts.len() == 2
                    && parts[0].parse::<u16>().is_ok()
                    && parts[1].parse::<u64>().is_ok();
                if !ok {
                    return Some(format!("跳过无法解析的快捷键 {}", spec.name));
                }
            }
        }
    }
    None
}

/// Export side: keep only allowlisted, well-typed keys actually
/// present. Secret keys in the shell's map are dropped with a warning
/// (plaintext residue on the exporting machine), never exported.
pub fn collect_settings(current: &SettingsMap) -> (SettingsMap, Vec<String>) {
    let mut out = SettingsMap::new();
    let mut warnings = Vec::new();
    for spec in SETTINGS_ALLOWLIST {
        if let Some(entry) = current.get(spec.name) {
            match check_entry(spec, entry) {
                None => {
                    out.insert(spec.name.to_string(), entry.clone());
                }
                Some(w) => warnings.push(w),
            }
        }
    }
    for secret in ["apiKey", "deepLKey", "deepSeekTTSKey"] {
        if current
            .get(secret)
            .and_then(|v| v.value.as_str())
            .is_some_and(|s| !s.is_empty())
        {
            warnings.push(format!(
                "本机存在 {secret} 明文残留，未导出，建议重新保存 Key 以迁入钥匙串"
            ));
        }
    }
    (out, warnings)
}

/// Import side: secret key name rejects the whole package; unknown
/// keys and invalid values are skipped with warnings (forward compat).
pub fn validate_settings(raw: &serde_json::Value) -> Result<(SettingsMap, Vec<String>)> {
    let obj = raw
        .as_object()
        .ok_or_else(|| CoreError::invalid("settings.json 无法解析，整包拒绝"))?;
    let mut out = SettingsMap::new();
    let mut warnings = Vec::new();
    for (name, value) in obj {
        if is_secret_key(name) {
            return Err(CoreError::invalid(format!(
                "备份 settings 含机密键 {name}，整包拒绝（正常导出永不包含）"
            )));
        }
        let Some(spec) = spec_for(name) else {
            warnings.push(format!("忽略未知设置键 {name}"));
            continue;
        };
        let entry: SettingValue = match serde_json::from_value(value.clone()) {
            Ok(e) => e,
            Err(_) => {
                warnings.push(format!("跳过格式不符的设置键 {name}"));
                continue;
            }
        };
        match check_entry(spec, &entry) {
            None => {
                out.insert(name.clone(), entry);
            }
            Some(w) => warnings.push(w),
        }
    }
    Ok((out, warnings))
}

/// Apply validated backup settings onto the shell's current map.
/// Replace: allowlisted keys follow the backup (present = write,
/// absent = delete back to default); non-allowlist keys untouched.
/// Merge: only fill keys missing locally; `clipboardWatch=true` is
/// never auto-filled. Replace with `clipboardWatch=true` requires the
/// shell's second confirmation, otherwise it lands as false.
/// Returns (new map, report lines).
pub fn apply_settings(
    backup: &SettingsMap,
    current: &SettingsMap,
    replace: bool,
    clipboard_watch_confirmed: bool,
) -> (SettingsMap, Vec<String>) {
    let mut next = current.clone();
    let mut applied: Vec<String> = Vec::new();
    let mut skipped: Vec<String> = Vec::new();
    for spec in SETTINGS_ALLOWLIST {
        let entry = backup.get(spec.name);
        if replace {
            match entry {
                Some(entry) => {
                    if spec.name == "clipboardWatch"
                        && entry.as_bool() == Some(true)
                        && !clipboard_watch_confirmed
                    {
                        next.insert(spec.name.into(), SettingValue::bool(false));
                        skipped.push("clipboardWatch（未确认监听，落为关）".into());
                    } else {
                        next.insert(spec.name.into(), entry.clone());
                        applied.push(spec.name.into());
                    }
                }
                None => {
                    next.remove(spec.name);
                }
            }
        } else if let Some(entry) = entry {
            if next.contains_key(spec.name) {
                skipped.push(spec.name.into());
            } else if spec.name == "clipboardWatch" && entry.as_bool() == Some(true) {
                skipped.push("clipboardWatch（合并模式不自动开启监听）".into());
            } else {
                next.insert(spec.name.into(), entry.clone());
                applied.push(spec.name.into());
            }
        }
    }
    let line = format!(
        "设置{}：写入 {} 项{}",
        if replace { "覆盖" } else { "合并" },
        applied.len(),
        if skipped.is_empty() {
            String::new()
        } else {
            format!("，跳过 {}", skipped.join("、"))
        }
    );
    (next, vec![line])
}

/// Keys the user must re-enter after import, inferred from the
/// resulting settings and which secrets the shell already has in its
/// secret store (`configured` holds account names like "apiKey").
pub fn keys_needed(
    resulting: &SettingsMap,
    configured: &std::collections::BTreeSet<String>,
) -> Vec<String> {
    let get = |k: &str| resulting.get(k).and_then(|v| v.as_str());
    let mut needs = Vec::new();
    if get("engine") == Some("openAI") && !configured.contains("apiKey") {
        needs.push("AI API Key".into());
    }
    if get("engine") == Some("deepL") && !configured.contains("deepLKey") {
        needs.push("DeepL Key".into());
    }
    if get("speechEngine") == Some("deepseek")
        && !configured.contains("deepSeekTTSKey")
        && !configured.contains("apiKey")
    {
        needs.push("DeepSeek TTS Key".into());
    }
    needs
}

// ---------------------------------------------------------------- history

/// `history.json` record, field-for-field the Mac `HistoryRecord`.
/// `date` is a JSON number of seconds since 2001-01-01 (Swift `Date`
/// Codable default), NOT a Unix timestamp.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct HistoryRecord {
    pub id: String,
    pub source: String,
    pub translation: String,
    pub engine: String,
    pub date: f64,
    pub favorite: bool,
    #[serde(rename = "sourceLang")]
    pub source_lang: String,
    #[serde(rename = "targetLang")]
    pub target_lang: String,
    #[serde(default = "one")]
    pub count: i64,
}

fn one() -> i64 {
    1
}

pub const HISTORY_MAX_RECORDS: usize = 500;

pub fn decode_history(data: &[u8]) -> Result<Vec<HistoryRecord>> {
    let records: Vec<HistoryRecord> = serde_json::from_slice(data)
        .map_err(|_| CoreError::invalid("history.json 无法解析，整包拒绝"))?;
    // Swift decodes `id` as UUID and rejects malformed values; mirror it.
    for r in &records {
        let ok = r.id.len() == 36
            && r.id.chars().enumerate().all(|(i, c)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    c == '-'
                } else {
                    c.is_ascii_hexdigit()
                }
            });
        if !ok {
            return Err(CoreError::invalid("history.json 无法解析，整包拒绝"));
        }
    }
    Ok(records)
}

/// Merge by `source` (HistoryStore's dedupe key): favorite OR, count
/// max, newer record wins translation/engine/langs/date. Sorted by
/// date desc; over the 500 cap favorites are all kept and non-favorites
/// truncated newest-first, with the truncated count reported.
/// Identical to the Mac `mergeHistory`.
pub fn merge_history(
    local: &[HistoryRecord],
    backup: &[HistoryRecord],
) -> (Vec<HistoryRecord>, usize) {
    let mut by_source: BTreeMap<String, HistoryRecord> = BTreeMap::new();
    let mut order: Vec<String> = Vec::new();
    for rec in local.iter().chain(backup.iter()) {
        if let Some(old) = by_source.get_mut(&rec.source) {
            if rec.date >= old.date {
                old.translation = rec.translation.clone();
                old.engine = rec.engine.clone();
                old.source_lang = rec.source_lang.clone();
                old.target_lang = rec.target_lang.clone();
            }
            old.date = old.date.max(rec.date);
            old.favorite = old.favorite || rec.favorite;
            old.count = old.count.max(rec.count);
        } else {
            by_source.insert(rec.source.clone(), rec.clone());
            order.push(rec.source.clone());
        }
    }
    let mut merged: Vec<HistoryRecord> = order
        .iter()
        .filter_map(|s| by_source.get(s).cloned())
        .collect();
    merged.sort_by(|a, b| {
        b.date
            .partial_cmp(&a.date)
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    // id collisions (same id, different source) get a fresh UUID.
    let mut seen: Vec<String> = Vec::new();
    for rec in merged.iter_mut() {
        if seen.contains(&rec.id) {
            rec.id = uuid_v7().to_uppercase();
        }
        seen.push(rec.id.clone());
    }
    let mut truncated = 0usize;
    if merged.len() > HISTORY_MAX_RECORDS {
        let favorites: Vec<HistoryRecord> = merged.iter().filter(|r| r.favorite).cloned().collect();
        let rest: Vec<HistoryRecord> = merged.iter().filter(|r| !r.favorite).cloned().collect();
        let keep_rest = HISTORY_MAX_RECORDS.saturating_sub(favorites.len());
        truncated = rest.len() - keep_rest.min(rest.len());
        merged = favorites
            .into_iter()
            .chain(rest.into_iter().take(keep_rest))
            .collect();
        merged.sort_by(|a, b| {
            b.date
                .partial_cmp(&a.date)
                .unwrap_or(std::cmp::Ordering::Equal)
        });
    }
    (merged, truncated)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn rec(source: &str, date: f64, favorite: bool, count: i64) -> HistoryRecord {
        HistoryRecord {
            id: uuid_v7().to_uppercase(),
            source: source.into(),
            translation: format!("译:{source}"),
            engine: "googleFree".into(),
            date,
            favorite,
            source_lang: "en".into(),
            target_lang: "zh".into(),
            count,
        }
    }

    #[test]
    fn secret_key_rejects_whole_package() {
        let raw = json!({"apiKey": {"type": "string", "value": "sk-x"}});
        assert!(validate_settings(&raw).is_err());
        let raw = json!({"secretConfigured_apiKey": {"type": "bool", "value": true}});
        assert!(validate_settings(&raw).is_err());
    }

    #[test]
    fn unknown_and_invalid_settings_skipped_with_warnings() {
        let raw = json!({
            "engine": {"type": "string", "value": "bogusEngine"},
            "futureKey": {"type": "bool", "value": true},
            "autoDetect": {"type": "bool", "value": true},
            "hotkey_selection": {"type": "string", "value": "not-a-hotkey"},
            "deepSeekVoice": {"type": "string", "value": "stella"}
        });
        let (values, warnings) = validate_settings(&raw).unwrap();
        assert_eq!(values.len(), 2);
        assert!(values.contains_key("autoDetect"));
        assert!(values.contains_key("deepSeekVoice"));
        assert_eq!(warnings.len(), 3);
    }

    #[test]
    fn collect_drops_secrets_with_warning() {
        let mut current = SettingsMap::new();
        current.insert("engine".into(), SettingValue::string("openAI"));
        current.insert("apiKey".into(), SettingValue::string("sk-secret"));
        current.insert("windowWidth".into(), SettingValue::string("800"));
        let (collected, warnings) = collect_settings(&current);
        assert_eq!(collected.len(), 1);
        assert!(!collected.contains_key("apiKey"));
        assert_eq!(warnings.len(), 1);
    }

    #[test]
    fn merge_settings_fills_missing_only_and_never_clipboard_watch() {
        let mut backup = SettingsMap::new();
        backup.insert("engine".into(), SettingValue::string("deepL"));
        backup.insert("clipboardWatch".into(), SettingValue::bool(true));
        backup.insert("autoSpeak".into(), SettingValue::bool(true));
        let mut current = SettingsMap::new();
        current.insert("engine".into(), SettingValue::string("googleFree"));
        let (next, _) = apply_settings(&backup, &current, false, false);
        assert_eq!(next["engine"].as_str(), Some("googleFree"));
        assert!(!next.contains_key("clipboardWatch"));
        assert_eq!(next["autoSpeak"].as_bool(), Some(true));
    }

    #[test]
    fn replace_settings_deletes_absent_and_gates_clipboard_watch() {
        let mut backup = SettingsMap::new();
        backup.insert("clipboardWatch".into(), SettingValue::bool(true));
        let mut current = SettingsMap::new();
        current.insert("engine".into(), SettingValue::string("openAI"));
        current.insert("customShellKey".into(), SettingValue::string("keep"));
        let (next, _) = apply_settings(&backup, &current, true, false);
        assert!(!next.contains_key("engine")); // absent in backup -> default
        assert_eq!(next["clipboardWatch"].as_bool(), Some(false));
        assert_eq!(next["customShellKey"].as_str(), Some("keep")); // non-allowlist untouched
        let (next, _) = apply_settings(&backup, &current, true, true);
        assert_eq!(next["clipboardWatch"].as_bool(), Some(true));
    }

    #[test]
    fn history_merge_dedupes_and_caps() {
        let local = vec![rec("brake", 100.0, false, 2), rec("break", 90.0, true, 1)];
        let mut newer = rec("brake", 200.0, true, 1);
        newer.translation = "制动".into();
        let backup = vec![newer, rec("clutch", 50.0, false, 3)];
        let (merged, truncated) = merge_history(&local, &backup);
        assert_eq!(truncated, 0);
        assert_eq!(merged.len(), 3);
        let brake = merged.iter().find(|r| r.source == "brake").unwrap();
        assert!(brake.favorite);
        assert_eq!(brake.count, 2);
        assert_eq!(brake.translation, "制动");
        assert_eq!(merged[0].source, "brake"); // newest first

        // Cap: 600 non-favorites + 10 favorites -> 500 kept, favorites all in.
        let many: Vec<HistoryRecord> = (0..600)
            .map(|i| rec(&format!("w{i}"), i as f64, false, 1))
            .chain((0..10).map(|i| rec(&format!("fav{i}"), i as f64, true, 1)))
            .collect();
        let (merged, truncated) = merge_history(&many, &[]);
        assert_eq!(merged.len(), HISTORY_MAX_RECORDS);
        assert_eq!(merged.iter().filter(|r| r.favorite).count(), 10);
        assert_eq!(truncated, 110);
    }

    #[test]
    fn history_decode_rejects_bad_uuid() {
        let bad = br#"[{"id":"nope","source":"a","translation":"b","engine":"g","date":1,"favorite":false,"sourceLang":"en","targetLang":"zh","count":1}]"#;
        assert!(decode_history(bad).is_err());
    }
}
