//! Native messaging host `com.wuglow.desktop` (§5.2).
//!
//! Framing: 4-byte little-endian length prefix + UTF-8 JSON, ≤1MB/message.
//! Envelope: `{v, id, type, ts, device_id, client, payload}`;
//! response `{v, id, ok, result|error{code,message,retryable}}`.
//! Implemented types: `hello`, `event.record`, `settings.get`,
//! `translate.request`, `tts.speak`, `sync.state`. All of them run
//! through the `wuglow-core` facade (privacy gates, success-only L0,
//! sync queueing in one place). `sync.state` is a purely local snapshot
//! (configured / enabled / login / queued counts); it never queries the
//! server and never claims the cloud is in sync — cloud production
//! deployment is retained/unwired,明示 in the payload (`cloud_state_known:
//! false`, `cloud_query_performed: false`).
//!
//! `translate.request` runs the core translation service (engine routing,
//! glossary/memory injection unless the injection switch is off, explicit
//! fallback) and records the L0 event on success only, subject to the
//! same collect/excluded-domain gates as `event.record`.
//! `tts.speak` runs the core TTS router (selected voice first, then the
//! configured order, actual provider/voice always reported). The host
//! process has no audio player, so synthesized audio returns to the
//! extension as `audio_base64` for playback there, and a system-TTS
//! result returns as a `native_utterance` descriptor; this deviates from
//! the §5.2 sketch ("audio plays on desktop") until the desktop shell
//! embeds the host and supplies a player. A play click is recorded only
//! when the payload sets `record_click: true` (the extension normally
//! reports clicks itself via `event.record`; recording here too would
//! double-count the click口径).
//!
//! API keys never come from the extension: the shell injects them via
//! environment (`WUGLOW_DEEPL_API_KEY`, `WUGLOW_DEEPSEEK_API_KEY`,
//! `WUGLOW_AI_API_KEY` + `WUGLOW_AI_BASE_URL`/`WUGLOW_AI_MODEL`).
//! Every `api_endpoints` entry in settings becomes an `api:<tag>:*`
//! TTS provider (base_url + resolved tts_model from the settings
//! mapping); its key is injected from `WUGLOW_SECRET_<SLOT>` where
//! SLOT is the endpoint's `secret_ref` uppercased with non-alphanumerics
//! as `_` (e.g. slot `api_key:openai` -> `WUGLOW_SECRET_API_KEY_OPENAI`),
//! falling back to `WUGLOW_AI_API_KEY` for the first endpoint. Keys are
//! never read from settings JSON or the extension payload. Without a
//! key the AI/DeepL/DeepSeek/API paths fail explicitly and routing
//! falls back — Google translate and Edge TTS work keyless.
//!
//! Safety: schema-validated payloads, 60/min rate limit, no instruction
//! strings executed, `app_context` must be a bare domain (no URL path or
//! query — token leakage guard), excluded domains / collection-off are
//! blocked at this boundary and reported as `recorded:false`.
//!
//! Storage: `--db <path>` or `$WUGLOW_DB`; otherwise in-memory (reported
//! in `hello`). Settings: `$WUGLOW_SETTINGS` JSON file, else defaults.

use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;
use wuglow_core::WuglowCore;
use wuglow_memory::MemoryStore;
use wuglow_privacy::{identifiers_for, mask_email, validate_bare_domain, Platform};
use wuglow_settings::Settings;
use wuglow_sync::SyncClient;
use wuglow_translate::{
    detect_lang, AiEngine, DeeplEngine, GoogleEngine, TranslateEngine, TranslateRequest,
    TranslateService,
};
use wuglow_tts::{
    ApiTtsProvider, AudioOutput, DeepSeekProvider, EdgeProvider, SpeakRequest, SystemProvider,
    TtsProvider, TtsRouter,
};
use wuglow_types::{
    Action, ClientSource, CoreError, EngineId, Entry, EventDraft, Lang, ProviderId, SecretString,
};

const MAX_MESSAGE: usize = 1024 * 1024;
const RATE_LIMIT_PER_MIN: usize = 60;
const MAX_TRANSLATE_CHARS: usize = 5000;
const MAX_TTS_CHARS: usize = 1000;
/// Base64 audio must fit one native-messaging frame (≤1MB) with envelope.
const MAX_AUDIO_BASE64: usize = 900_000;
const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");

fn read_message(r: &mut impl Read) -> io::Result<Option<Vec<u8>>> {
    let mut len_buf = [0u8; 4];
    match r.read_exact(&mut len_buf) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_le_bytes(len_buf) as usize;
    if len > MAX_MESSAGE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("message too large: {len} > {MAX_MESSAGE}"),
        ));
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf)?;
    Ok(Some(buf))
}

fn write_message(w: &mut impl Write, payload: &[u8]) -> io::Result<()> {
    w.write_all(&(payload.len() as u32).to_le_bytes())?;
    w.write_all(payload)?;
    w.flush()
}

struct Host {
    /// The facade owns store/settings/translator/tts/sync and every
    /// privacy gate; the host is framing + payload validation only.
    core: WuglowCore,
    storage: &'static str,
    hits: Vec<Instant>,
}

