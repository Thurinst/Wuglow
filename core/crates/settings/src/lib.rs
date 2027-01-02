//! Shared settings model (§2, §6.1, §7.3). One JSON schema for all three
//! clients; shells own persistence (UserDefaults / registry / storage.local),
//! this crate owns shape, defaults, validation and version migration.
//!
//! Voice selection: a single unified voice list (Edge en-US/en-GB + DeepSeek
//! + system + user-added API voices discovered at runtime). The stored
//! selection is `(voice_provider, voice_id)` — US/UK English is simply a
//! different Edge voice, there is no separate accent switch (§6.1).

use serde::{Deserialize, Serialize};
use wuglow_types::{CoreError, DeviceId, EngineId, Lang, ProviderId, Result, VoiceId};

pub const SETTINGS_VERSION: u32 = 1;

/// Privacy definitions live in `wuglow-privacy` (§2); re-exported here so
/// existing `wuglow_settings::{Platform, ExcludedApp, PrivacySwitches}`
/// paths and the settings JSON shape are unchanged.
pub use wuglow_privacy::{ExcludedApp, Platform, PrivacyPolicy, PrivacySwitches};

/// User-added OpenAI-compatible API (translation and/or TTS).
///
/// Vendor mapping for `api:*` voices: `base_url` is where synthesis goes,
/// `tts_model` is the `/audio/speech` model, and `secret_ref` names the
/// shell SecretStore slot (Keychain / Credential Manager / env injection)
/// the shell reads the key from at call time. The key itself never lives
/// in settings JSON — only the slot name does. A discovered voice's
/// selection id is `api:<vendor_tag>:<voice>` (see `voice_selection_id`),
/// which binds the voice to this endpoint so a key is never sent to a
/// different vendor than the voice came from.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ApiEndpoint {
    /// Stable endpoint id / vendor tag, e.g. "openai". Empty on legacy
    /// documents; migration fills it from the base_url host.
    pub id: String,
    pub display_name: String,
    /// e.g. https://api.deepseek.com/v1
    pub base_url: String,
    /// Translation/chat model. Not used for TTS unless it is itself a
    /// speech model (see `resolved_tts_model`).
    pub model: Option<String>,
    /// Explicit `/audio/speech` model, e.g. "tts-1". `None` = resolve
    /// from discovery/known-vendor mapping; unresolvable means synthesis
    /// fails explicitly — no model name is invented.
    pub tts_model: Option<String>,
    /// Shell SecretStore slot name holding this endpoint's key, e.g.
    /// "api_key:openai". Never the key value itself.
    pub secret_ref: Option<String>,
    /// Whether this endpoint should be probed for TTS voices when added
    /// (GET {base}/audio/voices, then {base}/voices). Discovery failure is
    /// surfaced to the user; no voices are invented.
    pub discover_tts_voices: bool,
}
impl Default for ApiEndpoint {
    fn default() -> Self {
        Self {
            id: String::new(),
            display_name: String::new(),
            base_url: String::new(),
            model: None,
            tts_model: None,
            secret_ref: None,
            discover_tts_voices: true,
        }
    }
}

impl ApiEndpoint {
    /// Vendor tag binding voices to this endpoint: the explicit id when
    /// set, else derived from the base_url host.
    pub fn vendor_tag(&self) -> String {
        let id = self.id.trim();
        if !id.is_empty() {
            return sanitize_tag(id);
        }
        vendor_tag_from_base(&self.base_url)
    }

    /// SecretStore slot the shell injects this endpoint's key from.
    pub fn secret_slot(&self) -> String {
        match self.secret_ref.as_deref().map(str::trim) {
            Some(slot) if !slot.is_empty() => slot.to_string(),
            _ => format!("api_key:{}", self.vendor_tag()),
        }
    }

