//! .md memory layer export (MEMORY_V2 §26), mirroring the Mac shell's
//! `MemoryMarkdown.swift`: the database is the only ledger, MEMORY.md /
//! STYLE.md / PROFILE.md are derived summaries a human (or another agent)
//! can read; editing them never writes back.
//!
//! Content comes only from L0/L1/L2 queries and the glossary (plus
//! corrections/domains/user_preferences when those Mac-schema tables are
//! present in a shared db — absent tables render the same honest empty
//! state, nothing is invented). Inferences are labelled weak signals.
//! Retrieval switch off → explanation files only, no term data.
//! Dates are UTC (core has no timezone; Mac renders local time).

use rusqlite::params;
use std::path::{Path, PathBuf};
use wuglow_types::{now_unix_secs, Result};

use crate::{db_err, MemoryStore};

#[derive(Clone, Debug)]
pub struct MarkdownFiles {
    pub memory: String,
    pub style: String,
    pub profile: String,
}

impl MarkdownFiles {
    /// (filename, content) in fixed write order, same as Mac.
    pub fn named(&self) -> [(&'static str, &str); 3] {
        [
            ("MEMORY.md", &self.memory),
            ("STYLE.md", &self.style),
            ("PROFILE.md", &self.profile),
        ]
    }
}

const DAY: i64 = 86_400;

fn escape(text: &str) -> String {
    text.replace('|', "\\|").replace('\n', " ").trim().to_string()
}

/// UTC `yyyy-MM-dd HH:mm` (or day only) from unix seconds, no chrono dep.
fn date_string(unix: i64, day_only: bool) -> String {
    let days = unix.div_euclid(DAY);
    let secs = unix.rem_euclid(DAY);
    // Civil-from-days (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    if day_only {
        format!("{y:04}-{m:02}-{d:02}")
    } else {
        format!("{y:04}-{m:02}-{d:02} {:02}:{:02}", secs / 3600, (secs % 3600) / 60)
    }
}

struct TermRow {
    lemma: String,
    lang: String,
    count: i64,
    play_original: i64,
    play_translation: i64,
    distinct_days: i64,
    last_seen_at: i64,
}

fn term_section(title: &str, rows: &[TermRow], empty: &str, count_label: &str) -> String {
    let mut md = format!("## {title}\n\n");
    if rows.is_empty() {
        return md + empty + "\n\n";
    }
    md += &format!(
        "| 词条 | 语言 | {count_label} | 原文点击 | 译文点击 | 独立天 | 最近 |\n|---|---|---|---|---|---|---|\n"
    );
    for r in rows {
        md += &format!(
            "| {} | {} | {} | {} | {} | {} | {} |\n",
            escape(&r.lemma),
            escape(&r.lang),
            r.count,
            r.play_original,
            r.play_translation,
            r.distinct_days,
            date_string(r.last_seen_at, true)
        );
    }
    md + "\n"
}

impl MemoryStore {
    /// Render the three files. `retrieval_enabled=false` mirrors the Mac
    /// privacy switch: explanation only, no term data exported.
    pub fn render_markdown(&self, retrieval_enabled: bool) -> Result<MarkdownFiles> {
        self.render_markdown_at(now_unix_secs(), retrieval_enabled)
    }

    pub fn render_markdown_at(&self, now: i64, retrieval_enabled: bool) -> Result<MarkdownFiles> {
        let stamp = date_string(now, false);
        if !retrieval_enabled {
            let note = format!(
                "# 无感翻译记忆\n\n> 生成于 {stamp}（UTC）。记忆检索已关闭，本文件不导出任何词条数据。\n> 在记忆面板打开「允许检索记忆」后重新导出即可。\n"
            );
            return Ok(MarkdownFiles {
                memory: note.clone(),
                style: note.clone(),
                profile: note,
            });
        }
        Ok(MarkdownFiles {
            memory: self.render_memory_md(now, &stamp)?,
            style: self.render_style_md(&stamp)?,
            profile: self.render_profile_md(now, &stamp)?,
        })
    }

    /// Write the three files into `dir` (created if needed), atomically
    /// via temp file + rename. Returns written paths in fixed order.
    pub fn write_markdown(&self, dir: &Path, retrieval_enabled: bool) -> Result<Vec<PathBuf>> {
        let files = self.render_markdown(retrieval_enabled)?;
        std::fs::create_dir_all(dir)
            .map_err(|e| wuglow_types::CoreError::internal(format!("mkdir: {e}")))?;
        let mut paths = Vec::new();
        for (name, content) in files.named() {
            let path = dir.join(name);
            let tmp = dir.join(format!(".{name}.tmp"));
            std::fs::write(&tmp, content)
                .map_err(|e| wuglow_types::CoreError::internal(format!("write {name}: {e}")))?;
            std::fs::rename(&tmp, &path)
                .map_err(|e| wuglow_types::CoreError::internal(format!("rename {name}: {e}")))?;
            paths.push(path);
        }
        Ok(paths)
    }

