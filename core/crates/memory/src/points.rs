//! L2 memory points + L3 profile snapshots (MEMORY_V2 §3.3/§3.4/§6),
//! mirroring the Mac p3n semantics so all clients distill the same way:
//!
//! - L2 `memory_points`: only key events produce an explainable summary —
//!   first query / repeat query (≥3) / cross-day requery (weak signal,
//!   labelled as inference, never a mastery judgement) / favorite /
//!   correction / review failure. Deterministic id
//!   `l2:` + first 24 hex of SHA256(`{term_id}|{type}`) — byte-identical
//!   to the Mac shell's `memoryPointID`, so both sides upsert the same
//!   rows in a shared `memory.db` (pre-2027-01-02 core ids
//!   `l2:{term_id}|{type}` are rewritten on open, see
//!   `migrate_legacy_point_ids`). A managed point whose condition
//!   no longer holds is deleted. Candidate points (`candidate:*`, AI
//!   assist, pending user confirmation) and the explicit `user_mastered`
//!   mark are never touched by distillation.
//! - L3 `user_profile_snapshots`: windowed profile (7/30/90d/all) with
//!   confidence capped at 0.85 and a 7-day expiry — recomputed, never
//!   permanently solidified. No language-level judgement without evidence
//!   (`lang_level` stays empty).
//!
//! Table/column names match the Mac schema so the core can later take over
//! the same `memory.db`; extra columns the core needs are added with
//! `ALTER TABLE ... ADD COLUMN` when missing (schema only grows).
//! Times are stored as REAL unix seconds (Mac column affinity) and exposed
//! as integer seconds. Cross-day uses UTC days (core has no timezone;
//! the Mac shell uses local days — counts can differ by one day boundary).

use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use wuglow_types::{now_unix_secs, Lang, Result};

use crate::{db_err, MemoryStore};

pub const L2_SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS memory_points (
    memory_id TEXT PRIMARY KEY,
    term_id TEXT NOT NULL DEFAULT '',
    type TEXT NOT NULL DEFAULT '',
    summary TEXT NOT NULL DEFAULT '',
    evidence_event_ids TEXT NOT NULL DEFAULT '[]',
    confidence REAL NOT NULL DEFAULT 0,
    epistemic_status TEXT NOT NULL DEFAULT 'system_inference',
    trust_level TEXT NOT NULL DEFAULT '',
    scope TEXT NOT NULL DEFAULT 'global',
    domain_id TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'active',
    created_at REAL NOT NULL DEFAULT 0,
    last_reviewed_at REAL,
    next_review_at REAL,
    lemma TEXT NOT NULL DEFAULT '',
    lang TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_memory_points_term ON memory_points(term_id, status);
CREATE TABLE IF NOT EXISTS user_profile_snapshots (
    id TEXT PRIMARY KEY,
    window TEXT NOT NULL DEFAULT '',
    lang_level TEXT NOT NULL DEFAULT '',
    domains TEXT NOT NULL DEFAULT '[]',
    style TEXT NOT NULL DEFAULT '',
    speech_rate REAL NOT NULL DEFAULT 0,
    top_sources TEXT NOT NULL DEFAULT '[]',
    hard_types TEXT NOT NULL DEFAULT '[]',
    recent_topics TEXT NOT NULL DEFAULT '[]',
    confidence REAL NOT NULL DEFAULT 0,
    computed_at REAL NOT NULL DEFAULT 0,
    expires_at REAL NOT NULL DEFAULT 0,
    event_count INTEGER NOT NULL DEFAULT 0,
    translate_count INTEGER NOT NULL DEFAULT 0,
    play_original_click INTEGER NOT NULL DEFAULT 0,
    play_translation_click INTEGER NOT NULL DEFAULT 0,
    term_count INTEGER NOT NULL DEFAULT 0,
    hard_candidate_count INTEGER NOT NULL DEFAULT 0,
    direction_counts TEXT NOT NULL DEFAULT '{}'
);
"#;

/// Columns added after the Mac schema; ensured on open for existing DBs.
const EXTRA_COLUMNS: &[(&str, &str, &str)] = &[
    ("memory_points", "lemma", "TEXT NOT NULL DEFAULT ''"),
    ("memory_points", "lang", "TEXT NOT NULL DEFAULT ''"),
    (
        "user_profile_snapshots",
        "event_count",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "user_profile_snapshots",
        "translate_count",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "user_profile_snapshots",
        "play_original_click",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "user_profile_snapshots",
        "play_translation_click",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "user_profile_snapshots",
        "term_count",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "user_profile_snapshots",
        "hard_candidate_count",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "user_profile_snapshots",
        "direction_counts",
        "TEXT NOT NULL DEFAULT '{}'",
    ),
];

pub(crate) fn ensure_l2l3_schema(conn: &rusqlite::Connection) -> Result<()> {
    conn.execute_batch(L2_SCHEMA).map_err(db_err)?;
    for (table, column, decl) in EXTRA_COLUMNS {
        let mut stmt = conn
            .prepare(&format!("PRAGMA table_info({table})"))
            .map_err(db_err)?;
        let exists = stmt
            .query_map([], |r| r.get::<_, String>(1))
            .map_err(db_err)?
            .filter_map(|r| r.ok())
            .any(|name| name == *column);
        if !exists {
            conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} {decl}"))
                .map_err(db_err)?;
        }
    }
    migrate_legacy_point_ids(conn)?;
    Ok(())
}