    /// `/audio/speech` model resolution, in order: explicit `tts_model`;
    /// a discovered/configured `model` that is itself a speech model
    /// (id contains "tts" or "speech"); the documented default for a
    /// known vendor (OpenAI "tts-1", Mac p3o parity). Anything else is
    /// `None` — synthesis must say the model was not identified instead
    /// of guessing one.
    pub fn resolved_tts_model(&self) -> Option<String> {
        if let Some(m) = self.tts_model.as_deref().map(str::trim) {
            if !m.is_empty() {
                return Some(m.to_string());
            }
        }
        if let Some(m) = self.model.as_deref().map(str::trim) {
            let lower = m.to_ascii_lowercase();
            if !m.is_empty() && (lower.contains("tts") || lower.contains("speech")) {
                return Some(m.to_string());
            }
        }
        if host_of(&self.base_url).contains("openai.com") {
            return Some("tts-1".to_string());
        }
        None
    }

    /// Selection id stored in settings for one of this endpoint's voices.
    pub fn voice_selection_id(&self, voice: &str) -> String {
        format!("api:{}:{}", self.vendor_tag(), voice)
    }
}

fn host_of(base_url: &str) -> String {
    base_url
        .trim()
        .split("://")
        .last()
        .unwrap_or("")
        .split(['/', ':', '?', '#'])
        .next()
        .unwrap_or("")
        .to_ascii_lowercase()
}

fn sanitize_tag(s: &str) -> String {
    let tag: String = s
        .trim()
        .to_ascii_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '-'
            }
        })
        .collect();
    let tag = tag.trim_matches('-').to_string();
    if tag.is_empty() {
        "custom".to_string()
    } else {
        tag
    }
}

/// Vendor tag from a base URL host: `api.openai.com` -> "openai",
/// `tts.acme.io` -> "acme", `localhost` -> "localhost". Leading
/// service labels (api/tts/www) are dropped so the tag names the
/// vendor, not the subdomain role.
pub fn vendor_tag_from_base(base_url: &str) -> String {
    let host = host_of(base_url);
    let labels: Vec<&str> = host.split('.').filter(|l| !l.is_empty()).collect();
    let label = match labels.as_slice() {
        [] => "custom",
        [only] => only,
        [first, rest @ ..] if matches!(*first, "api" | "tts" | "www") && rest.len() >= 2 => rest[0],
        [first, ..] => first,
    };
    sanitize_tag(label)
}

/// Parse an `api:*` voice selection id. `api:<tag>:<voice>` yields
/// `(Some(tag), voice)`; the legacy Mac form `api:<voice>` (single
/// endpoint, no tag) yields `(None, voice)`. Voice ids may themselves
/// contain ':' — only the first segment after `api:` is the tag, and
/// only when a non-empty voice follows it.
pub fn parse_api_voice_id(id: &str) -> Option<(Option<String>, String)> {
    let rest = id.strip_prefix("api:")?.trim();
    if rest.is_empty() {
        return None;
    }
    match rest.split_once(':') {
        Some((tag, voice)) if !tag.trim().is_empty() && !voice.trim().is_empty() => {
            Some((Some(sanitize_tag(tag)), voice.trim().to_string()))
        }
        _ => Some((None, rest.to_string())),
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub version: u32,
    pub target_lang: Lang,
    /// Preferred source language; "auto" = detect (§ LANGUAGE_SPEC: direction
    /// is a preference, never a hard limit).
    pub source_lang_pref: Lang,
    pub engine_order: Vec<EngineId>,
    /// Selected voice in the unified list. `voice_provider` disambiguates
    /// ids that could exist on several providers (e.g. an API voice named
    /// like a system voice).
    pub voice_provider: Option<ProviderId>,
    pub voice_id: Option<VoiceId>,
    /// Fallback order when the selected provider fails (§6.1). The actual
    /// provider used is always surfaced to the UI, never silently swapped.
    pub tts_provider_order: Vec<ProviderId>,
    /// 0.5..=2.0, 1.0 = normal.
    pub speech_rate: f32,
    pub excluded_apps: Vec<ExcludedApp>,
    pub privacy: PrivacySwitches,
    pub api_endpoints: Vec<ApiEndpoint>,
    pub sync_server_url: Option<String>,
    pub device_id: Option<DeviceId>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            version: SETTINGS_VERSION,
            target_lang: Lang::zh_cn(),
            source_lang_pref: Lang::auto(),
            engine_order: vec![EngineId::Google, EngineId::Ai, EngineId::Deepl],
            voice_provider: None,
            voice_id: None,
            tts_provider_order: ProviderId::default_order(),
            speech_rate: 1.0,
            excluded_apps: Vec::new(),
            privacy: PrivacySwitches::default(),
            api_endpoints: Vec::new(),
            sync_server_url: None,
            device_id: None,
        }
    }
}

