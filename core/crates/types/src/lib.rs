//! Wuglow shared domain types (ARCHITECTURE_THREE_CLIENTS §2).
//!
//! Single definition point for every cross-client enum/string constant
//! (`action`, `entry`, `source`, engines, TTS providers). Swift/TS shells
//! mirror these values; they must not invent their own spellings.
//! No IO, no platform APIs.

use serde::{Deserialize, Serialize};
use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

// ---------------------------------------------------------------- time / ids

pub fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn now_unix_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

static ID_COUNTER: AtomicU64 = AtomicU64::new(0);

/// UUIDv7 (RFC 9562): 48-bit unix-ms timestamp + version/variant + randomness.
/// Randomness mixes time, pid and a process counter through splitmix64; this
/// is an identifier, not a secret, so no CSPRNG dependency is pulled in.
pub fn uuid_v7() -> String {
    let ms = now_unix_millis();
    let seq = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut state = ms ^ ((std::process::id() as u64) << 32) ^ seq.wrapping_mul(0x9E37_79B9_7F4A_7C15);
    let mut next = move || {
        state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    };
    let r1 = next();
    let r2 = next();
    let mut b = [0u8; 16];
    b[0..6].copy_from_slice(&ms.to_be_bytes()[2..8]);
    b[6] = 0x70 | ((r1 >> 56) as u8 & 0x0f);
    b[7] = (r1 >> 48) as u8;
    b[8] = 0x80 | ((r2 >> 56) as u8 & 0x3f);
    b[9..16].copy_from_slice(&r2.to_be_bytes()[1..8]);
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13],
        b[14], b[15]
    )
}

/// SHA-256 hex digest (FIPS 180-4), dependency-free. The Mac shell uses
/// CryptoKit SHA256 for deterministic ids (`memoryPointID`, sentence and
/// context hashes); the core must produce byte-identical digests so both
/// sides can share one `memory.db`. Not for password storage.
pub fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = data.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
            (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (hi, v) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *hi = hi.wrapping_add(v);
        }
    }
    h.iter().map(|v| format!("{v:08x}")).collect()
}

macro_rules! id_newtype {
    ($name:ident) => {
        #[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(transparent)]
        pub struct $name(pub String);
        impl $name {
            pub fn new(s: impl Into<String>) -> Self {
                Self(s.into())
            }
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }
        impl From<&str> for $name {
            fn from(s: &str) -> Self {
                Self(s.to_string())
            }
        }
        impl From<String> for $name {
            fn from(s: String) -> Self {
                Self(s)
            }
        }
    };
}

id_newtype!(EventId);
id_newtype!(TermId);
id_newtype!(VoiceId);
id_newtype!(DeviceId);

/// API keys / tokens injected by the shell's SecretStore. Debug is redacted;
/// the value is never logged or serialized.
#[derive(Clone)]
pub struct SecretString(String);
impl SecretString {
    pub fn new(s: impl Into<String>) -> Self {
        Self(s.into())
    }
    pub fn expose(&self) -> &str {
        &self.0
    }
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}
impl fmt::Debug for SecretString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("SecretString(***)")
    }
}

// ------------------------------------------------------------------ language

/// BCP-47-ish language tag, kept as a string so new locales need no release.
/// Known tags are exposed as constructors; `base()` gives the primary subtag.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Lang(pub String);

