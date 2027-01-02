//! Cloud-sync client skeleton (§2, §7), speaking the v1 OpenAPI
//! (`docs/cloud-sync/openapi.yaml`): email auth, settings sync, history
//! batch push / cursor pull with tombstones, LWW by server time.
//!
//! Invariants:
//! - `context_text` is never uploaded — history items are built from
//!   `StoredEvent`, which does not carry it.
//! - Unverified email cannot sync (server 403 `email_not_verified` maps to
//!   a distinct, non-retryable error).
//! - Every write carries an `Idempotency-Key`; history upsert dedupes on
//!   `(user_id, idempotency_key)` server-side (§7.1).
//! - Production deployment is the owner's retained decision; with no
//!   server URL configured the client reports `not_configured` and sends
//!   nothing.
//!
//! Transport is a trait so the state machine/outbox are unit-testable
//! without a server.

use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use wuglow_memory::StoredEvent;
use wuglow_settings::Settings;
use wuglow_types::{
    now_unix_secs, uuid_v7, Action, CoreError, DeviceId, ErrorCode, EventDraft, Result,
    SecretString,
};

// ----------------------------------------------------------------- transport

pub struct HttpResponse {
    pub status: u16,
    pub body: serde_json::Value,
}

pub trait HttpTransport: Send + Sync {
    fn request(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        body: Option<&serde_json::Value>,
    ) -> Result<HttpResponse>;
}

pub struct UreqTransport;
impl HttpTransport for UreqTransport {
    fn request(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        body: Option<&serde_json::Value>,
    ) -> Result<HttpResponse> {
        let mut req = ureq::request(method, url).timeout(std::time::Duration::from_secs(20));
        for (k, v) in headers {
            req = req.set(k, v);
        }
        let result = match body {
            Some(b) => req.send_json(b.clone()),
            None => req.call(),
        };
        match result {
            Ok(resp) => Ok(HttpResponse {
                status: resp.status(),
                body: resp.into_json().unwrap_or(serde_json::Value::Null),
            }),
            Err(ureq::Error::Status(status, resp)) => Ok(HttpResponse {
                status,
                body: resp.into_json().unwrap_or(serde_json::Value::Null),
            }),
            Err(e) => Err(CoreError::network(format!("sync transport: {e}"))),
        }
    }
}