impl Settings {
    pub fn validate(&self) -> Result<()> {
        if self.version > SETTINGS_VERSION {
            return Err(CoreError::invalid(format!(
                "settings version {} newer than supported {}",
                self.version, SETTINGS_VERSION
            )));
        }
        if !(0.5..=2.0).contains(&self.speech_rate) {
            return Err(CoreError::invalid("speech_rate must be within 0.5..=2.0"));
        }
        if self.engine_order.is_empty() {
            return Err(CoreError::invalid("engine_order must not be empty"));
        }
        for excluded in &self.excluded_apps {
            excluded.validate()?;
        }
        if self.tts_provider_order.is_empty() {
            return Err(CoreError::invalid("tts_provider_order must not be empty"));
        }
        let mut tags: Vec<String> = Vec::new();
        for ep in &self.api_endpoints {
            if ep.base_url.trim().is_empty()
                || !(ep.base_url.starts_with("https://") || ep.base_url.starts_with("http://"))
            {
                return Err(CoreError::invalid(format!(
                    "api endpoint {} has invalid base_url",
                    ep.id
                )));
            }
            // Two endpoints sharing a vendor tag would make api:<tag>:*
            // voices ambiguous — and could send one vendor's key to the
            // other. Reject instead of resolving arbitrarily.
            let tag = ep.vendor_tag();
            if tags.contains(&tag) {
                return Err(CoreError::invalid(format!(
                    "duplicate api endpoint vendor tag: {tag}"
                )));
            }
            tags.push(tag);
            if let Some(m) = &ep.tts_model {
                if m.trim().is_empty() {
                    return Err(CoreError::invalid(format!(
                        "api endpoint {} has empty tts_model",
                        ep.id
                    )));
                }
            }
            if let Some(slot) = &ep.secret_ref {
                let slot = slot.trim();
                // secret_ref is a slot name; refuse anything that looks
                // like key material so a key can never be persisted in
                // settings JSON by mistake.
                if slot.is_empty()
                    || slot.chars().any(char::is_whitespace)
                    || slot.starts_with("sk-")
                    || slot.len() > 128
                {
                    return Err(CoreError::invalid(format!(
                        "api endpoint {} secret_ref must be a SecretStore slot name, not a key",
                        ep.id
                    )));
                }
            }
        }
        Ok(())
    }

    /// Endpoint a tagged `api:<tag>:<voice>` selection belongs to.
    pub fn api_endpoint_for_tag(&self, tag: &str) -> Option<&ApiEndpoint> {
        let want = sanitize_tag(tag);
        self.api_endpoints.iter().find(|ep| ep.vendor_tag() == want)
    }

    /// Is this source excluded from collection on the given platform?
    /// Delegates to `wuglow-privacy` (browser: domain + subdomains;
    /// Windows: exe base name; macOS: bundle id — lists never mix, §7.3).
    pub fn is_excluded(&self, platform: Platform, identifier: &str) -> bool {
        wuglow_privacy::is_excluded(&self.excluded_apps, platform, identifier)
    }

    /// The privacy policy (switches + exclusion lists) as one value for
    /// the collection/injection gates in `wuglow-privacy`.
    pub fn privacy_policy(&self) -> PrivacyPolicy {
        PrivacyPolicy::new(self.privacy.clone(), self.excluded_apps.clone())
    }

    pub fn to_json(&self) -> Result<String> {
        serde_json::to_string(self).map_err(|e| CoreError::internal(e.to_string()))
    }

    /// Parse + migrate. Missing fields take defaults; a bare legacy
    /// `voice_id` (no provider) gets its provider inferred so old settings
    /// keep pointing at the same voice in the unified list.
    pub fn from_json(s: &str) -> Result<Settings> {
        let v: serde_json::Value = serde_json::from_str(s)
            .map_err(|e| CoreError::invalid(format!("settings json: {e}")))?;
        Self::migrate(v)
    }

