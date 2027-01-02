//! Native messaging host `com.wuglow.desktop` (§5.2).
//!
//! Framing: 4-byte little-endian length prefix + UTF-8 JSON, ≤1MB/message.
//! Envelope: `{v, id, type, ts, device_id, client, payload}`;
//! response `{v, id, ok, result|error{code,message,retryable}}`.
//! Implemented types: `hello`, `event.record`, `settings.get`,
//! `translate.request`, `tts.speak`. (`sync.state` still returns
//! `unsupported` — cloud sync production is retained/unwired,明示 not faked.)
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
//! `WUGLOW_AI_API_KEY` + `WUGLOW_AI_BASE_URL`/`WUGLOW_AI_MODEL`, or the
//! first `api_endpoints` entry in settings for base/model). Without a
//! key the AI/DeepL/DeepSeek paths fail explicitly and routing falls
//! back — Google translate and Edge TTS work keyless.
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
use wuglow_memory::MemoryStore;
use wuglow_settings::{Platform, Settings};
use wuglow_translate::{
    detect_lang, event_draft_for, AiEngine, DeeplEngine, GoogleEngine, TranslateEngine,
    TranslateRequest, TranslateService,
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
    store: Arc<MemoryStore>,
    settings: Settings,
    storage: &'static str,
    hits: Vec<Instant>,
    translator: TranslateService,
    tts: TtsRouter,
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
        Box::new(AiEngine::new(ai_base, ai_model, env_secret("WUGLOW_AI_API_KEY"))),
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

/// Build the TTS router: Edge + system (shell voices not injected into the
/// standalone host; synthesis still returns a native utterance) + DeepSeek
/// + the first user API endpoint when present.
fn build_tts(settings: &Settings) -> TtsRouter {
    let mut providers: Vec<Box<dyn TtsProvider>> = vec![
        Box::new(EdgeProvider),
        Box::new(SystemProvider::new(Vec::new())),
        Box::new(DeepSeekProvider::new(env_secret("WUGLOW_DEEPSEEK_API_KEY"))),
    ];
    if let Some(ep) = settings.api_endpoints.first() {
        providers.push(Box::new(ApiTtsProvider::new(
            if ep.display_name.is_empty() { "API".to_string() } else { ep.display_name.clone() },
            ep.base_url.clone(),
            ep.model.clone(),
            env_secret("WUGLOW_AI_API_KEY"),
        )));
    }
    TtsRouter::new(providers, settings.tts_provider_order.clone())
}

fn base64_encode(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(TABLE[(n >> 18) as usize & 63] as char);
        out.push(TABLE[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { TABLE[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { TABLE[n as usize & 63] as char } else { '=' });
    }
    out
}

/// Shared `app_context` guard: bare domain only (§5.2).
fn bare_domain(p: &serde_json::Value) -> Result<Option<String>, CoreError> {
    let ctx = p.get("app_context").and_then(|v| v.as_str()).map(String::from);
    if let Some(ctx) = &ctx {
        if ctx.contains("://") || ctx.contains('/') || ctx.contains('?') || ctx.contains('@') {
            return Err(CoreError::invalid("app_context must be a bare domain, not a URL"));
        }
    }
    Ok(ctx)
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
                // Desktop login state is wired by the shell later;明示 null.
                "logged_in_user": null,
                "capabilities": ["hello", "event.record", "settings.get",
                                 "translate.request", "tts.speak"],
            })),
            Some("settings.get") => Ok(serde_json::json!({
                "target_lang": self.settings.target_lang.as_str(),
                "source_lang_pref": self.settings.source_lang_pref.as_str(),
                "voice_provider": self.settings.voice_provider.map(|p| p.as_str()),
                "voice_id": self.settings.voice_id.as_ref().map(|v| v.as_str()),
                "tts_provider_order": self.settings.tts_provider_order.iter().map(|p| p.as_str()).collect::<Vec<_>>(),
                "excluded_domains": self.settings.excluded_apps.iter()
                    .filter(|e| e.platform == Platform::Browser)
                    .map(|e| e.identifier.clone()).collect::<Vec<_>>(),
                "collect_events": self.settings.privacy.collect_events,
            })),
            Some("event.record") => self.record_event(msg, &payload),
            Some("translate.request") => self.translate_request(msg, &payload),
            Some("tts.speak") => self.tts_speak(msg, &payload),
            Some(other) => Err(CoreError::new(
                wuglow_types::ErrorCode::Unsupported,
                format!("message type not implemented in host skeleton: {other}"),
            )),
            None => Err(CoreError::invalid("envelope type is required")),
        }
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
        if !self.settings.privacy.collect_events {
            return Ok(serde_json::json!({"recorded": false, "reason": "collect_events_off"}));
        }
        if let Some(ctx) = &app_context {
            if self.settings.is_excluded(Platform::Browser, ctx) {
                return Ok(serde_json::json!({"recorded": false, "reason": "excluded_domain"}));
            }
        }
        let mut draft = EventDraft::new(action, entry, ClientSource::BrowserExtension, surface);
        if let Some(k) = get_str("idempotency_key") {
            draft.idempotency_key = k.to_string();
        }
        draft.lemma = get_str("lemma").map(String::from);
        draft.source_lang = get_str("lang").or_else(|| get_str("source_lang")).map(Lang::new);
        draft.target_lang = get_str("target_lang").map(Lang::new);
        draft.translation_text = get_str("translation_text").map(String::from);
        draft.engine = get_str("engine").and_then(EngineId::parse);
        draft.app_context = app_context;
        // Context only when the privacy switch allows it; default dropped.
        if self.settings.privacy.collect_context {
            draft.context_text = get_str("context_text").map(String::from);
        }
        draft.device_id = msg
            .get("device_id")
            .and_then(|v| v.as_str())
            .map(|s| wuglow_types::DeviceId::new(s));
        draft.occurred_at = msg.get("ts").and_then(|v| v.as_i64()).unwrap_or(0);
        let outcome = self.store.record_event(&draft)?;
        Ok(serde_json::json!({
            "recorded": outcome.inserted,
            "duplicate": !outcome.inserted,
            "event_id": outcome.event_id.as_str(),
        }))
    }
    /// Whether an L0 write is allowed for this source right now.
    fn collect_gate(&self, app_context: &Option<String>) -> Option<&'static str> {
        if !self.settings.privacy.collect_events {
            return Some("collect_events_off");
        }
        if let Some(ctx) = app_context {
            if self.settings.is_excluded(Platform::Browser, ctx) {
                return Some("excluded_domain");
            }
        }
        None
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
            Some(e) => Entry::parse(e)
                .ok_or_else(|| CoreError::invalid("payload.entry invalid"))?,
            None => Entry::Selection,
        };
        let mut req = TranslateRequest::new(
            text,
            get_str("target_lang")
                .map(Lang::new)
                .unwrap_or_else(|| self.settings.target_lang.clone()),
        );
        req.source_lang = get_str("source_lang")
            .or_else(|| get_str("lang"))
            .map(Lang::new)
            .unwrap_or_else(|| self.settings.source_lang_pref.clone());
        req.entry = entry;
        req.source = ClientSource::BrowserExtension;
        req.app_context = app_context.clone();
        if let Some(k) = get_str("idempotency_key") {
            req.idempotency_key = k.to_string();
        }
        let result = self.translator.translate(&req)?;
        // Success only writes L0 (§2.1), under the same gates as event.record.
        let (recorded, event_id, reason) = match self.collect_gate(&app_context) {
            Some(reason) => (false, None, Some(reason)),
            None => {
                let mut draft = event_draft_for(&req, &result);
                draft.device_id = msg
                    .get("device_id")
                    .and_then(|v| v.as_str())
                    .map(wuglow_types::DeviceId::new);
                draft.occurred_at = msg.get("ts").and_then(|v| v.as_i64()).unwrap_or(0);
                let outcome = self.store.record_event(&draft)?;
                (outcome.inserted, Some(outcome.event_id.as_str().to_string()), None)
            }
        };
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
            None => self.settings.voice_provider,
        };
        req.voice_id = get_str("voice_id")
            .map(String::from)
            .or_else(|| self.settings.voice_id.as_ref().map(|v| v.as_str().to_string()));
        if let Some(rate) = p.get("rate").and_then(|v| v.as_f64()) {
            if !(0.5..=2.0).contains(&rate) {
                return Err(CoreError::invalid("payload.rate must be within 0.5..=2.0"));
            }
            req.rate = rate as f32;
        } else {
            req.rate = self.settings.speech_rate;
        }
        if let Some(k) = get_str("idempotency_key") {
            req.idempotency_key = k.to_string();
        }
        let outcome = self.tts.speak(&req)?;
        let mut result = serde_json::json!({
            "accepted": true,
            "actual_provider": outcome.actual_provider.as_str(),
            "actual_voice_id": outcome.actual_voice_id,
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
            AudioOutput::NativeUtterance { text, voice_id, rate } => {
                result["kind"] = serde_json::json!("native_utterance");
                result["utterance"] = serde_json::json!({
                    "text": text, "voice_id": voice_id, "rate": rate,
                });
            }
        }
        // Click counting: only on explicit request (see module docs).
        let record_click = p.get("record_click").and_then(|v| v.as_bool()).unwrap_or(false);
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
                    let recorded = self.store.record_event(&draft)?;
                    result["recorded"] = serde_json::json!(recorded.inserted);
                    result["event_id"] = serde_json::json!(recorded.event_id.as_str());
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
    let mut host = Host {
        store,
        settings,
        storage,
        hits: Vec::new(),
        translator,
        tts,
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
        fn synthesize(
            &self,
            req: &SpeakRequest,
        ) -> wuglow_types::Result<AudioOutput> {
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
        Host {
            translator: TranslateService::new(
                vec![Box::new(FakeEngine)],
                vec![EngineId::Google],
                Some(store.clone()),
            ),
            tts: TtsRouter::new(
                vec![
                    Box::new(FakeTts { fail: tts_fail }),
                    Box::new(SystemProvider::new(Vec::new())),
                ],
                vec![ProviderId::Edge, ProviderId::System],
            ),
            store,
            settings,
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
        let unknown = h.handle(&serde_json::json!({"v":1,"id":"2","type":"sync.state","payload":{}}));
        assert_eq!(unknown["error"]["code"], "unsupported");
    }

    #[test]
    fn excluded_domain_not_recorded() {
        let mut h = host();
        h.settings.excluded_apps.push(wuglow_settings::ExcludedApp {
            platform: Platform::Browser,
            identifier: "bank.example.com".into(),
        });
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
        let detail = h.store.lookup_term("brake", None).unwrap().unwrap();
        assert_eq!(detail.state.translate_count, 1);
        assert_eq!(h.store.memory_points("brake", None).unwrap().len(), 1);

        // Excluded domain: still translates, does not record.
        h.settings.excluded_apps.push(wuglow_settings::ExcludedApp {
            platform: Platform::Browser,
            identifier: "bank.example.com".into(),
        });
        let r2 = h.handle(&serde_json::json!({
            "v":1,"id":"2","type":"translate.request",
            "payload":{"text":"clutch","app_context":"login.bank.example.com"}
        }));
        assert_eq!(r2["result"]["recorded"], false);
        assert_eq!(r2["result"]["record_reason"], "excluded_domain");
        assert!(h.store.lookup_term("clutch", None).unwrap().is_none());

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
        assert_eq!(r["result"]["audio_base64"], base64_encode(&[0xff, 0xfb, 1, 2, 3]));
        // No click recorded by default (extension reports clicks itself).
        assert!(h.store.lookup_term("brake", None).unwrap().is_none());

        // Explicit record_click writes the play click once.
        let r2 = h.handle(&serde_json::json!({
            "v":1,"id":"2","type":"tts.speak","ts":1735689600,
            "payload":{"text":"brake","lang":"en-US","record_click":true,
                       "action":"play_original","idempotency_key":"pk1"}
        }));
        assert_eq!(r2["result"]["recorded"], true);
        let detail = h.store.lookup_term("brake", None).unwrap().unwrap();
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
    fn base64_vectors() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
        assert_eq!(base64_encode(b"foobar"), "Zm9vYmFy");
    }
}
