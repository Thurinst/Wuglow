//! `database/memory.db` payload (BACKUP_FORMAT_SPEC §3.1/§7.2/§8).
//!
//! Snapshot via the SQLite Online Backup API (never copy the live
//! file or its -wal/-shm), integrity-checked. Two deliberate
//! tightenings over the Mac shell, per ARCHITECTURE_THREE_CLIENTS
//! §7.7 ("context_text 不进备份明文") and the spec's own §1
//! ("归档不含设备标识"): every `context_text` and `device_id` column
//! is nulled in the exported snapshot, and nulled again on import so
//! a crafted package cannot smuggle them in either. Rollback points
//! are local-only and keep the raw database for faithful restore.
//!
//! The core schema (meta/behavior_events/term_state/glossary/
//! memory_points/user_profile_snapshots, `core_schema_version` in
//! meta, mirrored into `PRAGMA user_version` in the snapshot) is not
//! yet the Mac 24-table schema v3. A Mac-flavor database is therefore
//! recognised during validation but marked not restorable by the
//! core: settings/history/markdown from a Mac backup still import
//! selectively, the database category must be skipped until the core
//! takes over the Mac schema. Rejecting is fail-closed — the core
//! never guesses at a schema it does not own.

use rusqlite::{params, Connection, DatabaseName, OptionalExtension};
use std::collections::BTreeMap;
use std::path::Path;
use wuglow_types::{CoreError, Result};

pub const CORE_SCHEMA_VERSION: i64 = 1;

/// Tables the core schema owns; all must be present for a database
/// payload to be restorable by the core.
pub const CORE_TABLES: &[&str] = &[
    "meta",
    "behavior_events",
    "term_state",
    "glossary",
    "memory_points",
    "user_profile_snapshots",
];

/// Mac schema v3 table set (LocalBackup.swift `expectedTables`), used
/// only to recognise a Mac-flavor payload.
pub const MAC_TABLES: &[&str] = &[
    "meta",
    "lexemes",
    "word_forms",
    "parts_of_speech",
    "senses",
    "word_form_relations",
    "context_instances",
    "behavior_events",
    "word_statistics",
    "word_learning_status",
    "translation_history",
    "domains",
    "glossary",
    "corrections",
    "user_preferences",
    "memory_records",
    "translation_cache",
    "term_state",
    "term_contexts",
    "memory_points",
    "user_profile_snapshots",
    "review_schedule",
    "excluded_apps",
    "client_quota",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DbFlavor {
    Core,
    Mac,
}

#[derive(Clone, Debug, Default)]
pub struct DbCounts {
    pub event_count: i64,
    pub term_count: i64,
    pub glossary_count: i64,
    pub correction_count: i64,
}

fn db_err(e: rusqlite::Error) -> CoreError {
    CoreError::internal(format!("sqlite: {e}"))
}

fn table_names(conn: &Connection) -> Result<Vec<String>> {
    let mut stmt = conn
        .prepare("SELECT name FROM sqlite_master WHERE type='table'")
        .map_err(db_err)?;
    let rows = stmt
        .query_map([], |r| r.get::<_, String>(0))
        .map_err(db_err)?
        .collect::<std::result::Result<Vec<_>, _>>()
        .map_err(db_err)?;
    Ok(rows)
}

fn columns(conn: &Connection, table: &str) -> Result<Vec<String>> {
    let mut stmt = conn
        .prepare(&format!("PRAGMA table_info({table})"))
        .map_err(db_err)?;
    let rows = stmt
        .query_map([], |r| r.get::<_, String>(1))
        .map_err(db_err)?
        .collect::<std::result::Result<Vec<_>, _>>()
        .map_err(db_err)?;
    Ok(rows)
}

fn count_if(conn: &Connection, table: &str) -> i64 {
    conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| {
        r.get::<_, i64>(0)
    })
    .unwrap_or(0)
}

pub fn integrity_check(conn: &Connection) -> Result<()> {
    let result: String = conn
        .query_row("PRAGMA integrity_check", [], |r| r.get(0))
        .map_err(db_err)?;
    if result != "ok" {
        return Err(CoreError::invalid(format!(
            "备份库完整性检查失败（{result}），整包拒绝"
        )));
    }
    Ok(())
}