    pub fn migrate(v: serde_json::Value) -> Result<Settings> {
        let mut settings: Settings =
            serde_json::from_value(v).map_err(|e| CoreError::invalid(format!("settings: {e}")))?;
        // Legacy endpoints may lack an id; pin the derived vendor tag so
        // api:<tag>:* voice ids stay bound to the same endpoint even if
        // the base_url host later changes shape.
        for ep in &mut settings.api_endpoints {
            if ep.id.trim().is_empty() && !ep.base_url.trim().is_empty() {
                ep.id = vendor_tag_from_base(&ep.base_url);
            }
        }
        if settings.voice_provider.is_none() {
            if let Some(vid) = &settings.voice_id {
                settings.voice_provider = Some(infer_voice_provider(vid.as_str()));
            }
        }
        settings.version = SETTINGS_VERSION;
        settings.validate()?;
        Ok(settings)
    }

    /// Shallow-merge a JSON patch (native-host / sync settings update),
    /// then re-validate the whole document.
    pub fn apply_patch(&mut self, patch: serde_json::Value) -> Result<()> {
        let mut base =
            serde_json::to_value(&*self).map_err(|e| CoreError::internal(e.to_string()))?;
        merge_json(&mut base, patch);
        *self = Self::migrate(base)?;
        Ok(())
    }
}

fn merge_json(base: &mut serde_json::Value, patch: serde_json::Value) {
    match (base, patch) {
        (serde_json::Value::Object(b), serde_json::Value::Object(p)) => {
            for (k, v) in p {
                match b.get_mut(&k) {
                    Some(existing) => merge_json(existing, v),
                    None => {
                        b.insert(k, v);
                    }
                }
            }
        }
        (b, p) => *b = p,
    }
}