fn sync_client_for(settings: &Settings) -> SyncClient {
    SyncClient::new(
        settings.sync_server_url.clone(),
        settings
            .device_id
            .clone()
            .unwrap_or_else(|| wuglow_types::DeviceId::new("unassigned")),
    )
}

fn env_secret(name: &str) -> Option<SecretString> {
    std::env::var(name)
        .ok()
        .filter(|v| !v.trim().is_empty())
        .map(SecretString::new)
}

/// Build the translation service from settings + shell-injected keys.
/// Glossary/memory injection is wired only when the injection switch is on.
fn build_translator(store: &Arc<MemoryStore>, settings: &Settings) -> TranslateService {
    let endpoint = settings.api_endpoints.first();
    let ai_base = std::env::var("WUGLOW_AI_BASE_URL")
        .ok()
        .filter(|v| !v.trim().is_empty())
        .or_else(|| endpoint.map(|e| e.base_url.clone()))
        .unwrap_or_else(|| "https://api.deepseek.com/v1".to_string());
    let ai_model = std::env::var("WUGLOW_AI_MODEL")
        .ok()
        .filter(|v| !v.trim().is_empty())
        .or_else(|| endpoint.and_then(|e| e.model.clone()))
        .unwrap_or_else(|| "deepseek-chat".to_string());
    let engines: Vec<Box<dyn TranslateEngine>> = vec![
        Box::new(GoogleEngine),
        Box::new(AiEngine::new(
            ai_base,
            ai_model,
            env_secret("WUGLOW_AI_API_KEY"),
        )),
        Box::new(DeeplEngine::new(env_secret("WUGLOW_DEEPL_API_KEY"))),
    ];
    let memory: Option<Arc<dyn wuglow_translate::GlossarySource>> =
        if settings.privacy.memory_injection {
            Some(store.clone())
        } else {
            None
        };
    TranslateService::new(engines, settings.engine_order.clone(), memory)
}

/// Env var the shell injects one endpoint's key through, derived from
/// its SecretStore slot name (`secret_ref`).
fn secret_env_name(slot: &str) -> String {
    let sanitized: String = slot
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_uppercase()
            } else {
                '_'
            }
        })
        .collect();
    format!("WUGLOW_SECRET_{sanitized}")
}

/// Build the TTS router: Edge + system (shell voices not injected into
/// the standalone host; synthesis still returns a native utterance) +
/// DeepSeek + every user API endpoint from the settings mapping.
/// Endpoints whose speech model was not identified are still
/// registered: selecting their voice fails explicitly (no invented
/// model) and routing falls back with the reason in `attempts`.
fn build_tts(settings: &Settings) -> TtsRouter {
    let mut providers: Vec<Box<dyn TtsProvider>> = vec![
        Box::new(EdgeProvider),
        Box::new(SystemProvider::new(Vec::new())),
        Box::new(DeepSeekProvider::new(env_secret("WUGLOW_DEEPSEEK_API_KEY"))),
    ];
    for (i, ep) in settings.api_endpoints.iter().enumerate() {
        let key = env_secret(&secret_env_name(&ep.secret_slot())).or_else(|| {
            // Legacy single-endpoint injection.
            if i == 0 {
                env_secret("WUGLOW_AI_API_KEY")
            } else {
                None
            }
        });
        providers.push(Box::new(ApiTtsProvider::new(
            ep.vendor_tag(),
            if ep.display_name.is_empty() {
                ep.vendor_tag()
            } else {
                ep.display_name.clone()
            },
            ep.base_url.clone(),
            ep.resolved_tts_model(),
            key,
        )));
    }
    TtsRouter::new(providers, settings.tts_provider_order.clone())
}

fn base64_encode(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(TABLE[(n >> 18) as usize & 63] as char);
        out.push(TABLE[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 {
            TABLE[(n >> 6) as usize & 63] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[n as usize & 63] as char
        } else {
            '='
        });
    }
    out
}

/// Shared `app_context` guard: bare domain only (§5.2),判定 in
/// `wuglow-privacy` so every shell rejects URLs the same way.
fn bare_domain(p: &serde_json::Value) -> Result<Option<String>, CoreError> {
    match p.get("app_context").and_then(|v| v.as_str()) {
        Some(ctx) => Ok(Some(validate_bare_domain(ctx)?)),
        None => Ok(None),
    }
}

impl Host {
    fn rate_ok(&mut self) -> bool {
        let now = Instant::now();
        self.hits.retain(|t| now.duration_since(*t).as_secs() < 60);
        if self.hits.len() >= RATE_LIMIT_PER_MIN {
            return false;
        }
        self.hits.push(now);
        true
    }

    fn handle(&mut self, msg: &serde_json::Value) -> serde_json::Value {
        let id = msg.get("id").cloned().unwrap_or(serde_json::Value::Null);
        let result = self.dispatch(msg);
        match result {
            Ok(result) => serde_json::json!({"v":1,"id":id,"ok":true,"result":result}),
            Err(e) => serde_json::json!({
                "v":1,"id":id,"ok":false,
                "error":{"code":e.code.as_str(),"message":e.message,"retryable":e.retryable}
            }),
        }
    }