// ---------------------------------------------------------------------- auth

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum AuthState {
    LoggedOut,
    /// Registered but email not verified: sync is blocked (403口径).
    Unverified {
        user_id: String,
        email: String,
    },
    LoggedIn {
        user_id: String,
        email: String,
    },
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct SyncReport {
    pub pushed: usize,
    pub duplicates: usize,
    pub rejected: usize,
    pub pulled: usize,
    pub tombstones: usize,
    pub next_cursor: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct HistoryItem {
    pub id: String,
    pub source_text: String,
    pub translated_text: String,
    pub source_lang: String,
    pub target_lang: String,
    pub app_context: Option<String>,
    pub device_id: String,
    pub client_created_at: i64,
    pub deleted_at: Option<String>,
    pub server_updated_at: Option<String>,
}

impl HistoryItem {
    /// Build an upload item from a stored L0 event. Only translate events
    /// with a translation become history; context_text cannot leak because
    /// StoredEvent never carries it.
    pub fn from_event(ev: &StoredEvent, fallback_device: &str) -> Option<HistoryItem> {
        if ev.action != "translate" {
            return None;
        }
        Some(HistoryItem {
            id: ev.id.clone(),
            source_text: ev.surface.clone(),
            translated_text: ev.translation_text.clone()?,
            source_lang: ev.source_lang.clone().unwrap_or_default(),
            target_lang: ev.target_lang.clone().unwrap_or_default(),
            app_context: ev.app_context.clone(),
            device_id: ev
                .device_id
                .clone()
                .unwrap_or_else(|| fallback_device.to_string()),
            client_created_at: ev.occurred_at,
            deleted_at: None,
            server_updated_at: None,
        })
    }
    /// Build an upload item from a just-recorded L0 draft (facade /
    /// native-host enqueue path). Same filter as `from_event`:
    /// translate events with a translation only, never context_text.
    pub fn from_draft(
        draft: &EventDraft,
        event_id: &str,
        fallback_device: &str,
    ) -> Option<HistoryItem> {
        if draft.action != Action::Translate {
            return None;
        }
        Some(HistoryItem {
            id: event_id.to_string(),
            source_text: draft.surface.clone(),
            translated_text: draft.translation_text.clone()?,
            source_lang: draft
                .source_lang
                .as_ref()
                .map(|l| l.as_str().to_string())
                .unwrap_or_default(),
            target_lang: draft
                .target_lang
                .as_ref()
                .map(|l| l.as_str().to_string())
                .unwrap_or_default(),
            app_context: draft.app_context.clone(),
            device_id: draft
                .device_id
                .as_ref()
                .map(|d| d.as_str().to_string())
                .unwrap_or_else(|| fallback_device.to_string()),
            client_created_at: draft.occurred_at,
            deleted_at: None,
            server_updated_at: None,
        })
    }
    pub fn is_tombstone(&self) -> bool {
        self.deleted_at.is_some()
    }
}

/// LWW by server time (§7): the side with the later `server_updated_at`
/// wins; ties keep the server copy.
pub fn server_wins(local_server_updated_at: Option<&str>, remote: &HistoryItem) -> bool {
    match (local_server_updated_at, remote.server_updated_at.as_deref()) {
        (None, _) => true,
        (Some(l), Some(r)) => r >= l,
        (Some(_), None) => false,
    }
}

// -------------------------------------------------------------------- client

/// Coarse local sync status for UI / native-host `sync.state`.
/// There is intentionally no `Synced` variant: local knowledge alone
/// cannot establish that.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncStatus {
    /// No sync server URL configured; nothing is sent anywhere.
    NotConfigured,
    /// Server configured but the cloud_sync privacy switch is off.
    SyncDisabled,
    LoggedOut,
    /// Registered, email unverified: sync blocked (403口径).
    EmailUnverified,
    /// Logged in with items queued in the local outbox.
    PendingPush,
    /// Logged in, outbox empty. Server state not verified by this call.
    Ready,
}
impl SyncStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            SyncStatus::NotConfigured => "not_configured",
            SyncStatus::SyncDisabled => "sync_disabled",
            SyncStatus::LoggedOut => "logged_out",
            SyncStatus::EmailUnverified => "email_unverified",
            SyncStatus::PendingPush => "pending_push",
            SyncStatus::Ready => "ready",
        }
    }
}

/// Serializable local sync snapshot (see `SyncClient::local_state`).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LocalSyncState {
    pub status: SyncStatus,
    pub configured: bool,
    pub cloud_sync_enabled: bool,
    /// "logged_out" | "email_unverified" | "logged_in"
    pub auth_state: String,
    pub logged_in: bool,
    pub user_id: Option<String>,
    pub email: Option<String>,
    /// Items queued in this process's outbox awaiting push.
    pub pending_outbox: usize,
    /// The outbox is not persisted across restarts yet.
    pub outbox_persistent: bool,
    pub cursor_present: bool,
    /// Last successful push/pull in this process (unix seconds).
    pub last_push_at: Option<i64>,
    pub last_pull_at: Option<i64>,
    /// Always false for a local snapshot —明示, never faked.
    pub cloud_state_known: bool,
    pub note: String,
}