impl Lang {
    pub fn new(tag: impl Into<String>) -> Self {
        Self(tag.into())
    }
    pub fn auto() -> Self {
        Self("auto".into())
    }
    pub fn zh_cn() -> Self {
        Self("zh-CN".into())
    }
    pub fn en_us() -> Self {
        Self("en-US".into())
    }
    pub fn en_gb() -> Self {
        Self("en-GB".into())
    }
    pub fn en() -> Self {
        Self("en".into())
    }
    pub fn ja() -> Self {
        Self("ja".into())
    }
    pub fn ko() -> Self {
        Self("ko".into())
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
    pub fn base(&self) -> &str {
        self.0.split('-').next().unwrap_or(&self.0)
    }
    pub fn is_auto(&self) -> bool {
        self.0 == "auto" || self.0.is_empty()
    }
    /// Same primary language (en-US ~ en-GB). Used to avoid zh->zh / en->en.
    pub fn same_language(&self, other: &Lang) -> bool {
        !self.is_auto() && !other.is_auto() && self.base() == other.base()
    }
}
impl fmt::Display for Lang {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}
impl From<&str> for Lang {
    fn from(s: &str) -> Self {
        Self(s.to_string())
    }
}
impl Default for Lang {
    fn default() -> Self {
        Self::zh_cn()
    }
}

// ------------------------------------------------------- engines / providers

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EngineId {
    Google,
    Ai,
    Deepl,
}
impl EngineId {
    pub fn as_str(&self) -> &'static str {
        match self {
            EngineId::Google => "google",
            EngineId::Ai => "ai",
            EngineId::Deepl => "deepl",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "google" => Some(EngineId::Google),
            "ai" => Some(EngineId::Ai),
            "deepl" => Some(EngineId::Deepl),
            _ => None,
        }
    }
}
impl fmt::Display for EngineId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// TTS providers (§6). `Api` is a user-added OpenAI-compatible TTS endpoint;
/// its voices are discovered at runtime, never hardcoded.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderId {
    Edge,
    System,
    Deepseek,
    Api,
}
impl ProviderId {
    pub fn as_str(&self) -> &'static str {
        match self {
            ProviderId::Edge => "edge",
            ProviderId::System => "system",
            ProviderId::Deepseek => "deepseek",
            ProviderId::Api => "api",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "edge" => Some(ProviderId::Edge),
            "system" => Some(ProviderId::System),
            "deepseek" => Some(ProviderId::Deepseek),
            "api" => Some(ProviderId::Api),
            _ => None,
        }
    }
    /// §6.1 routing order.
    pub fn default_order() -> Vec<ProviderId> {
        vec![ProviderId::Edge, ProviderId::System, ProviderId::Deepseek]
    }
}
impl fmt::Display for ProviderId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

// ------------------------------------------------------------------- events

/// L0 action vocabulary (DATA_MODEL §4.3, new口径). Play actions count
/// speaker clicks, original/translation separately.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Action {
    Translate,
    PlayOriginal,
    PlayTranslation,
    Save,
    Dismiss,
    CopyResult,
    Correct,
    ReviewPass,
    ReviewFail,
}
impl Action {
    pub fn as_str(&self) -> &'static str {
        match self {
            Action::Translate => "translate",
            Action::PlayOriginal => "play_original",
            Action::PlayTranslation => "play_translation",
            Action::Save => "save",
            Action::Dismiss => "dismiss",
            Action::CopyResult => "copy_result",
            Action::Correct => "correct",
            Action::ReviewPass => "review_pass",
            Action::ReviewFail => "review_fail",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "translate" => Action::Translate,
            "play_original" => Action::PlayOriginal,
            "play_translation" => Action::PlayTranslation,
            "save" => Action::Save,
            "dismiss" => Action::Dismiss,
            "copy_result" => Action::CopyResult,
            "correct" => Action::Correct,
            "review_pass" => Action::ReviewPass,
            "review_fail" => Action::ReviewFail,
            _ => return None,
        })
    }
}

/// Where the user triggered the action (entry column).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Entry {
    Selection,
    DoubleClick,
    Copy,
    Screenshot,
    MainWindow,
    Learning,
    ContextMenu,
    FullPage,
}
impl Entry {
    pub fn as_str(&self) -> &'static str {
        match self {
            Entry::Selection => "selection",
            Entry::DoubleClick => "double_click",
            Entry::Copy => "copy",
            Entry::Screenshot => "screenshot",
            Entry::MainWindow => "main_window",
            Entry::Learning => "learning",
            Entry::ContextMenu => "context_menu",
            Entry::FullPage => "full_page",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "selection" => Entry::Selection,
            "double_click" => Entry::DoubleClick,
            "copy" => Entry::Copy,
            "screenshot" => Entry::Screenshot,
            "main_window" => Entry::MainWindow,
            "learning" => Entry::Learning,
            "context_menu" => Entry::ContextMenu,
            "full_page" => Entry::FullPage,
            _ => return None,
        })
    }
}

