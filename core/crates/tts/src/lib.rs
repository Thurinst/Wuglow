//! TTS abstraction & routing (§6).
//!
//! Unified voice list: Edge (en-US / en-GB / zh-CN / …) + DeepSeek
//! (stella/tide) + system voices (enumerated by the shell) + voices of
//! user-added APIs, discovered via each provider's `discover_voices`.
//! Discovery failure is surfaced in the catalog (`failures`), never papered
//! over with invented voices.
//!
//! Routing (§6.1): selected voice's provider first, then
//! Edge → System → DeepSeek. The outcome always names the *actual*
//! provider/voice and whether fallback happened — no silent switching.
//! Core returns audio bytes (Edge/DeepSeek/API) or a native utterance
//! (system); the shell plays it. Click counting lives in memory L0.

pub mod edge;
pub mod sha256;

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::Mutex;
use wuglow_types::{CoreError, Lang, ProviderId, Result, SecretString};

pub use edge::EdgeProvider;

// ------------------------------------------------------------------- voices

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VoiceSource {
    /// Fetched live from the provider's voice-list API.
    Discovered,
    /// Documented static catalog (DeepSeek stella/tide; no list API exists).
    Declared,
    /// Enumerated by the shell from OS voices (AVSpeech / OneCore / SAPI).
    SystemShell,
    /// Built-in common voices shown when live discovery failed (flagged).
    Curated,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct VoiceInfo {
    pub provider: ProviderId,
    pub voice_id: String,
    pub display_name: String,
    pub locale: Option<Lang>,
    pub gender: Option<String>,
    pub source: VoiceSource,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct VoiceDiscovery {
    pub provider: ProviderId,
    pub voices: Vec<VoiceInfo>,
    /// Set when discovery failed (voices may then be a flagged fallback
    /// or empty). UI must show this instead of pretending success.
    pub error: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DiscoveryFailure {
    pub provider: ProviderId,
    pub error: String,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct VoiceCatalog {
    pub voices: Vec<VoiceInfo>,
    pub failures: Vec<DiscoveryFailure>,
}

impl VoiceCatalog {
    /// Collect + merge voices from all providers. Group order for display:
    /// Edge (en-US, en-GB, zh-CN, then rest), DeepSeek, System, API.
    pub fn collect(providers: &[Box<dyn TtsProvider>]) -> VoiceCatalog {
        let mut catalog = VoiceCatalog::default();
        let mut seen: HashSet<(ProviderId, String)> = HashSet::new();
        for p in providers {
            let d = p.discover_voices();
            if let Some(error) = d.error {
                catalog.failures.push(DiscoveryFailure {
                    provider: d.provider,
                    error,
                });
            }
            for v in d.voices {
                if seen.insert((v.provider, v.voice_id.clone())) {
                    catalog.voices.push(v);
                }
            }
        }
        catalog.voices.sort_by_key(voice_sort_key);
        catalog
    }

    pub fn find(&self, provider: ProviderId, voice_id: &str) -> Option<&VoiceInfo> {
        self.voices
            .iter()
            .find(|v| v.provider == provider && v.voice_id == voice_id)
    }
}

fn voice_sort_key(v: &VoiceInfo) -> (u8, u8, String) {
    let group = match v.provider {
        ProviderId::Edge => 0,
        ProviderId::Deepseek => 1,
        ProviderId::System => 2,
        ProviderId::Api => 3,
    };
    let locale_rank = match v.locale.as_ref().map(|l| l.as_str()) {
        Some("en-US") => 0,
        Some("en-GB") => 1,
        Some("zh-CN") => 2,
        _ => 3,
    };
    (group, locale_rank, v.voice_id.clone())
}

// ------------------------------------------------------------------ request

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SpeakRequest {
    pub text: String,
    pub lang: Lang,
    /// Selected voice from the unified list (with its provider).
    pub voice_provider: Option<ProviderId>,
    pub voice_id: Option<String>,
    pub rate: f32,
    pub idempotency_key: String,
}

impl SpeakRequest {
    pub fn new(text: impl Into<String>, lang: Lang) -> Self {
        Self {
            text: text.into(),
            lang,
            voice_provider: None,
            voice_id: None,
            rate: 1.0,
            idempotency_key: wuglow_types::uuid_v7(),
        }
    }
    /// Short text gets terminal punctuation so the tail phoneme is not
    /// swallowed (p3l: "Success" -> "succe"). Applied uniformly here so
    /// every provider/cache key sees the same prepared text.
    pub fn prepared_text(&self) -> String {
        prepare_speech_text(&self.text)
    }
}

pub fn prepare_speech_text(text: &str) -> String {
    let t = text.trim();
    if t.is_empty() {
        return String::new();
    }
    let words = t.split_whitespace().count();
    let ends_punct = t.ends_with(['.', '!', '?', '。', '！', '？', ',', ';', ':']);
    if words <= 3 && !ends_punct {
        let cjk = t.chars().any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c));
        format!("{}{}", t, if cjk { "。" } else { "." })
    } else {
        t.to_string()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AudioOutput {
    Bytes {
        mime: String,
        #[serde(skip)]
        bytes: Vec<u8>,
        voice_id: String,
    },
    /// System TTS speaks directly; shell executes via its AudioPlayer.
    NativeUtterance {
        text: String,
        voice_id: Option<String>,
        rate: f32,
    },
}

impl AudioOutput {
    pub fn voice_id(&self) -> Option<&str> {
        match self {
            AudioOutput::Bytes { voice_id, .. } => Some(voice_id),
            AudioOutput::NativeUtterance { voice_id, .. } => voice_id.as_deref(),
        }
    }
}

pub trait TtsProvider: Send + Sync {
    fn id(&self) -> ProviderId;
    /// Vendor tag for `api:*` providers (`api:<tag>:<voice>` binding);
    /// `None` for single-instance providers. The router only sends a
    /// tagged voice to the provider with the matching tag, so one
    /// vendor's key is never sent to another vendor's endpoint.
    fn endpoint_tag(&self) -> Option<&str> {
        None
    }
    /// Discover this provider's voices for the unified list. Called when
    /// the provider/API is added and when the voice picker opens.
    fn discover_voices(&self) -> VoiceDiscovery;
    fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput>;
}

// ------------------------------------------------------------ system provider

/// System TTS: voices are enumerated by the shell (core has no platform
/// API) and injected here; synthesis returns a native utterance for the
/// shell to speak. Empty injected list = discovery error,明示.
pub struct SystemProvider {
    voices: Vec<VoiceInfo>,
}

impl SystemProvider {
    pub fn new(shell_voices: Vec<VoiceInfo>) -> Self {
        Self {
            voices: shell_voices
                .into_iter()
                .map(|mut v| {
                    v.provider = ProviderId::System;
                    v.source = VoiceSource::SystemShell;
                    v
                })
                .collect(),
        }
    }
}

impl TtsProvider for SystemProvider {
    fn id(&self) -> ProviderId {
        ProviderId::System
    }
    fn discover_voices(&self) -> VoiceDiscovery {
        if self.voices.is_empty() {
            VoiceDiscovery {
                provider: ProviderId::System,
                voices: Vec::new(),
                error: Some("系统音色未枚举（壳未注入），列表中暂无系统音色".into()),
            }
        } else {
            VoiceDiscovery {
                provider: ProviderId::System,
                voices: self.voices.clone(),
                error: None,
            }
        }
    }
    fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput> {
        Ok(AudioOutput::NativeUtterance {
            text: req.prepared_text(),
            voice_id: req.voice_id.clone(),
            rate: req.rate,
        })
    }
}

// ---------------------------------------------------------- DeepSeek provider

/// DeepSeek official TTS: POST /v1/tools/tts, voice_id stella|tide, WAV.
/// No voice-list API and no accent parameter — locale stays None and the
/// UI must not label it US/UK. 贝壳/白浪 are app-only, not listed here.
pub struct DeepSeekProvider {
    api_key: Option<SecretString>,
}

impl DeepSeekProvider {
    pub fn new(api_key: Option<SecretString>) -> Self {
        Self { api_key }
    }
    pub fn declared_voices() -> Vec<VoiceInfo> {
        [
            ("stella", "海星 Stella（DeepSeek 女声）", "Female"),
            ("tide", "暗潮 Tide（DeepSeek 男声）", "Male"),
        ]
        .iter()
        .map(|(id, name, gender)| VoiceInfo {
            provider: ProviderId::Deepseek,
            voice_id: (*id).into(),
            display_name: (*name).into(),
            locale: None,
            gender: Some((*gender).into()),
            source: VoiceSource::Declared,
        })
        .collect()
    }
}

impl TtsProvider for DeepSeekProvider {
    fn id(&self) -> ProviderId {
        ProviderId::Deepseek
    }
    fn discover_voices(&self) -> VoiceDiscovery {
        VoiceDiscovery {
            provider: ProviderId::Deepseek,
            voices: Self::declared_voices(),
            error: None,
        }
    }
    fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput> {
        let key = self
            .api_key
            .as_ref()
            .filter(|k| !k.is_empty())
            .ok_or_else(|| CoreError::unauthorized("DeepSeek TTS 未配置 API Key"))?;
        let voice = match req.voice_id.as_deref() {
            Some("tide") => "tide",
            _ => "stella",
        };
        let resp = ureq::post("https://api.deepseek.com/v1/tools/tts")
            .set("Authorization", &format!("Bearer {}", key.expose()))
            .timeout(std::time::Duration::from_secs(15))
            .send_json(serde_json::json!({
                "text": req.prepared_text(),
                "voice_id": voice,
                "format": "wav",
            }))
            .map_err(|e| CoreError::network(format!("deepseek tts: {e}")))?;
        let mut bytes = Vec::new();
        use std::io::Read;
        resp.into_reader()
            .take(16 * 1024 * 1024)
            .read_to_end(&mut bytes)
            .map_err(|e| CoreError::network(format!("deepseek tts read: {e}")))?;
        // Error JSON must not be played as audio: require a RIFF/WAV header.
        if bytes.len() <= 44 || &bytes[0..4] != b"RIFF" {
            return Err(CoreError::engine_unavailable(
                "deepseek tts returned non-WAV payload",
            ));
        }
        Ok(AudioOutput::Bytes {
            mime: "audio/wav".into(),
            bytes,
            voice_id: voice.into(),
        })
    }
}

// --------------------------------------------------------------- API provider

/// User-added OpenAI-compatible TTS API, bound to one settings endpoint
/// (`api:<endpoint_tag>:<voice>`). The shell injects base/model/key from
/// the settings mapping (`ApiEndpoint`: base_url + resolved tts_model +
/// SecretStore slot); the key is held only in memory here.
///
/// Discovery: OpenAI has no voice-list API, so its documented catalog is
/// declared (Mac p3o parity); other vendors are probed at
/// `GET {base}/audio/voices` then `GET {base}/voices`. If neither works
/// the failure is reported and no voices are invented.
/// Synthesis: `POST {base}/audio/speech` {model, voice, input,
/// response_format:"mp3", speed}. No voice or no resolved model is an
/// explicit error — neither "alloy" nor "tts-1" is guessed for an
/// unknown vendor.
pub struct ApiTtsProvider {
    pub endpoint_tag: String,
    pub display_name: String,
    pub base_url: String,
    /// Resolved speech model; `None` = not identified, synthesis fails
    /// explicitly instead of inventing a model name.
    pub model: Option<String>,
    api_key: Option<SecretString>,
}

/// OpenAI documented TTS voices (no list API exists). Declared, not
/// discovered — same catalog as the Mac shell (p3o).
pub const OPENAI_DECLARED_VOICES: [&str; 11] = [
    "alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse",
];

impl ApiTtsProvider {
    pub fn new(
        endpoint_tag: impl Into<String>,
        display_name: impl Into<String>,
        base_url: impl Into<String>,
        model: Option<String>,
        api_key: Option<SecretString>,
    ) -> Self {
        Self {
            endpoint_tag: endpoint_tag.into(),
            display_name: display_name.into(),
            base_url: base_url.into().trim().trim_end_matches('/').to_string(),
            model: model.filter(|m| !m.trim().is_empty()),
            api_key,
        }
    }

    fn label(&self) -> &str {
        if self.display_name.trim().is_empty() {
            &self.endpoint_tag
        } else {
            &self.display_name
        }
    }

    /// Bare voice for the request body, enforcing the endpoint binding:
    /// `api:<tag>:<voice>` / `<tag>:<voice>` must name this endpoint;
    /// a bare legacy voice (Mac `api:<voice>`) is accepted as-is.
    fn resolve_voice(&self, req: &SpeakRequest) -> Result<String> {
        let raw = req
            .voice_id
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .ok_or_else(|| {
                CoreError::invalid(format!(
                    "{} 音色未选择：api:* 合成需要已识别的音色，未编造默认音色",
                    self.label()
                ))
            })?;
        let rest = raw.strip_prefix("api:").unwrap_or(raw);
        match rest.split_once(':') {
            Some((tag, voice)) if !voice.trim().is_empty() => {
                if tag == self.endpoint_tag {
                    Ok(voice.trim().to_string())
                } else {
                    Err(CoreError::invalid(format!(
                        "音色 {raw} 属于厂商 {tag}，当前 API 端点是 {}（{}），未发送请求、未取用该厂商 Key",
                        self.endpoint_tag,
                        self.label()
                    )))
                }
            }
            _ => Ok(rest.to_string()),
        }
    }

    fn scrub(&self, msg: String) -> String {
        // A vendor error body must never echo the injected key back into
        // logs/UI.
        match self.api_key.as_ref().filter(|k| !k.is_empty()) {
            Some(k) => msg.replace(k.expose(), "***"),
            None => msg,
        }
    }

    fn http_error(&self, what: &str, e: ureq::Error) -> CoreError {
        match e {
            ureq::Error::Status(code, resp) => {
                let body = resp.into_string().unwrap_or_default();
                let detail = serde_json::from_str::<serde_json::Value>(&body)
                    .ok()
                    .and_then(|v| {
                        v.get("error")
                            .and_then(|err| {
                                err.get("message")
                                    .and_then(|m| m.as_str())
                                    .map(String::from)
                                    .or_else(|| err.as_str().map(String::from))
                            })
                            .or_else(|| v.get("message").and_then(|m| m.as_str()).map(String::from))
                    })
                    .unwrap_or_else(|| body.chars().take(200).collect());
                let msg = self.scrub(format!(
                    "{} {what} 失败（HTTP {code}）：{}",
                    self.label(),
                    detail.trim()
                ));
                match code {
                    401 | 403 => CoreError::unauthorized(msg),
                    429 => CoreError::new(wuglow_types::ErrorCode::RateLimited, msg),
                    _ => CoreError::engine_unavailable(msg),
                }
            }
            ureq::Error::Transport(t) => {
                CoreError::network(self.scrub(format!("{} {what} 网络失败：{t}", self.label())))
            }
        }
    }

    fn get_json(&self, path: &str) -> Result<serde_json::Value> {
        let mut req = ureq::get(&format!("{}{}", self.base_url, path))
            .timeout(std::time::Duration::from_secs(10));
        if let Some(k) = self.api_key.as_ref().filter(|k| !k.is_empty()) {
            req = req.set("Authorization", &format!("Bearer {}", k.expose()));
        }
        let resp = req.call().map_err(|e| self.http_error("音色识别", e))?;
        resp.into_json()
            .map_err(|e| CoreError::network(format!("{} 音色识别响应解析失败：{e}", self.label())))
    }

    fn declared_voices(&self) -> Option<Vec<VoiceInfo>> {
        if !self.base_url.to_ascii_lowercase().contains("openai.com") {
            return None;
        }
        Some(
            OPENAI_DECLARED_VOICES
                .iter()
                .map(|name| VoiceInfo {
                    provider: ProviderId::Api,
                    voice_id: format!("{}:{name}", self.endpoint_tag),
                    display_name: format!("OpenAI {name}"),
                    locale: None,
                    gender: None,
                    source: VoiceSource::Declared,
                })
                .collect(),
        )
    }
}

/// Parse common voice-list shapes:
/// `{"data":[{"id":..,"name":..,"language":..}]}`, `[{"id":..}]`,
/// `{"voices":[...]}`, or plain string arrays. Returned voice ids are
/// endpoint-tagged (`<tag>:<voice>`) when a tag is given, deduplicated
/// and capped; unparseable entries are dropped, never invented.
pub fn parse_api_voices(
    v: &serde_json::Value,
    provider: ProviderId,
    endpoint_tag: Option<&str>,
) -> Vec<VoiceInfo> {
    let items: Vec<&serde_json::Value> = match v {
        serde_json::Value::Array(a) => a.iter().collect(),
        serde_json::Value::Object(o) => ["data", "voices", "items"]
            .iter()
            .find_map(|k| o.get(*k).and_then(|x| x.as_array()))
            .map(|a| a.iter().collect())
            .unwrap_or_default(),
        _ => Vec::new(),
    };
    let tag = |voice: &str| match endpoint_tag {
        Some(t) if !t.is_empty() => format!("{t}:{voice}"),
        _ => voice.to_string(),
    };
    let mut seen: HashSet<String> = HashSet::new();
    let mut out: Vec<VoiceInfo> = Vec::new();
    for item in items {
        let parsed = match item {
            serde_json::Value::String(s) if !s.trim().is_empty() => Some(VoiceInfo {
                provider,
                voice_id: tag(s.trim()),
                display_name: s.trim().to_string(),
                locale: None,
                gender: None,
                source: VoiceSource::Discovered,
            }),
            serde_json::Value::Object(o) => {
                let id = o
                    .get("id")
                    .or_else(|| o.get("voice_id"))
                    .or_else(|| o.get("name"))
                    .and_then(|x| x.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                id.map(|id| VoiceInfo {
                    provider,
                    voice_id: tag(id),
                    display_name: o
                        .get("display_name")
                        .or_else(|| o.get("name"))
                        .and_then(|x| x.as_str())
                        .unwrap_or(id)
                        .to_string(),
                    locale: o
                        .get("language")
                        .or_else(|| o.get("locale"))
                        .and_then(|x| x.as_str())
                        .map(Lang::new),
                    gender: o.get("gender").and_then(|x| x.as_str()).map(String::from),
                    source: VoiceSource::Discovered,
                })
            }
            _ => None,
        };
        if let Some(v) = parsed {
            if seen.insert(v.voice_id.clone()) {
                out.push(v);
                if out.len() >= 100 {
                    break;
                }
            }
        }
    }
    out
}

/// Audio magic sniffing (Mac `looksLikeAudio` parity + ogg/flac/m4a):
/// error JSON must never be played as audio.
pub fn sniff_audio_mime(bytes: &[u8]) -> Option<&'static str> {
    if bytes.len() < 4 {
        return None;
    }
    if &bytes[0..4] == b"RIFF" {
        Some("audio/wav")
    } else if &bytes[0..3] == b"ID3" || (bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
        Some("audio/mpeg")
    } else if &bytes[0..4] == b"OggS" {
        Some("audio/ogg")
    } else if &bytes[0..4] == b"fLaC" {
        Some("audio/flac")
    } else if bytes.len() >= 8 && &bytes[4..8] == b"ftyp" {
        Some("audio/mp4")
    } else {
        None
    }
}

impl TtsProvider for ApiTtsProvider {
    fn id(&self) -> ProviderId {
        ProviderId::Api
    }
    fn endpoint_tag(&self) -> Option<&str> {
        Some(&self.endpoint_tag)
    }
    fn discover_voices(&self) -> VoiceDiscovery {
        if let Some(voices) = self.declared_voices() {
            return VoiceDiscovery {
                provider: ProviderId::Api,
                voices,
                error: None,
            };
        }
        let mut last_err = String::new();
        for path in ["/audio/voices", "/voices"] {
            match self.get_json(path) {
                Ok(v) => {
                    let voices = parse_api_voices(&v, ProviderId::Api, Some(&self.endpoint_tag));
                    if !voices.is_empty() {
                        return VoiceDiscovery {
                            provider: ProviderId::Api,
                            voices,
                            error: None,
                        };
                    }
                    last_err = format!("{path} 返回了空音色列表");
                }
                Err(e) => last_err = e.message,
            }
        }
        VoiceDiscovery {
            provider: ProviderId::Api,
            voices: Vec::new(),
            error: Some(format!(
                "未能自动识别 {} 的音色（{last_err}）；未编造音色，可手动填写 voice_id",
                self.label()
            )),
        }
    }
    fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput> {
        if !(self.base_url.starts_with("https://") || self.base_url.starts_with("http://")) {
            return Err(CoreError::invalid(format!(
                "{} API 地址无效（{}），未发送合成请求",
                self.label(),
                self.base_url
            )));
        }
        let voice = self.resolve_voice(req)?;
        let model = self.model.as_deref().ok_or_else(|| {
            CoreError::engine_unavailable(format!(
                "未识别到 {} 的语音模型（tts_model 未配置、模型列表也未识别到语音模型），未编造模型；请在翻译服务里填写语音模型",
                self.label()
            ))
        })?;
        let mut http = ureq::post(&format!("{}/audio/speech", self.base_url))
            .timeout(std::time::Duration::from_secs(30));
        if let Some(k) = self.api_key.as_ref().filter(|k| !k.is_empty()) {
            http = http.set("Authorization", &format!("Bearer {}", k.expose()));
        }
        let resp = http
            .send_json(serde_json::json!({
                "model": model,
                "voice": voice,
                "input": req.prepared_text(),
                "response_format": "mp3",
                "speed": req.rate.clamp(0.5, 2.0),
            }))
            .map_err(|e| self.http_error("朗读合成", e))?;
        let content_type = resp
            .header("Content-Type")
            .unwrap_or("")
            .split(';')
            .next()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let mut bytes = Vec::new();
        use std::io::Read;
        resp.into_reader()
            .take(32 * 1024 * 1024)
            .read_to_end(&mut bytes)
            .map_err(|e| CoreError::network(format!("{} 朗读合成读取失败：{e}", self.label())))?;
        if bytes.is_empty() {
            return Err(CoreError::engine_unavailable(format!(
                "{} 朗读合成返回空音频",
                self.label()
            )));
        }
        // Error JSON / HTML must not be played as audio. Trust an
        // explicit audio/* type; otherwise require known audio magic.
        let mime = if content_type.starts_with("audio/") {
            content_type
        } else if let Some(sniffed) = sniff_audio_mime(&bytes) {
            sniffed.to_string()
        } else {
            let snippet: String = String::from_utf8_lossy(&bytes).chars().take(200).collect();
            return Err(CoreError::engine_unavailable(self.scrub(format!(
                "{} 朗读合成返回非音频内容（Content-Type: {}）：{}",
                self.label(),
                if content_type.is_empty() {
                    "无"
                } else {
                    &content_type
                },
                snippet.trim()
            ))));
        };
        Ok(AudioOutput::Bytes {
            mime,
            bytes,
            voice_id: format!("{}:{voice}", self.endpoint_tag),
        })
    }
}

// -------------------------------------------------------------------- router

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Attempt {
    pub provider: ProviderId,
    pub error: String,
}

#[derive(Clone, Debug)]
pub struct SpeakOutcome {
    pub audio: AudioOutput,
    /// Actual provider that produced the audio — UI must display this.
    pub actual_provider: ProviderId,
    pub actual_voice_id: Option<String>,
    /// Vendor tag when the actual provider is a user API endpoint.
    pub actual_endpoint_tag: Option<String>,
    /// True when the first-choice provider failed and a later one served.
    pub fell_back: bool,
    pub from_cache: bool,
    pub attempts: Vec<Attempt>,
}

/// Cache key (§6.1): provider + voice + lang + rate + prepared-text hash.
/// Old entries are invalidated by key change, files are not deleted here.
pub fn cache_key(
    provider: ProviderId,
    voice_id: &str,
    lang: &Lang,
    rate: f32,
    text: &str,
) -> String {
    sha256::sha256_hex(
        format!(
            "{}|{}|{}|{:.2}|{}",
            provider.as_str(),
            voice_id,
            lang.as_str(),
            rate,
            prepare_speech_text(text)
        )
        .as_bytes(),
    )
}

/// Single-flight gate (§6.1): each new speak bumps the generation; shells
/// stop playback whose generation is no longer current. Clicking again
/// replays (cache returns identical bytes) rather than being swallowed.
#[derive(Default)]
pub struct SpeakGate {
    generation: Mutex<u64>,
}
impl SpeakGate {
    pub fn begin(&self) -> u64 {
        let mut g = self.generation.lock().unwrap();
        *g += 1;
        *g
    }
    pub fn is_current(&self, generation: u64) -> bool {
        *self.generation.lock().unwrap() == generation
    }
}

pub struct TtsRouter {
    providers: Vec<Box<dyn TtsProvider>>,
    order: Vec<ProviderId>,
    cache: Mutex<HashMap<String, AudioOutput>>,
}

impl TtsRouter {
    pub fn new(providers: Vec<Box<dyn TtsProvider>>, order: Vec<ProviderId>) -> Self {
        Self {
            providers,
            order: if order.is_empty() {
                ProviderId::default_order()
            } else {
                order
            },
            cache: Mutex::new(HashMap::new()),
        }
    }

    pub fn voice_catalog(&self) -> VoiceCatalog {
        VoiceCatalog::collect(&self.providers)
    }

    /// Candidates for one provider id, honoring the `api:<tag>:*`
    /// binding: a tagged voice only ever goes to its own endpoint; an
    /// untagged voice may try each registered endpoint in order.
    fn candidates(&self, id: ProviderId, req: &SpeakRequest) -> Vec<&dyn TtsProvider> {
        let all: Vec<&dyn TtsProvider> = self
            .providers
            .iter()
            .filter(|p| p.id() == id)
            .map(|p| p.as_ref())
            .collect();
        if id != ProviderId::Api || req.voice_provider != Some(ProviderId::Api) {
            return all;
        }
        let tag = req.voice_id.as_deref().and_then(|v| {
            let rest = v.strip_prefix("api:").unwrap_or(v);
            rest.split_once(':')
                .filter(|(_, voice)| !voice.trim().is_empty())
                .map(|(tag, _)| tag.to_string())
        });
        match tag {
            Some(tag) => all
                .into_iter()
                .filter(|p| p.endpoint_tag() == Some(tag.as_str()))
                .collect(),
            None => all,
        }
    }

    pub fn speak(&self, req: &SpeakRequest) -> Result<SpeakOutcome> {
        if req.text.trim().is_empty() {
            return Err(CoreError::invalid("speak text must not be empty"));
        }
        // Selected voice's provider first, then configured order (§6.1).
        let mut sequence: Vec<ProviderId> = Vec::new();
        if let Some(p) = req.voice_provider {
            sequence.push(p);
        }
        for p in &self.order {
            if !sequence.contains(p) {
                sequence.push(*p);
            }
        }
        let mut attempts = Vec::new();
        for (idx, pid) in sequence.iter().enumerate() {
            let candidates = self.candidates(*pid, req);
            if candidates.is_empty() {
                attempts.push(Attempt {
                    provider: *pid,
                    error: if *pid == ProviderId::Api
                        && req.voice_provider == Some(ProviderId::Api)
                    {
                        format!(
                            "音色 {} 对应的 API 端点未配置（厂商 base/Key/模型映射缺失），未发送请求",
                            req.voice_id.as_deref().unwrap_or("")
                        )
                    } else {
                        "provider not registered".into()
                    },
                });
                continue;
            }
            for provider in candidates {
                // Voice id only applies to its own provider; fallback
                // providers pick their default voice for the language.
                let mut sub = req.clone();
                if req.voice_provider != Some(*pid) {
                    sub.voice_id = None;
                }
                let voice_for_key = sub.voice_id.clone().unwrap_or_default();
                let key = cache_key(*pid, &voice_for_key, &req.lang, req.rate, &req.text);
                if let Some(cached) = self.cache.lock().unwrap().get(&key).cloned() {
                    return Ok(SpeakOutcome {
                        actual_voice_id: cached.voice_id().map(String::from),
                        audio: cached,
                        actual_provider: *pid,
                        actual_endpoint_tag: provider.endpoint_tag().map(String::from),
                        fell_back: idx > 0,
                        from_cache: true,
                        attempts,
                    });
                }
                match provider.synthesize(&sub) {
                    Ok(audio) => {
                        if matches!(audio, AudioOutput::Bytes { .. }) {
                            self.cache.lock().unwrap().insert(key, audio.clone());
                        }
                        return Ok(SpeakOutcome {
                            actual_voice_id: audio.voice_id().map(String::from),
                            audio,
                            actual_provider: *pid,
                            actual_endpoint_tag: provider.endpoint_tag().map(String::from),
                            fell_back: idx > 0,
                            from_cache: false,
                            attempts,
                        });
                    }
                    Err(e) => attempts.push(Attempt {
                        provider: *pid,
                        error: e.message,
                    }),
                }
            }
        }
        Err(CoreError::engine_unavailable(format!(
            "all TTS providers failed: {}",
            attempts
                .iter()
                .map(|a| format!("{}({})", a.provider, a.error))
                .collect::<Vec<_>>()
                .join("; ")
        )))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct FakeProvider {
        id: ProviderId,
        fail: bool,
        calls: AtomicUsize,
        voices: Vec<VoiceInfo>,
        discovery_error: Option<String>,
    }
    impl FakeProvider {
        fn new(id: ProviderId, fail: bool) -> Self {
            Self {
                id,
                fail,
                calls: AtomicUsize::new(0),
                voices: Vec::new(),
                discovery_error: None,
            }
        }
    }
    impl TtsProvider for FakeProvider {
        fn id(&self) -> ProviderId {
            self.id
        }
        fn discover_voices(&self) -> VoiceDiscovery {
            VoiceDiscovery {
                provider: self.id,
                voices: self.voices.clone(),
                error: self.discovery_error.clone(),
            }
        }
        fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.fail {
                Err(CoreError::network("boom"))
            } else {
                Ok(AudioOutput::Bytes {
                    mime: "audio/mpeg".into(),
                    bytes: vec![1, 2, 3],
                    voice_id: req.voice_id.clone().unwrap_or_else(|| "default".into()),
                })
            }
        }
    }

    #[test]
    fn router_fallback_is_explicit() {
        let router = TtsRouter::new(
            vec![
                Box::new(FakeProvider::new(ProviderId::Edge, true)),
                Box::new(FakeProvider::new(ProviderId::System, false)),
            ],
            ProviderId::default_order(),
        );
        let mut req = SpeakRequest::new("brake", Lang::en_us());
        req.voice_provider = Some(ProviderId::Edge);
        req.voice_id = Some("en-US-AriaNeural".into());
        let out = router.speak(&req).unwrap();
        assert_eq!(out.actual_provider, ProviderId::System);
        assert!(out.fell_back);
        assert_eq!(out.attempts.len(), 1);
        assert_eq!(out.attempts[0].provider, ProviderId::Edge);
    }

    #[test]
    fn cache_returns_same_bytes_without_resynthesis() {
        let router = TtsRouter::new(
            vec![Box::new(FakeProvider::new(ProviderId::Edge, false))],
            vec![ProviderId::Edge],
        );
        let req = SpeakRequest::new("Success", Lang::en_us());
        let a = router.speak(&req).unwrap();
        let b = router.speak(&req).unwrap();
        assert!(!a.from_cache);
        assert!(b.from_cache);
        assert_eq!(prepare_speech_text("Success"), "Success.");
        assert_eq!(prepare_speech_text("刹车"), "刹车。");
    }

    #[test]
    fn catalog_merges_groups_and_surfaces_failures() {
        let mut edge = FakeProvider::new(ProviderId::Edge, false);
        edge.voices = vec![
            VoiceInfo {
                provider: ProviderId::Edge,
                voice_id: "en-GB-SoniaNeural".into(),
                display_name: "Sonia".into(),
                locale: Some(Lang::en_gb()),
                gender: None,
                source: VoiceSource::Discovered,
            },
            VoiceInfo {
                provider: ProviderId::Edge,
                voice_id: "en-US-AriaNeural".into(),
                display_name: "Aria".into(),
                locale: Some(Lang::en_us()),
                gender: None,
                source: VoiceSource::Discovered,
            },
        ];
        let mut api = FakeProvider::new(ProviderId::Api, false);
        api.discovery_error = Some("未能自动识别音色".into());
        let catalog = VoiceCatalog::collect(&[
            Box::new(edge) as Box<dyn TtsProvider>,
            Box::new(DeepSeekProvider::new(None)),
            Box::new(SystemProvider::new(vec![VoiceInfo {
                provider: ProviderId::System,
                voice_id: "samantha".into(),
                display_name: "Samantha".into(),
                locale: Some(Lang::en_us()),
                gender: None,
                source: VoiceSource::SystemShell,
            }])),
            Box::new(api),
        ]);
        // Edge US before Edge UK, then DeepSeek, then system.
        assert_eq!(catalog.voices[0].voice_id, "en-US-AriaNeural");
        assert_eq!(catalog.voices[1].voice_id, "en-GB-SoniaNeural");
        assert_eq!(catalog.voices[2].provider, ProviderId::Deepseek);
        assert!(catalog.voices.iter().any(|v| v.voice_id == "stella"));
        assert!(catalog.voices.iter().any(|v| v.voice_id == "tide"));
        assert_eq!(catalog.voices.last().unwrap().provider, ProviderId::System);
        assert_eq!(catalog.failures.len(), 1);
        assert_eq!(catalog.failures[0].provider, ProviderId::Api);
    }

    #[test]
    fn api_voice_shapes_parse() {
        let v = serde_json::json!({"data":[{"id":"alloy","name":"Alloy","language":"en-US"},{"id":"echo"}]});
        let voices = parse_api_voices(&v, ProviderId::Api, Some("acme"));
        assert_eq!(voices.len(), 2);
        assert_eq!(voices[0].voice_id, "acme:alloy");
        assert_eq!(voices[0].locale.as_ref().unwrap().as_str(), "en-US");
        let v2 = serde_json::json!(["nova", "shimmer"]);
        assert_eq!(parse_api_voices(&v2, ProviderId::Api, None).len(), 2);
        assert!(parse_api_voices(&serde_json::json!({"nope":1}), ProviderId::Api, None).is_empty());
    }

    /// Loopback OpenAI-compatible mock: captures the request, replies
    /// with canned status/body. Real HTTP through ureq, no vendor call.
    fn mock_speech_server(
        status: u16,
        content_type: &str,
        body: Vec<u8>,
    ) -> (String, std::sync::mpsc::Receiver<String>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let content_type = content_type.to_string();
        std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 4096];
                // Read headers, then body per Content-Length.
                let mut need = usize::MAX;
                loop {
                    match stream.read(&mut chunk) {
                        Ok(0) => break,
                        Ok(n) => {
                            buf.extend_from_slice(&chunk[..n]);
                            let text = String::from_utf8_lossy(&buf);
                            if need == usize::MAX {
                                if let Some(pos) = text.find("\r\n\r\n") {
                                    let len: usize = text[..pos]
                                        .lines()
                                        .find_map(|l| {
                                            l.to_ascii_lowercase()
                                                .strip_prefix("content-length:")
                                                .and_then(|v| v.trim().parse().ok())
                                        })
                                        .unwrap_or(0);
                                    need = pos + 4 + len;
                                }
                            }
                            if buf.len() >= need {
                                break;
                            }
                        }
                        Err(_) => break,
                    }
                }
                let _ = tx.send(String::from_utf8_lossy(&buf).to_string());
                let reason = if status == 200 { "OK" } else { "Error" };
                let head = format!(
                    "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = stream.write_all(head.as_bytes());
                let _ = stream.write_all(&body);
            }
        });
        (format!("http://{addr}/v1"), rx)
    }

    fn api_req(voice: &str) -> SpeakRequest {
        let mut req = SpeakRequest::new("brake", Lang::en_us());
        req.voice_provider = Some(ProviderId::Api);
        req.voice_id = Some(voice.into());
        req
    }

    #[test]
    fn api_synthesis_posts_openai_speech_shape() {
        let mp3 = {
            let mut b = b"ID3".to_vec();
            b.extend_from_slice(&[0u8; 64]);
            b
        };
        let (base, rx) = mock_speech_server(200, "audio/mpeg", mp3);
        let provider = ApiTtsProvider::new(
            "acme",
            "Acme",
            base,
            Some("acme-tts-1".into()),
            Some(SecretString::new("sk-test-key")),
        );
        let out = provider.synthesize(&api_req("api:acme:v1")).unwrap();
        match out {
            AudioOutput::Bytes {
                mime,
                bytes,
                voice_id,
            } => {
                assert_eq!(mime, "audio/mpeg");
                assert_eq!(voice_id, "acme:v1");
                assert!(bytes.len() > 44);
            }
            _ => panic!("expected audio bytes"),
        }
        let request = rx.recv().unwrap();
        assert!(request.starts_with("POST /v1/audio/speech"), "{request}");
        assert!(
            request.contains("Authorization: Bearer sk-test-key"),
            "{request}"
        );
        let body: serde_json::Value =
            serde_json::from_str(request.split("\r\n\r\n").nth(1).unwrap()).unwrap();
        assert_eq!(body["model"], "acme-tts-1");
        assert_eq!(body["voice"], "v1");
        assert_eq!(body["input"], "brake.");
        assert_eq!(body["response_format"], "mp3");
    }

    #[test]
    fn api_synthesis_failures_are_explicit_and_key_safe() {
        // No model identified: no request, no invented model.
        let provider = ApiTtsProvider::new("acme", "Acme", "https://tts.acme.io/v1", None, None);
        let err = provider.synthesize(&api_req("api:acme:v1")).unwrap_err();
        assert!(err.message.contains("未识别到"), "{}", err.message);
        // No voice: no invented default.
        let provider = ApiTtsProvider::new(
            "acme",
            "Acme",
            "https://tts.acme.io/v1",
            Some("m".into()),
            None,
        );
        let mut req = api_req("api:acme:v1");
        req.voice_id = None;
        assert!(provider
            .synthesize(&req)
            .unwrap_err()
            .message
            .contains("未编造"));
        // Voice of another vendor: never sent to this endpoint.
        let err = provider.synthesize(&api_req("api:other:v1")).unwrap_err();
        assert!(err.message.contains("属于厂商 other"), "{}", err.message);

        // HTTP error surfaces vendor detail, scrubbed of the key.
        let (base, _rx) = mock_speech_server(
            401,
            "application/json",
            br#"{"error":{"message":"bad key sk-test-key"}}"#.to_vec(),
        );
        let provider = ApiTtsProvider::new(
            "acme",
            "Acme",
            base,
            Some("m".into()),
            Some(SecretString::new("sk-test-key")),
        );
        let err = provider.synthesize(&api_req("acme:v1")).unwrap_err();
        assert_eq!(err.code, wuglow_types::ErrorCode::Unauthorized);
        assert!(err.message.contains("HTTP 401"), "{}", err.message);
        assert!(!err.message.contains("sk-test-key"), "{}", err.message);

        // 200 with error JSON is not played as audio.
        let (base, _rx) =
            mock_speech_server(200, "application/json", br#"{"error":"nope"}"#.to_vec());
        let provider = ApiTtsProvider::new("acme", "Acme", base, Some("m".into()), None);
        let err = provider.synthesize(&api_req("acme:v1")).unwrap_err();
        assert!(err.message.contains("非音频"), "{}", err.message);
    }

    #[test]
    fn router_binds_tagged_voice_to_its_endpoint() {
        // Two API endpoints registered; the tagged voice must reach only
        // its own, and an unconfigured tag falls back explicitly.
        struct TaggedFake {
            tag: &'static str,
            calls: std::sync::Arc<AtomicUsize>,
        }
        impl TtsProvider for TaggedFake {
            fn id(&self) -> ProviderId {
                ProviderId::Api
            }
            fn endpoint_tag(&self) -> Option<&str> {
                Some(self.tag)
            }
            fn discover_voices(&self) -> VoiceDiscovery {
                VoiceDiscovery {
                    provider: ProviderId::Api,
                    voices: Vec::new(),
                    error: None,
                }
            }
            fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput> {
                self.calls.fetch_add(1, Ordering::SeqCst);
                Ok(AudioOutput::Bytes {
                    mime: "audio/mpeg".into(),
                    bytes: vec![1, 2, 3],
                    voice_id: req.voice_id.clone().unwrap_or_default(),
                })
            }
        }
        let acme_calls = std::sync::Arc::new(AtomicUsize::new(0));
        let other_calls = std::sync::Arc::new(AtomicUsize::new(0));
        let router = TtsRouter::new(
            vec![
                Box::new(TaggedFake {
                    tag: "other",
                    calls: other_calls.clone(),
                }),
                Box::new(TaggedFake {
                    tag: "acme",
                    calls: acme_calls.clone(),
                }),
                Box::new(FakeProvider::new(ProviderId::System, false)),
            ],
            vec![ProviderId::Api, ProviderId::System],
        );
        let out = router.speak(&api_req("api:acme:v1")).unwrap();
        assert_eq!(out.actual_provider, ProviderId::Api);
        assert_eq!(out.actual_endpoint_tag.as_deref(), Some("acme"));
        assert!(!out.fell_back);
        assert_eq!(acme_calls.load(Ordering::SeqCst), 1);
        assert_eq!(
            other_calls.load(Ordering::SeqCst),
            0,
            "wrong vendor never called"
        );

        let out = router.speak(&api_req("api:ghost:v1")).unwrap();
        assert_eq!(out.actual_provider, ProviderId::System);
        assert!(out.fell_back);
        assert!(
            out.attempts[0].error.contains("未配置"),
            "{}",
            out.attempts[0].error
        );
    }

    #[test]
    fn openai_declared_voices_tagged() {
        let provider = ApiTtsProvider::new(
            "openai",
            "OpenAI",
            "https://api.openai.com/v1",
            Some("tts-1".into()),
            None,
        );
        let d = provider.discover_voices();
        assert!(d.error.is_none());
        assert_eq!(d.voices.len(), 11);
        assert_eq!(d.voices[0].voice_id, "openai:alloy");
        assert_eq!(d.voices[0].source, VoiceSource::Declared);
    }

    #[test]
    fn gate_generation() {
        let gate = SpeakGate::default();
        let g1 = gate.begin();
        let g2 = gate.begin();
        assert!(!gate.is_current(g1));
        assert!(gate.is_current(g2));
    }
}