pub struct SyncClient {
    base_url: Option<String>,
    device_id: DeviceId,
    transport: Box<dyn HttpTransport>,
    pub auth: AuthState,
    access_token: Option<SecretString>,
    refresh_token: Option<SecretString>,
    /// Pending history items awaiting push (FIFO, drained on success).
    /// Process-local only: not persisted across restarts (no watermark
    /// table yet), so `local_state` reports it as such.
    outbox: VecDeque<HistoryItem>,
    cursor: Option<String>,
    /// Unix seconds of the last successful push/pull *in this process*;
    /// `None` = none observed, never a claim about the cloud.
    last_push_at: Option<i64>,
    last_pull_at: Option<i64>,
}

impl SyncClient {
    pub fn new(base_url: Option<String>, device_id: DeviceId) -> Self {
        Self::with_transport(base_url, device_id, Box::new(UreqTransport))
    }
    pub fn with_transport(
        base_url: Option<String>,
        device_id: DeviceId,
        transport: Box<dyn HttpTransport>,
    ) -> Self {
        Self {
            base_url: base_url.map(|u| u.trim_end_matches('/').to_string()),
            device_id,
            transport,
            auth: AuthState::LoggedOut,
            access_token: None,
            refresh_token: None,
            outbox: VecDeque::new(),
            cursor: None,
            last_push_at: None,
            last_pull_at: None,
        }
    }

    pub fn is_configured(&self) -> bool {
        self.base_url.as_deref().is_some_and(|u| !u.is_empty())
    }
    pub fn base_url(&self) -> Option<&str> {
        self.base_url.as_deref().filter(|u| !u.is_empty())
    }
    /// Point at a different server (settings change) without dropping
    /// auth or the queued outbox.
    pub fn set_base_url(&mut self, base_url: Option<String>) {
        self.base_url = base_url
            .map(|u| u.trim().trim_end_matches('/').to_string())
            .filter(|u| !u.is_empty());
    }
    pub fn device_id(&self) -> &DeviceId {
        &self.device_id
    }
    pub fn set_device_id(&mut self, device_id: DeviceId) {
        self.device_id = device_id;
    }
    pub fn cursor(&self) -> Option<&str> {
        self.cursor.as_deref()
    }
    pub fn set_cursor(&mut self, cursor: Option<String>) {
        self.cursor = cursor;
    }
    pub fn outbox_len(&self) -> usize {
        self.outbox.len()
    }
    pub fn enqueue(&mut self, item: HistoryItem) {
        if !self.outbox.iter().any(|i| i.id == item.id) {
            self.outbox.push_back(item);
        }
    }
    pub fn enqueue_events(&mut self, events: &[StoredEvent]) {
        for ev in events {
            if let Some(item) = HistoryItem::from_event(ev, self.device_id.as_str()) {
                self.enqueue(item);
            }
        }
    }

    /// Queue a just-recorded draft for push; returns true if queued.
    pub fn enqueue_draft(&mut self, draft: &EventDraft, event_id: &str) -> bool {
        match HistoryItem::from_draft(draft, event_id, self.device_id.as_str()) {
            Some(item) => {
                let before = self.outbox.len();
                self.enqueue(item);
                self.outbox.len() > before
            }
            None => false,
        }
    }

    fn url(&self, path: &str) -> Result<String> {
        match &self.base_url {
            Some(base) if !base.is_empty() => Ok(format!("{base}{path}")),
            _ => Err(CoreError::new(
                ErrorCode::Unsupported,
                "cloud sync server not configured; nothing sent",
            )),
        }
    }

    fn call(
        &self,
        method: &str,
        path: &str,
        body: Option<&serde_json::Value>,
        auth: bool,
        idempotent_write: bool,
    ) -> Result<serde_json::Value> {
        let mut headers = vec![("X-Device-Id".to_string(), self.device_id.to_string())];
        if auth {
            let token = self
                .access_token
                .as_ref()
                .ok_or_else(|| CoreError::unauthorized("not logged in"))?;
            headers.push(("Authorization".into(), format!("Bearer {}", token.expose())));
        }
        if idempotent_write {
            headers.push(("Idempotency-Key".into(), uuid_v7()));
        }
        let resp = self
            .transport
            .request(method, &self.url(path)?, &headers, body)?;
        if (200..300).contains(&resp.status) {
            return Ok(resp.body);
        }
        Err(map_error_response(resp.status, &resp.body))
    }

