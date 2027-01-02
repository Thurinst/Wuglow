//! `wuglow-core` facade (§2): assembles memory / tts / translate / sync /
//! settings / privacy (and re-exports mcp) behind one stable API that the
//! Tauri command layer, FFI bindings and the native host all call, so the
//! privacy gates and the success-only L0 recording rule live in exactly
//! one place instead of being re-implemented per shell.
//!
//! Deviations from the §2.1 sketch, as in the rest of the skeleton:
//! synchronous methods (no tokio; shells call from their own thread /
//! `spawn_blocking`), and no `export_backup` yet (backup format alignment
//! is a separate workstream). `sync_now` in the sketch is `push_sync`
//! here: pushing the outbox is wired, applying pulled history locally is
//! not, and the name must not pretend otherwise. `sync_state` is a purely
//! local snapshot — it never queries the server and never claims the
//! cloud is in sync (production deployment is the owner's retained call).
//!
//! Settings updates take effect immediately for privacy gates, language
//! defaults and the sync endpoint. Engine/provider *order* changes apply
//! on next construction: the translator/TTS router own their engine and
//! provider objects (keys injected by the shell), so the facade cannot
//! rebuild them from settings alone —明示 rather than silently ignored
//! where it matters: `update_settings` returns the stored snapshot and
//! shells that change order should reconstruct the core.

use std::sync::{Arc, Mutex};
use wuglow_memory::{MemoryPoint, MemoryStore, ProfileSnapshot, Stats, TermDetail, TermState};
use wuglow_privacy::{CollectionDecision, Platform, PrivacyPolicy};
use wuglow_settings::Settings;
use wuglow_sync::{LocalSyncState, SyncClient, SyncReport};
use wuglow_translate::{event_draft_for, TranslateRequest, TranslateResult, TranslateService};
use wuglow_tts::{SpeakOutcome, SpeakRequest, TtsRouter, VoiceCatalog};
use wuglow_types::{DeviceId, EventDraft, Lang, Result};

pub use wuglow_mcp as mcp;
pub use wuglow_memory as memory;
pub use wuglow_privacy as privacy;
pub use wuglow_settings as settings;
pub use wuglow_sync as sync;
pub use wuglow_translate as translate;
pub use wuglow_tts as tts;
pub use wuglow_types as types;

pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Outcome of a facade L0 write attempt. `recorded:false` always carries
/// the privacy `block_reason` code (or `duplicate:true` for an
/// idempotency replay) — never a silent drop.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecordOutcome {
    pub recorded: bool,
    pub duplicate: bool,
    pub event_id: Option<String>,
    pub block_reason: Option<&'static str>,
}

/// Translation result plus its L0 recording outcome (success only, §2.1).
#[derive(Clone, Debug)]
pub struct TranslateOutcome {
    pub result: TranslateResult,
    pub recorded: bool,
    pub duplicate: bool,
    pub event_id: Option<String>,
    pub block_reason: Option<&'static str>,
}

/// Local sync snapshot enriched with local store counts, so a shell can
/// show "N history items on this device, M queued" without inventing a
/// cloud-side number.
#[derive(Clone, Debug, serde::Serialize)]
pub struct CoreSyncState {
    #[serde(flatten)]
    pub local: LocalSyncState,
    /// Translate events stored locally (all time). Not a pending count:
    /// without a persisted sync watermark the core cannot know which of
    /// these the server already has — that is exactly what
    /// `pending_outbox` (this process's queue) is for.
    pub local_history_items: i64,
    pub local_total_events: i64,
}

pub struct WuglowCore {
    store: Arc<MemoryStore>,
    settings: Mutex<Settings>,
    translator: TranslateService,
    tts: TtsRouter,
    sync: Mutex<SyncClient>,
}

impl WuglowCore {
    /// Assemble from parts the shell built (engines/providers carry the
    /// shell-injected keys; the sync client carries auth state).
    pub fn new(
        store: Arc<MemoryStore>,
        settings: Settings,
        translator: TranslateService,
        tts: TtsRouter,
        sync: SyncClient,
    ) -> Self {
        Self {
            store,
            settings: Mutex::new(settings),
            translator,
            tts,
            sync: Mutex::new(sync),
        }
    }

