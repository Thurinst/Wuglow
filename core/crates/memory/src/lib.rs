//! Memory store (§2, §7): SQLite-backed L0/L1 foundation.
//!
//! - L0 `behavior_events` is append-only and authoritative; writes are
//!   idempotent on `request_id` (= idempotency key). A genuine repeat action
//!   carries a fresh key and counts again — no dedupe of real repeats.
//! - L1 `term_state` is derived and fully recomputable from L0
//!   (`rebuild_l1`); incremental updates happen in the same transaction.
//! - Column names follow DATA_MODEL §4.3/§4.4 so the core can later take
//!   over the existing Mac `memory.db` (schema only grows; §8 red lines:
//!   WAL + busy_timeout, single writer).
//! - `context_text` is stored only when the caller supplies it (privacy
//!   switch already applied upstream) and is never returned by the
//!   read APIs used for MCP/sync.
//! - L2 `memory_points` distillation + L3 `user_profile_snapshots` live in
//!   [`points`], mirroring the Mac p3n semantics (key events only, weak
//!   signals labelled, deterministic ids, snapshot expiry).

pub mod markdown;
pub mod points;
pub use markdown::MarkdownFiles;
pub use points::{memory_point_id, term_id_of, MemoryPoint, ProfileSnapshot};

use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::sync::Mutex;
use wuglow_types::{
    now_unix_secs, uuid_v7, Action, Category, ClientSource, CoreError, Entry, EventDraft, EventId,
    Lang, Result,
};

