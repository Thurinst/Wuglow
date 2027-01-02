//! Translation scheduling (§2): language detection, engine routing
//! (Google / AI / DeepL), memory injection, result validation.
//!
//! - Direction is a preference, not a limit: source is auto-detected,
//!   target defaults to the user's setting, and same-language output
//!   (zh->zh, en->en) is avoided by flipping to the paired language.
//! - Actual engine is always reported; fallback is explicit, never silent.
//! - Glossary entries are strong constraints: injected into the AI prompt
//!   and enforced by post-substitution for Google/DeepL. Cache key includes
//!   `memory_version`, so glossary edits invalidate stale results.
//! - API keys arrive via SecretString from the shell; never persisted here.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use wuglow_memory::{GlossaryEntry, MemoryStore};
use wuglow_types::{
    Action, ClientSource, CoreError, EngineId, Entry, EventDraft, Lang, Result, SecretString,
};

// ---------------------------------------------------------- language detect

/// Script-based detection, sufficient for routing (engines refine it).
/// Returns base tags; English defaults to en-US unless caller prefers en-GB.
pub fn detect_lang(text: &str) -> Lang {
    let mut counts = [0usize; 6]; // han, kana, hangul, cyrillic, arabic, latin
    for c in text.chars() {
        match c {
            '\u{4e00}'..='\u{9fff}' | '\u{3400}'..='\u{4dbf}' => counts[0] += 1,
            '\u{3040}'..='\u{30ff}' => counts[1] += 1,
            '\u{ac00}'..='\u{d7a3}' => counts[2] += 1,
            '\u{0400}'..='\u{04ff}' => counts[3] += 1,
            '\u{0600}'..='\u{06ff}' => counts[4] += 1,
            'a'..='z' | 'A'..='Z' | '\u{00c0}'..='\u{024f}' => counts[5] += 1,
            _ => {}
        }
    }
    // Kana presence means Japanese even with kanji mixed in.
    if counts[1] > 0 {
        return Lang::ja();
    }
    let (idx, _) = counts.iter().enumerate().max_by_key(|(_, n)| **n).unwrap();
    match idx {
        0 => Lang::zh_cn(),
        2 => Lang::ko(),
        3 => Lang::new("ru"),
        4 => Lang::new("ar"),
        _ => Lang::en_us(),
    }
}

/// Resolve (source, target): detect source when auto; if target would equal
/// source language, flip target to the paired language (zh<->en, else zh).
pub fn resolve_direction(
    text: &str,
    source_pref: &Lang,
    target_pref: &Lang,
) -> (Lang, Lang, bool) {
    let source = if source_pref.is_auto() {
        detect_lang(text)
    } else {
        source_pref.clone()
    };
    let mut target = if target_pref.is_auto() {
        Lang::zh_cn()
    } else {
        target_pref.clone()
    };
    let mut flipped = false;
    if source.same_language(&target) {
        target = if source.base() == "zh" {
            Lang::en_us()
        } else {
            Lang::zh_cn()
        };
        flipped = true;
    }
    (source, target, flipped)
}

// ------------------------------------------------------------------- engines

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TranslateRequest {
    pub text: String,
    pub source_lang: Lang,
    pub target_lang: Lang,
    pub entry: Entry,
    pub source: ClientSource,
    pub app_context: Option<String>,
    pub idempotency_key: String,
}

