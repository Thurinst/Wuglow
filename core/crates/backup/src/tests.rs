use super::*;
use std::path::PathBuf;
use wuglow_memory::MemoryStore;
use wuglow_types::{Action, ClientSource, Entry, EventDraft, Lang};

struct Fixture {
    root: PathBuf,
    service: BackupService,
}

impl Fixture {
    fn new(name: &str) -> Self {
        let root = std::env::temp_dir().join(format!("wuglow-backup-test-{name}-{}", uuid_v7()));
        let data_dir = root.join("TranslationMemory");
        std::fs::create_dir_all(&data_dir).unwrap();
        let service = BackupService::new(
            BackupPaths {
                data_dir,
                history_path: root.join("history.json"),
            },
            "2.3.0",
            "Windows",
        );
        Self { root, service }
    }

    fn seed_event(&self, surface: &str, key: &str, context: Option<&str>) {
        let store = MemoryStore::open(&self.service.paths.database_path()).unwrap();
        let mut draft = EventDraft::new(
            Action::Translate,
            Entry::Selection,
            ClientSource::Windows,
            surface,
        );
        draft.idempotency_key = key.into();
        draft.source_lang = Some(Lang::en_us());
        draft.target_lang = Some(Lang::zh_cn());
        draft.translation_text = Some("制动".into());
        draft.context_text = context.map(|c| c.to_string());
        draft.device_id = Some(wuglow_types::DeviceId::new("device-secret-id"));
        store.record_event(&draft).unwrap();
    }

    fn seed_history(&self, records: &[HistoryRecord]) {
        std::fs::write(
            &self.service.paths.history_path,
            serde_json::to_vec(records).unwrap(),
        )
        .unwrap();
    }

    fn history(&self) -> Vec<HistoryRecord> {
        decode_history(&std::fs::read(&self.service.paths.history_path).unwrap()).unwrap()
    }

