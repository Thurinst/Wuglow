//! Privacy policy (§2 `wuglow-privacy`, §7.3 sensitive lists per platform,
//! §7.7 context_text): pure decision functions, no IO, no collection itself.
//!
//! This crate owns the *definitions* (`Platform`, `ExcludedApp`,
//! `PrivacySwitches`) so `wuglow-settings` can depend on it and re-export
//! them under the historical `wuglow_settings::…` paths without a dependency
//! cycle (the architecture table lists privacy → settings; the settings
//! document embeds these types, so the edge must point this way).
//!
//! Sensitive identifiers are maintained per platform and never mixed:
//! macOS bundle id (`com.example.bank`), Windows exe name (`bank.exe`,
//! paths reduced to the base name), browser domain (`bank.example.com`,
//! subdomains included). A hit blocks collection at the source: no L0
//! write, no upload, no memory injection (§7.3).

use serde::{Deserialize, Serialize};
use wuglow_types::{CoreError, EventDraft, Result};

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
    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_lowercase().as_str() {
            "macos" | "mac" | "darwin" => Some(Platform::Macos),
            "windows" | "win" => Some(Platform::Windows),
            "browser" | "extension" => Some(Platform::Browser),
            _ => None,
        }
    }
}

/// Sensitive-source exclusion, maintained per platform (§7.3).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExcludedApp {
    pub platform: Platform,
    pub identifier: String,
}
impl ExcludedApp {
    pub fn new(platform: Platform, identifier: impl Into<String>) -> Self {
        Self {
            platform,
            identifier: identifier.into(),
        }
    }
    /// Normalized form (see [`normalize_identifier`]), `None` if invalid.
    pub fn normalized(&self) -> Option<ExcludedApp> {
        normalize_identifier(self.platform, &self.identifier).map(|identifier| ExcludedApp {
            platform: self.platform,
            identifier,
        })
    }
    pub fn validate(&self) -> Result<ExcludedApp> {
        self.normalized().ok_or_else(|| {
            CoreError::invalid(format!(
                "invalid excluded identifier for {}: {:?}",
                self.platform.as_str(),
                self.identifier
            ))
        })
    }
}

/// The six privacy switches. Defaults follow the standing strict口径:
/// context is not collected, copy-translation off, AI memory assist off,
/// cloud sync off; event collection and memory injection on.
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

// ------------------------------------------------------------ normalization

/// Normalize a sensitive-source identifier for storage/comparison.
/// Returns `None` for empty or malformed input — callers must treat that
/// as "no identifier", never as a wildcard.
///
/// - Browser: scheme/userinfo/path/query/port stripped, `*.` prefix and
///   trailing dot removed, lowercased (`HTTPS://Login.Bank.com:443/x`
///   → `login.bank.com`). Only `[a-z0-9.-]` labels survive.
/// - Windows: directory part stripped (`C:\Apps\Bank.EXE` → `bank`),
///   `.exe` suffix dropped so `bank`, `bank.exe` and a full path agree.
/// - macOS: trimmed and lowercased bundle id.
pub fn normalize_identifier(platform: Platform, raw: &str) -> Option<String> {
    let raw = raw.trim().trim_matches('"').trim();
    if raw.is_empty() {
        return None;
    }
    match platform {
        Platform::Browser => {
            let mut s = raw.to_lowercase();
            if let Some(rest) = s.split_once("://") {
                s = rest.1.to_string();
            }
            if let Some(rest) = s.rsplit_once('@') {
                s = rest.1.to_string();
            }
            s = s
                .split(['/', '?', '#'])
                .next()
                .unwrap_or_default()
                .to_string();
            if let Some((host, _port)) = s.rsplit_once(':') {
                s = host.to_string();
            }
            let s = s
                .strip_prefix("*.")
                .unwrap_or(&s)
                .trim_end_matches('.')
                .to_string();
            let valid = !s.is_empty()
                && s.chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '.')
                && !s.starts_with(['.', '-'])
                && !s.ends_with('-')
                && !s.contains("..");
            valid.then_some(s)
        }
        Platform::Windows => {
            let base = raw
                .rsplit(['\\', '/'])
                .next()
                .unwrap_or_default()
                .trim()
                .to_lowercase();
            let stem = base.strip_suffix(".exe").unwrap_or(&base).trim();
            (!stem.is_empty()).then(|| stem.to_string())
        }
        Platform::Macos => {
            let s = raw.to_lowercase();
            let s = s.trim_end_matches('.');
            let valid = !s.is_empty()
                && !s.chars().any(char::is_whitespace)
                && s.chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'));
            valid.then(|| s.to_string())
        }
    }
}