const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS behavior_events (
    id TEXT PRIMARY KEY,
    request_id TEXT,
    action TEXT NOT NULL,
    entry TEXT NOT NULL,
    source TEXT NOT NULL,
    category TEXT NOT NULL,
    surface TEXT NOT NULL,
    lemma TEXT NOT NULL,
    source_lang TEXT,
    target_lang TEXT,
    translation_text TEXT,
    engine TEXT,
    app_context TEXT,
    context_text TEXT,
    device_id TEXT,
    occurred_at INTEGER NOT NULL,
    recorded_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_events_request
    ON behavior_events(request_id) WHERE request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_events_lemma_time ON behavior_events(lemma, occurred_at);
CREATE INDEX IF NOT EXISTS idx_events_action_time ON behavior_events(action, occurred_at);
CREATE TABLE IF NOT EXISTS term_state (
    term_id TEXT PRIMARY KEY,
    lemma TEXT NOT NULL,
    lang TEXT NOT NULL,
    exposure_count INTEGER NOT NULL DEFAULT 0,
    translate_count INTEGER NOT NULL DEFAULT 0,
    play_original_click INTEGER NOT NULL DEFAULT 0,
    play_translation_click INTEGER NOT NULL DEFAULT 0,
    save_count INTEGER NOT NULL DEFAULT 0,
    distinct_days INTEGER NOT NULL DEFAULT 0,
    first_seen_at INTEGER NOT NULL,
    last_seen_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE(lemma, lang)
);
CREATE TABLE IF NOT EXISTS glossary (
    id TEXT PRIMARY KEY,
    term TEXT NOT NULL,
    translation TEXT NOT NULL,
    domain TEXT NOT NULL DEFAULT '',
    priority INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE(term, domain)
);
"#;

pub struct MemoryStore {
    pub(crate) conn: Mutex<Connection>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RecordOutcome {
    pub event_id: EventId,
    /// false when this idempotency key was already recorded (replay).
    pub inserted: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct TermState {
    pub lemma: String,
    pub lang: String,
    pub exposure_count: i64,
    pub translate_count: i64,
    pub play_original_click: i64,
    pub play_translation_click: i64,
    pub save_count: i64,
    pub distinct_days: i64,
    pub first_seen_at: i64,
    pub last_seen_at: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TermDetail {
    pub state: TermState,
    /// Distinct past translations, most recent first (no context_text).
    pub translations: Vec<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Stats {
    pub total_events: i64,
    pub translate_count: i64,
    pub play_original_click: i64,
    pub play_translation_click: i64,
    pub save_count: i64,
    pub distinct_terms: i64,
}

/// Event row as exposed to sync/MCP. Deliberately has no `context_text`.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct StoredEvent {
    pub id: String,
    pub idempotency_key: Option<String>,
    pub action: String,
    pub entry: String,
    pub source: String,
    pub category: String,
    pub surface: String,
    pub lemma: String,
    pub source_lang: Option<String>,
    pub target_lang: Option<String>,
    pub translation_text: Option<String>,
    pub engine: Option<String>,
    pub app_context: Option<String>,
    pub device_id: Option<String>,
    pub occurred_at: i64,
    pub recorded_at: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GlossaryEntry {
    pub term: String,
    pub translation: String,
    pub domain: String,
    pub priority: i64,
}

fn db_err(e: rusqlite::Error) -> CoreError {
    CoreError::internal(format!("sqlite: {e}"))
}

impl MemoryStore {
    pub fn open(path: &Path) -> Result<Self> {
        let conn = Connection::open(path).map_err(db_err)?;
        conn.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;",
        )
        .map_err(db_err)?;
        Self::init(conn)
    }

    pub fn in_memory() -> Result<Self> {
        Self::init(Connection::open_in_memory().map_err(db_err)?)
    }

    fn init(conn: Connection) -> Result<Self> {
        conn.execute_batch(SCHEMA).map_err(db_err)?;
        points::ensure_l2l3_schema(&conn)?;
        conn.execute(
            "INSERT OR IGNORE INTO meta(key,value) VALUES('core_schema_version','1'),('memory_version','1')",
            [],
        )
        .map_err(db_err)?;
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    /// Append one L0 event (idempotent) and update L1 in the same tx.
    pub fn record_event(&self, draft: &EventDraft) -> Result<RecordOutcome> {
        if draft.surface.trim().is_empty() {
            return Err(CoreError::invalid("event surface must not be empty"));
        }
        let now = now_unix_secs();
        let occurred = if draft.occurred_at > 0 { draft.occurred_at } else { now };
        let lemma = draft.resolved_lemma();
        let category = draft.resolved_category();
        let lang = draft
            .source_lang
            .as_ref()
            .map(|l| l.as_str().to_string())
            .unwrap_or_default();

        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().map_err(db_err)?;
        let id = uuid_v7();
        let inserted = tx
            .execute(
                "INSERT OR IGNORE INTO behavior_events
                 (id,request_id,action,entry,source,category,surface,lemma,source_lang,
                  target_lang,translation_text,engine,app_context,context_text,device_id,
                  occurred_at,recorded_at)
                 VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17)",
                params![
                    id,
                    draft.idempotency_key,
                    draft.action.as_str(),
                    draft.entry.as_str(),
                    draft.source.as_str(),
                    category.as_str(),
                    draft.surface,
                    lemma,
                    draft.source_lang.as_ref().map(|l| l.as_str()),
                    draft.target_lang.as_ref().map(|l| l.as_str()),
                    draft.translation_text,
                    draft.engine.map(|e| e.as_str()),
                    draft.app_context,
                    draft.context_text,
                    draft.device_id.as_ref().map(|d| d.as_str()),
                    occurred,
                    now,
                ],
            )
            .map_err(db_err)?;
        if inserted == 0 {
            // Replay of an already-recorded request: return the original id.
            let existing: String = tx
                .query_row(
                    "SELECT id FROM behavior_events WHERE request_id=?1",
                    params![draft.idempotency_key],
                    |r| r.get(0),
                )
                .map_err(db_err)?;
            tx.commit().map_err(db_err)?;
            return Ok(RecordOutcome {
                event_id: EventId(existing),
                inserted: false,
            });
        }
        Self::apply_l1(&tx, &lemma, &lang, draft.action, occurred, now)?;
        Self::refresh_points_tx(&tx, &lemma, &lang, now)?;
        tx.commit().map_err(db_err)?;
        Ok(RecordOutcome {
            event_id: EventId(id),
            inserted: true,
        })
    }

    fn apply_l1(
        tx: &rusqlite::Transaction,
        lemma: &str,
        lang: &str,
        action: Action,
        occurred: i64,
        now: i64,
    ) -> Result<()> {
        if lemma.is_empty() {
            return Ok(());
        }
        let (translate, play_o, play_t, save) = match action {
            Action::Translate => (1, 0, 0, 0),
            Action::PlayOriginal => (0, 1, 0, 0),
            Action::PlayTranslation => (0, 0, 1, 0),
            Action::Save => (0, 0, 0, 1),
            _ => (0, 0, 0, 0),
        };
        tx.execute(
            "INSERT INTO term_state
             (term_id,lemma,lang,exposure_count,translate_count,play_original_click,
              play_translation_click,save_count,distinct_days,first_seen_at,last_seen_at,updated_at)
             VALUES (?1,?2,?3,1,?4,?5,?6,?7,1,?8,?8,?9)
             ON CONFLICT(lemma,lang) DO UPDATE SET
               exposure_count=exposure_count+1,
               translate_count=translate_count+?4,
               play_original_click=play_original_click+?5,
               play_translation_click=play_translation_click+?6,
               save_count=save_count+?7,
               distinct_days=(SELECT COUNT(DISTINCT date(occurred_at,'unixepoch'))
                              FROM behavior_events
                              WHERE lemma=?2 AND COALESCE(source_lang,'')=?3),
               first_seen_at=MIN(first_seen_at,?8),
               last_seen_at=MAX(last_seen_at,?8),
               updated_at=?9",
            params![uuid_v7(), lemma, lang, translate, play_o, play_t, save, occurred, now],
        )
        .map_err(db_err)?;
        Ok(())
    }

    /// Full L1 recompute from L0 (L1 is a cache; L0 is truth, §7.1).
    pub fn rebuild_l1(&self) -> Result<i64> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().map_err(db_err)?;
        tx.execute("DELETE FROM term_state", []).map_err(db_err)?;
        let now = now_unix_secs();
        let n = tx
            .execute(
                "INSERT INTO term_state
                 (term_id,lemma,lang,exposure_count,translate_count,play_original_click,
                  play_translation_click,save_count,distinct_days,first_seen_at,last_seen_at,updated_at)
                 SELECT lower(hex(randomblob(16))), lemma, COALESCE(source_lang,''),
                   COUNT(*),
                   SUM(action='translate'), SUM(action='play_original'),
                   SUM(action='play_translation'), SUM(action='save'),
                   COUNT(DISTINCT date(occurred_at,'unixepoch')),
                   MIN(occurred_at), MAX(occurred_at), ?1
                 FROM behavior_events WHERE lemma<>''
                 GROUP BY lemma, COALESCE(source_lang,'')",
                params![now],
            )
            .map_err(db_err)?;
        // L2 is derived from L0 too: refresh every term in the same tx.
        let terms: Vec<(String, String)> = {
            let mut stmt = tx
                .prepare(
                    "SELECT DISTINCT lemma, COALESCE(source_lang,'') FROM behavior_events
                     WHERE lemma<>''",
                )
                .map_err(db_err)?;
            let rows = stmt
                .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
                .map_err(db_err)?
                .collect::<std::result::Result<Vec<_>, _>>()
                .map_err(db_err)?;
            rows
        };
        for (lemma, lang) in &terms {
            Self::refresh_points_tx(&tx, lemma, lang, now)?;
        }
        tx.commit().map_err(db_err)?;
        Ok(n as i64)
    }

    pub fn lookup_term(&self, lemma: &str, lang: Option<&Lang>) -> Result<Option<TermDetail>> {
        let conn = self.conn.lock().unwrap();
        let lemma = wuglow_types::normalize_lemma(lemma);
        let state = conn
            .query_row(
                "SELECT lemma,lang,exposure_count,translate_count,play_original_click,
                        play_translation_click,save_count,distinct_days,first_seen_at,last_seen_at
                 FROM term_state WHERE lemma=?1 AND (?2 IS NULL OR lang=?2)
                 ORDER BY exposure_count DESC LIMIT 1",
                params![lemma, lang.map(|l| l.as_str())],
                |r| {
                    Ok(TermState {
                        lemma: r.get(0)?,
                        lang: r.get(1)?,
                        exposure_count: r.get(2)?,
                        translate_count: r.get(3)?,
                        play_original_click: r.get(4)?,
                        play_translation_click: r.get(5)?,
                        save_count: r.get(6)?,
                        distinct_days: r.get(7)?,
                        first_seen_at: r.get(8)?,
                        last_seen_at: r.get(9)?,
                    })
                },
            )
            .optional()
            .map_err(db_err)?;
        let Some(state) = state else { return Ok(None) };
        let mut stmt = conn
            .prepare(
                "SELECT DISTINCT translation_text FROM behavior_events
                 WHERE lemma=?1 AND translation_text IS NOT NULL AND translation_text<>''
                 ORDER BY occurred_at DESC LIMIT 10",
            )
            .map_err(db_err)?;
        let translations = stmt
            .query_map(params![lemma], |r| r.get::<_, String>(0))
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        Ok(Some(TermDetail { state, translations }))
    }

    pub fn search_terms(&self, query: &str, limit: i64) -> Result<Vec<TermState>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT lemma,lang,exposure_count,translate_count,play_original_click,
                        play_translation_click,save_count,distinct_days,first_seen_at,last_seen_at
                 FROM term_state WHERE lemma LIKE ?1
                 ORDER BY last_seen_at DESC LIMIT ?2",
            )
            .map_err(db_err)?;
        let rows = stmt
            .query_map(params![format!("%{}%", query.to_lowercase()), limit.clamp(1, 200)], |r| {
                Ok(TermState {
                    lemma: r.get(0)?,
                    lang: r.get(1)?,
                    exposure_count: r.get(2)?,
                    translate_count: r.get(3)?,
                    play_original_click: r.get(4)?,
                    play_translation_click: r.get(5)?,
                    save_count: r.get(6)?,
                    distinct_days: r.get(7)?,
                    first_seen_at: r.get(8)?,
                    last_seen_at: r.get(9)?,
                })
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        Ok(rows)
    }

    pub fn stats(&self, since: i64, until: i64) -> Result<Stats> {
        let conn = self.conn.lock().unwrap();
        let mut s = Stats::default();
        let mut stmt = conn
            .prepare(
                "SELECT action, COUNT(*) FROM behavior_events
                 WHERE occurred_at>=?1 AND occurred_at<=?2 GROUP BY action",
            )
            .map_err(db_err)?;
        let rows = stmt
            .query_map(params![since, until], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
            })
            .map_err(db_err)?;
        for row in rows {
            let (action, n) = row.map_err(db_err)?;
            s.total_events += n;
            match action.as_str() {
                "translate" => s.translate_count = n,
                "play_original" => s.play_original_click = n,
                "play_translation" => s.play_translation_click = n,
                "save" => s.save_count = n,
                _ => {}
            }
        }
        s.distinct_terms = conn
            .query_row(
                "SELECT COUNT(DISTINCT lemma) FROM behavior_events WHERE occurred_at>=?1 AND occurred_at<=?2",
                params![since, until],
                |r| r.get(0),
            )
            .map_err(db_err)?;
        Ok(s)
    }

    /// Recent events for sync push / MCP. Never includes context_text.
    pub fn events_since(&self, recorded_after: i64, limit: i64) -> Result<Vec<StoredEvent>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT id,request_id,action,entry,source,category,surface,lemma,source_lang,
                        target_lang,translation_text,engine,app_context,device_id,occurred_at,recorded_at
                 FROM behavior_events WHERE recorded_at>?1 ORDER BY recorded_at, id LIMIT ?2",
            )
            .map_err(db_err)?;
        let rows = stmt
            .query_map(params![recorded_after, limit.clamp(1, 1000)], |r| {
                Ok(StoredEvent {
                    id: r.get(0)?,
                    idempotency_key: r.get(1)?,
                    action: r.get(2)?,
                    entry: r.get(3)?,
                    source: r.get(4)?,
                    category: r.get(5)?,
                    surface: r.get(6)?,
                    lemma: r.get(7)?,
                    source_lang: r.get(8)?,
                    target_lang: r.get(9)?,
                    translation_text: r.get(10)?,
                    engine: r.get(11)?,
                    app_context: r.get(12)?,
                    device_id: r.get(13)?,
                    occurred_at: r.get(14)?,
                    recorded_at: r.get(15)?,
                })
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        Ok(rows)
    }

    /// Delete a term everywhere (L0 + L1). Caller re-runs stats; deletion is
    /// explicit user action only — inferred memory never deletes silently.
    pub fn delete_term(&self, lemma: &str, lang: Option<&Lang>) -> Result<i64> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().map_err(db_err)?;
        let lemma = wuglow_types::normalize_lemma(lemma);
        let n = tx
            .execute(
                "DELETE FROM behavior_events WHERE lemma=?1 AND (?2 IS NULL OR COALESCE(source_lang,'')=?2)",
                params![lemma, lang.map(|l| l.as_str())],
            )
            .map_err(db_err)?;
        tx.execute(
            "DELETE FROM term_state WHERE lemma=?1 AND (?2 IS NULL OR lang=?2)",
            params![lemma, lang.map(|l| l.as_str())],
        )
        .map_err(db_err)?;
        // L2 cascade (§7): points for the term go with its events.
        tx.execute(
            "DELETE FROM memory_points WHERE lemma=?1 AND (?2 IS NULL OR lang=?2)",
            params![lemma, lang.map(|l| l.as_str())],
        )
        .map_err(db_err)?;
        tx.execute(
            "UPDATE meta SET value=CAST(CAST(value AS INTEGER)+1 AS TEXT) WHERE key='memory_version'",
            [],
        )
        .map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        Ok(n as i64)
    }

    // ------------------------------------------------------------ glossary

    pub fn upsert_glossary(&self, term: &str, translation: &str, domain: &str, priority: i64) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let now = now_unix_secs();
        conn.execute(
            "INSERT INTO glossary(id,term,translation,domain,priority,created_at,updated_at)
             VALUES(?1,?2,?3,?4,?5,?6,?6)
             ON CONFLICT(term,domain) DO UPDATE SET translation=?3, priority=?5, updated_at=?6",
            params![uuid_v7(), term, translation, domain, priority, now],
        )
        .map_err(db_err)?;
        conn.execute(
            "UPDATE meta SET value=CAST(CAST(value AS INTEGER)+1 AS TEXT) WHERE key='memory_version'",
            [],
        )
        .map_err(db_err)?;
        Ok(())
    }

    pub fn glossary_entries(&self) -> Result<Vec<GlossaryEntry>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT term,translation,domain,priority FROM glossary ORDER BY priority DESC, term")
            .map_err(db_err)?;
        let rows = stmt
            .query_map([], |r| {
                Ok(GlossaryEntry {
                    term: r.get(0)?,
                    translation: r.get(1)?,
                    domain: r.get(2)?,
                    priority: r.get(3)?,
                })
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        Ok(rows)
    }

    /// Bumped whenever glossary/corrections change; part of the translation
    /// cache key so stale injected results are not reused (§2 translate).
    pub fn memory_version(&self) -> Result<i64> {
        let conn = self.conn.lock().unwrap();
        let v: String = conn
            .query_row("SELECT value FROM meta WHERE key='memory_version'", [], |r| r.get(0))
            .map_err(db_err)?;
        Ok(v.parse().unwrap_or(1))
    }
}

/// Convenience constructors re-exported for callers building drafts.
pub fn draft(action: Action, entry: Entry, source: ClientSource, surface: &str) -> EventDraft {
    EventDraft::new(action, entry, source, surface)
}
pub fn category_of(text: &str) -> Category {
    Category::classify(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use wuglow_types::EngineId;

    fn translate_draft(surface: &str, key: &str) -> EventDraft {
        let mut d = EventDraft::new(Action::Translate, Entry::Selection, ClientSource::Macos, surface);
        d.idempotency_key = key.into();
        d.source_lang = Some(Lang::en_us());
        d.target_lang = Some(Lang::zh_cn());
        d.translation_text = Some("刹车".into());
        d.engine = Some(EngineId::Google);
        d
    }

    #[test]
    fn idempotent_replay_vs_real_repeat() {
        let store = MemoryStore::in_memory().unwrap();
        let a = store.record_event(&translate_draft("brake", "k1")).unwrap();
        let replay = store.record_event(&translate_draft("brake", "k1")).unwrap();
        assert!(a.inserted);
        assert!(!replay.inserted);
        assert_eq!(a.event_id, replay.event_id);
        // Genuine repeat: fresh key counts again.
        let b = store.record_event(&translate_draft("brake", "k2")).unwrap();
        assert!(b.inserted);
        let detail = store.lookup_term("Brake", None).unwrap().unwrap();
        assert_eq!(detail.state.translate_count, 2);
        assert_eq!(detail.translations, vec!["刹车".to_string()]);
    }

    #[test]
    fn play_clicks_counted_separately_and_l1_rebuild_matches() {
        let store = MemoryStore::in_memory().unwrap();
        store.record_event(&translate_draft("break", "k1")).unwrap();
        let mut p = EventDraft::new(Action::PlayOriginal, Entry::Selection, ClientSource::Macos, "break");
        p.source_lang = Some(Lang::en_us());
        store.record_event(&p).unwrap();
        store.record_event(&p).unwrap(); // same key -> replay, not double count
        let before = store.lookup_term("break", None).unwrap().unwrap().state;
        assert_eq!(before.play_original_click, 1);
        assert_eq!(before.play_translation_click, 0);
        store.rebuild_l1().unwrap();
        let after = store.lookup_term("break", None).unwrap().unwrap().state;
        assert_eq!(before.translate_count, after.translate_count);
        assert_eq!(before.play_original_click, after.play_original_click);
        assert_eq!(before.exposure_count, after.exposure_count);
    }

    #[test]
    fn stats_and_delete_cascade_and_no_context_leak() {
        let store = MemoryStore::in_memory().unwrap();
        let mut d = translate_draft("brake", "k1");
        d.context_text = Some("secret sentence".into());
        store.record_event(&d).unwrap();
        let s = store.stats(0, i64::MAX).unwrap();
        assert_eq!(s.translate_count, 1);
        assert_eq!(s.distinct_terms, 1);
        let events = store.events_since(0, 10).unwrap();
        let json = serde_json::to_string(&events).unwrap();
        assert!(!json.contains("secret sentence"), "context_text must not leak");
        assert_eq!(store.delete_term("brake", None).unwrap(), 1);
        assert!(store.lookup_term("brake", None).unwrap().is_none());
    }

    #[test]
    fn glossary_bumps_memory_version() {
        let store = MemoryStore::in_memory().unwrap();
        let v0 = store.memory_version().unwrap();
        store.upsert_glossary("brake", "制动", "auto-ivi", 10).unwrap();
        assert!(store.memory_version().unwrap() > v0);
        assert_eq!(store.glossary_entries().unwrap()[0].translation, "制动");
    }
}