/// Provider inference for legacy bare voice ids. Edge voices look like
/// `en-US-AriaNeural`; DeepSeek's documented ids are stella/tide; anything
/// else is treated as a system voice id.
pub fn infer_voice_provider(voice_id: &str) -> ProviderId {
    if voice_id.starts_with("api:") {
        ProviderId::Api
    } else if voice_id == "stella" || voice_id == "tide" {
        ProviderId::Deepseek
    } else if voice_id.ends_with("Neural") && voice_id.matches('-').count() >= 2 {
        ProviderId::Edge
    } else {
        ProviderId::System
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_follow_strict_privacy() {
        let s = Settings::default();
        assert!(!s.privacy.collect_context);
        assert!(!s.privacy.copy_translate);
        assert!(!s.privacy.ai_memory_assist);
        assert_eq!(
            s.tts_provider_order,
            vec![ProviderId::Edge, ProviderId::System, ProviderId::Deepseek]
        );
        s.validate().unwrap();
    }

    #[test]
    fn legacy_voice_id_gets_provider_inferred() {
        let s = Settings::from_json(r#"{"voice_id":"en-GB-SoniaNeural"}"#).unwrap();
        assert_eq!(s.voice_provider, Some(ProviderId::Edge));
        let s = Settings::from_json(r#"{"voice_id":"tide"}"#).unwrap();
        assert_eq!(s.voice_provider, Some(ProviderId::Deepseek));
        let s = Settings::from_json(r#"{"voice_id":"com.apple.voice.compact.en-US.Samantha"}"#)
            .unwrap();
        assert_eq!(s.voice_provider, Some(ProviderId::System));
    }

    #[test]
    fn excluded_apps_per_platform_and_subdomain() {
        let mut s = Settings::default();
        s.excluded_apps.push(ExcludedApp {
            platform: Platform::Browser,
            identifier: "bank.example.com".into(),
        });
        s.excluded_apps.push(ExcludedApp {
            platform: Platform::Macos,
            identifier: "com.example.Bank".into(),
        });
        assert!(s.is_excluded(Platform::Browser, "login.bank.example.com"));
        assert!(!s.is_excluded(Platform::Browser, "notbank.example.com"));
        assert!(!s.is_excluded(Platform::Windows, "com.example.Bank"));
        assert!(s.is_excluded(Platform::Macos, "com.example.bank"));
    }

    #[test]
    fn patch_merges_and_validates() {
        let mut s = Settings::default();
        s.apply_patch(serde_json::json!({"speech_rate": 1.25, "privacy": {"cloud_sync": true}}))
            .unwrap();
        assert_eq!(s.speech_rate, 1.25);
        assert!(s.privacy.cloud_sync);
        assert!(s.privacy.collect_events, "untouched fields survive patch");
        assert!(s
            .apply_patch(serde_json::json!({"speech_rate": 9.0}))
            .is_err());
    }

    #[test]
    fn api_endpoint_mapping_resolves_model_and_slot() {
        // Known vendor: documented default model, slot from tag.
        let openai: ApiEndpoint = serde_json::from_value(serde_json::json!({
            "base_url": "https://api.openai.com/v1", "model": "gpt-4o-mini"
        }))
        .unwrap();
        assert_eq!(openai.vendor_tag(), "openai");
        assert_eq!(openai.resolved_tts_model().as_deref(), Some("tts-1"));
        assert_eq!(openai.secret_slot(), "api_key:openai");
        assert_eq!(openai.voice_selection_id("alloy"), "api:openai:alloy");

        // Unknown vendor, chat model only: no model invented.
        let acme: ApiEndpoint = serde_json::from_value(serde_json::json!({
            "id": "acme", "base_url": "https://tts.acme.io/v1", "model": "acme-chat"
        }))
        .unwrap();
        assert_eq!(acme.resolved_tts_model(), None);
        // Explicit tts_model wins; a discovered speech model maps too.
        let mut acme2 = acme.clone();
        acme2.tts_model = Some("acme-voice-2".into());
        assert_eq!(acme2.resolved_tts_model().as_deref(), Some("acme-voice-2"));
        let mut acme3 = acme.clone();
        acme3.model = Some("acme-tts-1".into());
        assert_eq!(acme3.resolved_tts_model().as_deref(), Some("acme-tts-1"));

        assert_eq!(
            vendor_tag_from_base("https://api.deepseek.com/v1"),
            "deepseek"
        );
        assert_eq!(
            vendor_tag_from_base("http://localhost:8080/v1"),
            "localhost"
        );
        assert_eq!(
            parse_api_voice_id("api:openai:alloy"),
            Some((Some("openai".into()), "alloy".into()))
        );
        assert_eq!(parse_api_voice_id("api:nova"), Some((None, "nova".into())));
        assert_eq!(parse_api_voice_id("edge:en-US-AriaNeural"), None);
    }

    #[test]
    fn api_endpoint_validation_rejects_key_material_and_dup_tags() {
        let mut s = Settings::default();
        s.api_endpoints.push(ApiEndpoint {
            id: "acme".into(),
            base_url: "https://tts.acme.io/v1".into(),
            secret_ref: Some("sk-live-secret".into()),
            ..Default::default()
        });
        assert!(s.validate().is_err(), "key material must not persist");
        s.api_endpoints[0].secret_ref = Some("api_key:acme".into());
        s.validate().unwrap();
        // Settings JSON carries the slot name only.
        assert!(!s.to_json().unwrap().contains("sk-live"));
        s.api_endpoints.push(ApiEndpoint {
            base_url: "https://api.acme.io/v1".into(),
            ..Default::default()
        });
        assert!(s.validate().is_err(), "duplicate vendor tag rejected");
    }

    #[test]
    fn legacy_api_voice_and_endpoint_id_migrate() {
        let s = Settings::from_json(
            r#"{"voice_id":"api:openai:alloy","api_endpoints":[{"base_url":"https://api.openai.com/v1"}]}"#,
        )
        .unwrap();
        assert_eq!(s.voice_provider, Some(ProviderId::Api));
        assert_eq!(s.api_endpoints[0].id, "openai");
        assert!(s.api_endpoint_for_tag("openai").is_some());
        assert!(s.api_endpoint_for_tag("acme").is_none());
    }

    #[test]
    fn roundtrip_json() {
        let s = Settings::default();
        let back = Settings::from_json(&s.to_json().unwrap()).unwrap();
        assert_eq!(s, back);
    }
}