    fn event_count(&self) -> i64 {
        let store = MemoryStore::open(&self.service.paths.database_path()).unwrap();
        store.stats(0, i64::MAX).unwrap().total_events
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn history_record(source: &str, date: f64, favorite: bool) -> HistoryRecord {
    HistoryRecord {
        id: uuid_v7().to_uppercase(),
        source: source.into(),
        translation: format!("译:{source}"),
        engine: "googleFree".into(),
        date,
        favorite,
        source_lang: "en".into(),
        target_lang: "zh".into(),
        count: 1,
    }
}

fn settings_with_engine(engine: &str) -> SettingsMap {
    let mut map = SettingsMap::new();
    map.insert("engine".into(), SettingValue::string(engine));
    map.insert("autoDetect".into(), SettingValue::bool(true));
    map
}

fn export_options(settings: SettingsMap) -> ExportOptions {
    ExportOptions {
        settings,
        markdown: Some(vec![
            ("MEMORY.md".into(), "# MEMORY\n".into()),
            ("STYLE.md".into(), "# STYLE\n".into()),
            ("PROFILE.md".into(), "# PROFILE\n".into()),
        ]),
        created_at: Some(1_800_000_000),
        ..ExportOptions::default()
    }
}

fn context(settings: SettingsMap) -> ImportContext {
    ImportContext {
        current_settings: settings,
        configured_secrets: BTreeSet::new(),
    }
}

/// Rebuild an archive from modified entries with correct manifest
/// hashes/sums, the way a crafted-but-self-consistent package would.
fn repackage(entries: &[zip::Entry]) -> Vec<u8> {
    let manifest_entry = entries.iter().find(|e| e.path == "manifest.json").unwrap();
    let mut manifest: Value = serde_json::from_slice(&manifest_entry.data).unwrap();
    let payloads: Vec<&zip::Entry> = entries
        .iter()
        .filter(|e| e.path != "manifest.json" && e.path != "SHA256SUMS")
        .collect();
    manifest["files"] = Value::Array(
        payloads
            .iter()
            .map(|e| json!({"path": e.path, "size": e.data.len(), "sha256": sha256_hex(&e.data)}))
            .collect(),
    );
    let manifest_data = json_bytes(&manifest).unwrap();
    let mut sums: Vec<(String, Vec<u8>)> = vec![("manifest.json".into(), manifest_data.clone())];
    sums.extend(payloads.iter().map(|e| (e.path.clone(), e.data.clone())));
    sums.sort_by(|a, b| a.0.cmp(&b.0));
    let sums_text = sums
        .iter()
        .map(|(p, d)| format!("{}  {p}", sha256_hex(d)))
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    let mut out = vec![
        zip::Entry {
            path: "manifest.json".into(),
            data: manifest_data,
        },
        zip::Entry {
            path: "SHA256SUMS".into(),
            data: sums_text.into_bytes(),
        },
    ];
    out.extend(payloads.into_iter().cloned());
    zip::write(&out)
}

#[test]
fn export_format_and_no_secrets_or_context() {
    let fx = Fixture::new("export");
    fx.seed_event("brake", "k1", Some("top secret context sentence"));
    fx.seed_history(&[history_record("brake", 100.0, true)]);
    let mut settings = settings_with_engine("openAI");
    settings.insert("apiKey".into(), SettingValue::string("sk-plaintext-secret"));
    let dest = fx.root.join("Wuglow-Backup-test.zip");
    let report = fx.service.export(&dest, &export_options(settings)).unwrap();
    assert!(report.text().contains("不含 API Key"));
    assert!(report.text().contains("明文残留"));

    let bytes = std::fs::read(&dest).unwrap();
    let text = String::from_utf8_lossy(&bytes);
    assert!(
        !text.contains("sk-plaintext-secret"),
        "secret must not be exported"
    );
    assert!(
        !text.contains("top secret context"),
        "context_text must be excluded"
    );
    assert!(
        !text.contains("device-secret-id"),
        "device_id must be excluded"
    );

    let entries = zip::read(&bytes).unwrap();
    let paths: Vec<&str> = entries.iter().map(|e| e.path.as_str()).collect();
    assert_eq!(
        paths,
        vec![
            "manifest.json",
            "SHA256SUMS",
            "database/memory.db",
            "history/history.json",
            "markdown/MEMORY.md",
            "markdown/PROFILE.md",
            "markdown/STYLE.md",
            "settings/settings.json",
        ]
    );
    let manifest: Value = serde_json::from_slice(&entries[0].data).unwrap();
    assert_eq!(manifest["format"], "wuglow-backup");
    assert_eq!(manifest["backup_format_version"], 1);
    assert_eq!(manifest["schema_version"], 1);
    assert_eq!(manifest["encryption"]["type"], "none");
    assert_eq!(manifest["contents"]["database"]["event_count"], 1);
    assert_eq!(manifest["contents"]["history"]["favorite_count"], 1);
    assert_eq!(
        manifest["excluded"],
        json!(["api_keys", "tts_cache", "system_permissions"])
    );
    assert_eq!(manifest["app"]["platform"], "Windows");
    // SHA256SUMS covers manifest too, GNU two-space format.
    let sums = String::from_utf8(entries[1].data.clone()).unwrap();
    assert!(sums.contains(&format!("{}  manifest.json", sha256_hex(&entries[0].data))));

    // Live database still has its context (only the snapshot is stripped).
    let conn = rusqlite::Connection::open(fx.service.paths.database_path()).unwrap();
    let ctx: Option<String> = conn
        .query_row("SELECT context_text FROM behavior_events", [], |r| r.get(0))
        .unwrap();
    assert_eq!(ctx.as_deref(), Some("top secret context sentence"));
}

#[test]
fn replace_import_restores_everything() {
    let src = Fixture::new("replace-src");
    src.seed_event("brake", "k1", Some("ctx"));
    src.seed_history(&[history_record("brake", 100.0, true)]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("openAI")))
        .unwrap();

    let dst = Fixture::new("replace-dst");
    dst.seed_event("clutch", "other", None);
    dst.seed_history(&[history_record("clutch", 50.0, false)]);
    let preview = dst.service.validate(&dest).unwrap();
    assert_eq!(preview.db_counts.event_count, 1);
    assert!(preview.database_restorable());
    let outcome = dst
        .service
        .perform_import(&preview, &Plan::replace_all(), &context(SettingsMap::new()))
        .unwrap();
    dst.service.cleanup_preview(&preview);
    assert_eq!(dst.event_count(), 1);
    assert_eq!(dst.history().len(), 1);
    assert_eq!(dst.history()[0].source, "brake");
    assert!(dst.history()[0].favorite);
    let settings = outcome.settings.unwrap();
    assert_eq!(settings["engine"].as_str(), Some("openAI"));
    assert_eq!(outcome.report.needs_keys, vec!["AI API Key".to_string()]);
    assert!(outcome.report.rollback_directory.unwrap().exists());
    // Restored database carries no context_text.
    let conn = rusqlite::Connection::open(dst.service.paths.database_path()).unwrap();
    let ctx: Option<String> = conn
        .query_row("SELECT context_text FROM behavior_events", [], |r| r.get(0))
        .unwrap();
    assert!(ctx.is_none());
}

#[test]
fn merge_import_is_idempotent() {
    let src = Fixture::new("merge-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[history_record("brake", 100.0, true)]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();

    let dst = Fixture::new("merge-dst");
    dst.seed_event("clutch", "k2", None);
    dst.seed_history(&[history_record("clutch", 90.0, false)]);
    for round in 0..2 {
        let preview = dst.service.validate(&dest).unwrap();
        let outcome = dst
            .service
            .perform_import(
                &preview,
                &Plan::merge_all(),
                &context(settings_with_engine("googleFree")),
            )
            .unwrap();
        dst.service.cleanup_preview(&preview);
        if round == 1 {
            assert!(
                outcome.report.text().contains("无新增"),
                "second merge must add nothing: {}",
                outcome.report.text()
            );
        }
        // Local engine wins in merge mode.
        assert_eq!(
            outcome.settings.unwrap()["engine"].as_str(),
            Some("googleFree")
        );
    }
    assert_eq!(dst.event_count(), 2);
    assert_eq!(dst.history().len(), 2);
    assert!(
        dst.history()
            .iter()
            .find(|r| r.source == "brake")
            .unwrap()
            .favorite
    );
}

#[test]
fn selective_import_skips_categories() {
    let src = Fixture::new("selective-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[history_record("brake", 100.0, false)]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();

    let dst = Fixture::new("selective-dst");
    dst.seed_event("clutch", "k2", None);
    dst.seed_history(&[history_record("clutch", 90.0, false)]);
    let preview = dst.service.validate(&dest).unwrap();
    let plan = Plan {
        database: Strategy::Skip,
        history: Strategy::Skip,
        settings: Strategy::Replace,
        clipboard_watch_confirmed: false,
    };
    let outcome = dst
        .service
        .perform_import(&preview, &plan, &context(SettingsMap::new()))
        .unwrap();
    dst.service.cleanup_preview(&preview);
    assert_eq!(dst.event_count(), 1);
    assert_eq!(dst.history()[0].source, "clutch");
    assert_eq!(outcome.settings.unwrap()["engine"].as_str(), Some("deepL"));
    assert!(outcome.report.text().contains("database：保持不变"));
}

#[test]
fn tampered_package_rejected_zero_writes() {
    let src = Fixture::new("tamper-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[history_record("brake", 100.0, false)]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();

    // Flip a byte inside history payload without fixing hashes.
    let mut entries = zip::read(&std::fs::read(&dest).unwrap()).unwrap();
    let hist = entries
        .iter_mut()
        .find(|e| e.path == "history/history.json")
        .unwrap();
    hist.data[2] ^= 0xFF;
    let tampered = src.root.join("tampered.zip");
    std::fs::write(&tampered, zip::write(&entries)).unwrap();

    let dst = Fixture::new("tamper-dst");
    dst.seed_event("clutch", "k2", None);
    assert!(dst.service.validate(&tampered).is_err());
    assert_eq!(dst.event_count(), 1);
}

#[test]
fn secret_in_settings_and_future_format_rejected() {
    let src = Fixture::new("crafted-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();
    let entries = zip::read(&std::fs::read(&dest).unwrap()).unwrap();

    // Self-consistent hashes but a secret key in settings: reject.
    let mut crafted = entries.clone();
    let settings = crafted
        .iter_mut()
        .find(|e| e.path == "settings/settings.json")
        .unwrap();
    settings.data = br#"{"apiKey":{"type":"string","value":"sk-x"}}"#.to_vec();
    let path = src.root.join("secret.zip");
    std::fs::write(&path, repackage(&crafted)).unwrap();
    assert!(src.service.validate(&path).is_err());

    // Future format version: reject with upgrade hint.
    let mut crafted = entries.clone();
    let manifest_entry = crafted
        .iter_mut()
        .find(|e| e.path == "manifest.json")
        .unwrap();
    let mut manifest: Value = serde_json::from_slice(&manifest_entry.data).unwrap();
    manifest["backup_format_version"] = json!(2);
    manifest_entry.data = json_bytes(&manifest).unwrap();
    let path = src.root.join("future.zip");
    std::fs::write(&path, repackage(&crafted)).unwrap();
    let err = src.service.validate(&path).unwrap_err();
    assert!(err.message.contains("升级"), "{}", err.message);
}

#[test]
fn unknown_file_ignored_with_warning() {
    let src = Fixture::new("unknown-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();
    let mut entries = zip::read(&std::fs::read(&dest).unwrap()).unwrap();
    entries.push(zip::Entry {
        path: "future/extra.json".into(),
        data: b"{}".to_vec(),
    });
    // Unknown file listed in manifest files + sums (forward compat).
    let path = src.root.join("unknown.zip");
    std::fs::write(&path, repackage(&entries)).unwrap();
    let preview = src.service.validate(&path).unwrap();
    src.service.cleanup_preview(&preview);
}

#[test]
fn rollback_point_restores_pre_import_state() {
    let src = Fixture::new("rollback-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[history_record("brake", 100.0, false)]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();

    let dst = Fixture::new("rollback-dst");
    dst.seed_event("clutch", "k2", Some("local ctx"));
    dst.seed_history(&[history_record("clutch", 90.0, false)]);
    let preview = dst.service.validate(&dest).unwrap();
    let outcome = dst
        .service
        .perform_import(&preview, &Plan::replace_all(), &context(SettingsMap::new()))
        .unwrap();
    dst.service.cleanup_preview(&preview);
    assert_eq!(dst.history()[0].source, "brake");

    let points = dst.service.list_rollback_points();
    assert_eq!(points.len(), 1);
    assert_eq!(
        points[0].directory,
        outcome.report.rollback_directory.unwrap()
    );
    let restored = dst
        .service
        .restore_rollback_point(&points[0], &SettingsMap::new())
        .unwrap();
    assert_eq!(dst.history()[0].source, "clutch");
    assert_eq!(dst.event_count(), 1);
    // Rollback database is raw: local context survives the round trip.
    let conn = rusqlite::Connection::open(dst.service.paths.database_path()).unwrap();
    let ctx: Option<String> = conn
        .query_row("SELECT context_text FROM behavior_events", [], |r| r.get(0))
        .unwrap();
    assert_eq!(ctx.as_deref(), Some("local ctx"));
    assert!(restored.report.rollback_directory.is_some());
    // Safety point taken before restore => two points now.
    assert_eq!(dst.service.list_rollback_points().len(), 2);
}

#[test]
fn failed_import_auto_rolls_back() {
    let src = Fixture::new("autorb-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[history_record("brake", 100.0, false)]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();

    let mut dst = Fixture::new("autorb-dst");
    dst.seed_event("clutch", "k2", None);
    // Point history_path under a regular file: rollback-point
    // creation skips the missing history, but the history swap's
    // directory creation fails after the database swap, so the
    // import must restore the rollback point.
    let blocker = dst.root.join("blocker");
    std::fs::write(&blocker, b"x").unwrap();
    dst.service.paths.history_path = blocker.join("history.json");
    let preview = dst.service.validate(&dest).unwrap();
    let err = dst
        .service
        .perform_import(&preview, &Plan::replace_all(), &context(SettingsMap::new()))
        .err()
        .expect("import must fail");
    dst.service.cleanup_preview(&preview);
    assert!(err.message.contains("已恢复导入前状态"), "{}", err.message);
    // Database is back to the pre-import single clutch event.
    let conn = rusqlite::Connection::open(dst.service.paths.database_path()).unwrap();
    let lemma: String = conn
        .query_row("SELECT lemma FROM behavior_events", [], |r| r.get(0))
        .unwrap();
    assert_eq!(lemma, "clutch");
}

#[test]
fn mac_flavor_database_recognised_but_not_restorable() {
    // Craft a Mac-flavor package: 24 tables, user_version 3, plus
    // settings/history payloads in the shared format.
    let fx = Fixture::new("mac-flavor");
    let mac_db = fx.root.join("mac-memory.db");
    {
        let conn = rusqlite::Connection::open(&mac_db).unwrap();
        for table in db::MAC_TABLES {
            conn.execute_batch(&format!("CREATE TABLE {table} (id TEXT PRIMARY KEY);"))
                .unwrap();
        }
        conn.execute_batch("PRAGMA user_version=3;").unwrap();
    }
    let history = serde_json::to_vec(&vec![history_record("brake", 100.0, true)]).unwrap();
    let settings = json_bytes(&json!({
        "engine": {"type": "string", "value": "deepL"}
    }))
    .unwrap();
    let payloads: Vec<zip::Entry> = vec![
        zip::Entry {
            path: "database/memory.db".into(),
            data: std::fs::read(&mac_db).unwrap(),
        },
        zip::Entry {
            path: "history/history.json".into(),
            data: history,
        },
        zip::Entry {
            path: "settings/settings.json".into(),
            data: settings,
        },
    ];
    let manifest = json!({
        "format": "wuglow-backup",
        "backup_format_version": 1,
        "backup_id": uuid_v7().to_uppercase(),
        "created_at": "2026-12-29T01:05:11Z",
        "app": {"name": "无感翻译", "name_en": "Wuglow",
                "bundle_id": "com.pudding.wuganfanyi",
                "version": "2.3.0", "build": "2.3.0", "platform": "macOS"},
        "schema_version": 3,
        "encryption": {"type": "none"},
        "contents": {
            "database": {"included": true, "event_count": 0, "term_count": 0,
                         "glossary_count": 0, "correction_count": 0},
            "history": {"included": true, "record_count": 1, "favorite_count": 1},
            "settings": {"included": true, "key_count": 1},
            "markdown": {"included": false}
        },
        "excluded": ["api_keys", "tts_cache", "system_permissions"],
        "files": []
    });
    let mut entries = vec![zip::Entry {
        path: "manifest.json".into(),
        data: json_bytes(&manifest).unwrap(),
    }];
    entries.extend(payloads);
    let package = fx.root.join("mac-backup.zip");
    std::fs::write(&package, repackage(&entries)).unwrap();

    let dst = Fixture::new("mac-flavor-dst");
    dst.seed_event("clutch", "k2", None);
    let preview = dst.service.validate(&package).unwrap();
    assert_eq!(preview.db_flavor, Some(DbFlavor::Mac));
    assert!(!preview.database_restorable());
    // Merge-all refuses before any write.
    assert!(dst
        .service
        .perform_import(&preview, &Plan::merge_all(), &context(SettingsMap::new()))
        .is_err());
    assert_eq!(dst.event_count(), 1);
    // Selective settings+history import works.
    let plan = Plan {
        database: Strategy::Skip,
        history: Strategy::Merge,
        settings: Strategy::Merge,
        clipboard_watch_confirmed: false,
    };
    let outcome = dst
        .service
        .perform_import(&preview, &plan, &context(SettingsMap::new()))
        .unwrap();
    dst.service.cleanup_preview(&preview);
    assert_eq!(outcome.settings.unwrap()["engine"].as_str(), Some("deepL"));
    assert_eq!(dst.history().len(), 1);
    assert_eq!(dst.event_count(), 1);
}

#[test]
fn crafted_context_in_backup_stripped_on_replace() {
    let src = Fixture::new("crafted-ctx-src");
    src.seed_event("brake", "k1", None);
    src.seed_history(&[]);
    let dest = src.root.join("backup.zip");
    src.service
        .export(&dest, &export_options(settings_with_engine("deepL")))
        .unwrap();
    // Inject context_text into the packaged database, fix hashes.
    let mut entries = zip::read(&std::fs::read(&dest).unwrap()).unwrap();
    let db_path = src.root.join("injected.db");
    let db_entry = entries
        .iter()
        .find(|e| e.path == "database/memory.db")
        .unwrap();
    std::fs::write(&db_path, &db_entry.data).unwrap();
    {
        let conn = rusqlite::Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE behavior_events SET context_text='injected secret', device_id='dev-1'",
            [],
        )
        .unwrap();
    }
    let db_entry = entries
        .iter_mut()
        .find(|e| e.path == "database/memory.db")
        .unwrap();
    db_entry.data = std::fs::read(&db_path).unwrap();
    let package = src.root.join("injected.zip");
    std::fs::write(&package, repackage(&entries)).unwrap();

    let dst = Fixture::new("crafted-ctx-dst");
    let preview = dst.service.validate(&package).unwrap();
    dst.service
        .perform_import(&preview, &Plan::replace_all(), &context(SettingsMap::new()))
        .unwrap();
    dst.service.cleanup_preview(&preview);
    let conn = rusqlite::Connection::open(dst.service.paths.database_path()).unwrap();
    let (ctx, dev): (Option<String>, Option<String>) = conn
        .query_row(
            "SELECT context_text, device_id FROM behavior_events",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert!(ctx.is_none() && dev.is_none());
}

#[test]
fn export_without_database_category_and_disk_precheck() {
    let fx = Fixture::new("partial");
    fx.seed_history(&[history_record("brake", 100.0, false)]);
    let mut options = export_options(settings_with_engine("deepL"));
    options.include.remove(&Category::Database);
    let dest = fx.root.join("partial.zip");
    fx.service.export(&dest, &options).unwrap();
    let preview = fx.service.validate(&dest).unwrap();
    assert!(!preview.includes(Category::Database));
    fx.service.cleanup_preview(&preview);
    // Disk precheck rejects when the shell reports too little space.
    assert!(fx
        .service
        .validate_with_free_space(&dest, Some(1024))
        .is_err());
    // Export with no restorable category is refused.
    let mut options = export_options(SettingsMap::new());
    options.include = [Category::Markdown].into_iter().collect();
    assert!(fx.service.export(&fx.root.join("x.zip"), &options).is_err());
}

#[test]
fn iso8601_utc_format() {
    assert_eq!(iso8601_utc(0), "1970-01-01T00:00:00Z");
    assert_eq!(iso8601_utc(1_800_000_000), "2027-01-15T08:00:00Z");
}
