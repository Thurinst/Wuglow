//! Native messaging host `com.wuglow.desktop` (§5.2).
//!
//! Framing: 4-byte little-endian length prefix + UTF-8 JSON, ≤1MB/message.
//! Envelope: `{v, id, type, ts, device_id, client, payload}`;
//! response `{v, id, ok, result|error{code,message,retryable}}`.
//! Implemented types: `hello`, `event.record`, `settings.get`.
//! (`translate.request` / `tts.speak` / `sync.state` return `unsupported`
//! until the desktop shell wires the full core —明示, not faked.)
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
use std::time::Instant;
use wuglow_memory::MemoryStore;
use wuglow_settings::{Platform, Settings};
use wuglow_types::{
    Action, ClientSource, CoreError, EngineId, Entry, EventDraft, Lang,
};

const MAX_MESSAGE: usize = 1024 * 1024;
const RATE_LIMIT_PER_MIN: usize = 60;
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
    store: MemoryStore,
    settings: Settings,
    storage: &'static str,
    hits: Vec<Instant>,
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
                "capabilities": ["hello", "event.record", "settings.get"],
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
        // app_context: bare domain only (§5.2). Reject URL/path/query.
        let app_context = get_str("app_context").map(String::from);
        if let Some(ctx) = &app_context {
            if ctx.contains("://") || ctx.contains('/') || ctx.contains('?') || ctx.contains('@') {
                return Err(CoreError::invalid(
                    "app_context must be a bare domain, not a URL",
                ));
            }
        }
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
    let mut host = Host {
        store,
        settings,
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

    fn host() -> Host {
        Host {
            store: MemoryStore::in_memory().unwrap(),
            settings: Settings::default(),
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
        let unknown = h.handle(&serde_json::json!({"v":1,"id":"2","type":"tts.speak","payload":{}}));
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
}