/// Which client produced the event (source column, §5.2/§7.1).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClientSource {
    Macos,
    Windows,
    BrowserExtension,
    Mcp,
    Unknown,
}
impl ClientSource {
    pub fn as_str(&self) -> &'static str {
        match self {
            ClientSource::Macos => "macos",
            ClientSource::Windows => "windows",
            ClientSource::BrowserExtension => "browser_extension",
            ClientSource::Mcp => "mcp",
            ClientSource::Unknown => "unknown",
        }
    }
    pub fn parse(s: &str) -> Self {
        match s {
            "macos" => ClientSource::Macos,
            "windows" => ClientSource::Windows,
            "browser_extension" => ClientSource::BrowserExtension,
            "mcp" => ClientSource::Mcp,
            _ => ClientSource::Unknown,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Category {
    Word,
    Phrase,
    Sentence,
    Paragraph,
}
impl Category {
    pub fn as_str(&self) -> &'static str {
        match self {
            Category::Word => "word",
            Category::Phrase => "phrase",
            Category::Sentence => "sentence",
            Category::Paragraph => "paragraph",
        }
    }
    pub fn parse(s: &str) -> Self {
        match s {
            "word" => Category::Word,
            "phrase" => Category::Phrase,
            "paragraph" => Category::Paragraph,
            _ => Category::Sentence,
        }
    }
    pub fn classify(text: &str) -> Category {
        let t = text.trim();
        if t.contains('\n') || t.chars().count() > 240 {
            return Category::Paragraph;
        }
        let words = t.split_whitespace().count();
        let cjk = t.chars().filter(|c| ('\u{4e00}'..='\u{9fff}').contains(c)).count();
        if words <= 1 && cjk <= 4 {
            Category::Word
        } else if words <= 4 && cjk <= 12 && !t.ends_with(['.', '!', '?', '。', '！', '？']) {
            Category::Phrase
        } else {
            Category::Sentence
        }
    }
}

/// Lowercased, trimmed lookup form. Deliberately not a stemmer: lemma
/// inference is a weak signal and must not merge distinct forms silently.
pub fn normalize_lemma(surface: &str) -> String {
    surface
        .trim()
        .trim_matches(|c: char| c.is_ascii_punctuation())
        .to_lowercase()
}

/// L0 event as produced by a client, before storage assigns id/recorded_at.
/// `idempotency_key` is request-scoped: replaying the same request dedupes,
/// a genuine repeat action carries a fresh key and counts again (§7.1).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct EventDraft {
    pub idempotency_key: String,
    pub action: Action,
    pub entry: Entry,
    pub source: ClientSource,
    #[serde(default)]
    pub category: Option<Category>,
    pub surface: String,
    #[serde(default)]
    pub lemma: Option<String>,
    #[serde(default)]
    pub source_lang: Option<Lang>,
    #[serde(default)]
    pub target_lang: Option<Lang>,
    #[serde(default)]
    pub translation_text: Option<String>,
    #[serde(default)]
    pub engine: Option<EngineId>,
    /// Bundle id / exe name / domain only — never a full URL (§5.2).
    #[serde(default)]
    pub app_context: Option<String>,
    /// Sensitive; default absent, never synced (§7.7).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_text: Option<String>,
    #[serde(default)]
    pub device_id: Option<DeviceId>,
    /// Unix seconds; 0 means "now" at record time.
    #[serde(default)]
    pub occurred_at: i64,
}

impl EventDraft {
    pub fn new(action: Action, entry: Entry, source: ClientSource, surface: impl Into<String>) -> Self {
        Self {
            idempotency_key: uuid_v7(),
            action,
            entry,
            source,
            category: None,
            surface: surface.into(),
            lemma: None,
            source_lang: None,
            target_lang: None,
            translation_text: None,
            engine: None,
            app_context: None,
            context_text: None,
            device_id: None,
            occurred_at: 0,
        }
    }
    pub fn resolved_category(&self) -> Category {
        self.category.unwrap_or_else(|| Category::classify(&self.surface))
    }
    pub fn resolved_lemma(&self) -> String {
        self.lemma
            .clone()
            .unwrap_or_else(|| normalize_lemma(&self.surface))
    }
}