    fn term_rows(&self, sql: &str, args: &[&dyn rusqlite::ToSql]) -> Result<Vec<TermRow>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(sql).map_err(db_err)?;
        let rows = stmt
            .query_map(args, |r| {
                Ok(TermRow {
                    lemma: r.get(0)?,
                    lang: r.get(1)?,
                    count: r.get(2)?,
                    play_original: r.get(3)?,
                    play_translation: r.get(4)?,
                    distinct_days: r.get(5)?,
                    last_seen_at: r.get(6)?,
                })
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        Ok(rows)
    }

    fn render_memory_md(&self, now: i64, stamp: &str) -> Result<String> {
        let month = self.stats(now - 30 * DAY, now)?;
        let term_count: i64 = {
            let conn = self.conn.lock().unwrap();
            conn.query_row("SELECT COUNT(*) FROM term_state", [], |r| r.get(0))
                .map_err(db_err)?
        };
        // High frequency, last 7 days, counted from L0 translate events.
        let high = self.term_rows(
            "SELECT e.lemma, COALESCE(e.source_lang,''), COUNT(*),
                    COALESCE(t.play_original_click,0), COALESCE(t.play_translation_click,0),
                    COALESCE(t.distinct_days,0), MAX(e.occurred_at)
             FROM behavior_events e
             LEFT JOIN term_state t ON t.lemma=e.lemma AND t.lang=COALESCE(e.source_lang,'')
             WHERE e.action='translate' AND e.lemma<>'' AND e.occurred_at>=?1
             GROUP BY e.lemma, COALESCE(e.source_lang,'')
             ORDER BY COUNT(*) DESC, MAX(e.occurred_at) DESC LIMIT 20",
            params![now - 7 * DAY],
        )?;
        // Hard candidates: active L2 weak-signal points (never a judgement).
        let hard = self.term_rows(
            "SELECT t.lemma, t.lang, t.translate_count, t.play_original_click,
                    t.play_translation_click, t.distinct_days, t.last_seen_at
             FROM term_state t
             WHERE EXISTS (SELECT 1 FROM memory_points mp
                           WHERE mp.lemma=t.lemma AND mp.lang=t.lang
                             AND mp.status='active'
                             AND mp.type IN ('cross_day_requery','repeat_query','review_fail'))
             ORDER BY t.distinct_days DESC, t.translate_count DESC LIMIT 20",
            params![],
        )?;
        let favorites = self.term_rows(
            "SELECT lemma, lang, translate_count, play_original_click,
                    play_translation_click, distinct_days, last_seen_at
             FROM term_state WHERE save_count>0
             ORDER BY last_seen_at DESC LIMIT 20",
            params![],
        )?;
        let recent = self.term_rows(
            "SELECT lemma, lang, translate_count, play_original_click,
                    play_translation_click, distinct_days, last_seen_at
             FROM term_state ORDER BY last_seen_at DESC LIMIT 20",
            params![],
        )?;

        let mut md = format!(
            "# MEMORY.md — 翻译记忆\n\n> 无感翻译自动生成于 {stamp}（UTC）。数据库为唯一底账，本文件为派生摘要，\n> 手工修改不会回写。标签与分数为弱信号候选，不代表能力判定。\n\n## 概览（近 30 天）\n\n- 事件 {} 条，翻译 {} 次\n- 词条 {term_count} 个，难记候选 {} 个\n- 原文朗读点击 {} 次，译文朗读点击 {} 次\n\n",
            month.total_events,
            month.translate_count,
            hard.len(),
            month.play_original_click,
            month.play_translation_click,
        );
        md += &term_section(
            "近期高发（近 7 天）",
            &high,
            "近 7 天暂无翻译记录。用划词/双击/截图翻译后，这里会自动积累。",
            "近7天翻译",
        );
        md += &term_section(
            "难记候选（弱信号）",
            &hard,
            "暂无难记候选。跨天反复查询的词会出现在这里，仅作提醒、非判定。",
            "累计翻译",
        );
        md += &term_section("收藏", &favorites, "暂无收藏词条。", "累计翻译");
        md += &term_section("最近查过", &recent, "暂无词条记录。", "累计翻译");
        Ok(md)
    }

    fn table_exists(&self, table: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?1",
                params![table],
                |r| r.get(0),
            )
            .map_err(db_err)?;
        Ok(n > 0)
    }