/// Deterministic term key (Mac `termID` for word/phrase: `lemma|lang`).
pub fn term_id_of(lemma: &str, lang: &str) -> String {
    format!("{lemma}|{lang}")
}

/// Mac `MemoryService.memoryPointID`: `"l2:" + SHA256(termID|type).prefix(24)`.
pub fn memory_point_id(term_id: &str, point_type: &str) -> String {
    let digest = wuglow_types::sha256_hex(format!("{term_id}|{point_type}").as_bytes());
    format!("l2:{}", &digest[..24])
}

/// Rewrite pre-alignment core ids (`l2:{term_id}|{type}`, contains `|`)
/// to the Mac hash form. Rows are recomputed from their own term_id/type
/// columns; if the hash row already exists (both sides wrote), the legacy
/// row is dropped — managed points are derived, and candidate/mastered
/// rows keep their content under the new id. Idempotent: hash ids have
/// no `|` and are left alone.
fn migrate_legacy_point_ids(conn: &rusqlite::Connection) -> Result<()> {
    let legacy: Vec<(String, String, String)> = {
        let mut stmt = conn
            .prepare(
                "SELECT memory_id, term_id, type FROM memory_points
                 WHERE memory_id LIKE 'l2:%|%'",
            )
            .map_err(db_err)?;
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        rows
    };
    for (old_id, term_id, point_type) in legacy {
        let new_id = memory_point_id(&term_id, &point_type);
        if new_id == old_id {
            continue;
        }
        let clash: bool = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM memory_points WHERE memory_id=?1)",
                params![new_id],
                |r| r.get(0),
            )
            .map_err(db_err)?;
        if clash {
            conn.execute(
                "DELETE FROM memory_points WHERE memory_id=?1",
                params![old_id],
            )
            .map_err(db_err)?;
        } else {
            conn.execute(
                "UPDATE memory_points SET memory_id=?1 WHERE memory_id=?2",
                params![new_id, old_id],
            )
            .map_err(db_err)?;
        }
    }
    Ok(())
}

/// Point types distillation owns; anything else (candidate:*, user_mastered)
/// is left alone.
const MANAGED_TYPES: [&str; 6] = [
    "first_seen",
    "repeat_query",
    "cross_day_requery",
    "favorite",
    "correction",
    "review_fail",
];

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct MemoryPoint {
    pub memory_id: String,
    pub term_id: String,
    pub lemma: String,
    pub lang: String,
    #[serde(rename = "type")]
    pub point_type: String,
    pub summary: String,
    pub evidence_event_ids: Vec<String>,
    pub confidence: f64,
    /// observed_fact | system_inference | user_confirmed | user_correction
    pub epistemic_status: String,
    pub status: String,
    pub created_at: i64,
    pub last_reviewed_at: Option<i64>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct ProfileSnapshot {
    pub id: String,
    /// "7d" | "30d" | "90d" | "all"
    pub window: String,
    pub window_days: Option<i64>,
    pub event_count: i64,
    pub translate_count: i64,
    pub play_original_click: i64,
    pub play_translation_click: i64,
    pub term_count: i64,
    pub hard_candidate_count: i64,
    /// (entry, count) most frequent first. Core events carry `entry`
    /// (selection/main_window/…); the Mac `source` column is the same axis.
    pub top_sources: Vec<(String, i64)>,
    /// "en-US->zh-CN" -> count, translate events only.
    pub direction_counts: HashMap<String, i64>,
    /// Most-translated lemmas in the window (≤10).
    pub recent_topics: Vec<String>,
    pub hard_types: Vec<String>,
    /// Weak-signal confidence, capped at 0.85; never a capability judgement.
    pub confidence: f64,
    pub evidence_summary: String,
    pub computed_at: i64,
    pub expires_at: i64,
}

struct TermFacts {
    translate_count: i64,
    save_count: i64,
    dismiss_count: i64,
    correct_count: i64,
    review_pass: i64,
    review_fail: i64,
    play_clicks: i64,
    distinct_days: i64,
    distinct_apps: i64,
    event_count: i64,
    cross_day_requeries: i64,
    evidence: HashMap<String, Vec<String>>,
}

fn term_facts(tx: &rusqlite::Transaction, lemma: &str, lang: &str) -> Result<TermFacts> {
    let mut stmt = tx
        .prepare(
            "SELECT id, action, app_context, occurred_at FROM behavior_events
             WHERE lemma=?1 AND COALESCE(source_lang,'')=?2
             ORDER BY occurred_at ASC, id ASC",
        )
        .map_err(db_err)?;
    let rows = stmt
        .query_map(params![lemma, lang], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, Option<String>>(2)?,
                r.get::<_, i64>(3)?,
            ))
        })
        .map_err(db_err)?
        .collect::<std::result::Result<Vec<_>, _>>()
        .map_err(db_err)?;
    let mut f = TermFacts {
        translate_count: 0,
        save_count: 0,
        dismiss_count: 0,
        correct_count: 0,
        review_pass: 0,
        review_fail: 0,
        play_clicks: 0,
        distinct_days: 0,
        distinct_apps: 0,
        event_count: rows.len() as i64,
        cross_day_requeries: 0,
        evidence: HashMap::new(),
    };
    let mut days = std::collections::HashSet::new();
    let mut apps = std::collections::HashSet::new();
    let mut last_translate_day: Option<i64> = None;
    for (id, action, app, occurred) in rows {
        days.insert(occurred.div_euclid(86_400));
        if let Some(app) = app.filter(|a| !a.is_empty()) {
            apps.insert(app);
        }
        f.evidence.entry(action.clone()).or_default().push(id);
        match action.as_str() {
            "translate" => {
                f.translate_count += 1;
                let day = occurred.div_euclid(86_400);
                if let Some(last) = last_translate_day {
                    if last != day {
                        f.cross_day_requeries += 1;
                    }
                }
                last_translate_day = Some(day);
            }
            "save" => f.save_count += 1,
            "dismiss" => f.dismiss_count += 1,
            "correct" => f.correct_count += 1,
            "review_pass" => f.review_pass += 1,
            "review_fail" => f.review_fail += 1,
            "play_original" | "play_translation" => f.play_clicks += 1,
            _ => {}
        }
    }
    f.distinct_days = days.len() as i64;
    f.distinct_apps = apps.len() as i64;
    Ok(f)
}

