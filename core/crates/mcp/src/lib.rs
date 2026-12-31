//! MCP read-only tool logic (§2, MEMORY_V2_DESIGN §12).
//!
//! Transport-agnostic: stdio and Streamable HTTP shells both call
//! `list_tools` / `call_tool`. Five scopes, per-client authorization
//! checked server-side on every call (`requires_user_approval` annotations
//! are not authorization). Read-only in this skeleton: write tools
//! (record_feedback, subscribe_memory_digest) are listed in the design
//! but not implemented here, and no tool exposes full history, raw
//! context, API keys or the database. Audit entries never contain raw text.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use wuglow_memory::MemoryStore;
use wuglow_settings::Settings;
use wuglow_types::{now_unix_secs, CoreError, ErrorCode, Lang, Result};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Scope {
    Translate,
    MemoryRead,
    FeedbackWrite,
    PreferencesRead,
    SubscriptionWrite,
}
impl Scope {
    pub fn as_str(&self) -> &'static str {
        match self {
            Scope::Translate => "translate",
            Scope::MemoryRead => "memory.read",
            Scope::FeedbackWrite => "feedback.write",
            Scope::PreferencesRead => "preferences.read",
            Scope::SubscriptionWrite => "subscription.write",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "translate" => Scope::Translate,
            "memory.read" => Scope::MemoryRead,
            "feedback.write" => Scope::FeedbackWrite,
            "preferences.read" => Scope::PreferencesRead,
            "subscription.write" => Scope::SubscriptionWrite,
            _ => return None,
        })
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ToolDef {
    pub name: &'static str,
    pub description: &'static str,
    pub required_scope: Scope,
    pub read_only: bool,
    pub input_schema: serde_json::Value,
}