impl TranslateRequest {
    pub fn new(text: impl Into<String>, target_lang: Lang) -> Self {
        Self {
            text: text.into(),
            source_lang: Lang::auto(),
            target_lang,
            entry: Entry::MainWindow,
            source: ClientSource::Unknown,
            app_context: None,
            idempotency_key: wuglow_types::uuid_v7(),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct EngineAttempt {
    pub engine: EngineId,
    pub error: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TranslateResult {
    pub text: String,
    pub source_lang: Lang,
    pub target_lang: Lang,
    /// Actual engine that produced the result — UI must display this.
    pub actual_engine: EngineId,
    pub fell_back: bool,
    pub target_flipped: bool,
    pub attempts: Vec<EngineAttempt>,
    /// Glossary terms enforced on this result.
    pub memory_applied: Vec<String>,
    pub from_cache: bool,
}

pub trait TranslateEngine: Send + Sync {
    fn id(&self) -> EngineId;
    /// `glossary` is provided for prompt injection (AI); other engines may
    /// ignore it — the service enforces terms post-hoc for them.
    fn translate(
        &self,
        text: &str,
        source: &Lang,
        target: &Lang,
        glossary: &[GlossaryEntry],
    ) -> Result<String>;
}

fn http_err(engine: &str, e: ureq::Error) -> CoreError {
    match e {
        ureq::Error::Status(401 | 403, _) => {
            CoreError::unauthorized(format!("{engine}: unauthorized (check API key)"))
        }
        ureq::Error::Status(429, _) => {
            CoreError::new(wuglow_types::ErrorCode::RateLimited, format!("{engine}: rate limited"))
        }
        other => CoreError::network(format!("{engine}: {other}")),
    }
}

/// Google Translate free endpoint (same host the extension already uses).
pub struct GoogleEngine;
impl TranslateEngine for GoogleEngine {
    fn id(&self) -> EngineId {
        EngineId::Google
    }
    fn translate(&self, text: &str, source: &Lang, target: &Lang, _g: &[GlossaryEntry]) -> Result<String> {
        let resp = ureq::get("https://translate.googleapis.com/translate_a/single")
            .query("client", "gtx")
            .query("sl", source.base())
            .query("tl", target.base())
            .query("dt", "t")
            .query("q", text)
            .timeout(std::time::Duration::from_secs(15))
            .call()
            .map_err(|e| http_err("google", e))?;
        let v: serde_json::Value = resp
            .into_json()
            .map_err(|e| CoreError::network(format!("google parse: {e}")))?;
        parse_google_response(&v)
            .ok_or_else(|| CoreError::engine_unavailable("google returned no translation"))
    }
}

pub fn parse_google_response(v: &serde_json::Value) -> Option<String> {
    let segments = v.get(0)?.as_array()?;
    let mut out = String::new();
    for seg in segments {
        if let Some(s) = seg.get(0).and_then(|x| x.as_str()) {
            out.push_str(s);
        }
    }
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

/// DeepL API (free or pro host chosen by key suffix `:fx`).
pub struct DeeplEngine {
    api_key: Option<SecretString>,
}
impl DeeplEngine {
    pub fn new(api_key: Option<SecretString>) -> Self {
        Self { api_key }
    }
}
impl TranslateEngine for DeeplEngine {
    fn id(&self) -> EngineId {
        EngineId::Deepl
    }
    fn translate(&self, text: &str, source: &Lang, target: &Lang, _g: &[GlossaryEntry]) -> Result<String> {
        let key = self
            .api_key
            .as_ref()
            .filter(|k| !k.is_empty())
            .ok_or_else(|| CoreError::unauthorized("DeepL 未配置 API Key"))?;
        let host = if key.expose().ends_with(":fx") {
            "https://api-free.deepl.com"
        } else {
            "https://api.deepl.com"
        };
        let resp = ureq::post(&format!("{host}/v2/translate"))
            .set("Authorization", &format!("DeepL-Auth-Key {}", key.expose()))
            .timeout(std::time::Duration::from_secs(15))
            .send_json(serde_json::json!({
                "text": [text],
                "source_lang": source.base().to_uppercase(),
                "target_lang": deepl_target(target),
            }))
            .map_err(|e| http_err("deepl", e))?;
        let v: serde_json::Value = resp
            .into_json()
            .map_err(|e| CoreError::network(format!("deepl parse: {e}")))?;
        v.get("translations")
            .and_then(|t| t.get(0))
            .and_then(|t| t.get("text"))
            .and_then(|t| t.as_str())
            .map(String::from)
            .ok_or_else(|| CoreError::engine_unavailable("deepl returned no translation"))
    }
}

fn deepl_target(target: &Lang) -> String {
    match target.as_str() {
        "en-US" => "EN-US".into(),
        "en-GB" => "EN-GB".into(),
        "zh-CN" | "zh" => "ZH".into(),
        _ => target.base().to_uppercase(),
    }
}

/// OpenAI-compatible chat endpoint (DeepSeek / OpenAI / user-added API).
/// Glossary + abbreviation rules go into the system prompt.
pub struct AiEngine {
    pub base_url: String,
    pub model: String,
    api_key: Option<SecretString>,
}
impl AiEngine {
    pub fn new(base_url: impl Into<String>, model: impl Into<String>, api_key: Option<SecretString>) -> Self {
        Self {
            base_url: base_url.into().trim_end_matches('/').to_string(),
            model: model.into(),
            api_key,
        }
    }
}
impl TranslateEngine for AiEngine {
    fn id(&self) -> EngineId {
        EngineId::Ai
    }
    fn translate(&self, text: &str, source: &Lang, target: &Lang, glossary: &[GlossaryEntry]) -> Result<String> {
        let key = self
            .api_key
            .as_ref()
            .filter(|k| !k.is_empty())
            .ok_or_else(|| CoreError::unauthorized("AI 翻译未配置 API Key"))?;
        let mut system = format!(
            "You are a professional translator. Translate the user text from {} to {}. \
             Output only the translation. Keep abbreviations and proper nouns in their \
             original form; for a standalone abbreviation give its full form plus a brief \
             meaning. Prefer the professional sense of technical terms.",
            source.as_str(),
            target.as_str()
        );
        if !glossary.is_empty() {
            system.push_str("\nMandatory glossary (use exactly these renderings):");
            for g in glossary {
                system.push_str(&format!("\n- {} => {}", g.term, g.translation));
            }
        }
        let resp = ureq::post(&format!("{}/chat/completions", self.base_url))
            .set("Authorization", &format!("Bearer {}", key.expose()))
            .timeout(std::time::Duration::from_secs(30))
            .send_json(serde_json::json!({
                "model": self.model,
                "messages": [
                    {"role": "system", "content": system},
                    {"role": "user", "content": text},
                ],
                "temperature": 0.2,
            }))
            .map_err(|e| http_err("ai", e))?;
        let v: serde_json::Value = resp
            .into_json()
            .map_err(|e| CoreError::network(format!("ai parse: {e}")))?;
        v.get("choices")
            .and_then(|c| c.get(0))
            .and_then(|c| c.get("message"))
            .and_then(|m| m.get("content"))
            .and_then(|c| c.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| CoreError::engine_unavailable("ai returned empty translation"))
    }
}

// ------------------------------------------------------------------- service

/// Read-only memory view for injection (memory never depends on translate).
pub trait GlossarySource: Send + Sync {
    fn glossary(&self) -> Vec<GlossaryEntry>;
    fn memory_version(&self) -> i64;
}
impl GlossarySource for Arc<MemoryStore> {
    fn glossary(&self) -> Vec<GlossaryEntry> {
        GlossarySource::glossary(self.as_ref())
    }
    fn memory_version(&self) -> i64 {
        GlossarySource::memory_version(self.as_ref())
    }
}
impl GlossarySource for MemoryStore {
    fn glossary(&self) -> Vec<GlossaryEntry> {
        self.glossary_entries().unwrap_or_default()
    }
    fn memory_version(&self) -> i64 {
        MemoryStore::memory_version(self).unwrap_or(1)
    }
}

pub struct TranslateService {
    engines: Vec<Box<dyn TranslateEngine>>,
    order: Vec<EngineId>,
    memory: Option<Arc<dyn GlossarySource>>,
    cache: Mutex<HashMap<String, TranslateResult>>,
}

impl TranslateService {
    pub fn new(
        engines: Vec<Box<dyn TranslateEngine>>,
        order: Vec<EngineId>,
        memory: Option<Arc<dyn GlossarySource>>,
    ) -> Self {
        Self {
            engines,
            order: if order.is_empty() {
                vec![EngineId::Google, EngineId::Ai, EngineId::Deepl]
            } else {
                order
            },
            memory,
            cache: Mutex::new(HashMap::new()),
        }
    }

    fn engine(&self, id: EngineId) -> Option<&dyn TranslateEngine> {
        self.engines.iter().find(|e| e.id() == id).map(|e| e.as_ref())
    }

    pub fn translate(&self, req: &TranslateRequest) -> Result<TranslateResult> {
        if req.text.trim().is_empty() {
            return Err(CoreError::invalid("translate text must not be empty"));
        }
        let (source, target, flipped) =
            resolve_direction(&req.text, &req.source_lang, &req.target_lang);
        let glossary = self.memory.as_ref().map(|m| m.glossary()).unwrap_or_default();
        let relevant: Vec<GlossaryEntry> = glossary
            .into_iter()
            .filter(|g| req.text.to_lowercase().contains(&g.term.to_lowercase()))
            .collect();
        let memory_version = self.memory.as_ref().map(|m| m.memory_version()).unwrap_or(0);
        let cache_key = format!(
            "{}|{}|{}|mv{}|{}",
            source.as_str(),
            target.as_str(),
            self.order.iter().map(|e| e.as_str()).collect::<Vec<_>>().join(","),
            memory_version,
            req.text
        );
        if let Some(hit) = self.cache.lock().unwrap().get(&cache_key).cloned() {
            return Ok(TranslateResult {
                from_cache: true,
                ..hit
            });
        }
        let mut attempts = Vec::new();
        for (idx, eid) in self.order.iter().enumerate() {
            let Some(engine) = self.engine(*eid) else {
                attempts.push(EngineAttempt {
                    engine: *eid,
                    error: "engine not registered".into(),
                });
                continue;
            };
            match engine.translate(&req.text, &source, &target, &relevant) {
                Ok(raw) => {
                    let (text, applied) = enforce_glossary(&raw, &req.text, &relevant);
                    let result = TranslateResult {
                        text,
                        source_lang: source.clone(),
                        target_lang: target.clone(),
                        actual_engine: *eid,
                        fell_back: idx > 0,
                        target_flipped: flipped,
                        attempts,
                        memory_applied: applied,
                        from_cache: false,
                    };
                    self.cache
                        .lock()
                        .unwrap()
                        .insert(cache_key, result.clone());
                    return Ok(result);
                }
                Err(e) => attempts.push(EngineAttempt {
                    engine: *eid,
                    error: e.message,
                }),
            }
        }
        Err(CoreError::engine_unavailable(format!(
            "all translation engines failed: {}",
            attempts
                .iter()
                .map(|a| format!("{}({})", a.engine, a.error))
                .collect::<Vec<_>>()
                .join("; ")
        )))
    }
}

/// Strong-constraint enforcement: if the source contains a glossary term but
/// the output lacks its mandated rendering, substitute the term occurrence
/// (case-insensitive) — and report which terms were applied.
pub fn enforce_glossary(
    output: &str,
    source_text: &str,
    glossary: &[GlossaryEntry],
) -> (String, Vec<String>) {
    let mut text = output.to_string();
    let mut applied = Vec::new();
    for g in glossary {
        if !source_text.to_lowercase().contains(&g.term.to_lowercase()) {
            continue;
        }
        if text.contains(&g.translation) {
            applied.push(g.term.clone());
            continue;
        }
        // Replace a leftover source term in the output, if present.
        if let Some(pos) = text.to_lowercase().find(&g.term.to_lowercase()) {
            text.replace_range(pos..pos + g.term.len(), &g.translation);
            applied.push(g.term.clone());
        }
    }
    (text, applied)
}

/// L0 draft for a successful translation (caller records it; success only).
pub fn event_draft_for(req: &TranslateRequest, result: &TranslateResult) -> EventDraft {
    let mut d = EventDraft::new(Action::Translate, req.entry, req.source, req.text.clone());
    d.idempotency_key = req.idempotency_key.clone();
    d.source_lang = Some(result.source_lang.clone());
    d.target_lang = Some(result.target_lang.clone());
    d.translation_text = Some(result.text.clone());
    d.engine = Some(result.actual_engine);
    d.app_context = req.app_context.clone();
    d
}

#[cfg(test)]
mod tests {
    use super::*;

    struct FakeEngine {
        id: EngineId,
        fail: bool,
        output: String,
    }
    impl TranslateEngine for FakeEngine {
        fn id(&self) -> EngineId {
            self.id
        }
        fn translate(&self, _t: &str, _s: &Lang, _tg: &Lang, _g: &[GlossaryEntry]) -> Result<String> {
            if self.fail {
                Err(CoreError::network("down"))
            } else {
                Ok(self.output.clone())
            }
        }
    }

    #[test]
    fn detect_languages() {
        assert_eq!(detect_lang("刹车失灵").as_str(), "zh-CN");
        assert_eq!(detect_lang("brake failure").as_str(), "en-US");
        assert_eq!(detect_lang("ブレーキ故障").as_str(), "ja");
        assert_eq!(detect_lang("브레이크").as_str(), "ko");
        assert_eq!(detect_lang("тормоз").as_str(), "ru");
    }

    #[test]
    fn same_language_target_flips() {
        let (s, t, flipped) = resolve_direction("hello world", &Lang::auto(), &Lang::en_us());
        assert_eq!(s.as_str(), "en-US");
        assert_eq!(t.as_str(), "zh-CN");
        assert!(flipped);
        let (_, t2, f2) = resolve_direction("你好", &Lang::auto(), &Lang::zh_cn());
        assert_eq!(t2.as_str(), "en-US");
        assert!(f2);
    }

    #[test]
    fn router_fallback_explicit_and_cache() {
        let svc = TranslateService::new(
            vec![
                Box::new(FakeEngine { id: EngineId::Google, fail: true, output: String::new() }),
                Box::new(FakeEngine { id: EngineId::Ai, fail: false, output: "刹车".into() }),
            ],
            vec![EngineId::Google, EngineId::Ai],
            None,
        );
        let req = TranslateRequest::new("brake", Lang::zh_cn());
        let r = svc.translate(&req).unwrap();
        assert_eq!(r.actual_engine, EngineId::Ai);
        assert!(r.fell_back);
        assert_eq!(r.attempts.len(), 1);
        let r2 = svc.translate(&req).unwrap();
        assert!(r2.from_cache);
    }

    #[test]
    fn glossary_enforced_and_google_parse() {
        let g = vec![GlossaryEntry {
            term: "brake".into(),
            translation: "制动".into(),
            domain: "auto-ivi".into(),
            priority: 10,
        }];
        let (text, applied) = enforce_glossary("brake 故障", "brake failure", &g);
        assert_eq!(text, "制动 故障");
        assert_eq!(applied, vec!["brake".to_string()]);
        let v = serde_json::json!([[["刹车", "brake", null, null, 10]], null, "en"]);
        assert_eq!(parse_google_response(&v).unwrap(), "刹车");
    }
}