    // -- auth -------------------------------------------------------------
    pub fn register(&mut self, email: &str, password: &str) -> Result<()> {
        let v = self.call(
            "POST",
            "/auth/register",
            Some(&serde_json::json!({"email": email, "password": password})),
            false,
            true,
        )?;
        let user_id = v
            .get("user_id")
            .and_then(|x| x.as_str())
            .unwrap_or_default()
            .to_string();
        let verified = v
            .get("email_verified")
            .and_then(|x| x.as_bool())
            .unwrap_or(false);
        self.auth = if verified {
            AuthState::LoggedIn {
                user_id,
                email: email.into(),
            }
        } else {
            AuthState::Unverified {
                user_id,
                email: email.into(),
            }
        };
        Ok(())
    }

    pub fn login(&mut self, email: &str, password: &str) -> Result<()> {
        let v = self.call(
            "POST",
            "/auth/login",
            Some(&serde_json::json!({"email": email, "password": password})),
            false,
            false,
        )?;
        self.store_tokens(&v);
        // Resolve identity/verification via /auth/me.
        let me = self.call("GET", "/auth/me", None, true, false)?;
        let user_id = me
            .get("user_id")
            .and_then(|x| x.as_str())
            .unwrap_or_default()
            .to_string();
        let verified = me
            .get("email_verified")
            .and_then(|x| x.as_bool())
            .unwrap_or(false);
        self.auth = if verified {
            AuthState::LoggedIn {
                user_id,
                email: email.into(),
            }
        } else {
            AuthState::Unverified {
                user_id,
                email: email.into(),
            }
        };
        Ok(())
    }

    pub fn refresh(&mut self) -> Result<()> {
        let token = self
            .refresh_token
            .as_ref()
            .ok_or_else(|| CoreError::unauthorized("no refresh token"))?
            .expose()
            .to_string();
        let v = self.call(
            "POST",
            "/auth/refresh",
            Some(&serde_json::json!({"refresh_token": token})),
            false,
            false,
        )?;
        self.store_tokens(&v);
        Ok(())
    }

    pub fn logout(&mut self) {
        let _ = self.call("POST", "/auth/logout", None, true, false);
        self.auth = AuthState::LoggedOut;
        self.access_token = None;
        self.refresh_token = None;
    }

    fn store_tokens(&mut self, v: &serde_json::Value) {
        if let Some(t) = v.get("access_token").and_then(|x| x.as_str()) {
            self.access_token = Some(SecretString::new(t));
        }
        if let Some(t) = v.get("refresh_token").and_then(|x| x.as_str()) {
            self.refresh_token = Some(SecretString::new(t));
        }
    }

    fn require_syncable(&self) -> Result<()> {
        if !self.is_configured() {
            return Err(CoreError::new(
                ErrorCode::Unsupported,
                "cloud sync server not configured; nothing sent",
            ));
        }
        match &self.auth {
            AuthState::LoggedIn { .. } => Ok(()),
            AuthState::Unverified { .. } => Err(CoreError::new(
                ErrorCode::PermissionDenied,
                "email_not_verified: verify email before syncing",
            )),
            AuthState::LoggedOut => Err(CoreError::unauthorized("not logged in")),
        }
    }