    /// Rows of a Mac-schema table that the core schema does not create
    /// (corrections/domains/user_preferences): empty when absent.
    fn optional_rows(&self, table: &str, sql: &str, cols: usize) -> Result<Vec<Vec<String>>> {
        if !self.table_exists(table)? {
            return Ok(Vec::new());
        }
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(sql).map_err(db_err)?;
        let rows = stmt
            .query_map([], |r| {
                let mut row = Vec::with_capacity(cols);
                for i in 0..cols {
                    row.push(r.get::<_, Option<String>>(i)?.unwrap_or_default());
                }
                Ok(row)
            })
            .map_err(db_err)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(db_err)?;
        Ok(rows)
    }

    fn render_style_md(&self, stamp: &str) -> Result<String> {
        let glossary = self.glossary_entries()?;
        let corrections = self.optional_rows(
            "corrections",
            "SELECT original, wrong_translation, correct_translation, context
             FROM corrections ORDER BY created_at DESC LIMIT 50",
            4,
        )?;
        let prefs = self.optional_rows(
            "user_preferences",
            "SELECT key, value, source FROM user_preferences
             WHERE key NOT IN ('memory_collect_enabled', 'memory_retrieval_enabled')
             ORDER BY key",
            3,
        )?;

        let mut md = format!(
            "# STYLE.md — 翻译品味\n\n> 无感翻译自动生成于 {stamp}（UTC）。记录术语偏好与纠错，是翻译的默认判断。\n> 数据库为底账，本文件为派生摘要。\n\n## 术语偏好\n\n"
        );
        if glossary.is_empty() {
            md += "暂无术语偏好。确认过的译法（如 regression 在汽车测试领域译「回归测试」）会记到这里，并带适用领域，不全局覆盖其他领域。\n\n";
        } else {
            md += "| 术语 | 译法 | 领域 |\n|---|---|---|\n";
            for g in &glossary {
                md += &format!(
                    "| {} | {} | {} |\n",
                    escape(&g.term),
                    escape(&g.translation),
                    escape(&g.domain)
                );
            }
            md += "\n";
        }
        md += "## 纠错记录\n\n";
        if corrections.is_empty() {
            md += "暂无纠错记录。\n\n";
        } else {
            for row in &corrections {
                md += &format!("- {}：", escape(&row[0]));
                if !row[1].is_empty() {
                    md += &format!("~~{}~~ → ", escape(&row[1]));
                }
                md += &escape(&row[2]);
                if !row[3].is_empty() {
                    md += &format!("（{}）", escape(&row[3]));
                }
                md += "\n";
            }
            md += "\n";
        }
        md += "## 显式偏好\n\n";
        if prefs.is_empty() {
            md += "暂无显式偏好设置。\n\n";
        } else {
            for row in &prefs {
                md += &format!("- {} = {}（来源 {}）\n", row[0], row[1], row[2]);
            }
            md += "\n";
        }
        md += "## 风格推断\n\n尚无足够证据推断直译/意译、正式/口语等风格偏好，不做猜测；\n从纠正与采用行为中提炼时将标注置信度。\n";
        Ok(md)
    }