    fn dispatch(&mut self, msg: &serde_json::Value) -> Result<serde_json::Value, CoreError> {
        if msg.get("v").and_then(|v| v.as_u64()) != Some(1) {
            return Err(CoreError::invalid("envelope v must be 1"));
        }
        if !self.rate_ok() {
            return Err(CoreError::new(
                wuglow_types::ErrorCode::RateLimited,
                "native host rate limit 60/min",
            ));
        }
        let payload = msg.get("payload").cloned().unwrap_or(serde_json::json!({}));
        match msg.get("type").and_then(|t| t.as_str()) {
            Some("hello") => Ok(serde_json::json!({
                "core_version": CORE_VERSION,
                "host": "com.wuglow.desktop",
                "storage": self.storage,
                // Masked email when the shell has logged the sync client
                // in; null otherwise (standalone host never logs in).
                "logged_in_user": self.core.sync_state().ok()
                    .and_then(|st| if st.local.logged_in {
                        st.local.email.map(|e| mask_email(&e))
                    } else { None }),
                "capabilities": ["hello", "event.record", "settings.get",
                                 "translate.request", "tts.speak", "sync.state"],
            })),
            Some("settings.get") => Ok(serde_json::json!({
                "target_lang": self.core.settings().target_lang.as_str(),
                "source_lang_pref": self.core.settings().source_lang_pref.as_str(),
                "voice_provider": self.core.settings().voice_provider.map(|p| p.as_str()),
                "voice_id": self.core.settings().voice_id.as_ref().map(|v| v.as_str()),
                "tts_provider_order": self.core.settings().tts_provider_order.iter().map(|p| p.as_str()).collect::<Vec<_>>(),
                "excluded_domains": identifiers_for(
                    &self.core.settings().excluded_apps, Platform::Browser),
                "collect_events": self.core.settings().privacy.collect_events,
                // Vendor mapping for api:* voices; slot names only, no keys.
                "api_endpoints": self.core.settings().api_endpoints.iter().map(|ep| serde_json::json!({
                    "id": ep.vendor_tag(),
                    "display_name": ep.display_name,
                    "base_url": ep.base_url,
                    "tts_model": ep.resolved_tts_model(),
                    "secret_ref": ep.secret_slot(),
                })).collect::<Vec<_>>(),
            })),
            Some("event.record") => self.record_event(msg, &payload),
            Some("translate.request") => self.translate_request(msg, &payload),
            Some("tts.speak") => self.tts_speak(msg, &payload),
            Some("sync.state") => self.sync_state(),
            Some(other) => Err(CoreError::new(
                wuglow_types::ErrorCode::Unsupported,
                format!("message type not implemented in host skeleton: {other}"),
            )),
            None => Err(CoreError::invalid("envelope type is required")),
        }
    }

    /// Local sync snapshot (§5.2 `sync.state`): configured / enabled /
    /// login / queued counts from the facade, email masked across this
    /// boundary, and明示 that no cloud query was performed — the server
    /// side stays unknown until production deployment + a real sync.
    fn sync_state(&self) -> Result<serde_json::Value, CoreError> {
        let state = self.core.sync_state()?;
        let mut value =
            serde_json::to_value(&state).map_err(|e| CoreError::internal(e.to_string()))?;
        if let Some(email) = value
            .get("email")
            .and_then(|e| e.as_str())
            .map(String::from)
        {
            value["email"] = serde_json::json!(mask_email(&email));
        }
        value["storage"] = serde_json::json!(self.storage);
        value["cloud_query_performed"] = serde_json::json!(false);
        Ok(value)
    }