/// Does one exclusion pattern match an identifier on the same platform?
/// Browser patterns cover subdomains (`bank.example.com` matches
/// `login.bank.example.com`, never `notbank.example.com`); other
/// platforms are exact after normalization.
pub fn identifier_matches(platform: Platform, pattern: &str, identifier: &str) -> bool {
    let (Some(pat), Some(id)) = (
        normalize_identifier(platform, pattern),
        normalize_identifier(platform, identifier),
    ) else {
        return false;
    };
    id == pat || (platform == Platform::Browser && id.ends_with(&format!(".{pat}")))
}

/// Is this source excluded from collection on the given platform?
/// Entries for other platforms never match (§7.3 three separate lists).
pub fn is_excluded(excluded: &[ExcludedApp], platform: Platform, identifier: &str) -> bool {
    excluded
        .iter()
        .filter(|e| e.platform == platform)
        .any(|e| identifier_matches(platform, &e.identifier, identifier))
}

/// Normalized, de-duplicated identifiers for one platform (settings.get
/// hands the browser list to the extension, §5.2).
pub fn identifiers_for(excluded: &[ExcludedApp], platform: Platform) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for e in excluded.iter().filter(|e| e.platform == platform) {
        if let Some(id) = normalize_identifier(platform, &e.identifier) {
            if !out.contains(&id) {
                out.push(id);
            }
        }
    }
    out
}

/// Native-messaging `app_context` guard (§5.2): a bare domain only, never
/// a URL — paths/query strings can carry tokens into the memory store.
/// Unlike [`normalize_identifier`] this *rejects* URL-shaped input instead
/// of silently reducing it, so a leaking client fails loudly.
pub fn validate_bare_domain(raw: &str) -> Result<String> {
    if raw.contains("://")
        || raw.contains('/')
        || raw.contains('?')
        || raw.contains('#')
        || raw.contains('@')
        || raw.chars().any(char::is_whitespace)
    {
        return Err(CoreError::invalid(
            "app_context must be a bare domain, not a URL",
        ));
    }
    normalize_identifier(Platform::Browser, raw)
        .ok_or_else(|| CoreError::invalid("app_context must be a bare domain, not a URL"))
}

/// Mask an email for display across a trust boundary (native host →
/// extension): `alice@example.com` → `a***@example.com`.
pub fn mask_email(email: &str) -> String {
    match email.split_once('@') {
        Some((local, domain)) if !local.is_empty() => {
            format!(
                "{}***@{}",
                &local[..local.char_indices().nth(1).map_or(local.len(), |(i, _)| i)],
                domain
            )
        }
        _ => "***".to_string(),
    }
}