    // -- history ------------------------------------------------------------
    /// Push up to 100 queued items; per-item results drain the outbox
    /// (created/updated/duplicate leave, rejected stay for inspection).
    pub fn push_outbox(&mut self) -> Result<SyncReport> {
        self.require_syncable()?;
        let mut report = SyncReport::default();
        if self.outbox.is_empty() {
            return Ok(report);
        }
        let batch: Vec<HistoryItem> = self.outbox.iter().take(100).cloned().collect();
        let items: Vec<serde_json::Value> = batch
            .iter()
            .map(|i| {
                serde_json::json!({
                    "id": i.id,
                    "source_text": i.source_text,
                    "translated_text": i.translated_text,
                    "source_lang": i.source_lang,
                    "target_lang": i.target_lang,
                    "app_context": i.app_context,
                    "client_created_at": i.client_created_at,
                    "device_id": i.device_id,
                })
            })
            .collect();
        let v = self.call(
            "POST",
            "/history/batch",
            Some(&serde_json::json!({"items": items})),
            true,
            true,
        )?;
        let mut done: Vec<String> = Vec::new();
        if let Some(results) = v.get("results").and_then(|r| r.as_array()) {
            for r in results {
                let id = r
                    .get("id")
                    .and_then(|x| x.as_str())
                    .unwrap_or_default()
                    .to_string();
                match r.get("status").and_then(|x| x.as_str()) {
                    Some("created") | Some("updated") => {
                        report.pushed += 1;
                        done.push(id);
                    }
                    Some("duplicate") => {
                        report.duplicates += 1;
                        done.push(id);
                    }
                    _ => report.rejected += 1,
                }
            }
        }
        self.outbox.retain(|i| !done.contains(&i.id));
        self.last_push_at = Some(now_unix_secs());
        Ok(report)
    }

    /// Pull one page from the cursor; returns items (incl. tombstones) and
    /// advances the cursor. Caller applies LWW + tombstone deletes locally.
    pub fn pull_history(&mut self, limit: u32) -> Result<(Vec<HistoryItem>, SyncReport)> {
        self.require_syncable()?;
        let mut path = format!("/history?limit={}", limit.clamp(1, 100));
        if let Some(c) = &self.cursor {
            path.push_str(&format!("&cursor={}", url_encode(c)));
        }
        let v = self.call("GET", &path, None, true, false)?;
        let items: Vec<HistoryItem> = v
            .get("items")
            .cloned()
            .and_then(|i| serde_json::from_value(i).ok())
            .unwrap_or_default();
        let mut report = SyncReport {
            pulled: items.len(),
            tombstones: items.iter().filter(|i| i.is_tombstone()).count(),
            ..Default::default()
        };
        if let Some(next) = v.get("next_cursor").and_then(|x| x.as_str()) {
            self.cursor = Some(next.to_string());
            report.next_cursor = Some(next.to_string());
        }
        self.last_pull_at = Some(now_unix_secs());
        Ok((items, report))
    }

    pub fn delete_history(&mut self, id: &str) -> Result<()> {
        self.require_syncable()?;
        self.call("DELETE", &format!("/history/{id}"), None, true, true)?;
        Ok(())
    }

    // -- settings -------------------------------------------------------------
    pub fn pull_settings(&mut self) -> Result<Option<Settings>> {
        self.require_syncable()?;
        let v = self.call("GET", "/settings", None, true, false)?;
        match v.get("settings") {
            Some(s) if !s.is_null() => Ok(Some(Settings::migrate(s.clone())?)),
            _ => Ok(None),
        }
    }

    pub fn push_settings(&mut self, settings: &Settings) -> Result<()> {
        self.require_syncable()?;
        let body = serde_json::json!({
            "settings": serde_json::to_value(settings).map_err(|e| CoreError::internal(e.to_string()))?,
        });
        self.call("PUT", "/settings", Some(&body), true, true)?;
        Ok(())
    }