    fn render_profile_md(&self, now: i64, stamp: &str) -> Result<String> {
        let domains = self.optional_rows(
            "domains",
            "SELECT name FROM domains WHERE enabled = 1 ORDER BY name",
            1,
        )?;
        let mut md = format!(
            "# PROFILE.md — 领域与画像\n\n> 无感翻译自动生成于 {stamp}（UTC）。画像带时间窗口与置信度，不永久固化；\n> 数据库为底账，本文件为派生摘要。\n\n## 领域\n\n"
        );
        if domains.is_empty() {
            md += "尚未设置领域。选择行业/职业方向（如汽车座舱）后，术语与记忆按领域隔离。\n\n";
        } else {
            for row in &domains {
                md += &format!("- {}\n", escape(&row[0]));
            }
            md += "\n";
        }
        md += "## 使用画像（弱信号）\n\n| 窗口 | 翻译 | 原文点击 | 译文点击 | 事件 |\n|---|---|---|---|---|\n";
        for (label, days) in [("近7天", 7), ("近30天", 30), ("近90天", 90)] {
            let s = self.stats(now - days * DAY, now)?;
            md += &format!(
                "| {label} | {} | {} | {} | {} |\n",
                s.translate_count, s.play_original_click, s.play_translation_click, s.total_events
            );
        }
        // Language directions + entries, last 30 days, from L0.
        let (directions, sources) = {
            let conn = self.conn.lock().unwrap();
            let mut stmt = conn
                .prepare(
                    "SELECT COALESCE(source_lang,'?') || '->' || COALESCE(target_lang,'?'), COUNT(*)
                     FROM behavior_events
                     WHERE action='translate' AND occurred_at>=?1
                     GROUP BY 1 ORDER BY COUNT(*) DESC LIMIT 10",
                )
                .map_err(db_err)?;
            let directions = stmt
                .query_map(params![now - 30 * DAY], |r| {
                    Ok(format!("{} {} 次", r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
                })
                .map_err(db_err)?
                .collect::<std::result::Result<Vec<_>, _>>()
                .map_err(db_err)?;
            let mut stmt = conn
                .prepare(
                    "SELECT entry, COUNT(*) FROM behavior_events
                     WHERE occurred_at>=?1 GROUP BY entry ORDER BY COUNT(*) DESC LIMIT 10",
                )
                .map_err(db_err)?;
            let sources = stmt
                .query_map(params![now - 30 * DAY], |r| {
                    Ok(format!("{} {} 次", r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
                })
                .map_err(db_err)?
                .collect::<std::result::Result<Vec<_>, _>>()
                .map_err(db_err)?;
            (directions, sources)
        };
        md += &format!(
            "\n- 语言方向（近30天）：{}\n- 常用入口（近30天）：{}\n\n",
            if directions.is_empty() { "暂无数据".into() } else { directions.join("、") },
            if sources.is_empty() { "暂无数据".into() } else { sources.join("、") },
        );
        md += "## 语言水平\n\n尚无足够证据判定语言水平，不做推断。结合难记词、复习结果\n与用户自评逐步形成时将标注证据与置信度。\n";
        Ok(md)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wuglow_types::{Action, ClientSource, EngineId, Entry, EventDraft, Lang};

    const T0: i64 = 1_735_689_600; // 2025-01-01T00:00:00Z

    fn draft(action: Action, surface: &str, key: &str, occurred_at: i64) -> EventDraft {
        let mut d = EventDraft::new(action, Entry::Selection, ClientSource::Macos, surface);
        d.idempotency_key = key.into();
        d.source_lang = Some(Lang::en_us());
        d.target_lang = Some(Lang::zh_cn());
        d.translation_text = Some("刹车".into());
        d.engine = Some(EngineId::Google);
        d.occurred_at = occurred_at;
        d.context_text = Some("secret context".into());
        d
    }

    #[test]
    fn date_string_utc() {
        assert_eq!(date_string(T0, false), "2025-01-01 00:00");
        assert_eq!(date_string(T0 + 3661, false), "2025-01-01 01:01");
        assert_eq!(date_string(0, true), "1970-01-01");
        assert_eq!(date_string(1_709_164_800, true), "2024-02-29"); // leap day
    }

    #[test]
    fn render_three_files_from_real_data_no_context_leak() {
        let store = MemoryStore::in_memory().unwrap();
        store.record_event(&draft(Action::Translate, "brake", "k1", T0)).unwrap();
        store.record_event(&draft(Action::Translate, "brake", "k2", T0 + DAY)).unwrap();
        store.record_event(&draft(Action::Save, "brake", "k3", T0 + DAY)).unwrap();
        store.upsert_glossary("regression", "回归测试", "汽车测试", 10).unwrap();

        let files = store.render_markdown_at(T0 + 2 * DAY, true).unwrap();
        assert!(files.memory.contains("# MEMORY.md"));
        assert!(files.memory.contains("brake"), "term listed: {}", files.memory);
        assert!(files.memory.contains("## 收藏"));
        assert!(files.memory.contains("难记候选（弱信号）"));
        assert!(files.style.contains("回归测试"));
        assert!(files.style.contains("暂无纠错记录"), "absent corrections table = empty state");
        assert!(files.profile.contains("en-US->zh-CN 2 次"));
        assert!(files.profile.contains("尚无足够证据判定语言水平"));
        for (_, content) in files.named() {
            assert!(!content.contains("secret context"), "context_text must not leak");
        }
    }

    #[test]
    fn retrieval_off_exports_explanation_only() {
        let store = MemoryStore::in_memory().unwrap();
        store.record_event(&draft(Action::Translate, "brake", "k1", T0)).unwrap();
        let files = store.render_markdown_at(T0, false).unwrap();
        for (_, content) in files.named() {
            assert!(content.contains("记忆检索已关闭"));
            assert!(!content.contains("brake"));
        }
    }

    #[test]
    fn empty_store_renders_empty_states_and_writes_files() {
        let store = MemoryStore::in_memory().unwrap();
        let files = store.render_markdown_at(T0, true).unwrap();
        assert!(files.memory.contains("暂无收藏词条"));
        assert!(files.style.contains("暂无术语偏好"));
        assert!(files.profile.contains("尚未设置领域"));

        let dir = std::env::temp_dir().join(format!("wuglow-md-test-{}", std::process::id()));
        let paths = store.write_markdown(&dir, true).unwrap();
        assert_eq!(paths.len(), 3);
        for p in &paths {
            assert!(p.exists(), "{p:?}");
            assert!(!std::fs::read_to_string(p).unwrap().is_empty());
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