pub fn tool_definitions() -> Vec<ToolDef> {
    vec![
        ToolDef {
            name: "lookup_term",
            description: "Look up one term: exposure/translate/play counts and past translations. No raw context.",
            required_scope: Scope::MemoryRead,
            read_only: true,
            input_schema: serde_json::json!({
                "type":"object","required":["term"],
                "properties":{"term":{"type":"string"},"lang":{"type":"string"}}
            }),
        },
        ToolDef {
            name: "query_memory",
            description: "Search remembered terms by substring, most recently seen first.",
            required_scope: Scope::MemoryRead,
            read_only: true,
            input_schema: serde_json::json!({
                "type":"object","required":["query"],
                "properties":{"query":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":100}}
            }),
        },
        ToolDef {
            name: "get_high_frequency_terms",
            description: "Most frequently translated terms (weak signal only; not a mastery judgement).",
            required_scope: Scope::MemoryRead,
            read_only: true,
            input_schema: serde_json::json!({
                "type":"object",
                "properties":{"limit":{"type":"integer","minimum":1,"maximum":100}}
            }),
        },
        ToolDef {
            name: "get_stats",
            description: "Translation / speaker-click statistics for a window (clicks counted, original vs translation separate).",
            required_scope: Scope::MemoryRead,
            read_only: true,
            input_schema: serde_json::json!({
                "type":"object",
                "properties":{"window_days":{"type":"integer","minimum":1,"maximum":365}}
            }),
        },
        ToolDef {
            name: "get_user_preferences",
            description: "Non-sensitive preferences: target language, engine order, selected voice.",
            required_scope: Scope::PreferencesRead,
            read_only: true,
            input_schema: serde_json::json!({"type":"object","properties":{}}),
        },
    ]
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AuditEntry {
    pub ts: i64,
    pub client_id: String,
    pub tool: String,
    pub ok: bool,
    /// Error code only — never arguments or raw text.
    pub error_code: Option<String>,
}

pub struct McpService {
    memory: Arc<MemoryStore>,
    settings: Settings,
    audit: Mutex<Vec<AuditEntry>>,
    /// client_id -> call timestamps (read limit 60/min, §12.1)
    rate: Mutex<HashMap<String, Vec<i64>>>,
}

impl McpService {
    pub fn new(memory: Arc<MemoryStore>, settings: Settings) -> Self {
        Self {
            memory,
            settings,
            audit: Mutex::new(Vec::new()),
            rate: Mutex::new(HashMap::new()),
        }
    }

    pub fn list_tools(&self) -> Vec<ToolDef> {
        tool_definitions()
    }

    pub fn audit_log(&self) -> Vec<AuditEntry> {
        self.audit.lock().unwrap().clone()
    }

    fn check_rate(&self, client_id: &str) -> Result<()> {
        let now = now_unix_secs();
        let mut rate = self.rate.lock().unwrap();
        let hits = rate.entry(client_id.to_string()).or_default();
        hits.retain(|t| now - *t < 60);
        if hits.len() >= 60 {
            return Err(CoreError::new(
                ErrorCode::RateLimited,
                "mcp read limit 60/min exceeded",
            ));
        }
        hits.push(now);
        Ok(())
    }

    pub fn call_tool(
        &self,
        client_id: &str,
        granted: &[Scope],
        name: &str,
        args: &serde_json::Value,
    ) -> Result<serde_json::Value> {
        let result = self.call_tool_inner(client_id, granted, name, args);
        self.audit.lock().unwrap().push(AuditEntry {
            ts: now_unix_secs(),
            client_id: client_id.to_string(),
            tool: name.to_string(),
            ok: result.is_ok(),
            error_code: result
                .as_ref()
                .err()
                .map(|e| e.code.as_str().to_string()),
        });
        result
    }

    fn call_tool_inner(
        &self,
        client_id: &str,
        granted: &[Scope],
        name: &str,
        args: &serde_json::Value,
    ) -> Result<serde_json::Value> {
        let def = tool_definitions()
            .into_iter()
            .find(|t| t.name == name)
            .ok_or_else(|| CoreError::not_found(format!("unknown tool: {name}")))?;
        if !granted.contains(&def.required_scope) {
            return Err(CoreError::new(
                ErrorCode::PermissionDenied,
                format!("missing scope {}", def.required_scope.as_str()),
            ));
        }
        self.check_rate(client_id)?;
        match name {
            "lookup_term" => {
                let term = args
                    .get("term")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::invalid("term is required"))?;
                let lang = args.get("lang").and_then(|v| v.as_str()).map(Lang::new);
                match self.memory.lookup_term(term, lang.as_ref())? {
                    Some(detail) => Ok(serde_json::json!({
                        "found": true,
                        "lemma": detail.state.lemma,
                        "lang": detail.state.lang,
                        "exposure_count": detail.state.exposure_count,
                        "translate_count": detail.state.translate_count,
                        "play_original_click": detail.state.play_original_click,
                        "play_translation_click": detail.state.play_translation_click,
                        "distinct_days": detail.state.distinct_days,
                        "translations": detail.translations,
                        "memory_version": self.memory.memory_version()?,
                    })),
                    None => Ok(serde_json::json!({"found": false, "term": term})),
                }
            }
            "query_memory" => {
                let query = args
                    .get("query")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::invalid("query is required"))?;
                let limit = args.get("limit").and_then(|v| v.as_i64()).unwrap_or(20);
                let terms = self.memory.search_terms(query, limit)?;
                Ok(serde_json::json!({"terms": terms}))
            }
            "get_high_frequency_terms" => {
                let limit = args.get("limit").and_then(|v| v.as_i64()).unwrap_or(20);
                let mut terms = self.memory.search_terms("", 200)?;
                terms.sort_by_key(|t| -t.translate_count);
                terms.truncate(limit.clamp(1, 100) as usize);
                Ok(serde_json::json!({"terms": terms}))
            }
            "get_stats" => {
                let days = args
                    .get("window_days")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(7)
                    .clamp(1, 365);
                let until = now_unix_secs();
                let stats = self.memory.stats(until - days * 86_400, until)?;
                Ok(serde_json::to_value(stats).map_err(|e| CoreError::internal(e.to_string()))?)
            }
            "get_user_preferences" => Ok(serde_json::json!({
                "target_lang": self.settings.target_lang.as_str(),
                "source_lang_pref": self.settings.source_lang_pref.as_str(),
                "engine_order": self.settings.engine_order.iter().map(|e| e.as_str()).collect::<Vec<_>>(),
                "voice_provider": self.settings.voice_provider.map(|p| p.as_str()),
                "voice_id": self.settings.voice_id.as_ref().map(|v| v.as_str()),
            })),
            _ => Err(CoreError::not_found(format!("unknown tool: {name}"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wuglow_types::{Action, ClientSource, Entry, EventDraft};

    fn service() -> McpService {
        let store = Arc::new(MemoryStore::in_memory().unwrap());
        let mut d = EventDraft::new(Action::Translate, Entry::Selection, ClientSource::Macos, "brake");
        d.source_lang = Some(Lang::en_us());
        d.translation_text = Some("刹车".into());
        d.context_text = Some("raw secret context".into());
        store.record_event(&d).unwrap();
        McpService::new(store, Settings::default())
    }

    #[test]
    fn scope_enforced_and_no_context_leak() {
        let svc = service();
        let denied = svc.call_tool("agent-1", &[], "lookup_term", &serde_json::json!({"term":"brake"}));
        assert_eq!(denied.unwrap_err().code, ErrorCode::PermissionDenied);
        let ok = svc
            .call_tool(
                "agent-1",
                &[Scope::MemoryRead],
                "lookup_term",
                &serde_json::json!({"term":"brake"}),
            )
            .unwrap();
        assert_eq!(ok["found"], true);
        assert!(!ok.to_string().contains("raw secret context"));
        let audit = svc.audit_log();
        assert_eq!(audit.len(), 2);
        assert!(!audit[0].ok && audit[1].ok);
        assert!(!serde_json::to_string(&audit).unwrap().contains("brake"));
    }

    #[test]
    fn tools_are_read_only_and_stats_work() {
        let svc = service();
        assert!(svc.list_tools().iter().all(|t| t.read_only));
        let stats = svc
            .call_tool("a", &[Scope::MemoryRead], "get_stats", &serde_json::json!({"window_days":7}))
            .unwrap();
        assert_eq!(stats["translate_count"], 1);
        let prefs_denied = svc.call_tool("a", &[Scope::MemoryRead], "get_user_preferences", &serde_json::json!({}));
        assert!(prefs_denied.is_err(), "preferences need their own scope");
    }
}