    /// Local sync state, computed without any network call: configured /
    /// enabled / login / queued counts exactly as this process knows
    /// them. It never claims the cloud is in sync — `cloud_state_known`
    /// is always false here; only a real push/pull (or the server
    /// `sync_state` call below, which needs production deployment)
    /// can speak for the server side.
    pub fn local_state(&self, cloud_sync_enabled: bool) -> LocalSyncState {
        let configured = self.is_configured();
        let (auth_state, user_id, email) = match &self.auth {
            AuthState::LoggedOut => ("logged_out", None, None),
            AuthState::Unverified { user_id, email } => (
                "email_unverified",
                Some(user_id.clone()),
                Some(email.clone()),
            ),
            AuthState::LoggedIn { user_id, email } => {
                ("logged_in", Some(user_id.clone()), Some(email.clone()))
            }
        };
        let status = if !configured {
            SyncStatus::NotConfigured
        } else if !cloud_sync_enabled {
            SyncStatus::SyncDisabled
        } else {
            match &self.auth {
                AuthState::LoggedOut => SyncStatus::LoggedOut,
                AuthState::Unverified { .. } => SyncStatus::EmailUnverified,
                AuthState::LoggedIn { .. } if !self.outbox.is_empty() => SyncStatus::PendingPush,
                // Logged in, nothing queued locally. Deliberately not
                // "synced": the server was not queried.
                AuthState::LoggedIn { .. } => SyncStatus::Ready,
            }
        };
        LocalSyncState {
            status,
            configured,
            cloud_sync_enabled,
            auth_state: auth_state.to_string(),
            logged_in: matches!(self.auth, AuthState::LoggedIn { .. }),
            user_id,
            email,
            pending_outbox: self.outbox.len(),
            outbox_persistent: false,
            cursor_present: self.cursor.is_some(),
            last_push_at: self.last_push_at,
            last_pull_at: self.last_pull_at,
            cloud_state_known: false,
            note: "local state only; server not queried (cloud deployment retained)".to_string(),
        }
    }

    pub fn sync_state(&mut self) -> Result<serde_json::Value> {
        self.require_syncable()?;
        self.call("GET", "/sync/state", None, true, false)
    }
}

fn url_encode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