    fn record_event(
        &mut self,
        msg: &serde_json::Value,
        p: &serde_json::Value,
    ) -> Result<serde_json::Value, CoreError> {
        let get_str = |k: &str| p.get(k).and_then(|v| v.as_str());
        let surface = get_str("surface")
            .or_else(|| get_str("text"))
            .ok_or_else(|| CoreError::invalid("payload.surface is required"))?;
        let action = get_str("action")
            .and_then(Action::parse)
            .ok_or_else(|| CoreError::invalid("payload.action invalid"))?;
        let entry = get_str("entry")
            .and_then(Entry::parse)
            .ok_or_else(|| CoreError::invalid("payload.entry invalid"))?;
        let app_context = bare_domain(p)?;
        let mut draft = EventDraft::new(action, entry, ClientSource::BrowserExtension, surface);
        if let Some(k) = get_str("idempotency_key") {
            draft.idempotency_key = k.to_string();
        }
        draft.lemma = get_str("lemma").map(String::from);
        draft.source_lang = get_str("lang")
            .or_else(|| get_str("source_lang"))
            .map(Lang::new);
        draft.target_lang = get_str("target_lang").map(Lang::new);
        draft.translation_text = get_str("translation_text").map(String::from);
        draft.engine = get_str("engine").and_then(EngineId::parse);
        draft.app_context = app_context;
        // Context rides on the draft; the facade strips it unless the
        // privacy switch allows collection (default off).
        draft.context_text = get_str("context_text").map(String::from);
        draft.device_id = msg
            .get("device_id")
            .and_then(|v| v.as_str())
            .map(|s| wuglow_types::DeviceId::new(s));
        draft.occurred_at = msg.get("ts").and_then(|v| v.as_i64()).unwrap_or(0);
        let outcome = self.core.record_event(Platform::Browser, &draft)?;
        match outcome.block_reason {
            Some(reason) => Ok(serde_json::json!({"recorded": false, "reason": reason})),
            None => Ok(serde_json::json!({
                "recorded": outcome.recorded,
                "duplicate": outcome.duplicate,
                "event_id": outcome.event_id,
            })),
        }
    }
    /// Whether an L0 write is allowed for this source right now
    /// (判定 in `wuglow-privacy`, via the facade).
    fn collect_gate(&self, app_context: &Option<String>) -> Option<&'static str> {
        self.core
            .collection_decision(Platform::Browser, app_context.as_deref())
            .reason_code(Platform::Browser)
    }

    fn translate_request(
        &mut self,
        msg: &serde_json::Value,
        p: &serde_json::Value,
    ) -> Result<serde_json::Value, CoreError> {
        let get_str = |k: &str| p.get(k).and_then(|v| v.as_str());
        let text = get_str("text")
            .filter(|t| !t.trim().is_empty())
            .ok_or_else(|| CoreError::invalid("payload.text is required"))?;
        if text.chars().count() > MAX_TRANSLATE_CHARS {
            return Err(CoreError::invalid(format!(
                "payload.text exceeds {MAX_TRANSLATE_CHARS} chars"
            )));
        }
        let app_context = bare_domain(p)?;
        let entry = match get_str("entry") {
            Some(e) => {
                Entry::parse(e).ok_or_else(|| CoreError::invalid("payload.entry invalid"))?
            }
            None => Entry::Selection,
        };
        let mut req = TranslateRequest::new(
            text,
            get_str("target_lang")
                .map(Lang::new)
                .unwrap_or_else(|| self.core.settings().target_lang.clone()),
        );
        req.source_lang = get_str("source_lang")
            .or_else(|| get_str("lang"))
            .map(Lang::new)
            .unwrap_or_else(|| self.core.settings().source_lang_pref.clone());
        req.entry = entry;
        req.source = ClientSource::BrowserExtension;
        req.app_context = app_context.clone();
        if let Some(k) = get_str("idempotency_key") {
            req.idempotency_key = k.to_string();
        }
        // Success only writes L0 (§2.1), under the same gates as
        // event.record — both inside the facade.
        let outcome = self.core.translate(
            Platform::Browser,
            &req,
            msg.get("device_id")
                .and_then(|v| v.as_str())
                .map(wuglow_types::DeviceId::new),
            msg.get("ts").and_then(|v| v.as_i64()).unwrap_or(0),
        )?;
        let result = &outcome.result;
        let (recorded, event_id, reason) = (
            outcome.recorded,
            outcome.event_id.clone(),
            outcome.block_reason,
        );
        Ok(serde_json::json!({
            "text": result.text,
            "translation_text": result.text,
            "source_lang": result.source_lang.as_str(),
            "target_lang": result.target_lang.as_str(),
            "actual_engine": result.actual_engine.as_str(),
            "fell_back": result.fell_back,
            "target_flipped": result.target_flipped,
            "attempts": result.attempts.iter()
                .map(|a| serde_json::json!({"engine": a.engine.as_str(), "error": a.error}))
                .collect::<Vec<_>>(),
            "memory_applied": result.memory_applied,
            "from_cache": result.from_cache,
            "recorded": recorded,
            "event_id": event_id,
            "record_reason": reason,
        }))
    }

    fn tts_speak(
        &mut self,
        msg: &serde_json::Value,
        p: &serde_json::Value,
    ) -> Result<serde_json::Value, CoreError> {
        let get_str = |k: &str| p.get(k).and_then(|v| v.as_str());
        let text = get_str("text")
            .filter(|t| !t.trim().is_empty())
            .ok_or_else(|| CoreError::invalid("payload.text is required"))?;
        if text.chars().count() > MAX_TTS_CHARS {
            return Err(CoreError::invalid(format!(
                "payload.text exceeds {MAX_TTS_CHARS} chars"
            )));
        }
        let app_context = bare_domain(p)?;
        let lang = get_str("lang")
            .or_else(|| get_str("source_lang"))
            .map(Lang::new)
            .unwrap_or_else(|| detect_lang(text));
        let mut req = SpeakRequest::new(text, lang.clone());
        req.voice_provider = match get_str("voice_provider") {
            Some(v) => Some(
                ProviderId::parse(v)
                    .ok_or_else(|| CoreError::invalid("payload.voice_provider invalid"))?,
            ),
            None => self.core.settings().voice_provider,
        };
        req.voice_id = get_str("voice_id").map(String::from).or_else(|| {
            self.core
                .settings()
                .voice_id
                .as_ref()
                .map(|v| v.as_str().to_string())
        });
        // A structured api:<tag>:<voice> selection names its provider
        // even when voice_provider is omitted.
        if req.voice_provider.is_none()
            && req
                .voice_id
                .as_deref()
                .map(|v| v.starts_with("api:"))
                .unwrap_or(false)
        {
            req.voice_provider = Some(ProviderId::Api);
        }
        if let Some(rate) = p.get("rate").and_then(|v| v.as_f64()) {
            if !(0.5..=2.0).contains(&rate) {
                return Err(CoreError::invalid("payload.rate must be within 0.5..=2.0"));
            }
            req.rate = rate as f32;
        } else {
            req.rate = self.core.settings().speech_rate;
        }
        if let Some(k) = get_str("idempotency_key") {
            req.idempotency_key = k.to_string();
        }
        let outcome = self.core.speak(&req)?;
        let mut result = serde_json::json!({
            "accepted": true,
            "actual_provider": outcome.actual_provider.as_str(),
            "actual_voice_id": outcome.actual_voice_id,
            "actual_endpoint_tag": outcome.actual_endpoint_tag,
            "fell_back": outcome.fell_back,
            "from_cache": outcome.from_cache,
            "attempts": outcome.attempts.iter()
                .map(|a| serde_json::json!({"provider": a.provider.as_str(), "error": a.error}))
                .collect::<Vec<_>>(),
            "lang": lang.as_str(),
        });
        match &outcome.audio {
            AudioOutput::Bytes { mime, bytes, .. } => {
                let encoded = base64_encode(bytes);
                if encoded.len() > MAX_AUDIO_BASE64 {
                    return Err(CoreError::internal(format!(
                        "synthesized audio too large for one native message ({} bytes); shorten the text",
                        bytes.len()
                    )));
                }
                result["kind"] = serde_json::json!("audio");
                result["mime"] = serde_json::json!(mime);
                result["audio_base64"] = serde_json::json!(encoded);
            }
            AudioOutput::NativeUtterance {
                text,
                voice_id,
                rate,
            } => {
                result["kind"] = serde_json::json!("native_utterance");
                result["utterance"] = serde_json::json!({
                    "text": text, "voice_id": voice_id, "rate": rate,
                });
            }
        }
        // Click counting: only on explicit request (see module docs).
        let record_click = p
            .get("record_click")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        if record_click {
            let action = match get_str("action") {
                Some(a) => Action::parse(a)
                    .filter(|a| matches!(a, Action::PlayOriginal | Action::PlayTranslation))
                    .ok_or_else(|| {
                        CoreError::invalid("payload.action must be play_original|play_translation")
                    })?,
                None => Action::PlayOriginal,
            };
            match self.collect_gate(&app_context) {
                Some(reason) => {
                    result["recorded"] = serde_json::json!(false);
                    result["record_reason"] = serde_json::json!(reason);
                }
                None => {
                    let entry = match get_str("entry") {
                        Some(e) => Entry::parse(e)
                            .ok_or_else(|| CoreError::invalid("payload.entry invalid"))?,
                        None => Entry::Selection,
                    };
                    let mut draft =
                        EventDraft::new(action, entry, ClientSource::BrowserExtension, text);
                    draft.idempotency_key = req.idempotency_key.clone();
                    draft.source_lang = Some(lang.clone());
                    draft.app_context = app_context.clone();
                    draft.device_id = msg
                        .get("device_id")
                        .and_then(|v| v.as_str())
                        .map(wuglow_types::DeviceId::new);
                    draft.occurred_at = msg.get("ts").and_then(|v| v.as_i64()).unwrap_or(0);
                    let recorded = self.core.record_event(Platform::Browser, &draft)?;
                    result["recorded"] = serde_json::json!(recorded.recorded);
                    result["event_id"] = serde_json::json!(recorded.event_id);
                }
            }
        }
        Ok(result)
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let db_path: Option<PathBuf> = args
        .windows(2)
        .find(|w| w[0] == "--db")
        .map(|w| PathBuf::from(&w[1]))
        .or_else(|| std::env::var("WUGLOW_DB").ok().map(PathBuf::from));
    let (store, storage) = match &db_path {
        Some(path) => match MemoryStore::open(path) {
            Ok(s) => (s, "sqlite"),
            Err(e) => {
                eprintln!("wuglow-native-host: cannot open db {}: {e}", path.display());
                std::process::exit(1);
            }
        },
        None => (MemoryStore::in_memory().expect("in-memory store"), "memory"),
    };
    let settings = std::env::var("WUGLOW_SETTINGS")
        .ok()
        .and_then(|path| std::fs::read_to_string(path).ok())
        .and_then(|s| Settings::from_json(&s).ok())
        .unwrap_or_default();
    let store = Arc::new(store);
    let translator = build_translator(&store, &settings);
    let tts = build_tts(&settings);
    let sync = sync_client_for(&settings);
    let mut host = Host {
        core: WuglowCore::new(store, settings, translator, tts, sync),
        storage,
        hits: Vec::new(),
    };

    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = stdin.lock();
    let mut writer = stdout.lock();
    loop {
        match read_message(&mut reader) {
            Ok(Some(bytes)) => {
                let response = match serde_json::from_slice::<serde_json::Value>(&bytes) {
                    Ok(msg) => host.handle(&msg),
                    Err(e) => serde_json::json!({
                        "v":1,"id":null,"ok":false,
                        "error":{"code":"invalid_argument","message":format!("bad json: {e}"),"retryable":false}
                    }),
                };
                let out = serde_json::to_vec(&response).unwrap_or_default();
                if write_message(&mut writer, &out).is_err() {
                    break;
                }
            }
            Ok(None) => break, // EOF: browser closed the port
            Err(e) => {
                eprintln!("wuglow-native-host: framing error: {e}");
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct FakeEngine;
    impl TranslateEngine for FakeEngine {
        fn id(&self) -> EngineId {
            EngineId::Google
        }
        fn translate(
            &self,
            _t: &str,
            _s: &Lang,
            _tg: &Lang,
            _g: &[wuglow_memory::GlossaryEntry],
        ) -> wuglow_types::Result<String> {
            Ok("刹车".into())
        }
    }

    struct FakeTts {
        fail: bool,
    }
    impl TtsProvider for FakeTts {
        fn id(&self) -> ProviderId {
            ProviderId::Edge
        }
        fn discover_voices(&self) -> wuglow_tts::VoiceDiscovery {
            wuglow_tts::VoiceDiscovery {
                provider: ProviderId::Edge,
                voices: Vec::new(),
                error: None,
            }
        }
        fn synthesize(&self, req: &SpeakRequest) -> wuglow_types::Result<AudioOutput> {
            if self.fail {
                Err(CoreError::network("edge down"))
            } else {
                Ok(AudioOutput::Bytes {
                    mime: "audio/mpeg".into(),
                    bytes: vec![0xff, 0xfb, 1, 2, 3],
                    voice_id: req
                        .voice_id
                        .clone()
                        .unwrap_or_else(|| "en-US-AriaNeural".into()),
                })
            }
        }
    }

    fn host() -> Host {
        host_with_tts(false)
    }

    fn host_with_tts(tts_fail: bool) -> Host {
        let store = Arc::new(MemoryStore::in_memory().unwrap());
        let settings = Settings::default();
        let sync = sync_client_for(&settings);
        Host {
            core: WuglowCore::new(
                store.clone(),
                settings,
                TranslateService::new(
                    vec![Box::new(FakeEngine)],
                    vec![EngineId::Google],
                    Some(store),
                ),
                TtsRouter::new(
                    vec![
                        Box::new(FakeTts { fail: tts_fail }),
                        Box::new(SystemProvider::new(Vec::new())),
                    ],
                    vec![ProviderId::Edge, ProviderId::System],
                ),
                sync,
            ),
            storage: "memory",
            hits: Vec::new(),
        }
    }

    #[test]
    fn framing_roundtrip() {
        let mut buf = Vec::new();
        write_message(&mut buf, b"{\"v\":1}").unwrap();
        assert_eq!(&buf[0..4], &7u32.to_le_bytes());
        let mut slice = &buf[..];
        assert_eq!(read_message(&mut slice).unwrap().unwrap(), b"{\"v\":1}");
        assert!(read_message(&mut slice).unwrap().is_none());
    }

    #[test]
    fn hello_event_settings_flow() {
        let mut h = host();
        let hello = h.handle(&serde_json::json!({"v":1,"id":"1","type":"hello","payload":{}}));
        assert_eq!(hello["ok"], true);
        assert_eq!(hello["result"]["host"], "com.wuglow.desktop");

        let ev = serde_json::json!({
            "v":1,"id":"2","type":"event.record","ts":1735689600,"device_id":"dev-1",
            "client":"browser_extension",
            "payload":{"idempotency_key":"k1","action":"translate","entry":"selection",
                       "surface":"brake","lang":"en","target_lang":"zh-CN",
                       "translation_text":"刹车","engine":"google","app_context":"github.com"}
        });
        let r = h.handle(&ev);
        assert_eq!(r["result"]["recorded"], true);
        let replay = h.handle(&ev);
        assert_eq!(replay["result"]["duplicate"], true);

        let s = h.handle(&serde_json::json!({"v":1,"id":"3","type":"settings.get","payload":{}}));
        assert_eq!(s["result"]["target_lang"], "zh-CN");
    }

    #[test]
    fn url_app_context_and_unknown_type_rejected() {
        let mut h = host();
        let bad = h.handle(&serde_json::json!({
            "v":1,"id":"1","type":"event.record",
            "payload":{"action":"translate","entry":"selection","surface":"brake",
                       "app_context":"https://github.com/x?token=secret"}
        }));
        assert_eq!(bad["ok"], false);
        assert_eq!(bad["error"]["code"], "invalid_argument");
        let unknown =
            h.handle(&serde_json::json!({"v":1,"id":"2","type":"bogus.type","payload":{}}));
        assert_eq!(unknown["error"]["code"], "unsupported");
    }

    #[test]
    fn excluded_domain_not_recorded() {
        let mut h = host();
        exclude_bank_domain(&h);
        let r = h.handle(&serde_json::json!({
            "v":1,"id":"1","type":"event.record",
            "payload":{"action":"translate","entry":"selection","surface":"brake",
                       "app_context":"login.bank.example.com"}
        }));
        assert_eq!(r["result"]["recorded"], false);
        assert_eq!(r["result"]["reason"], "excluded_domain");
    }

    #[test]
    fn translate_request_records_l0_and_reports_engine() {
        let mut h = host();
        let hello = h.handle(&serde_json::json!({"v":1,"id":"0","type":"hello","payload":{}}));
        let caps = hello["result"]["capabilities"].as_array().unwrap();
        assert!(caps.iter().any(|c| c == "translate.request"));
        assert!(caps.iter().any(|c| c == "tts.speak"));

        let r = h.handle(&serde_json::json!({
            "v":1,"id":"1","type":"translate.request","ts":1735689600,"device_id":"dev-1",
            "payload":{"text":"brake","target_lang":"zh-CN","entry":"selection",
                       "app_context":"github.com","idempotency_key":"tk1"}
        }));
        assert_eq!(r["ok"], true, "{r}");
        assert_eq!(r["result"]["translation_text"], "刹车");
        assert_eq!(r["result"]["actual_engine"], "google");
        assert_eq!(r["result"]["fell_back"], false);
        assert_eq!(r["result"]["recorded"], true);
        // L0 + L2 written by the successful translation.
        let detail = h.core.store().lookup_term("brake", None).unwrap().unwrap();
        assert_eq!(detail.state.translate_count, 1);
        assert_eq!(
            h.core.store().memory_points("brake", None).unwrap().len(),
            1
        );

        // Excluded domain: still translates, does not record.
        exclude_bank_domain(&h);
        let r2 = h.handle(&serde_json::json!({
            "v":1,"id":"2","type":"translate.request",
            "payload":{"text":"clutch","app_context":"login.bank.example.com"}
        }));
        assert_eq!(r2["result"]["recorded"], false);
        assert_eq!(r2["result"]["record_reason"], "excluded_domain");
        assert!(h
            .core
            .store()
            .lookup_term("clutch", None)
            .unwrap()
            .is_none());

        // Validation: empty / oversized / URL context.
        let bad = h.handle(&serde_json::json!({
            "v":1,"id":"3","type":"translate.request","payload":{"text":"  "}
        }));
        assert_eq!(bad["error"]["code"], "invalid_argument");
        let bad2 = h.handle(&serde_json::json!({
            "v":1,"id":"4","type":"translate.request",
            "payload":{"text":"brake","app_context":"https://github.com/x"}
        }));
        assert_eq!(bad2["error"]["code"], "invalid_argument");
    }

    #[test]
    fn tts_speak_returns_audio_and_explicit_fallback() {
        let mut h = host();
        let r = h.handle(&serde_json::json!({
            "v":1,"id":"1","type":"tts.speak",
            "payload":{"text":"brake","lang":"en-US","voice_provider":"edge",
                       "voice_id":"en-GB-SoniaNeural"}
        }));
        assert_eq!(r["ok"], true, "{r}");
        assert_eq!(r["result"]["accepted"], true);
        assert_eq!(r["result"]["kind"], "audio");
        assert_eq!(r["result"]["actual_provider"], "edge");
        assert_eq!(r["result"]["actual_voice_id"], "en-GB-SoniaNeural");
        assert_eq!(r["result"]["fell_back"], false);
        assert_eq!(
            r["result"]["audio_base64"],
            base64_encode(&[0xff, 0xfb, 1, 2, 3])
        );
        // No click recorded by default (extension reports clicks itself).
        assert!(h.core.store().lookup_term("brake", None).unwrap().is_none());

        // Explicit record_click writes the play click once.
        let r2 = h.handle(&serde_json::json!({
            "v":1,"id":"2","type":"tts.speak","ts":1735689600,
            "payload":{"text":"brake","lang":"en-US","record_click":true,
                       "action":"play_original","idempotency_key":"pk1"}
        }));
        assert_eq!(r2["result"]["recorded"], true);
        let detail = h.core.store().lookup_term("brake", None).unwrap().unwrap();
        assert_eq!(detail.state.play_original_click, 1);

        // Edge failure falls back to system utterance,明示.
        let mut h2 = host_with_tts(true);
        let r3 = h2.handle(&serde_json::json!({
            "v":1,"id":"3","type":"tts.speak","payload":{"text":"brake","lang":"en-US"}
        }));
        assert_eq!(r3["result"]["kind"], "native_utterance");
        assert_eq!(r3["result"]["actual_provider"], "system");
        assert_eq!(r3["result"]["fell_back"], true);
        assert_eq!(r3["result"]["attempts"][0]["provider"], "edge");
        assert_eq!(r3["result"]["utterance"]["text"], "brake.");

        let bad = h.handle(&serde_json::json!({
            "v":1,"id":"4","type":"tts.speak",
            "payload":{"text":"brake","voice_provider":"nope"}
        }));
        assert_eq!(bad["error"]["code"], "invalid_argument");
    }

    #[test]
    fn api_endpoint_mapping_builds_tagged_provider() {
        assert_eq!(
            secret_env_name("api_key:openai"),
            "WUGLOW_SECRET_API_KEY_OPENAI"
        );
        let settings = Settings::from_json(
            r#"{"api_endpoints":[
                {"base_url":"https://api.openai.com/v1","model":"gpt-4o-mini"}
            ]}"#,
        )
        .unwrap();
        let router = build_tts(&settings);
        // OpenAI declared voices are catalogued under its tag
        // (declared catalog, no network call).
        let catalog = router.voice_catalog();
        assert!(catalog
            .voices
            .iter()
            .any(|v| v.provider == ProviderId::Api && v.voice_id == "openai:alloy"));
        // Selecting an unconfigured vendor falls back explicitly.
        let mut req = SpeakRequest::new("brake", Lang::en_us());
        req.voice_provider = Some(ProviderId::Api);
        req.voice_id = Some("api:ghost:v1".into());
        let out = router.speak(&req).unwrap();
        assert!(out.fell_back);
        assert!(
            out.attempts[0].error.contains("未配置"),
            "{}",
            out.attempts[0].error
        );
    }

    fn exclude_bank_domain(h: &Host) {
        let mut settings = h.core.settings();
        settings.excluded_apps.push(wuglow_settings::ExcludedApp {
            platform: Platform::Browser,
            identifier: "bank.example.com".into(),
        });
        h.core.replace_settings(settings).unwrap();
    }

    #[test]
    fn sync_state_local_snapshot_not_configured() {
        let mut h = host();
        let hello = h.handle(&serde_json::json!({"v":1,"id":"0","type":"hello","payload":{}}));
        let caps = hello["result"]["capabilities"].as_array().unwrap();
        assert!(caps.iter().any(|c| c == "sync.state"));
        assert_eq!(hello["result"]["logged_in_user"], serde_json::Value::Null);

        // Record one event, then ask: local counts real, cloud unknown.
        let ev = h.handle(&serde_json::json!({
            "v":1,"id":"1","type":"event.record","ts":1735689600,
            "payload":{"idempotency_key":"k1","action":"translate","entry":"selection",
                       "surface":"brake","lang":"en","target_lang":"zh-CN",
                       "translation_text":"刹车","engine":"google","app_context":"github.com"}
        }));
        assert_eq!(ev["result"]["recorded"], true);
        let r = h.handle(&serde_json::json!({"v":1,"id":"2","type":"sync.state","payload":{}}));
        assert_eq!(r["ok"], true, "{r}");
        let st = &r["result"];
        assert_eq!(st["status"], "not_configured");
        assert_eq!(st["configured"], false);
        assert_eq!(st["cloud_sync_enabled"], false);
        assert_eq!(st["auth_state"], "logged_out");
        assert_eq!(st["logged_in"], false);
        assert_eq!(st["pending_outbox"], 0);
        assert_eq!(st["local_history_items"], 1);
        assert_eq!(st["cloud_state_known"], false);
        assert_eq!(st["cloud_query_performed"], false);
        assert_eq!(st["storage"], "memory");
    }

    #[test]
    fn sync_state_configured_enabled_logged_out_queues_pending() {
        let mut h = host();
        // Point at a server + enable sync via settings; still logged out.
        h.core
            .update_settings(serde_json::json!({
                "sync_server_url": "https://sync.example.com/v1",
                "privacy": {"cloud_sync": true}
            }))
            .unwrap();
        let r = h.handle(&serde_json::json!({"v":1,"id":"1","type":"sync.state","payload":{}}));
        assert_eq!(r["result"]["status"], "logged_out");
        assert_eq!(r["result"]["configured"], true);
        assert_eq!(r["result"]["pending_outbox"], 0);

        let t = h.handle(&serde_json::json!({
            "v":1,"id":"2","type":"translate.request","ts":1735689600,
            "payload":{"text":"brake","target_lang":"zh-CN","app_context":"github.com",
                       "idempotency_key":"tk-sync"}
        }));
        assert_eq!(t["result"]["recorded"], true);
        let r = h.handle(&serde_json::json!({"v":1,"id":"3","type":"sync.state","payload":{}}));
        assert_eq!(r["result"]["status"], "logged_out");
        assert_eq!(
            r["result"]["pending_outbox"], 1,
            "queued, not sent, not faked"
        );
        assert_eq!(r["result"]["local_history_items"], 1);
        assert_eq!(r["result"]["cloud_state_known"], false);
    }

    #[test]
    fn base64_vectors() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
        assert_eq!(base64_encode(b"foobar"), "Zm9vYmFy");
    }
}