    /// Convenience assembly: translator/TTS/sync built from settings
    /// (engine order, provider order, memory-injection switch, sync URL,
    /// device id). Device id falls back to `"unassigned"` when settings
    /// has none — shells should persist a real one; sync stays
    /// `not_configured` until a server URL exists regardless.
    pub fn from_parts(
        store: Arc<MemoryStore>,
        settings: Settings,
        engines: Vec<Box<dyn wuglow_translate::TranslateEngine>>,
        tts_providers: Vec<Box<dyn wuglow_tts::TtsProvider>>,
    ) -> Self {
        let memory: Option<Arc<dyn wuglow_translate::GlossarySource>> =
            if settings.privacy.memory_injection {
                Some(store.clone())
            } else {
                None
            };
        let translator = TranslateService::new(engines, settings.engine_order.clone(), memory);
        let tts = TtsRouter::new(tts_providers, settings.tts_provider_order.clone());
        let sync = SyncClient::new(
            settings.sync_server_url.clone(),
            settings
                .device_id
                .clone()
                .unwrap_or_else(|| DeviceId::new("unassigned")),
        );
        Self::new(store, settings, translator, tts, sync)
    }

    pub fn version(&self) -> &'static str {
        CORE_VERSION
    }
    pub fn capabilities(&self) -> &'static [&'static str] {
        &[
            "translate",
            "record_event",
            "lookup_term",
            "speak",
            "settings",
            "sync_state",
            "push_sync",
        ]
    }
    pub fn store(&self) -> &Arc<MemoryStore> {
        &self.store
    }
    pub fn translator(&self) -> &TranslateService {
        &self.translator
    }
    pub fn tts(&self) -> &TtsRouter {
        &self.tts
    }
    /// Escape hatch for shell-driven auth (login/register/logout) and
    /// pull application, which the facade deliberately does not wrap yet.
    pub fn with_sync_mut<R>(&self, f: impl FnOnce(&mut SyncClient) -> R) -> R {
        f(&mut self.sync.lock().unwrap())
    }

    // ------------------------------------------------------------- settings
    pub fn settings(&self) -> Settings {
        self.settings.lock().unwrap().clone()
    }

    /// Merge a JSON patch, validate, store, and apply the parts that can
    /// apply live (privacy gates via the snapshot, sync endpoint/device
    /// preserving auth + outbox). Engine/provider order applies on next
    /// construction (see module docs).
    pub fn update_settings(&self, patch: serde_json::Value) -> Result<Settings> {
        let mut settings = self.settings.lock().unwrap();
        settings.apply_patch(patch)?;
        self.apply_sync_settings(&settings);
        Ok(settings.clone())
    }

    pub fn replace_settings(&self, new_settings: Settings) -> Result<Settings> {
        new_settings.validate()?;
        let mut settings = self.settings.lock().unwrap();
        *settings = new_settings;
        self.apply_sync_settings(&settings);
        Ok(settings.clone())
    }

    fn apply_sync_settings(&self, settings: &Settings) {
        let mut sync = self.sync.lock().unwrap();
        sync.set_base_url(settings.sync_server_url.clone());
        if let Some(device_id) = &settings.device_id {
            sync.set_device_id(device_id.clone());
        }
    }

    // -------------------------------------------------------------- privacy
    pub fn privacy_policy(&self) -> PrivacyPolicy {
        self.settings.lock().unwrap().privacy_policy()
    }
    pub fn collection_decision(
        &self,
        platform: Platform,
        identifier: Option<&str>,
    ) -> CollectionDecision {
        self.privacy_policy().decide(platform, identifier)
    }

    // --------------------------------------------------------------- memory
    /// Record one L0 event under the privacy gate for its platform.
    /// Blocked sources write nothing; context is stripped unless the
    /// switch allows it. A freshly inserted translate event is queued
    /// for sync only when cloud sync is enabled *and* a server is
    /// configured (otherwise nothing accumulates for a sync that cannot
    /// happen; the local store remains the record).
    pub fn record_event(&self, platform: Platform, draft: &EventDraft) -> Result<RecordOutcome> {
        let policy = self.privacy_policy();
        let mut draft = draft.clone();
        let decision = policy.apply_to_draft(platform, &mut draft);
        if !decision.allowed {
            return Ok(RecordOutcome {
                recorded: false,
                duplicate: false,
                event_id: None,
                block_reason: decision.reason_code(platform),
            });
        }
        let outcome = self.store.record_event(&draft)?;
        if outcome.inserted && policy.allows_cloud_sync() {
            let mut sync = self.sync.lock().unwrap();
            if sync.is_configured() {
                sync.enqueue_draft(&draft, outcome.event_id.as_str());
            }
        }
        Ok(RecordOutcome {
            recorded: outcome.inserted,
            duplicate: !outcome.inserted,
            event_id: Some(outcome.event_id.as_str().to_string()),
            block_reason: None,
        })
    }

    pub fn lookup_term(&self, lemma: &str, lang: Option<&Lang>) -> Result<Option<TermDetail>> {
        self.store.lookup_term(lemma, lang)
    }
    pub fn search_terms(&self, query: &str, limit: i64) -> Result<Vec<TermState>> {
        self.store.search_terms(query, limit)
    }
    pub fn stats(&self, since: i64, until: i64) -> Result<Stats> {
        self.store.stats(since, until)
    }
    pub fn memory_points(&self, lemma: &str, lang: Option<&Lang>) -> Result<Vec<MemoryPoint>> {
        self.store.memory_points(lemma, lang)
    }
    pub fn profile_snapshot(&self, window_days: Option<i64>) -> Result<ProfileSnapshot> {
        self.store.profile_snapshot(window_days)
    }
    pub fn delete_term(&self, lemma: &str, lang: Option<&Lang>) -> Result<i64> {
        self.store.delete_term(lemma, lang)
    }

    // ------------------------------------------------------------ translate
    /// Translate, then record the L0 event on success only under the
    /// same privacy gate as `record_event`. An excluded source still
    /// gets its translation; it just leaves no memory trace (§7.3).
    pub fn translate(
        &self,
        platform: Platform,
        req: &TranslateRequest,
        device_id: Option<DeviceId>,
        occurred_at: i64,
    ) -> Result<TranslateOutcome> {
        let result = self.translator.translate(req)?;
        let mut draft = event_draft_for(req, &result);
        draft.device_id = device_id;
        draft.occurred_at = occurred_at;
        let record = self.record_event(platform, &draft)?;
        Ok(TranslateOutcome {
            result,
            recorded: record.recorded,
            duplicate: record.duplicate,
            event_id: record.event_id,
            block_reason: record.block_reason,
        })
    }

    // ------------------------------------------------------------------ tts
    /// Speak via the router; the outcome明示 actual provider/voice and
    /// fallback. Click counting is the caller's explicit `record_event`
    /// (play_original/play_translation) — speaking alone never counts.
    pub fn speak(&self, req: &SpeakRequest) -> Result<SpeakOutcome> {
        self.tts.speak(req)
    }
    pub fn voice_catalog(&self) -> VoiceCatalog {
        self.tts.voice_catalog()
    }

    // ----------------------------------------------------------------- sync
    /// Local sync snapshot; no network, no cloud claim (see module docs).
    pub fn sync_state(&self) -> Result<CoreSyncState> {
        let enabled = self.settings.lock().unwrap().privacy.cloud_sync;
        let local = self.sync.lock().unwrap().local_state(enabled);
        let stats = self.store.stats(i64::MIN / 2, i64::MAX / 2)?;
        Ok(CoreSyncState {
            local,
            local_history_items: stats.translate_count,
            local_total_events: stats.total_events,
        })
    }

    /// Push the queued outbox. Fails explicitly when unconfigured /
    /// disabled / logged out / unverified — the queue is preserved.
    /// Pulling and applying remote history is not wrapped yet
    /// (`with_sync_mut` exposes the client for shells that do it).
    pub fn push_sync(&self) -> Result<SyncReport> {
        if !self.settings.lock().unwrap().privacy.cloud_sync {
            return Err(wuglow_types::CoreError::new(
                wuglow_types::ErrorCode::Unsupported,
                "cloud sync disabled in privacy settings; nothing sent",
            ));
        }
        self.sync.lock().unwrap().push_outbox()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wuglow_privacy::ExcludedApp;
    use wuglow_translate::{GlossarySource, TranslateEngine};
    use wuglow_tts::{AudioOutput, SystemProvider, TtsProvider, VoiceDiscovery};
    use wuglow_types::{Action, ClientSource, CoreError, EngineId, Entry, ProviderId};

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
        ) -> Result<String> {
            Ok("刹车".into())
        }
    }
    struct FakeTts;
    impl TtsProvider for FakeTts {
        fn id(&self) -> ProviderId {
            ProviderId::Edge
        }
        fn discover_voices(&self) -> VoiceDiscovery {
            VoiceDiscovery {
                provider: ProviderId::Edge,
                voices: Vec::new(),
                error: None,
            }
        }
        fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput> {
            Ok(AudioOutput::Bytes {
                mime: "audio/mpeg".into(),
                bytes: vec![1, 2, 3],
                voice_id: req
                    .voice_id
                    .clone()
                    .unwrap_or_else(|| "en-US-AriaNeural".into()),
            })
        }
    }

    fn core_with(settings: Settings) -> WuglowCore {
        let store = Arc::new(MemoryStore::in_memory().unwrap());
        WuglowCore::from_parts(
            store,
            settings,
            vec![Box::new(FakeEngine)],
            vec![Box::new(FakeTts), Box::new(SystemProvider::new(Vec::new()))],
        )
    }
    fn core() -> WuglowCore {
        core_with(Settings::default())
    }

    #[test]
    fn translate_records_l0_and_lookup_sees_it() {
        let core = core();
        let mut req = TranslateRequest::new("brake", Lang::zh_cn());
        req.app_context = Some("github.com".into());
        let out = core.translate(Platform::Browser, &req, None, 0).unwrap();
        assert_eq!(out.result.text, "刹车");
        assert!(out.recorded && out.event_id.is_some() && out.block_reason.is_none());
        let detail = core.lookup_term("brake", None).unwrap().unwrap();
        assert_eq!(detail.state.translate_count, 1);
        assert_eq!(core.memory_points("brake", None).unwrap().len(), 1);
    }

    #[test]
    fn excluded_source_translates_but_leaves_no_trace() {
        let mut settings = Settings::default();
        settings
            .excluded_apps
            .push(ExcludedApp::new(Platform::Browser, "bank.example.com"));
        let core = core_with(settings);
        let mut req = TranslateRequest::new("brake", Lang::zh_cn());
        req.app_context = Some("login.bank.example.com".into());
        let out = core.translate(Platform::Browser, &req, None, 0).unwrap();
        assert_eq!(out.result.text, "刹车", "translation still served");
        assert!(!out.recorded);
        assert_eq!(out.block_reason, Some("excluded_domain"));
        assert!(core.lookup_term("brake", None).unwrap().is_none());

        // Same gate on the direct record path, per-platform lists.
        let mut draft = EventDraft::new(
            Action::Translate,
            Entry::Selection,
            ClientSource::Macos,
            "clutch",
        );
        draft.app_context = Some("bank.example.com".into());
        let rec = core.record_event(Platform::Macos, &draft).unwrap();
        assert!(rec.recorded, "browser list must not block a macOS source");
    }

    #[test]
    fn collect_off_and_context_stripping() {
        let mut settings = Settings::default();
        settings.privacy.collect_events = false;
        let core = core_with(settings);
        let draft = EventDraft::new(
            Action::Translate,
            Entry::Selection,
            ClientSource::BrowserExtension,
            "brake",
        );
        let rec = core.record_event(Platform::Browser, &draft).unwrap();
        assert!(!rec.recorded);
        assert_eq!(rec.block_reason, Some("collect_events_off"));

        // Context switch off (default): draft context never reaches L0.
        let core = core_with(Settings::default());
        let mut draft = draft.clone();
        draft.translation_text = Some("刹车".into());
        draft.context_text = Some("secret sentence".into());
        draft.app_context = Some("github.com".into());
        assert!(
            core.record_event(Platform::Browser, &draft)
                .unwrap()
                .recorded
        );
        let events = core.store().events_since(0, 10).unwrap();
        assert_eq!(events.len(), 1);
        assert!(!serde_json::to_string(&events[0])
            .unwrap()
            .contains("secret sentence"));
    }

    #[test]
    fn speak_reports_actual_provider_without_counting() {
        let core = core();
        let out = core
            .speak(&SpeakRequest::new("brake", Lang::en_us()))
            .unwrap();
        assert_eq!(out.actual_provider, ProviderId::Edge);
        assert!(!out.fell_back);
        assert!(core.lookup_term("brake", None).unwrap().is_none());
        assert!(core.capabilities().contains(&"sync_state"));
        assert_eq!(core.version(), CORE_VERSION);
    }

    #[test]
    fn sync_state_local_truth_and_pending_queue() {
        // Default: no server, switch off -> not_configured, no cloud claim.
        let core = core();
        let st = core.sync_state().unwrap();
        assert_eq!(st.local.status.as_str(), "not_configured");
        assert!(!st.local.cloud_state_known);
        assert_eq!(st.local.pending_outbox, 0);
        assert!(core.push_sync().is_err(), "disabled sync fails explicitly");

        // Configured + enabled but logged out: recorded history queues.
        let mut settings = Settings::default();
        settings.sync_server_url = Some("https://sync.example.com/v1".into());
        settings.privacy.cloud_sync = true;
        settings.device_id = Some(DeviceId::new("dev-1"));
        let core = core_with(settings);
        let st = core.sync_state().unwrap();
        assert_eq!(st.local.status.as_str(), "logged_out");
        let mut req = TranslateRequest::new("brake", Lang::zh_cn());
        req.app_context = Some("github.com".into());
        core.translate(Platform::Browser, &req, None, 0).unwrap();
        let st = core.sync_state().unwrap();
        assert_eq!(st.local.pending_outbox, 1);
        assert_eq!(st.local_history_items, 1);
        assert_eq!(st.local.status.as_str(), "logged_out");
        // Push while logged out fails and preserves the queue.
        assert!(core.push_sync().is_err());
        assert_eq!(core.sync_state().unwrap().local.pending_outbox, 1);

        // Settings patch can disable sync live; queue is reported, not sent.
        core.update_settings(serde_json::json!({"privacy": {"cloud_sync": false}}))
            .unwrap();
        let st = core.sync_state().unwrap();
        assert_eq!(st.local.status.as_str(), "sync_disabled");
        assert_eq!(st.local.pending_outbox, 1);
    }

    #[test]
    fn update_settings_validates_and_applies_privacy_live() {
        let core = core();
        assert!(core
            .update_settings(serde_json::json!({"speech_rate": 9.0}))
            .is_err());
        assert!(core
            .update_settings(serde_json::json!({
                "excluded_apps": [{"platform": "browser", "identifier": " "}]
            }))
            .is_err());
        core.update_settings(serde_json::json!({
            "excluded_apps": [{"platform": "browser", "identifier": "bank.example.com"}]
        }))
        .unwrap();
        assert!(
            !core
                .collection_decision(Platform::Browser, Some("login.bank.example.com"))
                .allowed
        );
        assert_eq!(core.settings().excluded_apps.len(), 1);
        let _ = CoreError::invalid("x");
        let _ = GlossarySource::memory_version(core.store().as_ref());
    }
}