// ---------------------------------------------------------------- decisions

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BlockReason {
    CollectEventsOff,
    ExcludedSource,
}
impl BlockReason {
    /// Stable wire code. Browser exclusions keep the historical
    /// `excluded_domain` spelling the extension already understands.
    pub fn reason_code(&self, platform: Platform) -> &'static str {
        match (self, platform) {
            (BlockReason::CollectEventsOff, _) => "collect_events_off",
            (BlockReason::ExcludedSource, Platform::Browser) => "excluded_domain",
            (BlockReason::ExcludedSource, _) => "excluded_app",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CollectionDecision {
    /// May an L0 event be written for this source right now?
    pub allowed: bool,
    /// May `context_text` ride along? Only when allowed *and* the
    /// context switch is on (§7.7 default off).
    pub collect_context: bool,
    pub block_reason: Option<BlockReason>,
}
impl CollectionDecision {
    pub fn reason_code(&self, platform: Platform) -> Option<&'static str> {
        self.block_reason.map(|r| r.reason_code(platform))
    }
}

/// The collection gate every shell must apply before writing L0.
pub fn decide_collection(
    switches: &PrivacySwitches,
    excluded: &[ExcludedApp],
    platform: Platform,
    identifier: Option<&str>,
) -> CollectionDecision {
    if !switches.collect_events {
        return CollectionDecision {
            allowed: false,
            collect_context: false,
            block_reason: Some(BlockReason::CollectEventsOff),
        };
    }
    if let Some(id) = identifier {
        if is_excluded(excluded, platform, id) {
            return CollectionDecision {
                allowed: false,
                collect_context: false,
                block_reason: Some(BlockReason::ExcludedSource),
            };
        }
    }
    CollectionDecision {
        allowed: true,
        collect_context: switches.collect_context,
        block_reason: None,
    }
}

/// Switches + exclusion list as one policy value, the form shells hold.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PrivacyPolicy {
    pub switches: PrivacySwitches,
    pub excluded_apps: Vec<ExcludedApp>,
}
impl PrivacyPolicy {
    pub fn new(switches: PrivacySwitches, excluded_apps: Vec<ExcludedApp>) -> Self {
        Self {
            switches,
            excluded_apps,
        }
    }
    pub fn is_excluded(&self, platform: Platform, identifier: &str) -> bool {
        is_excluded(&self.excluded_apps, platform, identifier)
    }
    pub fn decide(&self, platform: Platform, identifier: Option<&str>) -> CollectionDecision {
        decide_collection(&self.switches, &self.excluded_apps, platform, identifier)
    }
    /// Memory/glossary injection into a translation from this source:
    /// switch on *and* source not excluded (§7.3 命中不注入).
    pub fn allows_memory_injection(&self, platform: Platform, identifier: Option<&str>) -> bool {
        self.switches.memory_injection
            && !identifier.is_some_and(|id| self.is_excluded(platform, id))
    }
    pub fn allows_copy_translate(&self, platform: Platform, identifier: Option<&str>) -> bool {
        self.switches.copy_translate && !identifier.is_some_and(|id| self.is_excluded(platform, id))
    }
    /// AI-assisted memory only ever proposes candidates for user
    /// confirmation; this gate says whether it may run at all.
    pub fn allows_ai_memory_assist(&self) -> bool {
        self.switches.ai_memory_assist
    }
    /// Whether locally recorded history may leave the device. Excluded
    /// sources are never recorded, so there is nothing of theirs to sync.
    pub fn allows_cloud_sync(&self) -> bool {
        self.switches.cloud_sync
    }