// -------------------------------------------------------------------- error

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    InvalidArgument,
    Unauthorized,
    RateLimited,
    EngineUnavailable,
    Network,
    NotFound,
    PermissionDenied,
    Cancelled,
    Unsupported,
    Internal,
}
impl ErrorCode {
    pub fn as_str(&self) -> &'static str {
        match self {
            ErrorCode::InvalidArgument => "invalid_argument",
            ErrorCode::Unauthorized => "unauthorized",
            ErrorCode::RateLimited => "rate_limited",
            ErrorCode::EngineUnavailable => "engine_unavailable",
            ErrorCode::Network => "network",
            ErrorCode::NotFound => "not_found",
            ErrorCode::PermissionDenied => "permission_denied",
            ErrorCode::Cancelled => "cancelled",
            ErrorCode::Unsupported => "unsupported",
            ErrorCode::Internal => "internal",
        }
    }
}

/// Unified core error (§2): `{code, message, retryable}`, aligned with the
/// cloud-sync and native-messaging error envelopes.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CoreError {
    pub code: ErrorCode,
    pub message: String,
    pub retryable: bool,
}
impl CoreError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        let retryable = matches!(
            code,
            ErrorCode::RateLimited | ErrorCode::Network | ErrorCode::EngineUnavailable
        );
        Self {
            code,
            message: message.into(),
            retryable,
        }
    }
    pub fn invalid(m: impl Into<String>) -> Self {
        Self::new(ErrorCode::InvalidArgument, m)
    }
    pub fn internal(m: impl Into<String>) -> Self {
        Self::new(ErrorCode::Internal, m)
    }
    pub fn network(m: impl Into<String>) -> Self {
        Self::new(ErrorCode::Network, m)
    }
    pub fn engine_unavailable(m: impl Into<String>) -> Self {
        Self::new(ErrorCode::EngineUnavailable, m)
    }
    pub fn unauthorized(m: impl Into<String>) -> Self {
        Self::new(ErrorCode::Unauthorized, m)
    }
    pub fn not_found(m: impl Into<String>) -> Self {
        Self::new(ErrorCode::NotFound, m)
    }
    pub fn cancelled() -> Self {
        Self::new(ErrorCode::Cancelled, "cancelled")
    }
}
impl fmt::Display for CoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code.as_str(), self.message)
    }
}
impl std::error::Error for CoreError {}

pub type Result<T> = std::result::Result<T, CoreError>;

// --------------------------------------------------------------- cancellation

#[derive(Clone, Default)]
pub struct CancellationToken {
    flag: Arc<AtomicBool>,
}
impl CancellationToken {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn cancel(&self) {
        self.flag.store(true, Ordering::SeqCst);
    }
    pub fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }
    pub fn check(&self) -> Result<()> {
        if self.is_cancelled() {
            Err(CoreError::cancelled())
        } else {
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uuid_v7_shape_and_uniqueness() {
        let a = uuid_v7();
        let b = uuid_v7();
        assert_ne!(a, b);
        assert_eq!(a.len(), 36);
        assert_eq!(&a[14..15], "7", "version nibble");
        assert!(matches!(&a[19..20], "8" | "9" | "a" | "b"), "variant");
    }

    #[test]
    fn sha256_known_vectors() {
        // FIPS 180-4 examples; must match CryptoKit on the Mac shell.
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
    }

    #[test]
    fn category_and_lemma() {
        assert_eq!(Category::classify("break"), Category::Word);
        assert_eq!(Category::classify("break down"), Category::Phrase);
        assert_eq!(Category::classify("The brake failed."), Category::Sentence);
        assert_eq!(normalize_lemma("  Brake, "), "brake");
    }

    #[test]
    fn lang_same_language() {
        assert!(Lang::en_us().same_language(&Lang::en_gb()));
        assert!(!Lang::en_us().same_language(&Lang::zh_cn()));
        assert!(!Lang::auto().same_language(&Lang::en()));
    }

    #[test]
    fn error_envelope_and_secret_redaction() {
        let e = CoreError::network("down");
        assert!(e.retryable);
        let j = serde_json::to_string(&e).unwrap();
        assert!(j.contains("\"code\":\"network\""));
        assert_eq!(format!("{:?}", SecretString::new("sk-x")), "SecretString(***)");
    }

    #[test]
    fn event_draft_defaults() {
        let d = EventDraft::new(Action::Translate, Entry::Selection, ClientSource::BrowserExtension, "Brake");
        assert_eq!(d.resolved_lemma(), "brake");
        assert_eq!(d.resolved_category(), Category::Word);
        assert!(!d.idempotency_key.is_empty());
    }
}