/// §5 confidence (heuristic, weak signal): distinct days/apps/evidence,
/// inference capped at 0.85. Distinct apps proxies Mac distinct contexts
/// (core L0 has no context hash).
fn point_confidence(f: &TermFacts) -> f64 {
    let raw = 0.4 * (f.distinct_days.min(5) as f64) / 5.0
        + 0.3 * (f.distinct_apps.min(4) as f64) / 4.0
        + 0.3 * (f.event_count.min(10) as f64) / 10.0;
    raw.clamp(0.0, 1.0).min(0.85)
}

impl MemoryStore {
    /// Refresh L2 points for one term inside an open transaction.
    /// Returns how many managed points are active afterwards.
    pub(crate) fn refresh_points_tx(
        tx: &rusqlite::Transaction,
        lemma: &str,
        lang: &str,
        now: i64,
    ) -> Result<i64> {
        if lemma.is_empty() {
            return Ok(0);
        }
        let term_id = term_id_of(lemma, lang);
        let f = term_facts(tx, lemma, lang)?;
        let confidence = point_confidence(&f);
        let ev = |action: &str, take: usize, from_end: bool| -> Vec<String> {
            let ids = f.evidence.get(action).cloned().unwrap_or_default();
            if from_end {
                ids[ids.len().saturating_sub(take)..].to_vec()
            } else {
                ids[..ids.len().min(take)].to_vec()
            }
        };
        // (type, summary, epistemic_status, evidence) — Mac p3n wording.
        let mut points: Vec<(&str, String, &str, Vec<String>)> = Vec::new();
        if f.translate_count >= 1 {
            points.push((
                "first_seen",
                format!("首次查询「{lemma}」"),
                "observed_fact",
                ev("translate", 1, false),
            ));
        }
        if f.translate_count >= 3 {
            points.push((
                "repeat_query",
                format!(
                    "「{lemma}」已查询 {} 次（{} 个独立天）",
                    f.translate_count, f.distinct_days
                ),
                "observed_fact",
                ev("translate", 5, true),
            ));
        }
        if f.cross_day_requeries >= 1 {
            points.push((
                "cross_day_requery",
                format!(
                    "「{lemma}」跨天再查 {} 次（弱信号，不判定掌握程度）",
                    f.cross_day_requeries
                ),
                "system_inference",
                ev("translate", 5, true),
            ));
        }
        if f.save_count > f.dismiss_count {
            points.push((
                "favorite",
                format!("用户收藏了「{lemma}」"),
                "user_confirmed",
                ev("save", 3, true),
            ));
        }
        if f.correct_count >= 1 {
            points.push((
                "correction",
                format!("用户纠正过「{lemma}」的译法（{} 次）", f.correct_count),
                "user_correction",
                ev("correct", 3, true),
            ));
        }
        if f.review_fail >= 1 {
            points.push((
                "review_fail",
                format!("「{lemma}」回忆未通过 {} 次（底层记录）", f.review_fail),
                "observed_fact",
                ev("review_fail", 3, true),
            ));
        }
        let keep: std::collections::HashSet<&str> = points.iter().map(|p| p.0).collect();
        for managed in MANAGED_TYPES {
            if !keep.contains(managed) {
                tx.execute(
                    "DELETE FROM memory_points WHERE memory_id=?1",
                    params![memory_point_id(&term_id, managed)],
                )
                .map_err(db_err)?;
            }
        }
        for (point_type, summary, epistemic, evidence) in &points {
            let evidence_json = serde_json::to_string(evidence).unwrap_or_else(|_| "[]".into());
            tx.execute(
                "INSERT INTO memory_points
                 (memory_id, term_id, type, summary, evidence_event_ids, confidence,
                  epistemic_status, status, created_at, last_reviewed_at, lemma, lang)
                 VALUES (?1,?2,?3,?4,?5,?6,?7,'active',?8,?8,?9,?10)
                 ON CONFLICT(memory_id) DO UPDATE SET
                   summary=excluded.summary,
                   evidence_event_ids=excluded.evidence_event_ids,
                   confidence=excluded.confidence,
                   epistemic_status=excluded.epistemic_status,
                   status='active',
                   last_reviewed_at=excluded.last_reviewed_at,
                   lemma=excluded.lemma, lang=excluded.lang",
                params![
                    memory_point_id(&term_id, point_type),
                    term_id,
                    point_type,
                    summary,
                    evidence_json,
                    confidence,
                    epistemic,
                    now as f64,
                    lemma,
                    lang,
                ],
            )
            .map_err(db_err)?;
        }
        Ok(points.len() as i64)
    }