pub fn user_version(conn: &Connection) -> Result<i64> {
    conn.query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(db_err)
}

/// Null every `context_text` / `device_id` column in every table.
pub fn strip_sensitive_columns(conn: &Connection) -> Result<()> {
    for table in table_names(conn)? {
        for column in columns(conn, &table)? {
            if column == "context_text" || column == "device_id" {
                conn.execute(&format!("UPDATE \"{table}\" SET \"{column}\" = NULL"), [])
                    .map_err(db_err)?;
            }
        }
    }
    Ok(())
}

/// Consistent snapshot of the live database to `dst` via the Online
/// Backup API. With `strip`, sensitive columns are nulled in the
/// snapshot (export); without, the snapshot is raw (rollback point).
/// Returns (schema_version for the manifest, counts). The snapshot's
/// `user_version` is set to the manifest schema version so the two
/// always agree (spec §3.1): Mac databases already carry 3, core
/// databases carry their `core_schema_version` meta value.
pub fn snapshot(live_path: &Path, dst: &Path, strip: bool) -> Result<(i64, DbCounts)> {
    let live = Connection::open(live_path).map_err(db_err)?;
    live.execute_batch("PRAGMA busy_timeout=5000;")
        .map_err(db_err)?;
    if dst.exists() {
        std::fs::remove_file(dst)
            .map_err(|e| CoreError::internal(format!("清理旧快照失败：{e}")))?;
    }
    live.backup(DatabaseName::Main, dst, None).map_err(db_err)?;
    drop(live);
    let snap = Connection::open(dst).map_err(db_err)?;
    if strip {
        strip_sensitive_columns(&snap)?;
    }
    let mut schema = user_version(&snap)?;
    if schema < 1 {
        schema = snap
            .query_row(
                "SELECT value FROM meta WHERE key='core_schema_version'",
                [],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(db_err)?
            .and_then(|v| v.parse::<i64>().ok())
            .unwrap_or(CORE_SCHEMA_VERSION);
        snap.execute_batch(&format!("PRAGMA user_version={schema};"))
            .map_err(db_err)?;
    }
    integrity_check(&snap)?;
    let tables = table_names(&snap)?;
    let counts = DbCounts {
        event_count: count_if(&snap, "behavior_events"),
        term_count: if tables.iter().any(|t| t == "word_forms") {
            count_if(&snap, "word_forms")
        } else {
            count_if(&snap, "term_state")
        },
        glossary_count: count_if(&snap, "glossary"),
        correction_count: count_if(&snap, "corrections"),
    };
    Ok((schema, counts))
}

/// Inspect a staged database payload: integrity, schema version vs
/// manifest, flavor. Unknown flavor rejects the whole package; Mac
/// flavor is reported so the caller can force-skip the category.
pub fn inspect(path: &Path, manifest_schema: i64) -> Result<(DbFlavor, DbCounts)> {
    let conn = Connection::open(path).map_err(db_err)?;
    integrity_check(&conn)?;
    let version = user_version(&conn)?;
    if version != manifest_schema {
        return Err(CoreError::invalid(format!(
            "库 schema v{version} 与 manifest v{manifest_schema} 不一致，整包拒绝"
        )));
    }
    let tables = table_names(&conn)?;
    let has = |t: &str| tables.iter().any(|x| x == t);
    // Core behavior_events carries surface/lemma; Mac's does not.
    let event_cols = if has("behavior_events") {
        columns(&conn, "behavior_events")?
    } else {
        Vec::new()
    };
    let core_shape = CORE_TABLES.iter().all(|t| has(t))
        && event_cols.iter().any(|c| c == "lemma")
        && event_cols.iter().any(|c| c == "surface");
    let counts = DbCounts {
        event_count: count_if(&conn, "behavior_events"),
        term_count: if has("word_forms") {
            count_if(&conn, "word_forms")
        } else {
            count_if(&conn, "term_state")
        },
        glossary_count: count_if(&conn, "glossary"),
        correction_count: count_if(&conn, "corrections"),
    };
    if core_shape {
        if manifest_schema > CORE_SCHEMA_VERSION {
            return Err(CoreError::invalid(format!(
                "备份 schema v{manifest_schema} 高于本机 v{CORE_SCHEMA_VERSION}，请先升级 App"
            )));
        }
        return Ok((DbFlavor::Core, counts));
    }
    if MAC_TABLES.iter().all(|t| has(t)) {
        return Ok((DbFlavor::Mac, counts));
    }
    let missing: Vec<&str> = CORE_TABLES.iter().filter(|t| !has(t)).copied().collect();
    Err(CoreError::invalid(format!(
        "备份库缺表 {}，整包拒绝",
        missing.join("、")
    )))
}

/// Merge a core-flavor source database into a working copy of the
/// local database, single transaction, append-only and idempotent
/// (spec §7.1/§7.2 adapted to the core tables):
/// - behavior_events: INSERT OR IGNORE on id/request_id, sensitive
///   columns forced NULL;
/// - glossary: (term, domain) conflict, newer updated_at wins;
/// - memory_points: same id, rejected > pending > other status wins;
///   a pending candidate whose (term_id, type) already pends locally
///   under another id is skipped (never resurrect/duplicate);
/// - meta: memory_version/glossary_version max+1 (cache invalidation),
///   other keys local-first fill-missing;
/// - term_state / user_profile_snapshots are derived: not imported,
///   caller rebuilds L1/L2 from L0 after the merge.
/// Returns per-table added counts for the report.
pub fn merge_core_database(source_path: &Path, into_path: &Path) -> Result<BTreeMap<String, i64>> {
    let src = Connection::open(source_path).map_err(db_err)?;
    let mut dst = Connection::open(into_path).map_err(db_err)?;
    let mut added: BTreeMap<String, i64> = BTreeMap::new();
    let tx = dst.transaction().map_err(db_err)?;

    // behavior_events
    {
        let mut stmt = src
            .prepare(
                "SELECT id,request_id,action,entry,source,category,surface,lemma,
                        source_lang,target_lang,translation_text,engine,app_context,
                        occurred_at,recorded_at FROM behavior_events",
            )
            .map_err(db_err)?;
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                    r.get::<_, String>(6)?,
                    r.get::<_, String>(7)?,
                    r.get::<_, Option<String>>(8)?,
                    r.get::<_, Option<String>>(9)?,
                    r.get::<_, Option<String>>(10)?,
                    r.get::<_, Option<String>>(11)?,
                    r.get::<_, Option<String>>(12)?,
                    r.get::<_, i64>(13)?,
                    r.get::<_, i64>(14)?,
                ))
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        drop(stmt);
        let mut n = 0i64;
        for row in rows {
            n += tx
                .execute(
                    "INSERT OR IGNORE INTO behavior_events
                     (id,request_id,action,entry,source,category,surface,lemma,source_lang,
                      target_lang,translation_text,engine,app_context,context_text,device_id,
                      occurred_at,recorded_at)
                     VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,NULL,NULL,?14,?15)",
                    params![
                        row.0, row.1, row.2, row.3, row.4, row.5, row.6, row.7, row.8, row.9,
                        row.10, row.11, row.12, row.13, row.14
                    ],
                )
                .map_err(db_err)? as i64;
        }
        if n > 0 {
            added.insert("behavior_events".into(), n);
        }
    }

    // glossary
    {
        let mut stmt = src
            .prepare(
                "SELECT id,term,translation,domain,priority,created_at,updated_at FROM glossary",
            )
            .map_err(db_err)?;
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                    r.get::<_, i64>(5)?,
                    r.get::<_, i64>(6)?,
                ))
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        drop(stmt);
        let mut n = 0i64;
        for (id, term, translation, domain, priority, created, updated) in rows {
            let local: Option<(String, i64)> = tx
                .query_row(
                    "SELECT id,updated_at FROM glossary WHERE term=?1 AND domain=?2",
                    params![term, domain],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()
                .map_err(db_err)?;
            match local {
                Some((local_id, local_updated)) => {
                    if updated > local_updated {
                        tx.execute(
                            "UPDATE glossary SET translation=?1,priority=?2,updated_at=?3 WHERE id=?4",
                            params![translation, priority, updated, local_id],
                        )
                        .map_err(db_err)?;
                    }
                }
                None => {
                    n += tx
                        .execute(
                            "INSERT OR IGNORE INTO glossary
                             (id,term,translation,domain,priority,created_at,updated_at)
                             VALUES (?1,?2,?3,?4,?5,?6,?7)",
                            params![id, term, translation, domain, priority, created, updated],
                        )
                        .map_err(db_err)? as i64;
                }
            }
        }
        if n > 0 {
            added.insert("glossary".into(), n);
        }
    }

    // memory_points (generic column copy; status-rank conflict rule)
    {
        let cols = columns(&tx, "memory_points")?;
        let src_cols = columns(&src, "memory_points")?;
        let shared: Vec<String> = cols
            .iter()
            .filter(|c| src_cols.contains(c))
            .cloned()
            .collect();
        let rank = |status: &str| match status {
            "rejected" => 3,
            "pending" => 2,
            _ => 1,
        };
        let mut stmt = src
            .prepare(&format!(
                "SELECT {} FROM memory_points",
                shared
                    .iter()
                    .map(|c| format!("\"{c}\""))
                    .collect::<Vec<_>>()
                    .join(",")
            ))
            .map_err(db_err)?;
        let col_count = shared.len();
        let rows = stmt
            .query_map([], |r| {
                (0..col_count)
                    .map(|i| r.get::<_, rusqlite::types::Value>(i))
                    .collect::<std::result::Result<Vec<_>, _>>()
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        drop(stmt);
        let idx = |name: &str| shared.iter().position(|c| c == name);
        let text = |row: &[rusqlite::types::Value], name: &str| -> String {
            idx(name)
                .and_then(|i| match &row[i] {
                    rusqlite::types::Value::Text(s) => Some(s.clone()),
                    _ => None,
                })
                .unwrap_or_default()
        };
        let mut n = 0i64;
        for row in rows {
            let memory_id = text(&row, "memory_id");
            let status = text(&row, "status");
            let local_status: Option<String> = tx
                .query_row(
                    "SELECT status FROM memory_points WHERE memory_id=?1",
                    params![memory_id],
                    |r| r.get(0),
                )
                .optional()
                .map_err(db_err)?;
            match local_status {
                Some(local) => {
                    if rank(&status) > rank(&local) {
                        tx.execute(
                            "UPDATE memory_points SET status=?1 WHERE memory_id=?2",
                            params![status, memory_id],
                        )
                        .map_err(db_err)?;
                    }
                }
                None => {
                    if status == "pending" {
                        let pending_exists: bool = tx
                            .query_row(
                                "SELECT EXISTS(SELECT 1 FROM memory_points
                                 WHERE term_id=?1 AND type=?2 AND status='pending')",
                                params![text(&row, "term_id"), text(&row, "type")],
                                |r| r.get(0),
                            )
                            .map_err(db_err)?;
                        if pending_exists {
                            continue;
                        }
                    }
                    let marks = (1..=shared.len())
                        .map(|i| format!("?{i}"))
                        .collect::<Vec<_>>()
                        .join(",");
                    n += tx
                        .execute(
                            &format!(
                                "INSERT OR IGNORE INTO memory_points ({}) VALUES ({marks})",
                                shared
                                    .iter()
                                    .map(|c| format!("\"{c}\""))
                                    .collect::<Vec<_>>()
                                    .join(",")
                            ),
                            rusqlite::params_from_iter(row.iter()),
                        )
                        .map_err(db_err)? as i64;
                }
            }
        }
        if n > 0 {
            added.insert("memory_points".into(), n);
        }
    }

    // meta
    {
        let mut stmt = src.prepare("SELECT key,value FROM meta").map_err(db_err)?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        drop(stmt);
        for (key, value) in rows {
            if key == "memory_version" || key == "glossary_version" {
                let local: i64 = tx
                    .query_row("SELECT value FROM meta WHERE key=?1", params![key], |r| {
                        r.get::<_, String>(0)
                    })
                    .optional()
                    .map_err(db_err)?
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(0);
                let merged = local.max(value.parse().unwrap_or(0)) + 1;
                tx.execute(
                    "INSERT INTO meta(key,value) VALUES(?1,?2)
                     ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                    params![key, merged.to_string()],
                )
                .map_err(db_err)?;
            } else {
                tx.execute(
                    "INSERT OR IGNORE INTO meta(key,value) VALUES(?1,?2)",
                    params![key, value],
                )
                .map_err(db_err)?;
            }
        }
    }

    tx.commit().map_err(db_err)?;
    Ok(added)
}