    /// Apply the policy to an outgoing L0 draft in place and return the
    /// decision. Context is stripped unless explicitly allowed;
    /// `app_context` is reduced to its normalized identifier (bundle id /
    /// exe name / bare domain) or dropped if malformed. When the decision
    /// blocks collection the caller must not record the draft at all.
    pub fn apply_to_draft(&self, platform: Platform, draft: &mut EventDraft) -> CollectionDecision {
        let decision = self.decide(platform, draft.app_context.as_deref());
        if !decision.collect_context {
            draft.context_text = None;
        }
        draft.app_context = draft
            .app_context
            .as_deref()
            .and_then(|id| normalize_identifier(platform, id));
        decision
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wuglow_types::{Action, ClientSource, Entry};

    fn policy() -> PrivacyPolicy {
        PrivacyPolicy::new(
            PrivacySwitches::default(),
            vec![
                ExcludedApp::new(Platform::Browser, "bank.example.com"),
                ExcludedApp::new(Platform::Macos, "com.example.Bank"),
                ExcludedApp::new(Platform::Windows, "Bank.EXE"),
            ],
        )
    }

    #[test]
    fn normalization_per_platform() {
        assert_eq!(
            normalize_identifier(Platform::Browser, "HTTPS://Login.Bank.com:443/x?t=1").as_deref(),
            Some("login.bank.com")
        );
        assert_eq!(
            normalize_identifier(Platform::Browser, "*.bank.example.com.").as_deref(),
            Some("bank.example.com")
        );
        assert_eq!(
            normalize_identifier(Platform::Windows, r"C:\Apps\Bank.EXE").as_deref(),
            Some("bank")
        );
        assert_eq!(
            normalize_identifier(Platform::Macos, " Com.Example.Bank ").as_deref(),
            Some("com.example.bank")
        );
        assert_eq!(normalize_identifier(Platform::Browser, "  "), None);
        assert_eq!(
            normalize_identifier(Platform::Browser, "not a domain"),
            None
        );
        assert_eq!(normalize_identifier(Platform::Macos, "has space.app"), None);
    }

    #[test]
    fn exclusion_is_per_platform_and_subdomain_aware() {
        let p = policy();
        assert!(p.is_excluded(Platform::Browser, "login.bank.example.com"));
        assert!(p.is_excluded(Platform::Browser, "bank.example.com"));
        assert!(!p.is_excluded(Platform::Browser, "notbank.example.com"));
        assert!(!p.is_excluded(Platform::Browser, "bank.example.com.evil.com"));
        assert!(p.is_excluded(Platform::Macos, "com.example.bank"));
        assert!(!p.is_excluded(Platform::Windows, "com.example.bank"));
        assert!(p.is_excluded(Platform::Windows, r"D:\tools\bank.exe"));
        assert!(p.is_excluded(Platform::Windows, "bank"));
        assert!(!p.is_excluded(Platform::Windows, "bankhelper.exe"));
        assert_eq!(
            identifiers_for(&p.excluded_apps, Platform::Browser),
            vec!["bank.example.com".to_string()]
        );
    }

    #[test]
    fn decide_collection_matrix() {
        let mut p = policy();
        let d = p.decide(Platform::Browser, Some("github.com"));
        assert!(d.allowed && !d.collect_context && d.block_reason.is_none());

        let d = p.decide(Platform::Browser, Some("login.bank.example.com"));
        assert!(!d.allowed);
        assert_eq!(d.reason_code(Platform::Browser), Some("excluded_domain"));
        let d = p.decide(Platform::Macos, Some("com.example.bank"));
        assert_eq!(d.reason_code(Platform::Macos), Some("excluded_app"));

        p.switches.collect_events = false;
        let d = p.decide(Platform::Browser, Some("github.com"));
        assert!(!d.allowed);
        assert_eq!(d.reason_code(Platform::Browser), Some("collect_events_off"));

        p.switches.collect_events = true;
        p.switches.collect_context = true;
        assert!(p.decide(Platform::Browser, None).collect_context);
        // Context never rides along on a blocked source.
        assert!(
            !p.decide(Platform::Browser, Some("bank.example.com"))
                .collect_context
        );
    }

    #[test]
    fn switch_gates_respect_exclusion() {
        let mut p = policy();
        assert!(p.allows_memory_injection(Platform::Browser, Some("github.com")));
        assert!(!p.allows_memory_injection(Platform::Browser, Some("bank.example.com")));
        assert!(!p.allows_copy_translate(Platform::Browser, Some("github.com")));
        p.switches.copy_translate = true;
        assert!(p.allows_copy_translate(Platform::Browser, Some("github.com")));
        assert!(!p.allows_copy_translate(Platform::Browser, Some("bank.example.com")));
        assert!(!p.allows_ai_memory_assist());
        assert!(!p.allows_cloud_sync());
    }

    #[test]
    fn apply_to_draft_strips_context_and_normalizes_source() {
        let p = policy();
        let mut draft = EventDraft::new(
            Action::Translate,
            Entry::Selection,
            ClientSource::BrowserExtension,
            "brake",
        );
        draft.app_context = Some("GitHub.com".into());
        draft.context_text = Some("surrounding sentence".into());
        let d = p.apply_to_draft(Platform::Browser, &mut draft);
        assert!(d.allowed);
        assert_eq!(draft.app_context.as_deref(), Some("github.com"));
        assert_eq!(draft.context_text, None, "context switch off by default");

        let mut draft2 = draft.clone();
        draft2.app_context = Some("https://github.com/x?token=secret".into());
        p.apply_to_draft(Platform::Browser, &mut draft2);
        assert_eq!(draft2.app_context.as_deref(), Some("github.com"));
    }

    #[test]
    fn bare_domain_guard_rejects_urls() {
        assert_eq!(validate_bare_domain("GitHub.com").unwrap(), "github.com");
        for bad in [
            "https://github.com/x",
            "github.com/x?token=1",
            "user@github.com",
            "git hub.com",
            "",
        ] {
            assert!(validate_bare_domain(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn excluded_app_validation_and_email_mask() {
        assert!(ExcludedApp::new(Platform::Browser, "bank.example.com")
            .validate()
            .is_ok());
        assert!(ExcludedApp::new(Platform::Browser, " ").validate().is_err());
        assert_eq!(mask_email("alice@example.com"), "a***@example.com");
        assert_eq!(mask_email("not-an-email"), "***");
    }

    #[test]
    fn switches_default_strict_and_serde_shape_stable() {
        let s = PrivacySwitches::default();
        assert!(s.collect_events && s.memory_injection);
        assert!(!s.collect_context && !s.copy_translate && !s.ai_memory_assist && !s.cloud_sync);
        let json =
            serde_json::to_string(&ExcludedApp::new(Platform::Macos, "com.example.bank")).unwrap();
        assert_eq!(
            json,
            r#"{"platform":"macos","identifier":"com.example.bank"}"#
        );
    }
}