pub fn map_error_response(status: u16, body: &serde_json::Value) -> CoreError {
    let code_str = body
        .get("error")
        .and_then(|e| e.get("code"))
        .and_then(|c| c.as_str())
        .unwrap_or("");
    let message = body
        .get("error")
        .and_then(|e| e.get("message"))
        .and_then(|m| m.as_str())
        .unwrap_or("sync request failed")
        .to_string();
    let code = match (status, code_str) {
        (403, "email_not_verified") => ErrorCode::PermissionDenied,
        (401, _) | (_, "unauthorized") => ErrorCode::Unauthorized,
        (403, _) => ErrorCode::PermissionDenied,
        (404, _) => ErrorCode::NotFound,
        (429, _) => ErrorCode::RateLimited,
        (400, _) => ErrorCode::InvalidArgument,
        _ => ErrorCode::Internal,
    };
    let mut err = CoreError::new(code, format!("{code_str}: {message}"));
    if let Some(r) = body
        .get("error")
        .and_then(|e| e.get("retryable"))
        .and_then(|r| r.as_bool())
    {
        err.retryable = r;
    }
    err
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    struct FakeTransport {
        responses: Mutex<Vec<(u16, serde_json::Value)>>,
        seen: Mutex<Vec<String>>,
    }
    impl FakeTransport {
        fn new(responses: Vec<(u16, serde_json::Value)>) -> Self {
            Self {
                responses: Mutex::new(responses.into()),
                seen: Mutex::new(Vec::new()),
            }
        }
    }
    impl HttpTransport for FakeTransport {
        fn request(
            &self,
            method: &str,
            url: &str,
            headers: &[(String, String)],
            body: Option<&serde_json::Value>,
        ) -> Result<HttpResponse> {
            self.seen.lock().unwrap().push(format!(
                "{method} {url} idem={} body={}",
                headers.iter().any(|(k, _)| k == "Idempotency-Key"),
                body.map(|b| b.to_string()).unwrap_or_default()
            ));
            let (status, body) = self.responses.lock().unwrap().remove(0);
            Ok(HttpResponse { status, body })
        }
    }

    fn client(responses: Vec<(u16, serde_json::Value)>) -> SyncClient {
        SyncClient::with_transport(
            Some("https://sync.example.com/v1".into()),
            DeviceId::new("dev-1"),
            Box::new(FakeTransport::new(responses)),
        )
    }

    #[test]
    fn unconfigured_and_unverified_never_sync() {
        let mut c = SyncClient::new(None, DeviceId::new("dev-1"));
        c.enqueue(HistoryItem {
            id: "1".into(),
            source_text: "brake".into(),
            translated_text: "刹车".into(),
            source_lang: "en".into(),
            target_lang: "zh-CN".into(),
            app_context: None,
            device_id: "dev-1".into(),
            client_created_at: 0,
            deleted_at: None,
            server_updated_at: None,
        });
        assert!(c.push_outbox().is_err());
        assert_eq!(c.outbox_len(), 1, "items stay queued");

        let mut c2 = client(vec![]);
        c2.auth = AuthState::Unverified {
            user_id: "u".into(),
            email: "a@b.c".into(),
        };
        let err = c2.pull_history(10).unwrap_err();
        assert_eq!(err.code, ErrorCode::PermissionDenied);
    }

    #[test]
    fn push_drains_outbox_per_item_results() {
        let mut c = client(vec![(
            200,
            serde_json::json!({"results":[
                {"id":"1","status":"created"},
                {"id":"2","status":"duplicate"},
                {"id":"3","status":"rejected"}
            ],"server_time":"2026-12-31T00:00:00Z"}),
        )]);
        c.auth = AuthState::LoggedIn {
            user_id: "u".into(),
            email: "a@b.c".into(),
        };
        c.access_token = Some(SecretString::new("tok"));
        for id in ["1", "2", "3"] {
            c.enqueue(HistoryItem {
                id: id.into(),
                source_text: "brake".into(),
                translated_text: "刹车".into(),
                source_lang: "en".into(),
                target_lang: "zh-CN".into(),
                app_context: None,
                device_id: "dev-1".into(),
                client_created_at: 0,
                deleted_at: None,
                server_updated_at: None,
            });
        }
        let report = c.push_outbox().unwrap();
        assert_eq!(report.pushed, 1);
        assert_eq!(report.duplicates, 1);
        assert_eq!(report.rejected, 1);
        assert_eq!(c.outbox_len(), 1, "rejected item remains");
    }

    #[test]
    fn pull_advances_cursor_and_counts_tombstones() {
        let mut c = client(vec![(
            200,
            serde_json::json!({"items":[
                {"id":"1","source_text":"a","translated_text":"b","source_lang":"en",
                 "target_lang":"zh-CN","app_context":null,"device_id":"d",
                 "client_created_at":0,"deleted_at":null,"server_updated_at":"2026-12-31T00:00:00Z"},
                {"id":"2","source_text":"a","translated_text":"b","source_lang":"en",
                 "target_lang":"zh-CN","app_context":null,"device_id":"d",
                 "client_created_at":0,"deleted_at":"2026-12-31T01:00:00Z","server_updated_at":"2026-12-31T01:00:00Z"}
            ],"next_cursor":"cur-2","has_more":false,"server_time":"2026-12-31T02:00:00Z"}),
        )]);
        c.auth = AuthState::LoggedIn {
            user_id: "u".into(),
            email: "a@b.c".into(),
        };
        c.access_token = Some(SecretString::new("tok"));
        let (items, report) = c.pull_history(50).unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(report.tombstones, 1);
        assert_eq!(c.cursor(), Some("cur-2"));
    }

    #[test]
    fn history_item_never_carries_context() {
        let ev = StoredEvent {
            id: "e1".into(),
            idempotency_key: Some("k".into()),
            action: "translate".into(),
            entry: "selection".into(),
            source: "browser_extension".into(),
            category: "word".into(),
            surface: "brake".into(),
            lemma: "brake".into(),
            source_lang: Some("en".into()),
            target_lang: Some("zh-CN".into()),
            translation_text: Some("刹车".into()),
            engine: Some("google".into()),
            app_context: Some("github.com".into()),
            device_id: None,
            occurred_at: 1,
            recorded_at: 1,
        };
        let item = HistoryItem::from_event(&ev, "dev-1").unwrap();
        let json = serde_json::to_string(&item).unwrap();
        assert!(!json.contains("context_text"));
        assert_eq!(item.app_context.as_deref(), Some("github.com"));
    }

    #[test]
    fn local_state_reports_each_stage_without_network() {
        // Not configured: even with the switch on, nothing pretends.
        let c = SyncClient::new(None, DeviceId::new("dev-1"));
        let st = c.local_state(true);
        assert_eq!(st.status, SyncStatus::NotConfigured);
        assert!(!st.configured && !st.logged_in && !st.cloud_state_known);
        assert_eq!(st.pending_outbox, 0);
        assert_eq!(st.last_push_at, None);

        // Configured but switch off.
        let mut c = client(vec![]);
        assert_eq!(c.local_state(false).status, SyncStatus::SyncDisabled);
        // Switch on, logged out.
        assert_eq!(c.local_state(true).status, SyncStatus::LoggedOut);
        // Unverified blocks sync distinctly.
        c.auth = AuthState::Unverified {
            user_id: "u".into(),
            email: "a@b.c".into(),
        };
        let st = c.local_state(true);
        assert_eq!(st.status, SyncStatus::EmailUnverified);
        assert!(!st.logged_in);
        // Logged in, empty outbox: ready, explicitly not "synced".
        c.auth = AuthState::LoggedIn {
            user_id: "u".into(),
            email: "a@b.c".into(),
        };
        let st = c.local_state(true);
        assert_eq!(st.status, SyncStatus::Ready);
        assert!(st.logged_in && !st.cloud_state_known);
        // Queued item: pending count is real.
        c.enqueue(HistoryItem {
            id: "1".into(),
            source_text: "brake".into(),
            translated_text: "刹车".into(),
            source_lang: "en".into(),
            target_lang: "zh-CN".into(),
            app_context: None,
            device_id: "dev-1".into(),
            client_created_at: 0,
            deleted_at: None,
            server_updated_at: None,
        });
        let st = c.local_state(true);
        assert_eq!(st.status, SyncStatus::PendingPush);
        assert_eq!(st.pending_outbox, 1);
        assert!(!st.outbox_persistent);
        // set_base_url preserves auth + outbox.
        c.set_base_url(Some("https://other.example.com/v1/".into()));
        assert_eq!(c.base_url(), Some("https://other.example.com/v1"));
        assert_eq!(c.local_state(true).pending_outbox, 1);
        c.set_base_url(None);
        assert_eq!(c.local_state(true).status, SyncStatus::NotConfigured);
    }

    #[test]
    fn enqueue_draft_filters_non_history_and_context() {
        let mut c = client(vec![]);
        let mut draft = EventDraft::new(
            Action::Translate,
            wuglow_types::Entry::Selection,
            wuglow_types::ClientSource::BrowserExtension,
            "brake",
        );
        draft.translation_text = Some("刹车".into());
        draft.context_text = Some("secret context".into());
        assert!(c.enqueue_draft(&draft, "ev-1"));
        assert!(!c.enqueue_draft(&draft, "ev-1"), "dedupe by event id");
        let json = serde_json::to_string(&c.local_state(true)).unwrap();
        assert!(!json.contains("secret context"));
        let click = EventDraft::new(
            Action::PlayOriginal,
            wuglow_types::Entry::Selection,
            wuglow_types::ClientSource::BrowserExtension,
            "brake",
        );
        assert!(!c.enqueue_draft(&click, "ev-2"));
        assert_eq!(c.outbox_len(), 1);
    }
}
