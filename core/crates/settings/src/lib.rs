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

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Platform {
    Macos,
    Windows,
    Browser,
}
impl Platform {
    pub fn as_str(&self) -> &'static str {
        match self {
            Platform::Macos => "macos",
            Platform::Windows => "windows",
            Platform::Browser => "browser",
        }
    }
}

/// Sensitive-source exclusion, maintained per platform (§7.3): macOS bundle
/// id, Windows exe name, browser domain. A hit blocks collection at the
/// source (no L0 write, no upload, no injection).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExcludedApp {
    pub platform: Platform,
    pub identifier: String,
}

/// Privacy switches. Defaults follow the standing strict口径: context is
/// not collected, copy-translation off, AI memory assist off.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct PrivacySwitches {
    pub collect_events: bool,
    pub collect_context: bool,
    pub copy_translate: bool,
    pub ai_memory_assist: bool,
    pub memory_injection: bool,
    pub cloud_sync: bool,
}
impl Default for PrivacySwitches {
    fn default() -> Self {
        Self {
            collect_events: true,
            collect_context: false,
            copy_translate: false,
            ai_memory_assist: false,
            memory_injection: true,
            cloud_sync: false,
        }
    }
}

/// User-added OpenAI-compatible API (translation and/or TTS). The key itself
/// lives in the shell SecretStore, never in settings JSON.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ApiEndpoint {
    pub id: String,
    pub display_name: String,
    /// e.g. https://api.deepseek.com/v1
    pub base_url: String,
    pub model: Option<String>,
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
            discover_tts_voices: true,
        }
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
        if self.tts_provider_order.is_empty() {
            return Err(CoreError::invalid("tts_provider_order must not be empty"));
        }
        for ep in &self.api_endpoints {
            if ep.base_url.trim().is_empty()
                || !(ep.base_url.starts_with("https://") || ep.base_url.starts_with("http://"))
            {
                return Err(CoreError::invalid(format!(
                    "api endpoint {} has invalid base_url",
                    ep.id
                )));
            }
        }
        Ok(())
    }

    /// Is this source excluded from collection on the given platform?
    /// Browser identifiers match the domain and its subdomains.
    pub fn is_excluded(&self, platform: Platform, identifier: &str) -> bool {
        let id = identifier.trim().to_lowercase();
        self.excluded_apps.iter().any(|e| {
            if e.platform != platform {
                return false;
            }
            let pat = e.identifier.trim().to_lowercase();
            id == pat || (platform == Platform::Browser && id.ends_with(&format!(".{pat}")))
        })
    }

    pub fn to_json(&self) -> Result<String> {
        serde_json::to_string(self).map_err(|e| CoreError::internal(e.to_string()))
    }

    /// Parse + migrate. Missing fields take defaults; a bare legacy
    /// `voice_id` (no provider) gets its provider inferred so old settings
    /// keep pointing at the same voice in the unified list.
    pub fn from_json(s: &str) -> Result<Settings> {
        let v: serde_json::Value =
            serde_json::from_str(s).map_err(|e| CoreError::invalid(format!("settings json: {e}")))?;
        Self::migrate(v)
    }

    pub fn migrate(v: serde_json::Value) -> Result<Settings> {
        let mut settings: Settings =
            serde_json::from_value(v).map_err(|e| CoreError::invalid(format!("settings: {e}")))?;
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
        let mut base = serde_json::to_value(&*self).map_err(|e| CoreError::internal(e.to_string()))?;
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
    if voice_id == "stella" || voice_id == "tide" {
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
        let s = Settings::from_json(r#"{"voice_id":"com.apple.voice.compact.en-US.Samantha"}"#).unwrap();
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
        assert!(s.apply_patch(serde_json::json!({"speech_rate": 9.0})).is_err());
    }

    #[test]
    fn roundtrip_json() {
        let s = Settings::default();
        let back = Settings::from_json(&s.to_json().unwrap()).unwrap();
        assert_eq!(s, back);
    }
}