    /// Distill L2 points for every term in L0 (backfill for events recorded
    /// before distillation existed, and after bulk import). Idempotent.
    /// Returns the number of active managed points.
    pub fn distill_all_memory_points(&self) -> Result<i64> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().map_err(db_err)?;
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
        let now = now_unix_secs();
        let mut total = 0;
        for (lemma, lang) in &terms {
            total += Self::refresh_points_tx(&tx, lemma, lang, now)?;
        }
        tx.commit().map_err(db_err)?;
        Ok(total)
    }

    /// Active L2 points for one term (candidates excluded — they are
    /// pending user confirmation, not memory yet).
    pub fn memory_points(&self, lemma: &str, lang: Option<&Lang>) -> Result<Vec<MemoryPoint>> {
        let conn = self.conn.lock().unwrap();
        let lemma = wuglow_types::normalize_lemma(lemma);
        Self::query_points(
            &conn,
            "WHERE lemma=?1 AND (?2 IS NULL OR lang=?2) AND status='active'
             AND type NOT LIKE 'candidate:%' ORDER BY type",
            params![lemma, lang.map(|l| l.as_str())],
        )
    }

    /// Recent active L2 points across terms (digest / MCP projection).
    pub fn recent_memory_points(&self, limit: i64) -> Result<Vec<MemoryPoint>> {
        let conn = self.conn.lock().unwrap();
        Self::query_points(
            &conn,
            "WHERE status='active' AND type NOT LIKE 'candidate:%'
             ORDER BY last_reviewed_at DESC LIMIT ?1",
            params![limit.clamp(1, 500)],
        )
    }

    fn query_points(
        conn: &rusqlite::Connection,
        tail: &str,
        params: impl rusqlite::Params,
    ) -> Result<Vec<MemoryPoint>> {
        let mut stmt = conn
            .prepare(&format!(
                "SELECT memory_id, term_id, lemma, lang, type, summary,
                        evidence_event_ids, confidence, epistemic_status, status,
                        created_at, last_reviewed_at
                 FROM memory_points {tail}"
            ))
            .map_err(db_err)?;
        let rows = stmt
            .query_map(params, |r| {
                let evidence: Vec<String> = r
                    .get::<_, String>(6)
                    .ok()
                    .and_then(|s| serde_json::from_str(&s).ok())
                    .unwrap_or_default();
                Ok(MemoryPoint {
                    memory_id: r.get(0)?,
                    term_id: r.get(1)?,
                    lemma: r.get(2)?,
                    lang: r.get(3)?,
                    point_type: r.get(4)?,
                    summary: r.get(5)?,
                    evidence_event_ids: evidence,
                    confidence: r.get(7)?,
                    epistemic_status: r.get(8)?,
                    status: r.get(9)?,
                    created_at: r.get::<_, f64>(10)? as i64,
                    last_reviewed_at: r.get::<_, Option<f64>>(11)?.map(|v| v as i64),
                })
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        Ok(rows)
    }

    /// Explicit user mark (§14): outranks weak-signal inference; a mastered
    /// term is no longer a hard candidate. Distillation never removes it.
    pub fn set_mastered(&self, lemma: &str, lang: &Lang, mastered: bool) -> Result<()> {
        let lemma = wuglow_types::normalize_lemma(lemma);
        let term_id = term_id_of(&lemma, lang.as_str());
        let id = memory_point_id(&term_id, "user_mastered");
        let conn = self.conn.lock().unwrap();
        if mastered {
            conn.execute(
                "INSERT INTO memory_points
                 (memory_id, term_id, type, summary, evidence_event_ids, confidence,
                  epistemic_status, status, created_at, lemma, lang)
                 VALUES (?1,?2,'user_mastered','用户标记已掌握','[]',1.0,
                         'user_confirmed','active',?3,?4,?5)
                 ON CONFLICT(memory_id) DO UPDATE SET status='active'",
                params![id, term_id, now_unix_secs() as f64, lemma, lang.as_str()],
            )
            .map_err(db_err)?;
        } else {
            conn.execute("DELETE FROM memory_points WHERE memory_id=?1", params![id])
                .map_err(db_err)?;
        }
        conn.execute(
            "UPDATE meta SET value=CAST(CAST(value AS INTEGER)+1 AS TEXT) WHERE key='memory_version'",
            [],
        )
        .map_err(db_err)?;
        Ok(())
    }

    pub fn is_mastered(&self, lemma: &str, lang: &Lang) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let lemma = wuglow_types::normalize_lemma(lemma);
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM memory_points WHERE term_id=?1
                 AND type='user_mastered' AND status='active'",
                params![term_id_of(&lemma, lang.as_str())],
                |r| r.get(0),
            )
            .map_err(db_err)?;
        Ok(n > 0)
    }

    // ------------------------------------------------------------ L3 profile

    /// Compute the windowed profile and persist it as an L3 snapshot
    /// (same window overwrites; expires in 7 days). `window_days=None`
    /// means all history.
    pub fn profile_snapshot(&self, window_days: Option<i64>) -> Result<ProfileSnapshot> {
        self.profile_snapshot_at(window_days, now_unix_secs())
    }

    pub fn profile_snapshot_at(
        &self,
        window_days: Option<i64>,
        now: i64,
    ) -> Result<ProfileSnapshot> {
        let window = match window_days {
            Some(d) => format!("{d}d"),
            None => "all".to_string(),
        };
        let start = window_days.map(|d| now - d * 86_400).unwrap_or(0);
        let conn = self.conn.lock().unwrap();
        let (event_count, translate_count, play_o, play_t): (i64, i64, i64, i64) = conn
            .query_row(
                "SELECT COUNT(*),
                        COALESCE(SUM(action='translate'),0),
                        COALESCE(SUM(action='play_original'),0),
                        COALESCE(SUM(action='play_translation'),0)
                 FROM behavior_events WHERE occurred_at>=?1",
                params![start],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .map_err(db_err)?;
        let top_sources: Vec<(String, i64)> = {
            let mut stmt = conn
                .prepare(
                    "SELECT entry, COUNT(*) FROM behavior_events
                     WHERE occurred_at>=?1 AND entry<>''
                     GROUP BY entry ORDER BY COUNT(*) DESC, entry LIMIT 5",
                )
                .map_err(db_err)?;
            let rows = stmt
                .query_map(params![start], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
                })
                .map_err(db_err)?
                .collect::<std::result::Result<Vec<_>, _>>()
                .map_err(db_err)?;
            rows
        };
        let mut direction_counts: HashMap<String, i64> = HashMap::new();
        {
            let mut stmt = conn
                .prepare(
                    "SELECT source_lang, target_lang, COUNT(*) FROM behavior_events
                     WHERE occurred_at>=?1 AND action='translate'
                       AND COALESCE(source_lang,'')<>'' AND COALESCE(target_lang,'')<>''
                     GROUP BY source_lang, target_lang",
                )
                .map_err(db_err)?;
            let rows = stmt
                .query_map(params![start], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                    ))
                })
                .map_err(db_err)?;
            for row in rows {
                let (s, t, n) = row.map_err(db_err)?;
                direction_counts.insert(format!("{s}->{t}"), n);
            }
        }
        let recent_topics: Vec<String> = {
            let mut stmt = conn
                .prepare(
                    "SELECT lemma FROM behavior_events
                     WHERE occurred_at>=?1 AND action='translate' AND lemma<>''
                     GROUP BY lemma ORDER BY COUNT(*) DESC, MAX(occurred_at) DESC LIMIT 10",
                )
                .map_err(db_err)?;
            let rows = stmt
                .query_map(params![start], |r| r.get::<_, String>(0))
                .map_err(db_err)?
                .collect::<std::result::Result<Vec<_>, _>>()
                .map_err(db_err)?;
            rows
        };
        let term_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM term_state", [], |r| r.get(0))
            .map_err(db_err)?;
        // Hard candidates (weak signal, Mac rule): review failures exceed
        // passes, or cross-day requery plus repeated listening/requerying.
        // Explicitly mastered terms are excluded.
        let hard_candidate_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM (
                   SELECT e.lemma, COALESCE(e.source_lang,'') AS lang,
                     SUM(e.action='review_fail') AS fails,
                     SUM(e.action='review_pass') AS passes,
                     SUM(e.action='translate') AS translates,
                     SUM(e.action IN ('play_original','play_translation')) AS plays,
                     COUNT(DISTINCT CASE WHEN e.action='translate'
                       THEN date(e.occurred_at,'unixepoch') END) AS translate_days
                   FROM behavior_events e WHERE e.lemma<>''
                   GROUP BY e.lemma, lang
                 ) t
                 WHERE (t.fails > t.passes
                        OR (t.translate_days >= 2 AND (t.plays >= 2 OR t.translates >= 3)))
                   AND NOT EXISTS (
                     SELECT 1 FROM memory_points mp
                     WHERE mp.term_id = t.lemma || '|' || t.lang
                       AND mp.type='user_mastered' AND mp.status='active')",
                [],
                |r| r.get(0),
            )
            .map_err(db_err)?;
        let confidence = ((event_count as f64) / 50.0 * 0.85).min(0.85);
        let snapshot = ProfileSnapshot {
            id: format!("profile:{window}"),
            window: window.clone(),
            window_days,
            event_count,
            translate_count,
            play_original_click: play_o,
            play_translation_click: play_t,
            term_count,
            hard_candidate_count,
            top_sources,
            direction_counts,
            recent_topics,
            hard_types: if hard_candidate_count > 0 {
                vec!["hard_candidate".to_string()]
            } else {
                Vec::new()
            },
            confidence,
            evidence_summary: format!(
                "窗口内事件 {event_count}、翻译 {translate_count}、词条 {term_count}、难记候选 {hard_candidate_count}"
            ),
            computed_at: now,
            expires_at: now + 7 * 86_400,
        };
        let top_sources_json = serde_json::to_string(
            &snapshot
                .top_sources
                .iter()
                .map(|(s, c)| serde_json::json!({"source": s, "count": c}))
                .collect::<Vec<_>>(),
        )
        .unwrap_or_else(|_| "[]".into());
        conn.execute(
            "INSERT INTO user_profile_snapshots
             (id, window, top_sources, hard_types, recent_topics, confidence,
              computed_at, expires_at, event_count, translate_count,
              play_original_click, play_translation_click, term_count,
              hard_candidate_count, direction_counts)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)
             ON CONFLICT(id) DO UPDATE SET
               window=excluded.window, top_sources=excluded.top_sources,
               hard_types=excluded.hard_types, recent_topics=excluded.recent_topics,
               confidence=excluded.confidence, computed_at=excluded.computed_at,
               expires_at=excluded.expires_at, event_count=excluded.event_count,
               translate_count=excluded.translate_count,
               play_original_click=excluded.play_original_click,
               play_translation_click=excluded.play_translation_click,
               term_count=excluded.term_count,
               hard_candidate_count=excluded.hard_candidate_count,
               direction_counts=excluded.direction_counts",
            params![
                snapshot.id,
                snapshot.window,
                top_sources_json,
                serde_json::to_string(&snapshot.hard_types).unwrap_or_else(|_| "[]".into()),
                serde_json::to_string(&snapshot.recent_topics).unwrap_or_else(|_| "[]".into()),
                snapshot.confidence,
                snapshot.computed_at as f64,
                snapshot.expires_at as f64,
                snapshot.event_count,
                snapshot.translate_count,
                snapshot.play_original_click,
                snapshot.play_translation_click,
                snapshot.term_count,
                snapshot.hard_candidate_count,
                serde_json::to_string(&snapshot.direction_counts).unwrap_or_else(|_| "{}".into()),
            ],
        )
        .map_err(db_err)?;
        Ok(snapshot)
    }

    /// Read back the persisted snapshot for a window, if any. Callers check
    /// `expires_at` themselves; an expired snapshot is stale, not truth.
    pub fn latest_profile_snapshot(
        &self,
        window_days: Option<i64>,
    ) -> Result<Option<ProfileSnapshot>> {
        let window = match window_days {
            Some(d) => format!("{d}d"),
            None => "all".to_string(),
        };
        let conn = self.conn.lock().unwrap();
        let row = conn
            .query_row(
                "SELECT id, window, top_sources, hard_types, recent_topics, confidence,
                        computed_at, expires_at, event_count, translate_count,
                        play_original_click, play_translation_click, term_count,
                        hard_candidate_count, direction_counts
                 FROM user_profile_snapshots WHERE id=?1",
                params![format!("profile:{window}")],
                |r| {
                    let top_raw: Vec<serde_json::Value> = r
                        .get::<_, String>(2)
                        .ok()
                        .and_then(|s| serde_json::from_str(&s).ok())
                        .unwrap_or_default();
                    let top_sources = top_raw
                        .iter()
                        .filter_map(|v| {
                            Some((
                                v.get("source")?.as_str()?.to_string(),
                                v.get("count")?.as_i64()?,
                            ))
                        })
                        .collect();
                    Ok(ProfileSnapshot {
                        id: r.get(0)?,
                        window: r.get(1)?,
                        window_days,
                        top_sources,
                        hard_types: r
                            .get::<_, String>(3)
                            .ok()
                            .and_then(|s| serde_json::from_str(&s).ok())
                            .unwrap_or_default(),
                        recent_topics: r
                            .get::<_, String>(4)
                            .ok()
                            .and_then(|s| serde_json::from_str(&s).ok())
                            .unwrap_or_default(),
                        confidence: r.get(5)?,
                        computed_at: r.get::<_, f64>(6)? as i64,
                        expires_at: r.get::<_, f64>(7)? as i64,
                        event_count: r.get(8)?,
                        translate_count: r.get(9)?,
                        play_original_click: r.get(10)?,
                        play_translation_click: r.get(11)?,
                        term_count: r.get(12)?,
                        hard_candidate_count: r.get(13)?,
                        direction_counts: r
                            .get::<_, String>(14)
                            .ok()
                            .and_then(|s| serde_json::from_str(&s).ok())
                            .unwrap_or_default(),
                        evidence_summary: String::new(),
                    })
                },
            )
            .optional()
            .map_err(db_err)?;
        Ok(row.map(|mut s| {
            s.evidence_summary = format!(
                "窗口内事件 {}、翻译 {}、词条 {}、难记候选 {}",
                s.event_count, s.translate_count, s.term_count, s.hard_candidate_count
            );
            s
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wuglow_types::{Action, ClientSource, EngineId, Entry, EventDraft};

    fn draft(action: Action, surface: &str, key: &str, occurred_at: i64) -> EventDraft {
        let mut d = EventDraft::new(action, Entry::Selection, ClientSource::Macos, surface);
        d.idempotency_key = key.into();
        d.source_lang = Some(Lang::en_us());
        d.target_lang = Some(Lang::zh_cn());
        d.translation_text = Some("刹车".into());
        d.engine = Some(EngineId::Google);
        d.app_context = Some("com.example.Editor".into());
        d.occurred_at = occurred_at;
        d
    }

    const DAY: i64 = 86_400;
    const T0: i64 = 1_735_689_600; // 2025-01-01T00:00:00Z

    #[test]
    fn point_id_matches_mac_hash_form() {
        // Mac: "l2:" + SHA256("brake|en-US|first_seen").prefix(24),
        // digest verified independently (hashlib) 2027-01-02.
        assert_eq!(
            memory_point_id("brake|en-US", "first_seen"),
            "l2:bddd1f96cf74cfa2e44bf091"
        );
    }

    #[test]
    fn legacy_point_ids_migrated_on_open() {
        let store = MemoryStore::in_memory().unwrap();
        store
            .record_event(&draft(Action::Translate, "brake", "k1", T0))
            .unwrap();
        // Simulate a pre-alignment core row + a candidate row.
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "UPDATE memory_points SET memory_id='l2:brake|en-US|first_seen'",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO memory_points(memory_id,term_id,type,summary,lemma,lang,status)
                 VALUES('l2:brake|en-US|candidate:ai','brake|en-US','candidate:ai','候选','brake','en-US','pending')",
                [],
            )
            .unwrap();
            migrate_legacy_point_ids(&conn).unwrap();
            // Idempotent second run.
            migrate_legacy_point_ids(&conn).unwrap();
        }
        let pts = store.memory_points("brake", None).unwrap();
        assert_eq!(pts.len(), 1, "candidate stays excluded from active list");
        assert_eq!(pts[0].memory_id, "l2:bddd1f96cf74cfa2e44bf091");
        let conn = store.conn.lock().unwrap();
        let cand: String = conn
            .query_row(
                "SELECT memory_id FROM memory_points WHERE type='candidate:ai'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(cand, memory_point_id("brake|en-US", "candidate:ai"));
        assert!(!cand.contains('|'));
    }

    #[test]
    fn l2_points_distilled_on_record_and_idempotent() {
        let store = MemoryStore::in_memory().unwrap();
        store
            .record_event(&draft(Action::Translate, "brake", "k1", T0))
            .unwrap();
        let pts = store.memory_points("brake", None).unwrap();
        assert_eq!(pts.len(), 1);
        assert_eq!(pts[0].point_type, "first_seen");
        assert_eq!(pts[0].epistemic_status, "observed_fact");
        assert_eq!(pts[0].evidence_event_ids.len(), 1);

        // Repeat across days + save + correction + review failure.
        store
            .record_event(&draft(Action::Translate, "brake", "k2", T0 + DAY))
            .unwrap();
        store
            .record_event(&draft(Action::Translate, "brake", "k3", T0 + DAY + 60))
            .unwrap();
        store
            .record_event(&draft(Action::Save, "brake", "k4", T0 + DAY))
            .unwrap();
        store
            .record_event(&draft(Action::Correct, "brake", "k5", T0 + DAY))
            .unwrap();
        store
            .record_event(&draft(Action::ReviewFail, "brake", "k6", T0 + DAY))
            .unwrap();

        let pts = store.memory_points("brake", Some(&Lang::en_us())).unwrap();
        let types: Vec<&str> = pts.iter().map(|p| p.point_type.as_str()).collect();
        assert_eq!(
            types,
            vec![
                "correction",
                "cross_day_requery",
                "favorite",
                "first_seen",
                "repeat_query",
                "review_fail"
            ]
        );
        let cross = pts
            .iter()
            .find(|p| p.point_type == "cross_day_requery")
            .unwrap();
        assert_eq!(cross.epistemic_status, "system_inference");
        assert!(cross.summary.contains("弱信号"));
        assert!(cross.confidence <= 0.85);
        let repeat = pts.iter().find(|p| p.point_type == "repeat_query").unwrap();
        assert!(repeat.summary.contains("3 次"), "{}", repeat.summary);
        assert!(repeat.summary.contains("2 个独立天"), "{}", repeat.summary);

        // Re-distilling everything changes nothing (deterministic ids).
        let n = store.distill_all_memory_points().unwrap();
        assert_eq!(n, 6);
        assert_eq!(store.memory_points("brake", None).unwrap().len(), 6);
        assert_eq!(store.recent_memory_points(10).unwrap().len(), 6);
    }

    #[test]
    fn l2_condition_loss_removes_point_but_keeps_mastered_and_candidates() {
        let store = MemoryStore::in_memory().unwrap();
        store
            .record_event(&draft(Action::Translate, "brake", "k1", T0))
            .unwrap();
        store
            .record_event(&draft(Action::Save, "brake", "k2", T0))
            .unwrap();
        store.set_mastered("brake", &Lang::en_us(), true).unwrap();
        assert!(store.is_mastered("brake", &Lang::en_us()).unwrap());
        // Dismiss outweighs save -> favorite point disappears on refresh,
        // user_mastered survives distillation.
        store
            .record_event(&draft(Action::Dismiss, "brake", "k3", T0))
            .unwrap();
        store
            .record_event(&draft(Action::Dismiss, "brake", "k4", T0))
            .unwrap();
        let types: Vec<String> = store
            .memory_points("brake", None)
            .unwrap()
            .into_iter()
            .map(|p| p.point_type)
            .collect();
        assert!(!types.contains(&"favorite".to_string()), "{types:?}");
        assert!(types.contains(&"user_mastered".to_string()), "{types:?}");
        store.set_mastered("brake", &Lang::en_us(), false).unwrap();
        assert!(!store.is_mastered("brake", &Lang::en_us()).unwrap());

        // Delete cascades L2 as well as L0/L1.
        assert_eq!(store.delete_term("brake", None).unwrap(), 4);
        assert!(store.memory_points("brake", None).unwrap().is_empty());
    }

    #[test]
    fn l3_snapshot_persisted_with_expiry_and_window() {
        let store = MemoryStore::in_memory().unwrap();
        // Cold start: empty profile, zero confidence, still persisted.
        let empty = store.profile_snapshot_at(Some(30), T0).unwrap();
        assert_eq!(empty.event_count, 0);
        assert_eq!(empty.confidence, 0.0);
        assert_eq!(empty.expires_at, T0 + 7 * DAY);

        for i in 0..3 {
            store
                .record_event(&draft(
                    Action::Translate,
                    "brake",
                    &format!("k{i}"),
                    T0 + i * DAY,
                ))
                .unwrap();
        }
        store
            .record_event(&draft(Action::PlayOriginal, "brake", "p1", T0))
            .unwrap();
        // Outside the 7d window ending at T0+3d: an old event 40 days prior.
        store
            .record_event(&draft(Action::Translate, "clutch", "old", T0 - 40 * DAY))
            .unwrap();

        let snap = store.profile_snapshot_at(Some(7), T0 + 3 * DAY).unwrap();
        assert_eq!(snap.window, "7d");
        assert_eq!(snap.translate_count, 3);
        assert_eq!(snap.play_original_click, 1);
        assert_eq!(snap.recent_topics, vec!["brake".to_string()]);
        assert_eq!(snap.direction_counts.get("en-US->zh-CN"), Some(&3));
        assert_eq!(snap.top_sources[0].0, "selection");
        assert!(snap.confidence > 0.0 && snap.confidence <= 0.85);
        // Cross-day requery + >=3 translates => hard candidate (weak signal).
        assert_eq!(snap.hard_candidate_count, 1);
        assert_eq!(snap.hard_types, vec!["hard_candidate".to_string()]);

        // Mastered excludes it; recompute overwrites same window row.
        store.set_mastered("brake", &Lang::en_us(), true).unwrap();
        let snap2 = store.profile_snapshot_at(Some(7), T0 + 3 * DAY).unwrap();
        assert_eq!(snap2.hard_candidate_count, 0);
        let back = store.latest_profile_snapshot(Some(7)).unwrap().unwrap();
        assert_eq!(back.id, "profile:7d");
        assert_eq!(back.translate_count, 3);
        assert_eq!(back.hard_candidate_count, 0);
        assert!(store.latest_profile_snapshot(Some(90)).unwrap().is_none());

        let all = store.profile_snapshot_at(None, T0 + 3 * DAY).unwrap();
        assert_eq!(all.window, "all");
        assert_eq!(all.translate_count, 4);
    }
}
