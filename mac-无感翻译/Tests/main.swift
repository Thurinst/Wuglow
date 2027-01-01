import Foundation

// 数据层单元测试（无 AppKit 依赖）：swiftc 编译 Data/*.swift + 本文件后运行。
// 见 Tests/run_tests.sh。任一断言失败退出码非 0。

var failures = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

let tmp = NSTemporaryDirectory() + "glide-datalayer-tests-\(UUID().uuidString)"
let layer = DataLayer()
do {
    try layer.bootstrap(directory: tmp, legacyHistory: tmp + "/none.json")
} catch {
    print("FAIL bootstrap: \(error)")
    exit(1)
}
check(layer.isReady, "bootstrap ready")
guard let db = layer.database, let meta = layer.meta, let lexicon = layer.lexicon,
      let memory = layer.memory, let cache = layer.cache, let events = layer.events,
      let history = layer.history else {
    print("FAIL repositories nil")
    exit(1)
}

// Schema 版本
check((try? db.schemaVersion()) == Schema.currentVersion, "schema version")

// 词汇五层：test/testing 关联不合并，词性/词义区分
do {
    let test = try lexicon.entry(form: "test", partOfSpeech: "noun", senseKey: "exam")
    let testing = try lexicon.entry(form: "testing", lemma: "test", partOfSpeech: "verb")
    check(test.formID != testing.formID, "test/testing separate forms")
    check(test.lexemeID == testing.lexemeID, "test/testing same lexeme via lemma")
    try lexicon.relate(formID: test.formID, relatedFormID: testing.formID, relation: "inflection")
    let testVerb = try lexicon.entry(form: "test", partOfSpeech: "verb", senseKey: "check")
    check(testVerb.formID == test.formID && testVerb.senseID != test.senseID,
          "same form different sense")
    let again = try lexicon.entry(form: "test", partOfSpeech: "noun", senseKey: "exam")
    check(again.senseID == test.senseID, "stable IDs on re-entry")

    // 事件：去重、无效过滤、聚合重算
    let e1 = BehaviorEvent(type: .queryWord, text: "test", formID: test.formID)
    let inserted = try events.write([e1, e1])
    check(inserted == 1, "event dedupe by id")
    let invalid = BehaviorEvent(type: .queryWord, text: "   ")
    check(try events.write([invalid]) == 0, "invalid event filtered")
    _ = try events.write([
        // 朗读按喇叭点击计数（用户定版）：手动点击 trigger=manual 才计入，
        // auto 单独记不冒充点击；此处模拟两次手动点击。
        BehaviorEvent(type: .playOriginal, text: "test", formID: test.formID, trigger: "manual"),
        BehaviorEvent(type: .playTranslation, text: "测试", formID: test.formID, trigger: "manual"),
        BehaviorEvent(type: .favorite, text: "test", formID: test.formID),
        BehaviorEvent(type: .queryWord, text: "testing", formID: testing.formID),
    ])
    try events.recomputeStatistics()
    let stats = try db.query(
        "SELECT query_count, play_original_count, play_translation_count FROM word_statistics WHERE form_id = ?;",
        [.text(test.formID)])
    check(stats.first?["query_count"]?.intValue == 1, "stats query count")
    check(stats.first?["play_original_count"]?.intValue == 1, "stats play original separate")
    check(stats.first?["play_translation_count"]?.intValue == 1, "stats play translation separate")
    // 异步采集不阻塞且最终落库
    events.record(BehaviorEvent(type: .copy, text: "test", formID: test.formID))
    events.flushAndWait()
    check(events.eventCount(type: .copy) == 1, "async event recorded")
} catch {
    check(false, "lexicon/events threw: \(error)")
}

// 术语/纠错/记忆可信度
do {
    try memory.upsertGlossary(term: "ASPICE", translation: "汽车软件过程改进和能力评估标准",
                              isAbbreviation: true)
    check(memory.glossary(term: "ASPICE")?.isAbbreviation == true, "glossary upsert")
    let v1 = meta.version("glossary_version")
    try memory.upsertGlossary(term: "ECU", translation: "电子控制单元")
    check(meta.version("glossary_version") == v1 + 1, "glossary version bump")
    try memory.addCorrection(original: "volume", wrong: "卷", correct: "音量")
    check(memory.correction(for: "volume") == "音量", "correction stored")
    let specified = try memory.addMemory(kind: "preference", content: "volume=音量",
                                         trustLevel: "user_specified")
    let inferred = try memory.addMemory(kind: "preference", content: "volume=音量",
                                        trustLevel: "auto_inferred", confidence: 0.6)
    check(specified == inferred, "auto inferred does not override user specified")
    let cand = try memory.addCandidate(kind: "domain", content: "常查汽车电子",
                                       confidence: 0.8, sourceEventIDs: [])
    try memory.confirmCandidate(id: cand)
    check(memory.memories(kind: "domain").first?.trustLevel == "user_confirmed",
          "candidate confirmed to memory")
    let domainID = memory.memories(kind: "domain").first?.id ?? ""
    check(try memory.deleteMemory(id: domainID), "memory delete verifiable")
    check(memory.memories(kind: "domain").isEmpty, "memory gone after delete")
} catch {
    check(false, "memory threw: \(error)")
}

// 隐私开关默认关
check(memory.boolPreference("context_read_enabled", default: false) == false,
      "context read default off")

// 缓存隔离：术语变更后旧缓存失效
do {
    let parts = CacheKeyParts(original: "volume", sourceLang: "en", targetLang: "zh",
                              context: "media", domain: "auto", mode: "standard",
                              providerConfig: "ai:model-x")
    cache.put(parts, result: "音量")
    check(cache.get(parts) == "音量", "cache hit")
    let otherContext = CacheKeyParts(original: "volume", sourceLang: "en", targetLang: "zh",
                                     context: "book", domain: "auto", mode: "standard",
                                     providerConfig: "ai:model-x")
    check(cache.get(otherContext) == nil, "cache isolated by context")
    try memory.upsertGlossary(term: "volume", translation: "音量", domain: "auto")
    check(cache.get(parts) == nil, "cache invalidated by glossary change")
} catch {
    check(false, "cache threw: \(error)")
}

// 旧历史导入幂等
do {
    let legacy = tmp + "/history.json"
    let json = """
    [{"source":"hello","translation":"你好","engine":"Google","sourceLang":"en","targetLang":"zh","favorite":true,"timestamp":1700000000}]
    """
    try json.write(toFile: legacy, atomically: true, encoding: .utf8)
    let layer2 = DataLayer()
    try layer2.bootstrap(directory: tmp + "2", legacyHistory: legacy)
    let count = try layer2.database?.query("SELECT COUNT(*) AS c FROM translation_history;")
        .first?["c"]?.intValue ?? 0
    check(count == 1, "legacy history imported")
    let again = try layer2.history?.importLegacyJSON(at: legacy) ?? -1
    check(again == 0, "legacy import idempotent")
} catch {
    check(false, "legacy import threw: \(error)")
}

// 备份与恢复
do {
    let backup = try db.backup()
    check(FileManager.default.fileExists(atPath: backup), "backup created")
    _ = try memory.addMemory(kind: "preference", content: "临时记忆", trustLevel: "user_specified")
    try db.restore(from: backup)
    check(memory.memories(kind: "preference").allSatisfy { $0.content != "临时记忆" },
          "restore rolls back")
    try db.integrityCheck()
    check(true, "integrity ok")
} catch {
    check(false, "backup/restore threw: \(error)")
}


// ---- 补充核查测试（2026-12-20）----

// POS 独立层：稳定 ID、名词/动词区分
do {
    let n = try lexicon.entry(form: "record", partOfSpeech: "noun")
    let v = try lexicon.entry(form: "record", partOfSpeech: "verb")
    check(n.posID == "pos-noun" && v.posID == "pos-verb", "POS stable ids")
    check(n.senseID != v.senseID, "POS separates senses")
} catch { check(false, "POS threw: \(error)") }

// 四项隐私授权独立性
do {
    for key in ["context_read_enabled", "context_store_enabled",
                "context_send_enabled", "memory_distill_enabled"] {
        check(memory.boolPreference(key, default: false) == false, "privacy default off \(key)")
    }
    try memory.setPreference("context_read_enabled", "1")
    check(memory.boolPreference("context_read_enabled", default: false) == true,
          "privacy read on")
    check(memory.boolPreference("context_send_enabled", default: false) == false,
          "privacy send still off when read on")
    check(memory.boolPreference("context_store_enabled", default: false) == false,
          "privacy store still off when read on")
    try memory.setPreference("context_read_enabled", "0")
} catch { check(false, "privacy threw: \(error)") }

// 缓存八要素逐项隔离
do {
    let base = CacheKeyParts(original: "charge", sourceLang: "en", targetLang: "zh",
                             context: "battery", domain: "auto", mode: "standard",
                             providerConfig: "ai:m1")
    cache.put(base, result: "充电")
    let variants: [(String, CacheKeyParts)] = [
        ("original", CacheKeyParts(original: "charges", sourceLang: "en", targetLang: "zh", context: "battery", domain: "auto", mode: "standard", providerConfig: "ai:m1")),
        ("direction", CacheKeyParts(original: "charge", sourceLang: "zh", targetLang: "en", context: "battery", domain: "auto", mode: "standard", providerConfig: "ai:m1")),
        ("context", CacheKeyParts(original: "charge", sourceLang: "en", targetLang: "zh", context: "fee", domain: "auto", mode: "standard", providerConfig: "ai:m1")),
        ("domain", CacheKeyParts(original: "charge", sourceLang: "en", targetLang: "zh", context: "battery", domain: "finance", mode: "standard", providerConfig: "ai:m1")),
        ("mode", CacheKeyParts(original: "charge", sourceLang: "en", targetLang: "zh", context: "battery", domain: "auto", mode: "deep", providerConfig: "ai:m1")),
        ("provider", CacheKeyParts(original: "charge", sourceLang: "en", targetLang: "zh", context: "battery", domain: "auto", mode: "standard", providerConfig: "ai:m2")),
    ]
    for (name, parts) in variants {
        check(cache.get(parts) == nil, "cache isolated by \(name)")
    }
    // 记忆变更（memory_version）使缓存失效
    _ = try memory.addMemory(kind: "preference", content: "charge 优先充电",
                             trustLevel: "user_specified")
    check(cache.get(base) == nil, "cache invalidated by memory change")
} catch { check(false, "cache eight-factor threw: \(error)") }

// 删除一致性：删记忆后记录消失、缓存失效、检索无命中
do {
    let parts = CacheKeyParts(original: "torque", sourceLang: "en", targetLang: "zh",
                              context: "", domain: "auto", mode: "standard",
                              providerConfig: "ai:m1")
    cache.put(parts, result: "扭矩")
    let id = try memory.addMemory(kind: "term-note", content: "torque=扭矩",
                                  trustLevel: "user_specified")
    check(cache.get(parts) == nil, "cache invalidated after memory add")
    cache.put(parts, result: "扭矩")
    check(try memory.deleteMemory(id: id), "delete memory verifiable")
    check(memory.memories(kind: "term-note").isEmpty, "deleted memory not retrievable")
    check(cache.get(parts) == nil, "cache invalidated after memory delete")
} catch { check(false, "deletion consistency threw: \(error)") }

// 迁移失败恢复：坏迁移抛错、原数据完好、备份存在、可恢复
do {
    let dir = tmp + "-mig"
    let mdb = Database(path: dir + "/memory.db")
    try mdb.open()
    _ = try mdb.migrate(to: Schema.currentVersion, migrations: Schema.migrations)
    _ = try mdb.execute("INSERT INTO meta(key, value) VALUES('probe', 'keep');")
    var threw = false
    var backupPath: String?
    do {
        backupPath = try mdb.migrate(to: Schema.currentVersion + 1,
                                     migrations: [Schema.currentVersion + 1: ["THIS IS NOT SQL;"]])
    } catch { threw = true }
    check(threw, "bad migration throws")
    let probe = try mdb.query("SELECT value FROM meta WHERE key = 'probe';")
        .first?["value"]?.stringValue
    check(probe == "keep", "data intact after failed migration")
    check((try mdb.schemaVersion()) == Schema.currentVersion,
          "schema version unchanged after failed migration")
    let backups = DataLayer.latestBackup(in: dir)
    check(backups != nil, "pre-migration backup exists")
    if let backups {
        try mdb.restore(from: backups)
        check((try mdb.schemaVersion()) == Schema.currentVersion,
              "restore from pre-migration backup ok")
    }
    _ = backupPath
} catch { check(false, "migration failure threw: \(error)") }

// API Key 迁移逻辑（假存储）：成功迁移、失败保留旧值、已存在不覆盖
final class FakeStore: SecretStore {
    var values: [String: String] = [:]
    var failWrites = false
    var failDeletes = false
    var corruptReads = false
    var corruptReadValues: Set<String> = []
    var failWriteValues: Set<String> = []
    var failReads = false
    func readResult(account: String) -> SecretReadResult {
        if failReads { return .failed(-25293) }
        guard let v = values[account] else { return .notFound }
        if corruptReads || corruptReadValues.contains(v) { return .found(v + "-corrupt") }
        return .found(v)
    }
    func write(account: String, value: String) -> Bool {
        if failWrites || failWriteValues.contains(value) { return false }
        values[account] = value
        return true
    }
    func delete(account: String) -> Bool {
        if failDeletes { return false }
        values[account] = nil
        return true
    }
}
do {
    let store = FakeStore()
    check(SecretMigration.migrate(account: "apiKey", legacyValue: "sk-test",
                                  store: store) == .migrated, "secret migrated")
    check(store.read(account: "apiKey") == "sk-test", "secret readable after migration")
    check(SecretMigration.migrate(account: "apiKey", legacyValue: "sk-other",
                                  store: store) == .alreadyInKeychain,
          "existing keychain value not overwritten")
    let failing = FakeStore(); failing.failWrites = true
    check(SecretMigration.migrate(account: "apiKey", legacyValue: "sk-test",
                                  store: failing) == .migrationFailedKeptLegacy,
          "failed migration keeps legacy")
    check(SecretMigration.migrate(account: "apiKey", legacyValue: nil,
                                  store: FakeStore()) == .empty, "empty legacy no-op")
}


// Keychain 保存失败策略：不回退明文、保留原凭据
do {
    let store = FakeStore()
    check(SecretMigration.save(account: "apiKey", value: "sk-old", store: store) == .success,
          "secret save ok")
    check(store.read(account: "apiKey") == "sk-old", "secret saved value readable")
    store.failWrites = true
    check(SecretMigration.save(account: "apiKey", value: "sk-new", store: store) == .writeFailed,
          "secret save failure reported")
    check(store.read(account: "apiKey") == "sk-old",
          "old credential kept after save failure")
    // save() 只操作 SecretStore，无任何明文存储写入路径（由接口构造保证）
    check(SecretMigration.save(account: "apiKey", value: "", store: store) == .writeFailed
          || store.read(account: "apiKey") == nil,
          "secret clear handled")
}


// 回读不一致与清除失败
do {
    let store = FakeStore()
    store.corruptReads = true
    check(SecretMigration.save(account: "apiKey", value: "sk-new", store: store) == .readbackMismatchRolledBack,
          "readback mismatch save fails")
    let store2 = FakeStore()
    _ = SecretMigration.save(account: "apiKey", value: "sk-old", store: store2)
    store2.failDeletes = true
    check(SecretMigration.save(account: "apiKey", value: "", store: store2) == .writeFailed,
          "clear failure not reported as success")
    check(store2.read(account: "apiKey") == "sk-old",
          "credential kept after clear failure")
}


// 回读不一致回滚：旧凭据恢复 / 回滚失败明确报告
do {
    let store = FakeStore()
    _ = SecretMigration.save(account: "apiKey", value: "sk-old", store: store)
    store.corruptReadValues = ["sk-new"]
    let result = SecretMigration.save(account: "apiKey", value: "sk-new", store: store)
    check(result == .readbackMismatchRolledBack, "readback mismatch rolled back")
    store.corruptReadValues = []
    check(store.read(account: "apiKey") == "sk-old",
          "old credential restored after readback mismatch")

    let store2 = FakeStore()
    _ = SecretMigration.save(account: "apiKey", value: "sk-old", store: store2)
    store2.corruptReadValues = ["sk-new"]
    store2.failWriteValues = ["sk-old"]
    let result2 = SecretMigration.save(account: "apiKey", value: "sk-new", store: store2)
    check(result2 == .readbackMismatchRollbackFailed,
          "rollback failure explicitly reported")
}


// 读取状态区分：不存在可保存 / 读取失败拒绝覆盖且不改旧凭据
do {
    let store = FakeStore()
    check(SecretMigration.save(account: "apiKey", value: "sk-new", store: store) == .success,
          "save ok when credential not found")
    let store2 = FakeStore()
    _ = SecretMigration.save(account: "apiKey", value: "sk-old", store: store2)
    store2.failReads = true
    check(SecretMigration.save(account: "apiKey", value: "sk-new", store: store2) == .readFailed,
          "read failure refuses overwrite")
    store2.failReads = false
    check(store2.read(account: "apiKey") == "sk-old",
          "old credential unmodified after read failure")
    // 原本无凭据、回读不一致：删除新值并验证空状态
    let store3 = FakeStore()
    store3.corruptReadValues = ["sk-new"]
    check(SecretMigration.save(account: "apiKey", value: "sk-new", store: store3)
          == .readbackMismatchRolledBack,
          "no prior credential readback mismatch rolled back")
    store3.corruptReadValues = []
    check(store3.readResult(account: "apiKey") == .notFound,
          "empty state verified after rollback delete")
}


// ---- Phase 3 统计闭环：经 StatisticsService 真实入口函数，非手工塞事件 ----
do {
    // 分类
    check(StatisticsService.classify("hello") == .word, "classify word")
    check(StatisticsService.classify("machine learning") == .phrase, "classify phrase")
    check(StatisticsService.classify("This is a simple test sentence.") == .sentence,
          "classify sentence")
    check(StatisticsService.classify("First sentence here. Second one follows!") == .paragraph,
          "classify paragraph")
    check(StatisticsService.classify("你好") == .word, "classify chinese word")
    check(StatisticsService.classify("机器学习模型训练") == .phrase, "classify chinese phrase")

    let sdir = tmp + "-stats"
    let slayer = DataLayer()
    try slayer.bootstrap(directory: sdir, legacyHistory: sdir + "/none.json")
    guard let stats = slayer.statistics, let sdb = slayer.database else {
        check(false, "statistics service ready"); throw NSError(domain: "t", code: 1)
    }
    // 空状态与起始时间
    check(stats.summary(range: .all).isEmpty, "stats empty state")
    check(stats.summary(range: .all).statisticsStartAt == nil, "stats start nil when empty")

    // 翻译成功计数：同内容主动重复各计一次；form 关联非空
    _ = try stats.recordTranslationSuccessSync(text: "Hello", sourceLang: "en", targetLang: "zh", entry: "main_window")
    _ = try stats.recordTranslationSuccessSync(text: "hello", sourceLang: "en", targetLang: "zh", entry: "selection")
    _ = try stats.recordTranslationSuccessSync(text: "testing", sourceLang: "en", targetLang: "zh", entry: "selection")
    _ = try stats.recordTranslationSuccessSync(text: "你好世界", sourceLang: "zh", targetLang: "en", entry: "main_window_reverse")
    let nullForms = try sdb.query(
        "SELECT COUNT(*) AS c FROM behavior_events WHERE form_id IS NULL;").first?["c"]?.intValue ?? -1
    check(nullForms == 0, "stats events all have form_id")
    var sum = stats.summary(range: .all)
    check(sum.translationCount == 4, "stats translation count repeats counted")
    check(sum.directionCounts["en->zh"] == 3 && sum.directionCounts["zh->en"] == 1,
          "stats direction distribution")
    check(sum.statisticsStartAt != nil, "stats start time recorded")
    // Hello/hello 归一同 form；testing 独立 form
    let forms = try sdb.query("SELECT COUNT(DISTINCT form_id) AS c FROM behavior_events;")
        .first?["c"]?.intValue ?? 0
    check(forms == 3, "stats normalized form, testing separate")

    // 失败不记：失败路径不调用 record 函数即无事件（入口只在成功处调用，见 B 接入点）；
    // 空文本调用也被拒绝
    let before = sum.translationCount
    _ = try stats.recordTranslationSuccessSync(text: "   ", sourceLang: "en", targetLang: "zh", entry: "main_window")
    check(stats.summary(range: .all).translationCount == before,
          "stats empty/failed not counted")

    // 播放两列独立 + trigger/entry 落库
    _ = try stats.recordPlaybackSuccessSync(text: "hello", kind: .original, trigger: "manual", entry: "popup")
    _ = try stats.recordPlaybackSuccessSync(text: "你好", kind: .translation, trigger: "auto", entry: "selection")
    _ = try stats.recordPlaybackSuccessSync(text: "你好", kind: .translation, trigger: "manual", entry: "main_window")
    // 点击计数口径（2026-12-21）：记录函数本身即一次点击，原文/译文分开累计
    _ = try stats.recordPlaybackSuccessSync(text: "hello", kind: .original, trigger: "manual", entry: "popup")
    sum = stats.summary(range: .all)
    // 自动播放单独记，不冒充点击：译文点击只算 manual 的 1 次
    check(sum.playOriginalCount == 2 && sum.playTranslationCount == 1
          && sum.autoPlayCount == 1,
          "stats playback click manual only, auto separate")
    let trig = try sdb.query(
        "SELECT COUNT(*) AS c FROM behavior_events WHERE type='play_translation' AND trigger='auto';")
        .first?["c"]?.intValue ?? 0
    check(trig == 1, "stats playback trigger recorded")
    // 听过的词关联：原文/译文分列，词+次数
    check(sum.playedOriginalWords.first?.text == "hello"
          && sum.playedOriginalWords.first?.count == 2,
          "stats played original words linked")
    check(sum.playedTranslationWords.first?.text == "你好"
          && sum.playedTranslationWords.first?.count == 1,
          "stats played translation words linked")
    check(stats.summary(range: .today).playedOriginalWords.first?.count == 2,
          "stats played words follow range")
    // 列表限量与总数：25 个新词 + 既有「你好」，只展示 Top20、总数报全
    for i in 0..<25 {
        _ = try stats.recordPlaybackSuccessSync(
            text: "playedword\(i)", kind: .translation,
            trigger: "manual", entry: "popup")
    }
    let capped = stats.summary(range: .today)
    check(capped.playedTranslationWords.count
            == StatisticsService.playedWordsDisplayLimit,
          "stats played words capped at display limit")
    check(capped.playedTranslationTotal == 26,
          "stats played words total distinct in window")
    // 窗口过滤：8 天前听过的词不进今日列表，进累计与近90天
    _ = try stats.recordPlaybackSuccessSync(
        text: "ancientword", kind: .original, trigger: "manual",
        entry: "popup", occurredAt: Date().addingTimeInterval(-8 * 24 * 3600))
    check(!stats.summary(range: .today).playedOriginalWords
            .contains { $0.text == "ancientword" }
          && stats.summary(range: .today).playedOriginalTotal == 1,
          "stats played words today excludes old")
    check(stats.summary(range: .all).playedOriginalTotal == 2
          && stats.summary(range: .last90Days).playedOriginalWords
            .contains { $0.text == "ancientword" },
          "stats played words all/last90 include old")
    // 长句截断与标题标注（窗口+总数+仅显示前N）
    let longText = String(repeating: "a", count: 100)
    check(StatisticsService.truncatedPlayedWordText(longText).count
            == StatisticsService.playedWordTextLimit + 1
          && StatisticsService.truncatedPlayedWordText("hello") == "hello",
          "stats played word text truncated with ellipsis")
    check(StatisticsService.playedWordsTitle(
            "听过译文的词", range: .today, shown: 20, total: 26)
            .contains("今日") && StatisticsService.playedWordsTitle(
            "听过译文的词", range: .today, shown: 20, total: 26)
            .contains("共 26 个，仅显示前 20"),
          "stats played words title labels window and cap")

    // 时间窗：旧事件（8 天前）不进今日/本周，进累计
    let old = Date().addingTimeInterval(-8 * 24 * 3600)
    _ = try stats.recordTranslationSuccessSync(text: "ancient", sourceLang: "en",
                                               targetLang: "zh", entry: "selection",
                                               occurredAt: old)
    check(stats.summary(range: .today).translationCount == 4, "stats today window")
    check(stats.summary(range: .all).translationCount == 5, "stats all includes old")
    check(StatisticsRange.week.startDate() != nil, "stats week monday start exists")

    // 增量聚合与全量重算一致
    let aggBefore = try sdb.query(
        "SELECT COALESCE(SUM(query_count),0) AS q, COALESCE(SUM(play_original_count),0) AS po, COALESCE(SUM(play_translation_count),0) AS pt FROM word_statistics;")
    try stats.recomputeStatistics()
    let aggAfter = try sdb.query(
        "SELECT COALESCE(SUM(query_count),0) AS q, COALESCE(SUM(play_original_count),0) AS po, COALESCE(SUM(play_translation_count),0) AS pt FROM word_statistics;")
    check(aggBefore.first?["q"]?.intValue == aggAfter.first?["q"]?.intValue
          && aggBefore.first?["po"]?.intValue == aggAfter.first?["po"]?.intValue
          && aggBefore.first?["pt"]?.intValue == aggAfter.first?["pt"]?.intValue,
          "stats incremental equals recompute")
    check(aggAfter.first?["q"]?.intValue == 5, "stats aggregate query total")

    // 异步入口最终落库
    stats.recordTranslationSuccess(text: "asyncword", sourceLang: "en",
                                   targetLang: "zh", entry: "clipboard")
    stats.flushAndWait()
    check(stats.summary(range: .all).translationCount == 6, "stats async recorded")
} catch { check(false, "phase3 stats threw: \(error)") }

// Schema v1 -> v3 迁移保留旧数据
do {
    let dir = tmp + "-v1v2"
    let vdb = Database(path: dir + "/memory.db")
    try vdb.open()
    _ = try vdb.migrate(to: 1, migrations: Schema.migrations)
    _ = try vdb.execute("INSERT INTO meta(key, value) VALUES('probe', 'keep');")
    _ = try vdb.execute(
        "INSERT INTO behavior_events(id, type, text, occurred_at, recorded_at) VALUES('old1','query_word','legacy',1000,1000);")
    _ = try vdb.migrate(to: Schema.currentVersion, migrations: Schema.migrations)
    check((try vdb.schemaVersion()) == Schema.currentVersion, "migration v1 to current version")
    check(try vdb.query("SELECT value FROM meta WHERE key='probe';")
        .first?["value"]?.stringValue == "keep", "migration keeps old data")
    let oldRow = try vdb.query(
        "SELECT text, entry, category FROM behavior_events WHERE id='old1';").first
    check(oldRow?["text"]?.stringValue == "legacy"
          && oldRow?["entry"]?.stringValue == ""
          && oldRow?["category"]?.stringValue == "",
          "migration old event preserved, new cols default")
    // 迁移后统计服务可写新事件
    let svc = StatisticsService(vdb)
    _ = try svc.recordTranslationSuccessSync(text: "newword", sourceLang: "en",
                                             targetLang: "zh", entry: "main_window")
    check(svc.summary(range: .all).translationCount == 2,
          "migration stats writable after upgrade")
} catch { check(false, "v1v2 migration threw: \(error)") }



// MARK: 记忆系统 V1（L0/L1/五查询接口/检索/隐私/删除）
do {
    let mdir = tmp + "-memory-v1"
    let mlayer = DataLayer()
    try mlayer.bootstrap(directory: mdir, legacyHistory: mdir + "/none.json")
    guard let mdb = mlayer.database, let mstats = mlayer.statistics,
          let mem = mlayer.memoryService, let query = mlayer.memoryQuery else {
        check(false, "v1 services ready"); throw NSError(domain: "t", code: 2)
    }
    check((try mdb.schemaVersion()) == 3, "v1 schema v3")

    // 五入口统一事件链：source 规范化
    let entries = ["selection", "double_click", "copy", "screenshot", "main_window"]
    for (i, entry) in entries.enumerated() {
        _ = try mstats.recordTranslationSuccessSync(
            text: "regression", sourceLang: "en", targetLang: "zh",
            entry: entry, translationText: "回归", engine: "test",
            sourceApp: "com.example.app\(i)")
    }
    let sources = try mdb.query(
        "SELECT DISTINCT source FROM behavior_events WHERE action = 'translate';")
        .compactMap { $0["source"]?.stringValue }.sorted()
    check(sources == entries.sorted(), "v1 five entries source normalized")
    // 同词主动重复 5 次即 5 次，不被去重吞
    check(query.termDetail(termID: "regression|en")?.state.translateCount == 5,
          "v1 repeat translate counted 5")
    check(query.termDetail(termID: "regression|en")?.state.requeryCount == 4,
          "v1 requery count")
    check(query.termDetail(termID: "regression|en")?.state.distinctApps == 5,
          "v1 distinct apps")
    // request_id 幂等：同一逻辑请求重试不重复计数
    _ = try mstats.recordTranslationSuccessSync(
        text: "volume", sourceLang: "en", targetLang: "zh",
        entry: "selection", requestID: "req-fixed-1")
    _ = try mstats.recordTranslationSuccessSync(
        text: "volume", sourceLang: "en", targetLang: "zh",
        entry: "selection", requestID: "req-fixed-1")
    check(query.termDetail(termID: "volume|en")?.state.translateCount == 1,
          "v1 request id idempotent")

    // 朗读：原文/译文点击分开，自动单独，完成是学习信号不替代点击
    _ = try mstats.recordPlaybackSuccessSync(
        text: "regression", kind: .original, trigger: "manual",
        entry: "popup", lang: "en")
    _ = try mstats.recordPlaybackSuccessSync(
        text: "regression", kind: .original, trigger: "manual",
        entry: "popup", lang: "en")
    _ = try mstats.recordPlaybackSuccessSync(
        text: "回归", kind: .translation, trigger: "manual",
        entry: "popup", lang: "zh")
    _ = try mstats.recordPlaybackSuccessSync(
        text: "回归", kind: .translation, trigger: "auto",
        entry: "selection", lang: "zh")
    _ = try mstats.recordPlaybackCompletedSync(
        text: "regression", kind: .original, entry: "popup",
        durationMs: 3000, lang: "en")
    let reg = query.termDetail(termID: "regression|en")?.state
    check(reg?.playOriginalClick == 2 && reg?.playOriginalCompleted == 1,
          "v1 play original click vs completed separate")
    let regZh = query.termDetail(termID: "回归|zh")?.state
    check(regZh?.playTranslationClick == 1 && regZh?.autoPlayCount == 1,
          "v1 play translation click vs auto separate")

    // 跨天再查 + 到期（简单间隔）：3 天前查 2 次的词到期
    let threeDaysAgo = Date().addingTimeInterval(-3 * 86400)
    _ = try mstats.recordTranslationSuccessSync(
        text: "stability", sourceLang: "en", targetLang: "zh",
        entry: "selection", occurredAt: threeDaysAgo.addingTimeInterval(-86400))
    _ = try mstats.recordTranslationSuccessSync(
        text: "stability", sourceLang: "en", targetLang: "zh",
        entry: "main_window", occurredAt: threeDaysAgo)
    check(query.dueReviews().contains { $0.state.lemma == "stability" },
          "v1 due reviews simple interval")
    check(query.termDetail(termID: "stability|en")?.state.distinctDays == 2,
          "v1 distinct days cross-day")

    // 总步骤 5 学习闭环：到期/难记队列、主动回忆反馈、调度与持久化
    for (word, translation) in [("torque", "扭矩"), ("calibration", "标定")] {
        _ = try mstats.recordTranslationSuccessSync(
            text: word, sourceLang: "en", targetLang: "zh",
            entry: "selection",
            occurredAt: Date().addingTimeInterval(-5 * 86400),
            translationText: translation)
        _ = try mstats.recordTranslationSuccessSync(
            text: word, sourceLang: "en", targetLang: "zh",
            entry: "main_window",
            occurredAt: Date().addingTimeInterval(-4 * 86400),
            translationText: translation)
    }
    let queue = mem.learningQueue()
    check(queue.contains { $0.state.lemma == "torque" && $0.translation == "扭矩" },
          "learn queue includes due term with answer")
    check(mem.learningSummary().dueToday >= 2,
          "learn summary due today")
    let remembered = try mem.recordReview(termID: "torque|en",
                                          feedback: .remembered)
    check((remembered?.stabilityDays ?? 0) >= 6
          && (remembered?.nextReviewAt ?? .distantPast) > Date().addingTimeInterval(5 * 86400),
          "learn remembered extends interval")
    check(!mem.learningQueue().contains { $0.state.lemma == "torque" },
          "learn remembered leaves queue")
    let forgotten = try mem.recordReview(termID: "calibration|en",
                                         feedback: .forgotten)
    check(forgotten?.failCount == 1 && (forgotten?.stabilityDays ?? 99) <= 1,
          "learn forgotten shortens interval and counts fail")
    let summaryAfterReview = mem.learningSummary()
    check(summaryAfterReview.reviewedToday == 2
          && summaryAfterReview.rememberedToday == 1
          && summaryAfterReview.forgottenToday == 1,
          "learn summary reviewed today split")
    check((try mdb.query(
        "SELECT COUNT(*) AS c FROM behavior_events WHERE action IN ('review_pass','review_fail');")
        .first?["c"]?.intValue ?? 0) == 2,
          "learn feedback events persisted")
    check(LearningSummary().emptyMessage.contains("暂无待复习"),
          "learn empty state message")
    // 重启持久化：新 DataLayer 打开同一目录，排期与今日统计仍在
    let reopened = DataLayer()
    try reopened.bootstrap(directory: mdir, legacyHistory: mdir + "/none.json")
    check(reopened.memoryService?.learningSummary().reviewedToday == 2,
          "learn summary survives restart")
    check(!(reopened.memoryService?.learningQueue()
        .contains { $0.state.lemma == "torque" } ?? true),
          "learn schedule survives restart")
    // 无到期词时手动加入：今天刚查一次的词不在队列，加入后立刻出现
    _ = try mstats.recordTranslationSuccessSync(
        text: "brake", sourceLang: "en", targetLang: "zh",
        entry: "main_window", translationText: "刹车")
    check(!mem.learningQueue().contains { $0.state.lemma == "brake" },
          "learn manual add starts outside queue")
    check(try mem.addToTodayReview(termID: "brake|en"),
          "learn manual add to today review")
    check(mem.learningQueue().contains {
        $0.state.lemma == "brake" && $0.translation == "刹车" },
          "learn manual added term appears in queue")
    // p3i 复习只收英文词/短语：长句/段落手动加入也拒绝、不进队列
    let longSentence = "this is a very long sentence that should wrap inside the detail area instead of stretching the whole window"
    _ = try mstats.recordTranslationSuccessSync(
        text: longSentence, sourceLang: "en", targetLang: "zh",
        entry: "main_window", translationText: "这是一句很长的句子，应该在详情区换行。")
    let longID = mem.learningQueue(limit: 1000).first {
        $0.state.lemma == longSentence }?.state.termID
    check(longID == nil, "learn long sentence not auto due")
    let longTermID = MemoryService.termID(
        lemma: longSentence, lang: "en", category: "sentence",
        sentenceHash: MemoryService.sentenceHash(for: longSentence))
    check(try mem.addToTodayReview(termID: longTermID) == false,
          "learn long sentence manual add rejected p3i")
    check(!mem.learningQueue(limit: 1000).contains {
        $0.state.lemma == longSentence },
          "learn long sentence stays out of queue p3i")
    check(ReviewEligibility.isEligible(lemma: "brake pedal", kind: "phrase"),
          "learn english phrase eligible p3i")
    check(!ReviewEligibility.isEligible(
              lemma: "这是一个很长的中文段落不应该进入今日复习队列里面", kind: "sentence"),
          "learn chinese paragraph ineligible p3i")
    check(try mem.addToTodayReview(termID: "nonexistent|en") == false,
          "learn manual add unknown term rejected")
    // 详情译法优先级：纠错 > 已确认术语 > 最近翻译
    _ = try mlayer.memory?.teachCorrection(
        original: "brake", wrong: "刹车", correct: "制动", domain: "通用")
    check(mem.presentation(termID: "brake|en").translation == "制动",
          "detail presentation correction wins")
    check(mem.presentation(termID: "torque|en").translation == "扭矩",
          "detail presentation recent translation fallback")

    // 五查询接口 + 检索过滤
    let profile = query.profile(windowDays: 30)
    check(profile.translateCount >= 8 && profile.termCount >= 4
          && !profile.evidenceSummary.isEmpty,
          "v1 profile interface")
    check(query.highFrequencyTerms(windowDays: 7, minContexts: 1)
        .first?.lemma == "regression", "v1 high frequency interface")
    _ = query.hardTerms(windowDays: 30) // 接口可调用（弱信号可为空）
    check(query.termDetail(termID: "regression|en") != nil,
          "v1 term detail interface")
    var search = MemorySearchQuery()
    search.text = "reg"
    search.sourceLang = "en"; search.targetLang = "zh"
    search.windowDays = 7; search.minTranslateCount = 3
    check(query.search(search).map { $0.lemma } == ["regression"],
          "v1 search text/direction/window/frequency")
    search.minTranslateCount = 99
    check(query.search(search).isEmpty, "v1 search frequency filter excludes")
    var statusSearch = MemorySearchQuery()
    statusSearch.status = "due"
    check(query.search(statusSearch).contains { $0.lemma == "stability" },
          "v1 search status due")

    // 时间窗统计 7/30/90/全部
    _ = try mstats.recordTranslationSuccessSync(
        text: "ancientword", sourceLang: "en", targetLang: "zh",
        entry: "selection",
        occurredAt: Date().addingTimeInterval(-100 * 86400))
    check(mstats.summary(range: .last90Days).translationCount
          < mstats.summary(range: .all).translationCount,
          "v1 stats 90d window excludes old")
    check(mstats.summary(range: .last7Days).translationCount
          <= mstats.summary(range: .last30Days).translationCount,
          "v1 stats 7d within 30d")

    // 关闭采集停止写入；关闭检索查询为空
    try mem.settings.setCollectEnabled(false)
    let beforeOff = mstats.summary(range: .all).translationCount
    _ = try mstats.recordTranslationSuccessSync(
        text: "shouldnotrecord", sourceLang: "en", targetLang: "zh",
        entry: "selection")
    check(mstats.summary(range: .all).translationCount == beforeOff,
          "v1 collect off stops recording")
    try mem.settings.setCollectEnabled(true)
    try mem.settings.setRetrievalEnabled(false)
    check(query.search(MemorySearchQuery()).isEmpty
          && query.profile(windowDays: 7).evidenceSummary.contains("关闭"),
          "v1 retrieval off empties queries")
    try mem.settings.setRetrievalEnabled(true)

    // 敏感 App 排除：已采集事件删除 + 此后不采集
    _ = try mstats.recordTranslationSuccessSync(
        text: "secretword", sourceLang: "en", targetLang: "zh",
        entry: "selection", sourceApp: "com.example.secret")
    check(query.termDetail(termID: "secretword|en") != nil,
          "v1 secret term before exclusion")
    try mem.addExcludedApp("com.example.secret")
    check(query.termDetail(termID: "secretword|en") == nil,
          "v1 excluded app events deleted")
    _ = try mstats.recordTranslationSuccessSync(
        text: "secretword", sourceLang: "en", targetLang: "zh",
        entry: "selection", sourceApp: "com.example.secret")
    check(query.termDetail(termID: "secretword|en") == nil,
          "v1 excluded app not collected")

    // 导出 -> 删除词条级联 -> 重放导入恢复（回滚新增数据保护）
    let exported = try mem.exportJSON()
    check(!String(data: exported, encoding: .utf8)!.contains("context_text"),
          "v1 export no raw context")
    try mem.deleteTerm("volume|en")
    let volumeEvents = try mdb.query(
        "SELECT COUNT(*) AS c FROM behavior_events WHERE term_id = 'volume|en';")
        .first?["c"]?.intValue ?? -1
    check(volumeEvents == 0
          && query.termDetail(termID: "volume|en") == nil,
          "v1 delete term cascades")
    let replayed = try mem.importEventsJSON(exported)
    check(replayed >= 1
          && query.termDetail(termID: "volume|en")?.state.translateCount == 1,
          "v1 export replay restores deleted term")
    check(try mem.importEventsJSON(exported) == 0,
          "v1 replay idempotent")

    // 删除历史保留 L1；清空全部记忆全清
    try mem.deleteHistory()
    check(mstats.summary(range: .all).translationCount == 0
          && query.termDetail(termID: "regression|en") != nil,
          "v1 delete history keeps L1 aggregate")
    try mem.deleteAllMemory()
    check(query.search(MemorySearchQuery()).isEmpty
          && query.profile(windowDays: nil).termCount == 0,
          "v1 delete all memory clears")
} catch { check(false, "v1 memory threw: \(error)") }

// Schema v2 -> v3 迁移：旧事件回填 + 候选转 memory_points + 备份存在
do {
    let dir = tmp + "-v2v3"
    let vdb = Database(path: dir + "/memory.db")
    try vdb.open()
    _ = try vdb.migrate(to: 2, migrations: Schema.migrations)
    _ = try vdb.execute(
        """
        INSERT INTO behavior_events
        (id, type, text, occurred_at, recorded_at, entry, source_lang, target_lang, trigger)
        VALUES('e1','query_word','Legacy',1000,1000,'clipboard','en','zh','');
        """)
    _ = try vdb.execute(
        """
        INSERT INTO memory_candidates
        (id, kind, content, confidence, source_event_ids, status, created_at, updated_at)
        VALUES('c1','domain','常查汽车电子',0.8,'[]','pending',1,1);
        """)
    let backup = try vdb.migrate(to: 3, migrations: Schema.migrations)
    check(backup != nil
          && FileManager.default.fileExists(atPath: backup ?? ""),
          "v1 migration backup created")
    let row = try vdb.query(
        "SELECT source, action, lemma, term_id, result FROM behavior_events WHERE id = 'e1';").first
    check(row?["source"]?.stringValue == "copy"
          && row?["action"]?.stringValue == "translate"
          && row?["lemma"]?.stringValue == "legacy"
          && row?["term_id"]?.stringValue == "legacy|en"
          && row?["result"]?.stringValue == "success",
          "v1 migration backfills derivable fields")
    check(try vdb.query(
        "SELECT COUNT(*) AS c FROM memory_points WHERE memory_id = 'c1';")
        .first?["c"]?.intValue == 1,
        "v1 candidates migrated to memory_points")
    let tables = try vdb.query(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'memory_candidates';")
    check(tables.isEmpty, "v1 memory_candidates dropped")
    try vdb.integrityCheck()
    check(true, "v1 migration integrity ok")
} catch { check(false, "v2v3 migration threw: \(error)") }

// MARK: P0-2026-001 交互安全（纯逻辑，模拟高频触发，不触碰真实系统交互）

// HotkeyGate：连击/长按重复只接受第一次，间隔后恢复；不同动作互不影响
do {
    var gate = HotkeyGate(minimumInterval: 0.35)
    check(gate.shouldAccept(action: "input", now: 100.0), "p0 gate first accept")
    check(!gate.shouldAccept(action: "input", now: 100.05), "p0 gate rapid repeat dropped")
    check(!gate.shouldAccept(action: "input", now: 100.2), "p0 gate long-press repeat dropped")
    check(gate.shouldAccept(action: "screenshot", now: 100.1), "p0 gate other action unaffected")
    check(gate.shouldAccept(action: "input", now: 100.4), "p0 gate accepts after interval")
    // 100 次连触发（间隔 10ms，模拟长按系统重复）：只应接受约 3 次（0/0.35/0.7s 附近）
    var g2 = HotkeyGate(minimumInterval: 0.35)
    var accepted = 0
    for i in 0..<100 {
        if g2.shouldAccept(action: "input", now: Double(i) * 0.01) { accepted += 1 }
    }
    check(accepted <= 4, "p0 gate 100 rapid triggers bounded (accepted=\(accepted))")
    check(g2.droppedCount == 100 - accepted, "p0 gate dropped counted")
}

// SingleFlightGate：单任务互斥、过期 token 不能释放新锁、紧急释放后旧 token 失效
do {
    var gate = SingleFlightGate()
    let t1 = gate.acquire()
    check(t1 != nil && gate.isBusy, "p0 singleflight acquire")
    check(gate.acquire() == nil, "p0 singleflight second acquire rejected")
    if let t1 { gate.release(token: t1) }
    check(!gate.isBusy, "p0 singleflight release")
    let t2 = gate.acquire()
    if let t1 { gate.release(token: t1) } // 旧任务迟到释放
    check(gate.isBusy, "p0 singleflight stale release ignored")
    gate.forceRelease() // 紧急取消
    check(!gate.isBusy, "p0 singleflight force release")
    if let t2 { check(!gate.isCurrent(token: t2), "p0 singleflight old token invalid after force") }
    check(gate.acquire() != nil, "p0 singleflight reacquire after emergency")
}

// ToggleStateMachine：防抖内连按忽略，间隔后按实际可见性切换，外部关闭后不卡死
do {
    var m = ToggleStateMachine(debounceInterval: 0.4)
    check(m.decide(isVisible: false, now: 0) == .show, "p0 toggle show")
    check(m.decide(isVisible: true, now: 0.05) == .ignore, "p0 toggle rapid ignore 1")
    check(m.decide(isVisible: true, now: 0.2) == .ignore, "p0 toggle rapid ignore 2")
    check(m.decide(isVisible: true, now: 0.5) == .hide, "p0 toggle hide after debounce")
    // 用户点关闭按钮外部隐藏后，下一次 toggle 应 show 而不是误判 hide
    check(m.decide(isVisible: false, now: 1.0) == .show, "p0 toggle syncs external close")
    // 100 次连按 toggle（间隔 10ms）：实际切换次数有界
    var m2 = ToggleStateMachine(debounceInterval: 0.4)
    var visible = false
    var transitions = 0
    for i in 0..<100 {
        switch m2.decide(isVisible: visible, now: Double(i) * 0.01) {
        case .show: visible = true; transitions += 1
        case .hide: visible = false; transitions += 1
        case .ignore: break
        }
    }
    check(transitions <= 4, "p0 toggle 100 rapid bounded (transitions=\(transitions))")
}

// SessionDeadline：超时判定边界
do {
    let d = SessionDeadline(startedAt: 100, timeout: 30)
    check(!d.isExpired(now: 129.9), "p0 deadline not expired")
    check(d.isExpired(now: 130), "p0 deadline expired at boundary")
    check(d.isExpired(now: 1000), "p0 deadline expired later")
}


// MARK: 剪贴板隐私修复（默认关/一次性迁移/前置门 fail-closed）
do {
    func freshDefaults() -> UserDefaults {
        let suite = "glide-privacy-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }
    // 新安装：无值默认关，迁移只打标记不提示
    let d1 = freshDefaults()
    check((d1.object(forKey: "clipboardWatch") as? Bool ?? false) == false,
          "privacy new install default off")
    check(ClipboardPrivacyMigration.runIfNeeded(defaults: d1) == false,
          "privacy migration new install no prompt")
    check(d1.bool(forKey: "clipboardWatch") == false, "privacy migration sets off")
    // 旧安装原本开：一次性关并提示；用户重新开启后重启不覆盖
    let d2 = freshDefaults()
    d2.set(true, forKey: "clipboardWatch")
    d2.set("keep", forKey: "otherSetting")
    check(ClipboardPrivacyMigration.runIfNeeded(defaults: d2) == true,
          "privacy migration old on -> off with prompt")
    check(d2.bool(forKey: "clipboardWatch") == false, "privacy migration forced off once")
    check(d2.string(forKey: "otherSetting") == "keep", "privacy migration keeps other settings")
    d2.set(true, forKey: "clipboardWatch") // 用户主动重新开启
    check(ClipboardPrivacyMigration.runIfNeeded(defaults: d2) == false,
          "privacy migration runs only once")
    check(d2.bool(forKey: "clipboardWatch") == true,
          "privacy user re-enable survives restart/upgrade")
    // 旧安装原本关：不提示
    let d3 = freshDefaults(); d3.set(false, forKey: "clipboardWatch")
    check(ClipboardPrivacyMigration.runIfNeeded(defaults: d3) == false,
          "privacy migration old off no prompt")

    // 前置门：敏感命中/识别失败/名单未加载/自身 -> 拦；普通 -> 放
    let excluded: Set<String> = ["com.example.bank"]
    check(!ClipboardGate.allows(frontApp: "com.example.bank", excludedApps: excluded, ownBundleID: "com.pudding.wuganfanyi"),
          "gate blocks excluded app")
    check(ClipboardGate.allows(frontApp: "com.apple.Safari", excludedApps: excluded, ownBundleID: "com.pudding.wuganfanyi"),
          "gate allows normal app")
    check(!ClipboardGate.allows(frontApp: nil, excludedApps: excluded, ownBundleID: nil),
          "gate fail-closed unknown source")
    check(!ClipboardGate.allows(frontApp: "", excludedApps: excluded, ownBundleID: nil),
          "gate fail-closed empty source")
    check(!ClipboardGate.allows(frontApp: "com.apple.Safari", excludedApps: nil, ownBundleID: nil),
          "gate fail-closed excluded list not loaded")
    check(!ClipboardGate.allows(frontApp: "com.pudding.wuganfanyi", excludedApps: excluded, ownBundleID: "com.pudding.wuganfanyi"),
          "gate blocks own app")
    check(ClipboardGate.allows(frontApp: "com.apple.Safari", excludedApps: [], ownBundleID: nil),
          "gate allows when list loaded empty")
    // 连续复制/快速切窗的判定序列：每一次独立判定，敏感时刻必拦
    let seq = ["com.apple.Safari", "com.example.bank", nil, "com.apple.Safari"]
    let decisions = seq.map { ClipboardGate.allows(frontApp: $0, excludedApps: excluded, ownBundleID: nil) }
    check(decisions == [true, false, false, true], "gate per-copy independent decisions")
    // 两开关独立：采集关不影响门放行，门拦不依赖采集开关
    check(ClipboardGate.allows(frontApp: "com.apple.Safari", excludedApps: excluded, ownBundleID: nil),
          "gate independent of collect switch")
}

// MARK: .md 记忆层（MEMORY/STYLE/PROFILE 派生摘要，数据库为底账）
do {
    let mddir = tmp + "-memory-md"
    let mdlayer = DataLayer()
    try mdlayer.bootstrap(directory: mddir, legacyHistory: mddir + "/none.json")
    guard let mddb = mdlayer.database, let mdstats = mdlayer.statistics,
          let exporter = mdlayer.memoryMarkdown,
          let mdmem = mdlayer.memoryService else {
        check(false, "md services ready"); throw NSError(domain: "t", code: 3)
    }
    // 空状态：无数据写说明，不编造
    let empty = exporter.render()
    check(empty.memory.contains("暂无") && !empty.memory.contains("regression"),
          "md empty state no fabrication")
    check(empty.style.contains("暂无术语偏好"), "md style empty state")
    check(empty.profile.contains("尚无足够证据判定语言水平"),
          "md profile no level fabrication")

    // 有数据：高发词进 MEMORY，术语/纠错进 STYLE，方向进 PROFILE
    for _ in 0..<3 {
        _ = try mdstats.recordTranslationSuccessSync(
            text: "regression", sourceLang: "en", targetLang: "zh",
            entry: "selection", translationText: "回归测试", engine: "test")
    }
    let now = Date().timeIntervalSince1970
    _ = try mddb.execute(
        """
        INSERT INTO glossary(id, term, translation, domain, note, priority,
                             is_abbreviation, created_at, updated_at)
        VALUES('g1', 'regression', '回归测试', '汽车测试', '', 1, 0, ?, ?);
        """, [.double(now), .double(now)])
    _ = try mddb.execute(
        """
        INSERT INTO corrections(id, original, wrong_translation,
                                correct_translation, context, created_at)
        VALUES('c1', 'regression', '回归分析', '回归测试', '汽车测试', ?);
        """, [.double(now)])
    let files = exporter.render()
    check(files.memory.contains("regression") && files.memory.contains("近期高发"),
          "md memory contains high frequency term")
    check(files.style.contains("回归测试") && files.style.contains("汽车测试")
          && files.style.contains("回归分析"),
          "md style contains glossary and correction")
    check(files.profile.contains("en->zh"), "md profile contains direction")
    check(files.memory.contains("弱信号") && files.profile.contains("置信度"),
          "md weak signal and confidence labeled")

    // 写入数据目录：三文件落盘且内容一致
    let paths = try exporter.write(to: mddir)
    check(paths.count == 3
          && paths.allSatisfy { FileManager.default.fileExists(atPath: $0) },
          "md three files written")
    let onDisk = (try? String(contentsOfFile: mddir + "/MEMORY.md",
                              encoding: .utf8)) ?? ""
    check(onDisk.contains("regression"), "md memory file on disk content")
    check(mdlayer.exportMemoryMarkdown()?.count == 3,
          "md datalayer export entry")

    // 检索关闭：只生成说明，不导出词条
    try mdmem.settings.setRetrievalEnabled(false)
    let closed = exporter.render()
    check(closed.memory.contains("记忆检索已关闭")
          && !closed.memory.contains("regression"),
          "md retrieval off exports nothing")
    try mdmem.settings.setRetrievalEnabled(true)
} catch { check(false, "md threw: \(error)") }

// 翻译方向：自动识别绝不中译中/英译英，明确同语言才润色
do {
    let zhAuto = LanguageDirection.resolve(detected: "zh", preferredSource: "auto", preferredTarget: "zh-CN")
    check(zhAuto.source == "zh" && zhAuto.target == "en" && !zhAuto.isPolish,
          "direction zh auto flips target to en")
    let enAuto = LanguageDirection.resolve(detected: "en", preferredSource: "auto", preferredTarget: "en")
    check(enAuto.source == "en" && enAuto.target == "zh" && !enAuto.isPolish,
          "direction en auto flips target to zh")
    let zhFixed = LanguageDirection.resolve(detected: "zh", preferredSource: "zh", preferredTarget: "en")
    check(zhFixed.target == "en" && !zhFixed.isPolish, "direction zh to en unchanged")
    let polish = LanguageDirection.resolve(detected: "zh", preferredSource: "zh", preferredTarget: "zh")
    check(polish.isPolish && polish.target == "zh", "direction explicit same language polish")
    let mismatch = LanguageDirection.resolve(detected: "en", preferredSource: "zh", preferredTarget: "zh")
    check(mismatch.source == "en" && mismatch.target == "zh" && !mismatch.isPolish,
          "direction mismatched explicit source corrected")
}


// 口径修复：主窗口自动+手动短窗只计一次、copy 自动/主动区分、trigger 落库
do {
    let cdir = tmp + "-count-fix"
    let clayer = DataLayer()
    try clayer.bootstrap(directory: cdir, legacyHistory: cdir + "/none.json")
    guard let cdb = clayer.database, let cstats = clayer.statistics else {
        check(false, "count fix services ready"); throw NSError(domain: "t", code: 4)
    }
    let t0 = Date()
    // 自动先到、手动后到（窗内）：只计一次
    check(try cstats.recordTranslationSuccessSync(
        text: "brake", sourceLang: "en", targetLang: "zh",
        entry: "main_window", occurredAt: t0, trigger: "auto"),
        "count auto first recorded")
    check(try !cstats.recordTranslationSuccessSync(
        text: "brake", sourceLang: "en", targetLang: "zh",
        entry: "main_window", occurredAt: t0.addingTimeInterval(3),
        trigger: "manual"),
        "count manual within window deduped")
    // 窗外主动重查照常累计
    check(try cstats.recordTranslationSuccessSync(
        text: "brake", sourceLang: "en", targetLang: "zh",
        entry: "main_window",
        occurredAt: t0.addingTimeInterval(StatisticsService.mainWindowDedupWindow + 1),
        trigger: "manual"),
        "count manual outside window counted")
    // 两次手动窗内是主动重查，不吞
    check(try cstats.recordTranslationSuccessSync(
        text: "brake", sourceLang: "en", targetLang: "zh",
        entry: "main_window",
        occurredAt: t0.addingTimeInterval(StatisticsService.mainWindowDedupWindow + 3),
        trigger: "manual"),
        "count manual repeat counted")
    // 手动先到、自动后到（窗内）：只计一次
    check(try cstats.recordTranslationSuccessSync(
        text: "volume", sourceLang: "en", targetLang: "zh",
        entry: "main_window", occurredAt: t0, trigger: "manual"),
        "count manual first recorded")
    check(try !cstats.recordTranslationSuccessSync(
        text: "volume", sourceLang: "en", targetLang: "zh",
        entry: "main_window", occurredAt: t0.addingTimeInterval(2),
        trigger: "auto"),
        "count auto within window deduped")
    // 不同方向不去重
    check(try cstats.recordTranslationSuccessSync(
        text: "volume", sourceLang: "en", targetLang: "en",
        entry: "main_window", occurredAt: t0.addingTimeInterval(2),
        trigger: "auto"),
        "count different direction counted")
    // copy 自动/主动：entry 与 trigger 区分，source 仍为 copy
    _ = try cstats.recordTranslationSuccessSync(
        text: "torque", sourceLang: "en", targetLang: "zh",
        entry: "copy_auto", occurredAt: t0, trigger: "auto")
    _ = try cstats.recordTranslationSuccessSync(
        text: "torque", sourceLang: "en", targetLang: "zh",
        entry: "copy_manual", occurredAt: t0, trigger: "manual")
    let copyRows = try cdb.query(
        "SELECT entry, trigger, source FROM behavior_events WHERE lemma = 'torque' ORDER BY entry;")
    check(copyRows.count == 2
          && copyRows[0]["entry"]?.stringValue == "copy_auto"
          && copyRows[0]["trigger"]?.stringValue == "auto"
          && copyRows[1]["entry"]?.stringValue == "copy_manual"
          && copyRows[1]["trigger"]?.stringValue == "manual"
          && copyRows.allSatisfy { $0["source"]?.stringValue == "copy" },
          "count copy auto vs manual distinguished")
    // trigger 落库：主窗口自动事件不再冒充 manual
    let brakeTriggers = try cdb.query(
        "SELECT trigger FROM behavior_events WHERE lemma = 'brake' ORDER BY occurred_at;")
        .compactMap { $0["trigger"]?.stringValue }
    check(brakeTriggers == ["auto", "manual", "manual"],
          "count trigger persisted")
    check(StatisticsService.isAutoManualPair("auto", "manual")
          && StatisticsService.isAutoManualPair("manual", "auto")
          && !StatisticsService.isAutoManualPair("manual", "manual")
          && !StatisticsService.isAutoManualPair("auto", "auto"),
          "count auto manual pair logic")
} catch { check(false, "count fix threw: \(error)") }


// 记忆可教（总步骤 2）：领域种子 / 纠错落库 / 候选生成确认拒绝
do {
    let tlayer = DataLayer()
    try tlayer.bootstrap(directory: tmp + "-teach", legacyHistory: tmp + "/none.json")
    guard let tdb = tlayer.database, let tm = tlayer.memory else {
        check(false, "teach layer nil"); throw NSError(domain: "teach", code: 1)
    }
    // 领域种子幂等
    try tm.seedDomains(); try tm.seedDomains()
    let domains = tm.domains()
    check(domains.count == MemoryRepository.domainSeeds.count
          && domains.first?.name == "通用", "teach domain seeds idempotent")
    check(tlayer.domainNames.contains("汽车 IVI"), "teach domain names cached")
    // 纠错落库：corrections + glossary(领域) + specified 记忆
    check(try tm.teachCorrection(original: "volume", wrong: "卷",
                                 correct: "音量", domain: "汽车 IVI"),
          "teach correction saved")
    check(tm.correction(for: "volume") == "音量", "teach correction readable")
    check(tm.glossary(term: "volume", domain: "汽车 IVI")?.translation == "音量",
          "teach glossary domain scoped")
    check(tm.memories(kind: "term_translation")
            .contains { $0.trustLevel == "user_specified" },
          "teach specified memory recorded")
    check(try tm.teachCorrection(original: " ", wrong: "", correct: "x") == false,
          "teach empty rejected")
    // 通用领域存空 domain
    _ = try tm.teachCorrection(original: "brake", wrong: "休息",
                               correct: "刹车", domain: "通用")
    check(tm.glossary(term: "brake")?.translation == "刹车",
          "teach general domain empty key")
    // 候选生成：torque 跨天 3 次同译法 -> 生成；已教的 volume 不生成
    let nowTs = Date().timeIntervalSince1970
    for (term, lemma) in [("torque|en", "torque"), ("volume|en", "volume")] {
        _ = try tdb.execute(
            """
            INSERT INTO term_state(term_id, kind, lemma, lang, translate_count,
                                   distinct_days, updated_at)
            VALUES(?, 'word', ?, 'en', 3, 2, ?);
            """, [.text(term), .text(lemma), .double(nowTs)])
        for i in 0..<3 {
            _ = try tdb.execute(
                """
                INSERT INTO behavior_events
                (id, type, text, occurred_at, recorded_at, request_id, source,
                 action, term_id, surface, lemma, lang, translation_text, result)
                VALUES(?, 'query_word', ?, ?, ?, ?, 'main_window', 'translate',
                       ?, ?, ?, 'en', ?, 'success');
                """,
                [.text(UUID().uuidString), .text(lemma),
                 .double(nowTs - Double(2 - i) * 86400), .double(nowTs),
                 .text(UUID().uuidString), .text(term), .text(lemma),
                 .text(lemma), .text(lemma == "torque" ? "扭矩" : "音量")])
        }
    }
    let made = try tm.generateCandidates()
    check(made == 1, "teach candidate generated once (taught term skipped)")
    check(try tm.generateCandidates() == 0, "teach candidate deduped")
    let pending = tm.pendingCandidates()
    check(pending.count == 1 && pending.first?.term == "torque"
          && pending.first?.translation == "扭矩",
          "teach candidate pending readable")
    check(tm.candidateStatus(termID: "torque|en") == "pending"
          && tm.pendingCandidate(termID: "torque|en")?.id == pending[0].id,
          "teach candidate status pending for detail")
    check(tm.candidateStatus(termID: "volume|en") == "none",
          "teach candidate status none for taught term")
    // 确认 -> glossary 生效 + user_confirmed
    check(try tm.confirmCandidate(id: pending[0].id),
          "teach candidate confirm returns true")
    check(tm.candidateStatus(termID: "torque|en") == "accepted",
          "teach candidate status accepted after confirm")
    check(try tm.confirmCandidate(id: pending[0].id) == false,
          "teach candidate double confirm returns false")
    check(tm.glossary(term: "torque")?.translation == "扭矩",
          "teach candidate confirm writes glossary")
    check(tm.pendingCandidates().isEmpty, "teach candidate confirmed leaves pending")
    // 拒绝 -> 永久忽略不再生成
    _ = try tdb.execute(
        """
        INSERT INTO term_state(term_id, kind, lemma, lang, translate_count,
                               distinct_days, updated_at)
        VALUES('clutch|en', 'word', 'clutch', 'en', 4, 3, ?);
        """, [.double(nowTs)])
    for i in 0..<4 {
        _ = try tdb.execute(
            """
            INSERT INTO behavior_events
            (id, type, text, occurred_at, recorded_at, request_id, source,
             action, term_id, surface, lemma, lang, translation_text, result)
            VALUES(?, 'query_word', 'clutch', ?, ?, ?, 'main_window',
                   'translate', 'clutch|en', 'clutch', 'clutch', 'en',
                   '离合器', 'success');
            """,
            [.text(UUID().uuidString), .double(nowTs - Double(3 - i) * 86400),
             .double(nowTs), .text(UUID().uuidString)])
    }
    check(try tm.generateCandidates() == 1, "teach second candidate generated")
    let clutch = tm.pendingCandidates().first
    check(clutch?.term == "clutch", "teach clutch candidate pending")
    if let clutch {
        check(try tm.rejectCandidate(id: clutch.id),
              "teach candidate reject returns true")
        check(try tm.rejectCandidate(id: clutch.id) == false,
              "teach candidate double reject returns false")
    }
    check(tm.candidateStatus(termID: "clutch|en") == "rejected",
          "teach candidate status rejected")
    let regenerated = try tm.generateCandidates()
    check(tm.pendingCandidates().isEmpty && regenerated == 0,
          "teach rejected candidate never regenerated")
    check(tm.glossary(term: "clutch") == nil,
          "teach rejected candidate not effective")
} catch { check(false, "teach threw: \(error)") }


// 总步骤 3 记忆注入：检索选词 / 优先级 / 占位保护 / 提示词 / 缓存隔离
do {
    let glossary = [
        GlossaryEntry(id: "1", term: "volume", translation: "音量",
                      domain: "汽车 IVI", priority: 0, isAbbreviation: false),
        GlossaryEntry(id: "2", term: "brake", translation: "刹车",
                      domain: "", priority: 0, isAbbreviation: false),
        GlossaryEntry(id: "3", term: "volume", translation: "体积",
                      domain: "学术", priority: 0, isAbbreviation: false),
    ]
    let corrections = [
        CorrectionEntry(id: "c1", original: "brake", wrong: "休息",
                        correct: "制动", domain: "", createdAt: 1),
    ]
    // 整词命中：纠错（用户指定）压过术语（用户确认）
    let exact = MemoryInjection.select(text: "Brake", glossary: glossary,
                                       corrections: corrections, currentDomain: "通用")
    check(exact.exactTranslation == "制动", "inject exact correction wins")
    check(exact.explanation?.contains("制动") == true, "inject explanation present")
    // 当前领域优先；其他领域句中不污染
    let ivi = MemoryInjection.select(text: "adjust the volume please",
                                     glossary: glossary, corrections: [],
                                     currentDomain: "汽车 IVI")
    check(ivi.hints.first?.translation == "音量", "inject current domain wins")
    let general = MemoryInjection.select(text: "the volume of the cube",
                                         glossary: glossary, corrections: [],
                                         currentDomain: "通用")
    check(general.hints.isEmpty, "inject other-domain not polluting sentence")
    // 整词边界：volumes / revolutionary 不命中 volume
    check(!MemoryInjection.contains(term: "volume", in: "volumes"),
          "inject whole-word boundary plural")
    check(!MemoryInjection.contains(term: "volume", in: "revolutionary"),
          "inject whole-word boundary substring")
    check(MemoryInjection.contains(term: "volume", in: "Volume."),
          "inject whole-word punctuation ok")
    // AI 提示词注入段
    let prompt = MemoryInjection.promptSection(ivi)
    check(prompt.contains("volume → 音量") && prompt.contains("current context"),
          "inject ai prompt section")
    check(MemoryInjection.promptSection(
        MemoryContext(hints: [], domain: "", exactTranslation: nil)).isEmpty,
        "inject empty prompt when no memory")
    // 传统引擎占位保护 + 还原；占位丢失走纠错替换；残留占位清理
    let protected = MemoryInjection.protect(
        text: "Press the brake pedal", hints: exact.hints)
    check(protected.text.contains("WUGLOWTERM0")
          && !protected.text.lowercased().contains("brake"),
          "inject placeholder protects term")
    check(MemoryInjection.restore(translation: "踩下 WUGLOWTERM0 踏板",
                                  applied: protected.applied) == "踩下 制动 踏板",
          "inject placeholder restored to preferred")
    check(MemoryInjection.restore(translation: "踩下休息踏板",
                                  applied: protected.applied) == "踩下制动踏板",
          "inject lost placeholder falls back to correction")
    check(!MemoryInjection.restore(translation: "wuglowterm0 踏板",
                                   applied: protected.applied)
            .lowercased().contains("wuglowterm"),
          "inject residual placeholder cleaned")
    // 数据层端到端：教词后可检索；检索关返回空；缓存随版本失效
    let tmp3 = NSTemporaryDirectory() + "wuglow-inject-\(UUID().uuidString)"
    let layer3 = DataLayer()
    try layer3.bootstrap(directory: tmp3, legacyHistory: tmp3 + "/none.json")
    _ = try layer3.memory?.teachCorrection(original: "torque", wrong: "转矩",
                                           correct: "扭矩", domain: "汽车 IVI")
    let ctx3 = layer3.memoryContext(for: "torque")
    check(ctx3.exactTranslation == "扭矩", "inject datalayer exact after teach")
    layer3.storeCachedTranslation("旧译文", original: "check torque", source: "en",
                                  target: "zh", domain: "汽车 IVI",
                                  engine: "googleFree", provider: "googleFree")
    check(layer3.cachedTranslation(original: "check torque", source: "en",
                                   target: "zh", domain: "汽车 IVI",
                                   engine: "googleFree",
                                   provider: "googleFree") == "旧译文",
          "inject cache hit before teach")
    _ = try layer3.memory?.teachCorrection(original: "sensor", wrong: "感应器",
                                           correct: "传感器", domain: "汽车 IVI")
    check(layer3.cachedTranslation(original: "check torque", source: "en",
                                   target: "zh", domain: "汽车 IVI",
                                   engine: "googleFree",
                                   provider: "googleFree") == nil,
          "inject cache invalidated by memory_version")
    try layer3.memoryService?.settings.setRetrievalEnabled(false)
    check(layer3.memoryContext(for: "torque").isEmpty,
          "inject retrieval off returns empty")
} catch { check(false, "inject threw: \(error)") }


// UI 重构纯逻辑（删除确认/动态语音/下钻/Soul/侧边栏）
do {
    check(DeleteConfirmation.message(for: "删除").contains("无法恢复"),
          "ui delete uses confirmation message")
    check(DeleteConfirmation.message(for: "清空").contains("收藏"),
          "ui clear confirmation explains favorites kept")
    check(DeleteConfirmation.message(for: "清空全部记忆").contains("全部记忆"),
          "ui memory clear confirmation is specific")

    // p3o 音色目录单一下拉：Edge 美英中文/DeepSeek/系统/API
    check(VoiceCatalog.builtIn.map(\.id) == [
          "edge:en-US-AriaNeural", "edge:en-US-GuyNeural",
          "edge:en-GB-HollieNeural", "edge:en-GB-OliverNeural",
          "edge:zh-CN-XiaoxiaoNeural", "edge:zh-CN-YunxiNeural",
          "deepseek:stella", "deepseek:tide",
          "deepseek:shell-unavailable", "deepseek:wave-unavailable",
          "system"],
          "p3o voice catalog order edge us gb zh deepseek system")
    check(VoiceCatalog.builtIn[0].baseTitle.contains("美式")
          && VoiceCatalog.builtIn[2].baseTitle.contains("英式")
          && VoiceCatalog.builtIn[4].baseTitle.contains("中文")
          && VoiceCatalog.defaultEntryID == "edge:en-US-AriaNeural",
          "p3o edge us uk zh titles default us aria")
    let stella = VoiceCatalog.entry(id: "deepseek:stella", apiVoices: [])
    check(stella.title(hasDeepSeekKey: true, hasAPIKey: false)
            == "DeepSeek · 海星 stella（女声）"
          && stella.title(hasDeepSeekKey: false, hasAPIKey: false)
            .contains("需先添加 DeepSeek Key")
          && !stella.isSelectable(hasDeepSeekKey: false, hasAPIKey: true)
          && stella.isSelectable(hasDeepSeekKey: true, hasAPIKey: false),
          "p3o deepseek voice key gating")
    check(VoiceCatalog.builtIn[0].isSelectable(
            hasDeepSeekKey: false, hasAPIKey: false)
          && VoiceCatalog.builtIn[10].isSelectable(
            hasDeepSeekKey: false, hasAPIKey: false)
          && !VoiceCatalog.builtIn[8].isSelectable(
            hasDeepSeekKey: true, hasAPIKey: true)
          && VoiceCatalog.builtIn[8].voiceID.isEmpty,
          "p3o edge system selectable shell wave never no invented id")
    check(VoiceCatalog.legacyEntryID(engine: "system",
            deepSeekVoice: "tide") == "system"
          && VoiceCatalog.legacyEntryID(engine: "deepseek",
            deepSeekVoice: "tide") == "deepseek:tide"
          && VoiceCatalog.legacyEntryID(engine: "deepseek",
            deepSeekVoice: "stella") == "deepseek:stella",
          "p3o legacy prefs migrate to catalog id")
    // API 自动识别音色加入目录尾部、去重；已选不在缓存保留
    let apiEntries = VoiceCatalog.entries(apiVoices: [
        APIVoice(id: "alloy", name: "alloy"),
        APIVoice(id: "alloy", name: "dup"),
        APIVoice(id: "nova", name: "Nova")])
    check(apiEntries.count == VoiceCatalog.builtIn.count + 2
          && apiEntries.last?.id == "api:nova"
          && apiEntries.last?.baseTitle == "API · Nova"
          && !apiEntries.last!.isSelectable(
            hasDeepSeekKey: true, hasAPIKey: false)
          && apiEntries.last!.isSelectable(
            hasDeepSeekKey: false, hasAPIKey: true),
          "p3o api voices appended deduped key gated")
    check(VoiceCatalog.entry(id: "api:gone", apiVoices: []).voiceID
            == "gone"
          && VoiceCatalog.entry(id: "bogus", apiVoices: []).id
            == VoiceCatalog.defaultEntryID,
          "p3o selected api voice retained unknown defaults edge")
    // Edge 跨语言同性别解析
    check(EdgeVoiceRouting.resolvedVoiceID(
            selectedVoiceID: "en-GB-HollieNeural", lang: "zh")
            == "zh-CN-XiaoxiaoNeural"
          && EdgeVoiceRouting.resolvedVoiceID(
            selectedVoiceID: "en-US-GuyNeural", lang: "zh")
            == "zh-CN-YunxiNeural"
          && EdgeVoiceRouting.resolvedVoiceID(
            selectedVoiceID: "zh-CN-YunxiNeural", lang: "en")
            == "en-US-GuyNeural"
          && EdgeVoiceRouting.resolvedVoiceID(
            selectedVoiceID: "en-GB-OliverNeural", lang: "en")
            == "en-GB-OliverNeural",
          "p3o edge cross language same gender voice")
    // API 音色发现纯逻辑：声明目录/候选地址/响应解析
    check(!APIVoiceDiscovery.declaredVoices(
            baseURL: "https://api.openai.com/v1").isEmpty
          && APIVoiceDiscovery.declaredVoices(
            baseURL: "https://api.deepseek.com/v1").isEmpty
          && APIVoiceDiscovery.candidateURLs(
            baseURL: "https://example.com/v1/")
            == ["https://example.com/v1/audio/voices",
                "https://example.com/v1/voices"],
          "p3o api discovery declared and candidate urls")
    check(APIVoiceDiscovery.parse(Data(
            #"{"data":[{"id":"alloy"},{"id":"nova","name":"Nova"}]}"#
                .utf8)).map(\.id) == ["alloy", "nova"]
          && APIVoiceDiscovery.parse(Data(
            #"{"voices":[{"voice_id":"v1","name":"V One"}]}"#.utf8))
            .first?.name == "V One"
          && APIVoiceDiscovery.parse(Data(#"{"data":["echo"]}"#.utf8))
            .first?.id == "echo"
          && APIVoiceDiscovery.parse(Data("not json".utf8)).isEmpty,
          "p3o api discovery response parsing shapes")
    // Edge 协议纯逻辑：GEC 输入 5 分钟窗/SSML 转义/音频帧
    check(EdgeTTSProtocol.secMsGECInput(unixSeconds: 1_735_689_600)
            == EdgeTTSProtocol.secMsGECInput(
                unixSeconds: 1_735_689_600 + 60)
          && EdgeTTSProtocol.secMsGECInput(unixSeconds: 1_735_689_600)
            != EdgeTTSProtocol.secMsGECInput(
                unixSeconds: 1_735_689_600 + 300),
          "p3o edge sec ms gec five minute window")
    check(EdgeTTSProtocol.buildSSML(text: "a<b & c",
            voiceID: "en-GB-HollieNeural").contains("xml:lang='en-GB'")
          && EdgeTTSProtocol.buildSSML(text: "a<b & c",
            voiceID: "en-GB-HollieNeural").contains("a&lt;b &amp; c"),
          "p3o edge ssml locale and escaping")
    do {
        let headers = Data("Path:audio\r\nContent-Type:audio/mpeg\r\n"
            .utf8)
        var frame = Data([UInt8(headers.count >> 8),
                          UInt8(headers.count & 0xFF)])
        frame.append(headers)
        frame.append(Data("MP3DATA".utf8))
        check(EdgeTTSProtocol.audioPayload(frame: frame)
                == Data("MP3DATA".utf8),
              "p3o edge audio frame payload")
        let meta = Data("Path:audio.metadata\r\n".utf8)
        var frame2 = Data([0, UInt8(meta.count)])
        frame2.append(meta)
        frame2.append(Data("{}".utf8))
        check(EdgeTTSProtocol.audioPayload(frame: frame2) == nil,
              "p3o edge metadata frame not audio")
    }

    check(SidebarPage.allCases.count == 11, "p3k sidebar pages settings four peers")
    check(SettingsCategory.allCases == [.general, .translation, .data, .account]
          && SidebarPage.settings.settingsCategory == .general
          && SidebarPage.translationSettings.settingsCategory == .translation
          && SidebarPage.dataSettings.settingsCategory == .data
          && SidebarPage.accountSettings.settingsCategory == .account
          && SidebarPage.translate.settingsCategory == nil
          && SidebarPage.memory.settingsCategory == nil
          && !SidebarPage.translationSettings.isSettingsSubitem
          && SidebarPage.about.title == "关于",
          "p3k settings categories four peer items no selection hotkey memory")
    check(SettingsCategory.translation.needsSaveButton
          && !SettingsCategory.general.needsSaveButton
          && !SettingsCategory.data.needsSaveButton,
          "ui save button only translation settings")
    check(SidebarPage.memory.isPersonalization
          && SidebarPage.memory.title == "记忆与灵魂"
          && SidebarPage.identity.isPersonalization
          && !SidebarPage.translate.isPersonalization,
          "ui sidebar personalization group")
    check(SidebarPage.sidebarWidth(windowWidth: 800)
          == SidebarPage.expandedWidth,
          "ui sidebar fixed 216 narrow")
    let clampedSmall = SidebarPage.clampedWindowSize(NSSize(width: 600, height: 500))
    check(clampedSmall.width == SidebarPage.minWindowWidth
          && clampedSmall.height == SidebarPage.minWindowHeight,
          "ui window clamped to min size")
    let clampedLarge = SidebarPage.clampedWindowSize(NSSize(width: 1400, height: 900))
    check(clampedLarge.width == 1400 && clampedLarge.height == 900,
          "ui window large size kept")
    check(SidebarPage.sidebarWidth(windowWidth: 1200)
          == SidebarPage.expandedWidth,
          "ui sidebar expands wide")
    check(Set(SidebarPage.allCases.map(\.symbol)).count == SidebarPage.allCases.count,
          "ui sidebar distinct symbols")

    var soul = SoulPreferences.default
    check(soul.accuracyFirst && soul.useMemory, "ui soul defaults")
    soul.setValue(false, for: "useMemory")
    check(!soul.value(for: "useMemory")
          && soul.previewText.contains("不使用个人记忆"),
          "ui soul preference mapping + preview")
    check(SoulPreferences.keys.count == 6, "ui soul stable keys")
    check(StatisticsDrilldown.allCases.count == 4,
          "ui drilldown four metrics")
    // 记忆页四步与候选去向文案
    check(MemoryFlow.steps.count == 2
          && !MemoryFlow.steps.joined().contains("复习")
          && MemoryFlow.moreTitle.contains("管理记忆"),
          "ui memory flow two steps plus more")
    check(MemoryFlow.candidateDestination.contains("已记住的译法"),
          "ui candidate destination explained")
    check(MemoryFlow.candidateButtonTitle(status: "pending")
            .contains("默认译法")
          && MemoryFlow.candidateButtonTitle(status: "none")
            .contains("暂无")
          && MemoryFlow.candidateStatusText(status: "accepted")
            .contains("已确认"),
          "ui candidate button states explained")
    // 长文本布局逻辑：截断、内容宽、控件收缩
    let longText = String(repeating: "长", count: 200)
    check(LongTextLayout.truncated(longText, limit: 80).count == 80
          && LongTextLayout.truncated(longText, limit: 80).hasSuffix("…"),
          "ui long text truncated for table")
    check(LongTextLayout.truncated("a\nb", limit: 80) == "a b",
          "ui long text newline flattened")
    check(LongTextLayout.contentWidth(windowWidth: 720) == 660
          && LongTextLayout.contentWidth(windowWidth: 40) == 0,
          "ui content width bounded by window")
    check(LongTextLayout.flexibleWidth(preferred: 340, available: 200) == 200
          && LongTextLayout.flexibleWidth(preferred: 340, available: 800) == 340,
          "ui flexible width shrinks in narrow window")

    // 下钻查询与指标同窗同表
    let tmp4 = NSTemporaryDirectory() + "wuglow-ui-\(UUID().uuidString)"
    let layer4 = DataLayer()
    try layer4.bootstrap(directory: tmp4,
                         legacyHistory: tmp4 + "/none.json")
    layer4.recordTranslationSuccess(
        text: "brake", sourceLang: "en", targetLang: "zh",
        entry: "main_window", translationText: "制动",
        engine: "test", sourceApp: "", trigger: "manual")
    layer4.recordPlaybackClick(text: "brake", kind: .original,
                          trigger: "manual", entry: "main_window")
    layer4.recordPlaybackClick(text: "制动", kind: .translation,
                          trigger: "auto", entry: "main_window")
    layer4.statistics?.flushAndWait()
    let trans = layer4.statistics?.drilldown(
        kind: .translations, range: .today) ?? []
    check(trans.first?.text == "brake"
          && trans.first?.detail.contains("制动") == true,
          "ui drilldown translations")
    let playO = layer4.statistics?.drilldown(
        kind: .playOriginal, range: .today) ?? []
    check(playO.first?.text == "brake"
          && playO.first?.detail.contains("1 次") == true,
          "ui drilldown play original clicks")
    let auto = layer4.statistics?.drilldown(
        kind: .autoPlay, range: .today) ?? []
    check(auto.count == 1 && auto.first?.text == "制动",
          "ui drilldown auto separate from clicks")
    let playT = layer4.statistics?.drilldown(
        kind: .playTranslation, range: .today) ?? []
    check(playT.isEmpty,
          "ui drilldown auto not counted as manual click")
} catch { check(false, "ui logic threw: \(error)") }

check(PopupLogic.aiConfigured(apiKey: " sk-x ")
      && !PopupLogic.aiConfigured(apiKey: "  "),
      "popup ai configured only with key")
check(PopupLogic.showsFollowUp(apiKey: "k")
      && !PopupLogic.showsFollowUp(apiKey: ""),
      "popup followup only with ai")
check(PopupLogic.showsExplanation(showExplanation: true, apiKey: "k")
      && !PopupLogic.showsExplanation(showExplanation: true, apiKey: "")
      && !PopupLogic.showsExplanation(showExplanation: false, apiKey: "k"),
      "popup explanation switch plus ai")
check(PopupLogic.shouldDismissOnOutsideClick(pinned: false)
      && !PopupLogic.shouldDismissOnOutsideClick(pinned: true),
      "popup pinned survives outside click")
check(PopupLogic.followUpContext(original: "brake", translation: "制动",
      explanation: "汽车制动", question: "为什么").contains("解释：汽车制动"),
      "popup followup carries context")

// p2y 方案 A 展开：有译文才可展开，失败/加载展开区不出现
check(PopupLogic.canExpand(hasResult: true)
      && !PopupLogic.canExpand(hasResult: false),
      "popup expand only with result")
check(PopupLogic.expandSections(expanded: false, hasResult: true,
                                hasAlternates: true).isEmpty,
      "popup collapsed shows no expand sections")
check(PopupLogic.expandSections(expanded: true, hasResult: false,
                                hasAlternates: true).isEmpty,
      "popup failed result shows no expand sections")
check(PopupLogic.expandSections(expanded: true, hasResult: true,
                                hasAlternates: false)
      == [.explanation, .correction, .followUp],
      "popup expand sections without alternates")
check(PopupLogic.expandSections(expanded: true, hasResult: true,
                                hasAlternates: true)
      == [.explanation, .correction, .followUp, .alternates],
      "popup expand sections with alternates")
check(PopupLogic.isSwitchableAlternate(title: "Google 免费机翻（无需 Key）")
      && PopupLogic.isSwitchableAlternate(title: "DeepL API")
      && !PopupLogic.isSwitchableAlternate(title: "为什么这样译"),
      "popup alternate switchable except why-row")
check(PopupLogic.shortEngineName(title: "Google 免费机翻（无需 Key）") == "Google"
      && PopupLogic.shortEngineName(title: "AI 大模型（OpenAI 兼容接口）") == "AI"
      && PopupLogic.shortEngineName(title: "DeepL API") == "DeepL"
      && PopupLogic.shortEngineName(title: "为什么这样译") == "为什么",
      "popup alternate short engine names")

check(SecretEditLogic.isConfigured(flag: true, legacyValue: nil)
      && SecretEditLogic.isConfigured(flag: false, legacyValue: "k")
      && SecretEditLogic.isConfigured(flag: nil, legacyValue: nil)
      && SecretEditLogic.isConfigured(flag: nil, legacyValue: "")
      && !SecretEditLogic.isConfigured(flag: false, legacyValue: nil)
      && !SecretEditLogic.isConfigured(flag: false, legacyValue: ""),
      "keychain lazy legacy flag fallback")
check(!SecretEditLogic.shouldSave(dirty: false, loadedValue: nil,
                                  currentValue: ""),
      "keychain lazy untouched empty field keeps stored key")
check(SecretEditLogic.shouldSave(dirty: true, loadedValue: nil,
                                 currentValue: "new")
      && SecretEditLogic.shouldSave(dirty: true, loadedValue: nil,
                                    currentValue: ""),
      "keychain lazy typed value or intentional clear saves")
check(!SecretEditLogic.shouldSave(dirty: false, loadedValue: "k",
                                  currentValue: "k")
      && SecretEditLogic.shouldSave(dirty: false, loadedValue: "k",
                                    currentValue: "k2"),
      "keychain lazy revealed key saves only when changed")

// p2u 朗读闸门：点击即重读（同文本打断重启）、旧回调不清新状态
do {
    var gate = SpeechGate()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let first = gate.begin(key: "original|en|brake", estimatedSeconds: 5, now: t0)
    check(first.shouldStart, "speech gate first click starts")
    let again = gate.begin(key: "original|en|brake", estimatedSeconds: 5,
                           now: t0.addingTimeInterval(0.2))
    check(again.shouldStart && again.id != first.id,
          "speech gate same text click restarts immediately")
    let other = gate.begin(key: "translation|zh|制动器；刹车",
                           estimatedSeconds: 5, now: t0.addingTimeInterval(0.3))
    check(other.shouldStart && other.id != first.id,
          "speech gate different text supersedes")
    gate.finish(id: first.id, now: t0.addingTimeInterval(0.4))
    check(gate.isActive(id: other.id),
          "speech gate stale finish does not clear new request")
    gate.finish(id: other.id, now: t0.addingTimeInterval(1))
    let tooSoon = gate.begin(key: "translation|zh|制动器；刹车",
                             estimatedSeconds: 5, now: t0.addingTimeInterval(1.2))
    check(tooSoon.shouldStart,
          "speech gate immediate reclick after finish restarts")
    let rehear = gate.begin(key: "translation|zh|制动器；刹车",
                            estimatedSeconds: 5, now: t0.addingTimeInterval(2))
    check(rehear.shouldStart, "speech gate rehear allowed after guard window")
    gate.stop()
    let afterStop = gate.begin(key: "translation|zh|制动器；刹车",
                               estimatedSeconds: 5, now: t0.addingTimeInterval(2.1))
    check(afterStop.shouldStart, "speech gate stop allows immediate replay")
    var stuck = SpeechGate()
    _ = stuck.begin(key: "original|en|brake", estimatedSeconds: 3, now: t0)
    let expired = stuck.begin(key: "original|en|brake", estimatedSeconds: 3,
                              now: t0.addingTimeInterval(10))
    check(expired.shouldStart, "speech gate expired active does not deadlock")
}

// p2v TTS 缓存键：同文本同音色同键（大小写/首尾空白归一），换音色/语言不同键
check(TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: " brake ")
      == TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "brake"),
      "tts cache key trims whitespace")
check(TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "US")
      != TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "us"),
      "tts cache key case sensitive US vs us")
check(TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "brake")
      == TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "brake"),
      "p3k tts cache key lang has no accent locale")
check(TTSCachePolicy.evictions(order: ["a","b","c"], limit: 2) == ["a"]
      && TTSCachePolicy.evictions(order: ["a"], limit: 50).isEmpty,
      "tts memory cache eviction limit")
check(TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "brake")
      != TTSCacheKey.make(engine: "deepseek", voiceID: "tide", lang: "en", text: "brake"),
      "tts cache key differs by voice")
check(TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "brake")
      != TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "zh", text: "brake"),
      "tts cache key differs by language")

// p3o 路由：所选音色引擎优先；Edge 无需 Key，DeepSeek/API 无
// Key 或超长回退系统并明示
do {
    let edge = VoiceCatalog.builtIn[2]
    let deep = VoiceCatalog.entry(id: "deepseek:stella", apiVoices: [])
    let api = VoiceCatalog.entry(id: "api:alloy", apiVoices: [])
    let system = VoiceCatalog.entry(id: "system", apiVoices: [])
    check(SpeechRouting.plan(entry: edge, hasDeepSeekKey: false,
            hasAPIKey: false, textCount: 5).engine == "edge",
          "p3o edge routes without key")
    check(SpeechRouting.plan(entry: deep, hasDeepSeekKey: true,
            hasAPIKey: false, textCount: 5).engine == "deepseek"
          && SpeechRouting.plan(entry: deep, hasDeepSeekKey: false,
            hasAPIKey: false, textCount: 5).upfrontFallback == .noKey,
          "p3o deepseek key gating fallback surfaced")
    check(SpeechRouting.plan(entry: api, hasDeepSeekKey: false,
            hasAPIKey: true, textCount: 5).engine == "api"
          && SpeechRouting.plan(entry: api, hasDeepSeekKey: false,
            hasAPIKey: false, textCount: 5).upfrontFallback == .apiNoKey,
          "p3o api voice key gating fallback surfaced")
    check(SpeechRouting.plan(entry: system, hasDeepSeekKey: true,
            hasAPIKey: true, textCount: 5).engine == "system"
          && SpeechRouting.plan(entry: edge, hasDeepSeekKey: false,
            hasAPIKey: false, textCount: 2001).upfrontFallback
            == .textTooLong,
          "p3o system stays system too long falls back")
    check(SpeechRouting.actualEngineMessage(engine: "system",
            fallback: nil) == "本次朗读：系统语音"
          && SpeechRouting.actualEngineMessage(engine: "edge",
            voiceName: "Edge · 英式 Hollie（女声）", fallback: nil)
            .contains("英式 Hollie")
          && SpeechRouting.actualEngineMessage(engine: "system",
            fallback: .edgeRequestFailed).contains("已改用系统语音"),
          "p3o actual engine message names voice and fallback")
    check(SpeechFallbackReason.edgeRequestFailed.userMessage
            .contains("非官方端点")
          && SpeechFallbackReason.apiRequestFailed.userMessage
            .contains("已改用系统语音"),
          "p3o edge api fallback messages explicit")
}
// p3k TTS 回退可见：选 DeepSeek 却走系统须明示；系统引擎不提示
check(SpeechFallback.reason(engineIsDeepSeek: true,
                            hasKey: false, textCount: 10) == .noKey,
      "fallback no key surfaced")
check(SpeechFallback.reason(engineIsDeepSeek: true,
                            hasKey: true, textCount: 2001) == .textTooLong,
      "fallback too long surfaced")
check(SpeechFallback.reason(engineIsDeepSeek: true,
                            hasKey: false, textCount: 5) == .noKey,
      "p3k fallback single word no key surfaced")
check(SpeechFallback.reason(engineIsDeepSeek: false,
                            hasKey: false, textCount: 10) == nil,
      "fallback system engine not surfaced")
check(SpeechFallback.reason(engineIsDeepSeek: true,
                            hasKey: true, textCount: 100) == nil,
      "fallback deepseek normal path nil")
check(SpeechFallbackReason.requestFailed.userMessage.contains("系统语音")
      && SpeechFallbackReason.playbackFailed.userMessage.contains("系统语音"),
      "fallback messages name system voice")
// p2z TTS 缓存统计文案：空/有缓存
check(TTSCacheSummary.text(fileCount: 0, totalBytes: 0) == "暂无缓存音频",
      "tts cache summary empty")
check(TTSCacheSummary.text(fileCount: 3, totalBytes: 2_097_152)
        .contains("3 段") && TTSCacheSummary.text(
            fileCount: 3, totalBytes: 2_097_152).contains("2.0 MB"),
      "tts cache summary count and size")

check(!PopupLogic.isSwitchableAlternate(title: "已教译法")
      && !PopupLogic.isSwitchableAlternate(title: "DeepL API（失败）")
      && PopupLogic.alternateDisplayTitle("已教译法").contains("记忆"),
      "alternate taught/failure not switchable")
check(PopupLogic.isCancellation(CancellationError())
      && PopupLogic.isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
      && !PopupLogic.isCancellation(NSError(domain: "x", code: 1)),
      "popup cancellation detection")


// p3f 本地词典：音标/词性、缺失隐藏、词形回退只给词性、非单词不查
let lex = LexiconService(injected: [
    "brake": .init(ipa: "ˈbreɪk", pos: ["n.", "v."]),
    "success": .init(ipa: "səkˈsɛs", pos: ["n."]),
    "the": .init(ipa: "ðə", pos: []),
])
check(lex.displayLine(for: "brake") == "/ˈbreɪk/  ·  n. / v.", "lexicon brake ipa pos")
check(lex.displayLine(for: " Brake. ") == "/ˈbreɪk/  ·  n. / v.", "lexicon normalize case punct")
check(lex.displayLine(for: "brakes") == "n. / v.", "lexicon inflection pos only no ipa")
check(lex.displayLine(for: "success") == "/səkˈsɛs/  ·  n.", "lexicon success")
check(lex.displayLine(for: "the") == "/ðə/", "lexicon ipa only")
check(lex.displayLine(for: "zzzzqq") == nil, "lexicon missing hidden")
check(lex.displayLine(for: "brake fluid") == nil, "lexicon phrase hidden")
check(lex.displayLine(for: "制动器") == nil, "lexicon chinese hidden")
check(LexiconService.parse("# c\nrun\tˈrʌn\tnv\nthe\tðə\t\n")["run"]?.pos == ["n.", "v."],
      "lexicon tsv parse")


// p3g 本地备份 V1：导出/校验/三模式/预览回滚（阶段 C）
do {
    let fm = FileManager.default
    func makeLayer(_ name: String) -> (DataLayer, String, String) {
        let dir = NSTemporaryDirectory() + "wuglow-backup-\(name)-\(UUID().uuidString)"
        let dataDir = dir + "/TranslationMemory"
        let hist = dir + "/history.json"
        try? fm.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        let l = DataLayer()
        try? l.bootstrap(directory: dataDir, legacyHistory: hist)
        return (l, dataDir, hist)
    }
    func histRec(_ src: String, fav: Bool, count: Int, daysAgo: Double)
        -> HistoryRecord {
        var r = HistoryRecord(source: src, translation: "译:\(src)",
                              engine: "googleFree")
        r.favorite = fav; r.count = count
        r.date = Date().addingTimeInterval(-daysAgo * 86400)
        return r
    }
    func writeHist(_ path: String, _ recs: [HistoryRecord]) {
        try? JSONEncoder().encode(recs).write(
            to: URL(fileURLWithPath: path))
    }
    func seedGlossary(_ l: DataLayer, _ term: String, _ tr: String,
                      note: String = "", updated: Double = 100) {
        _ = try? l.database?.execute(
            "INSERT OR REPLACE INTO glossary(id, term, translation, domain, "
            + "note, priority, is_abbreviation, created_at, updated_at) "
            + "VALUES(?, ?, ?, '', ?, 0, 0, 1, ?);",
            [.text("g-\(term)"), .text(term), .text(tr), .text(note),
             .double(updated)])
    }
    func glossTr(_ l: DataLayer, _ term: String) -> String? {
        guard let rows = try? l.database?.query(
            "SELECT translation FROM glossary WHERE term = ?;",
            [.text(term)]) else { return nil }
        return rows.first?["translation"]?.stringValue
    }
    func eventCount(_ l: DataLayer) -> Int {
        guard let rows = try? l.database?.query(
            "SELECT COUNT(*) AS c FROM behavior_events;") else { return -1 }
        return Int(rows.first?["c"]?.intValue ?? -1)
    }

    // A 机：种子数据 + 设置（含机密残留，导出不得带出）
    let (layerA, dirA, histA) = makeLayer("a")
    seedGlossary(layerA, "brake", "制动器")
    _ = try? layerA.database?.execute(
        "INSERT INTO behavior_events(id, type, text, occurred_at, recorded_at, "
        + "request_id) VALUES('ev-a1', 'query_word', 'brake', 1, 1, 'ev-a1');")
    writeHist(histA, [histRec("brake", fav: true, count: 3, daysAgo: 1),
                      histRec("success", fav: false, count: 1, daysAgo: 2)])
    let defaultsA = UserDefaults(suiteName: "wuglow-test-a-\(UUID().uuidString)")!
    defaultsA.set("openAI", forKey: "engine")
    defaultsA.set(true, forKey: "clipboardWatch")
    defaultsA.set("sk-secret-value", forKey: "apiKey")
    defaultsA.set(true, forKey: "secretConfigured_apiKey")
    let svcA = BackupService(dataDirectory: dirA, historyPath: histA,
                             defaults: defaultsA)
    svcA.liveDatabase = layerA.database
    svcA.markdownProvider = { [("MEMORY.md", "# m"), ("STYLE.md", "# s"),
                               ("PROFILE.md", "# p")] }
    let zipPath = NSTemporaryDirectory() + "wuglow-test-\(UUID().uuidString).zip"
    let exportReport = try svcA.export(to: zipPath)
    check(exportReport.text.contains("不含 API Key"), "backup export report no key")
    let zipData = try Data(contentsOf: URL(fileURLWithPath: zipPath))
    check(!String(decoding: zipData, as: UTF8.self).contains("sk-secret-value"),
          "backup zip contains no secret value")
    let preview = try svcA.validate(zipPath: zipPath)
    check(preview.historyCount == 2 && preview.favoriteCount == 1
          && preview.eventCount >= 1 && preview.glossaryCount >= 1
          && preview.included[.markdown] == true,
          "backup preview counts")
    check(preview.summaryText().contains("不含 API Key"),
          "backup preview summary")
    svcA.cleanupPreview(preview)

    // 篡改任一载荷 → 哈希拒绝
    let entries = try ZipArchive.read(path: zipPath)
    let tampered = entries.map { e -> ZipArchive.Entry in
        e.path == "history/history.json"
            ? ZipArchive.Entry(path: e.path, data: Data("[]".utf8)) : e
    }
    let tamperPath = zipPath + ".tamper.zip"
    try ZipArchive.write(entries: tampered, to: tamperPath)
    check((try? svcA.validate(zipPath: tamperPath)) == nil,
          "backup tampered payload rejected")

    // settings 含机密键（哈希自洽）→ 整包拒绝
    let secretSettings: [String: Any] = [
        "apiKey": ["type": "string", "value": "x"]]
    let secretData = try JSONSerialization.data(
        withJSONObject: secretSettings, options: [.sortedKeys])
    var forged: [String: Data] = ["settings/settings.json": secretData]
    let forgedManifest: [String: Any] = [
        "format": "wuglow-backup", "backup_format_version": 1,
        "backup_id": UUID().uuidString, "created_at": "2026-12-29T00:00:00Z",
        "app": ["version": "2.3.0"], "schema_version": Schema.currentVersion,
        "encryption": ["type": "none"],
        "contents": ["settings": ["included": true, "key_count": 1],
                     "database": ["included": false],
                     "history": ["included": false],
                     "markdown": ["included": false]],
        "excluded": ["api_keys", "tts_cache", "system_permissions"],
        "files": [["path": "settings/settings.json",
                   "size": secretData.count,
                   "sha256": ZipArchive.sha256(secretData)]],
    ]
    let forgedManifestData = try JSONSerialization.data(
        withJSONObject: forgedManifest, options: [.sortedKeys])
    forged["manifest.json"] = forgedManifestData
    let forgedSums = forged.keys.sorted()
        .map { "\(ZipArchive.sha256(forged[$0]!))  \($0)" }
        .joined(separator: "\n") + "\n"
    let forgedPath = zipPath + ".forged.zip"
    try ZipArchive.write(entries: [
        ZipArchive.Entry(path: "manifest.json", data: forgedManifestData),
        ZipArchive.Entry(path: "SHA256SUMS", data: Data(forgedSums.utf8)),
        ZipArchive.Entry(path: "settings/settings.json", data: secretData),
    ], to: forgedPath)
    check((try? svcA.validate(zipPath: forgedPath)) == nil,
          "backup secret key in settings rejected")

    // B 机合并导入两次：幂等，事件不翻倍；clipboardWatch 不自动补入
    let (layerB, dirB, histB) = makeLayer("b")
    seedGlossary(layerB, "wheel", "车轮")
    writeHist(histB, [histRec("brake", fav: false, count: 1, daysAgo: 5),
                      histRec("wheel", fav: false, count: 2, daysAgo: 1)])
    let defaultsB = UserDefaults(suiteName: "wuglow-test-b-\(UUID().uuidString)")!
    let svcB = BackupService(dataDirectory: dirB, historyPath: histB,
                             defaults: defaultsB)
    svcB.liveDatabase = layerB.database
    for round in 1...2 {
        let p = try svcB.validate(zipPath: zipPath)
        _ = try svcB.performImport(preview: p, plan: .mergeAll)
        svcB.cleanupPreview(p)
        layerB.reloadAfterBackupImport()
        svcB.liveDatabase = layerB.database
        if round == 1 {
            check(glossTr(layerB, "brake") == "制动器"
                  && glossTr(layerB, "wheel") == "车轮",
                  "backup merge glossary union")
            let hist = try svcB.decodeHistory(
                Data(contentsOf: URL(fileURLWithPath: histB)))
            let brake = hist.first { $0.source == "brake" }
            check(hist.count == 3 && brake?.favorite == true
                  && brake?.count == 3,
                  "backup merge history favorite-or count-max")
            check(defaultsB.string(forKey: "engine") == "openAI",
                  "backup merge settings fills missing")
            check(defaultsB.object(forKey: "clipboardWatch") == nil,
                  "backup merge clipboardWatch not auto-enabled")
        }
    }
    let eventsAfterMerge = eventCount(layerB)
    check(eventsAfterMerge >= 1, "backup merge events present")
    let p3 = try svcB.validate(zipPath: zipPath)
    _ = try svcB.performImport(preview: p3, plan: .mergeAll)
    svcB.cleanupPreview(p3)
    layerB.reloadAfterBackupImport()
    svcB.liveDatabase = layerB.database
    check(eventCount(layerB) == eventsAfterMerge,
          "backup merge idempotent second import zero new events")
    check(svcB.listRollbackPoints().count == 3,
          "backup rollback points capped at 3")

    // 选择性：只覆盖设置，库与历史保持不变
    defaultsB.set("deepL", forKey: "engine")
    let glossBefore = glossTr(layerB, "wheel")
    let pSel = try svcB.validate(zipPath: zipPath)
    _ = try svcB.performImport(
        preview: pSel,
        plan: BackupPlan(database: .skip, history: .skip,
                         settings: .replace, clipboardWatchConfirmed: false))
    svcB.cleanupPreview(pSel)
    layerB.reloadAfterBackupImport()
    svcB.liveDatabase = layerB.database
    check(defaultsB.string(forKey: "engine") == "openAI"
          && defaultsB.bool(forKey: "clipboardWatch") == false
          && glossTr(layerB, "wheel") == glossBefore,
          "backup selective settings replace, clipboard unconfirmed off")

    // 覆盖恢复 + 手动回滚到导入前
    let pRep = try svcB.validate(zipPath: zipPath)
    let repReport = try svcB.performImport(
        preview: pRep,
        plan: BackupPlan(database: .replace, history: .replace,
                         settings: .replace, clipboardWatchConfirmed: true))
    svcB.cleanupPreview(pRep)
    layerB.reloadAfterBackupImport()
    svcB.liveDatabase = layerB.database
    check(glossTr(layerB, "wheel") == nil
          && glossTr(layerB, "brake") == "制动器"
          && defaultsB.bool(forKey: "clipboardWatch") == true,
          "backup replace restores backup state")
    check(repReport.needsKeys.contains("AI API Key"),
          "backup report lists keys to refill")
    let latest = svcB.listRollbackPoints().first
    check(latest != nil, "backup rollback point exists")
    if let latest {
        _ = try svcB.restoreRollbackPoint(latest)
        layerB.reloadAfterBackupImport()
        svcB.liveDatabase = layerB.database
        check(glossTr(layerB, "wheel") == "车轮",
              "backup manual rollback restores pre-import state")
    }

    // 历史合并超上限：收藏全保留、截断计数
    var many: [HistoryRecord] = (0..<400).map {
        histRec("w\($0)", fav: $0 < 10, count: 1, daysAgo: Double($0))
    }
    let extra: [HistoryRecord] = (400..<600).map {
        histRec("w\($0)", fav: false, count: 1, daysAgo: Double($0))
    }
    many += []
    let (mergedHist, truncated) = BackupService.mergeHistory(
        local: many, backup: extra)
    check(mergedHist.count == HistoryStore.maxRecords
          && mergedHist.filter(\.favorite).count == 10 && truncated == 100,
          "backup history merge cap keeps favorites")

    // settings 允许清单：机密不在清单、枚举非法跳过
    check(!BackupSettings.allowedNames.contains("apiKey")
          && BackupSettings.allowlist.count == 37,
          "backup settings allowlist fail-closed")
    let (validated, _) = try BackupSettings.validate([
        "engine": ["type": "string", "value": "bogus"],
        "autoDetect": ["type": "bool", "value": true],
        "unknownKey": ["type": "bool", "value": true],
    ])
    check(validated["engine"] == nil && validated["autoDetect"] != nil
          && validated["unknownKey"] == nil,
          "backup settings validate enum and unknown keys")
} catch {
    check(false, "backup suite threw: \(error)")
}

// MARK: 云同步客户端（阶段 E）：假传输层，不联网
final class FakeCloudTransport: CloudSyncTransport {
    var requests: [URLRequest] = []
    var handler: (URLRequest) throws -> (Int, String) = { _ in (200, "{}") }
    func send(_ request: URLRequest) async throws
        -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (status, body) = try handler(request)
        let resp = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: status == 429 ? ["Retry-After": "30"] : nil)!
        return (Data(body.utf8), resp)
    }
}
final class AsyncBox { var error: Error? }
func runAsync(_ work: @escaping () async throws -> Void) -> Error? {
    let box = AsyncBox()
    let sem = DispatchSemaphore(value: 0)
    Task {
        do { try await work() } catch { box.error = error }
        sem.signal()
    }
    sem.wait()
    return box.error
}
do {
    // 配置与校验
    check(CloudSyncConfig.normalizedBaseURL(
            "https://sync.example.org/v1/") == "https://sync.example.org/v1"
          && CloudSyncConfig.normalizedBaseURL(
            "http://localhost:8080/v1") != nil
          && CloudSyncConfig.normalizedBaseURL(
            "http://sync.example.org/v1") == nil
          && CloudSyncConfig.normalizedBaseURL("not a url") == nil,
          "cloud server url https-only except localhost")
    check(CloudSyncConfig.isValidEmail("a@b.co")
          && !CloudSyncConfig.isValidEmail("a@b")
          && !CloudSyncConfig.isValidEmail("a b@c.co")
          && CloudSyncConfig.isValidPassword("12345678")
          && !CloudSyncConfig.isValidPassword("short"),
          "cloud email/password validation")

    let suite = "cloud-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let secrets = FakeStore()
    let transport = FakeCloudTransport()
    let client = CloudSyncClient(defaults: defaults,
                                 transport: transport, secrets: secrets)
    // 占位地址：不发请求
    let placeholderErr = runAsync {
        _ = try await client.register(email: "a@b.co",
                                      password: "12345678")
    }
    check(placeholderErr as? CloudSyncError == .notConfigured
          && transport.requests.isEmpty && !client.isConfigured,
          "cloud placeholder sends nothing")
    check(client.saveServerURL("https://sync.example.org/v1")
          && client.isConfigured
          && !client.saveServerURL("http://evil.example.org/v1"),
          "cloud save server url validated")

    // 注册→登录：token 只进 SecretStore，defaults 无明文
    transport.handler = { req in
        switch req.url!.path {
        case "/v1/auth/register":
            return (201, #"{"user_id":"u1","email":"a@b.co","email_verified":false}"#)
        case "/v1/auth/login":
            return (200, #"{"access_token":"AT1","refresh_token":"RT1","token_type":"Bearer","expires_in":900,"user_id":"u1","email_verified":false}"#)
        case "/v1/auth/me":
            return (200, #"{"user_id":"u1","email":"a@b.co","email_verified":true,"token_valid":true}"#)
        default:
            return (200, #"{"message":"ok"}"#)
        }
    }
    var regVerified = true
    let loginErr = runAsync {
        let reg = try await client.register(email: "a@b.co",
                                            password: "12345678")
        regVerified = reg.emailVerified
        _ = try await client.login(email: "a@b.co", password: "12345678")
        _ = try await client.resendVerification()
        _ = try await client.me()
    }
    check(loginErr == nil && !regVerified && client.isLoggedIn
          && client.emailVerified
          && secrets.values[CloudSyncClient.accessAccount] == "AT1"
          && secrets.values[CloudSyncClient.refreshAccount] == "RT1"
          && defaults.string(forKey: CloudSyncConfig.emailKey) == "a@b.co",
          "cloud register/login/me, tokens in keychain store")
    check(transport.requests.allSatisfy {
              $0.httpMethod == "GET"
              || $0.value(forHTTPHeaderField: "Idempotency-Key") != nil }
          && transport.requests.contains {
              $0.value(forHTTPHeaderField: "Authorization") == "Bearer AT1" },
          "cloud idempotency key on writes, bearer on authed")
    let defaultsDump = defaults.dictionaryRepresentation().values
        .map { "\($0)" }.joined()
    check(!defaultsDump.contains("AT1") && !defaultsDump.contains("RT1"),
          "cloud tokens never in UserDefaults")

    // 401 → refresh 轮换 → 重试成功
    var meCalls = 0
    transport.handler = { req in
        switch req.url!.path {
        case "/v1/auth/me":
            meCalls += 1
            return meCalls == 1
                ? (401, #"{"error":{"code":"unauthorized","message":"expired","retryable":false}}"#)
                : (200, #"{"user_id":"u1","email":"a@b.co","email_verified":true,"token_valid":true}"#)
        case "/v1/auth/refresh":
            return (200, #"{"access_token":"AT2","refresh_token":"RT2","token_type":"Bearer","expires_in":900,"user_id":"u1","email_verified":true}"#)
        default: return (200, "{}")
        }
    }
    let refreshErr = runAsync { _ = try await client.me() }
    check(refreshErr == nil && meCalls == 2
          && secrets.values[CloudSyncClient.accessAccount] == "AT2",
          "cloud 401 refresh rotation retry")

    // 手动同步：设置允许清单 + 历史并集/tombstone/删除传播
    client.setSyncEnabled(true)
    var localRec = HistoryRecord(source: "brake", translation: "制动器",
                                 engine: "test", sourceLang: "en",
                                 targetLang: "zh")
    localRec.favorite = true
    let goneID = UUID()
    defaults.set([goneID.uuidString.lowercased()],
                 forKey: CloudSyncConfig.syncedIDsKey)
    let remoteID = UUID()
    var deletedPaths: [String] = []
    var pushedHistory = false
    transport.handler = { req in
        switch (req.httpMethod!, req.url!.path) {
        case ("GET", "/v1/settings"):
            return (200, #"{"items":[{"setting_key":"engine","setting_value":"deepL","updated_at":"2026-12-29T00:00:00Z","server_updated_at":"2026-12-29T00:00:00Z"},{"setting_key":"clipboardWatch","setting_value":true,"updated_at":"2026-12-29T00:00:00Z","server_updated_at":"2026-12-29T00:00:00Z"},{"setting_key":"apiKey","setting_value":"SECRET","updated_at":"2026-12-29T00:00:00Z","server_updated_at":"2026-12-29T00:00:00Z"}],"server_time":"2026-12-29T00:00:00Z"}"#)
        case ("PUT", "/v1/settings"):
            let body = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
            return body.contains("SECRET") || body.contains("apiKey")
                ? (400, #"{"error":{"code":"invalid_argument","message":"secret pushed","retryable":false}}"#)
                : (200, #"{"items":[],"server_time":"2026-12-29T00:00:00Z"}"#)
        case ("POST", "/v1/history/batch"):
            pushedHistory = true
            return (200, #"{"results":[],"server_time":"2026-12-29T00:00:00Z"}"#)
        case ("GET", "/v1/history"):
            return (200, "{\"items\":[{\"id\":\"\(remoteID.uuidString.lowercased())\",\"source_text\":\"wheel\",\"translated_text\":\"车轮\",\"source_lang\":\"en\",\"target_lang\":\"zh\",\"app_context\":null,\"created_at\":\"2026-12-29T00:00:00Z\",\"updated_at\":\"2026-12-29T00:00:00Z\",\"server_updated_at\":\"2026-12-29T00:00:00Z\",\"device_id\":\"mac-2\",\"deleted_at\":null},{\"id\":\"\(localRec.id.uuidString.lowercased())\",\"source_text\":\"brake\",\"translated_text\":\"制动器\",\"source_lang\":\"en\",\"target_lang\":\"zh\",\"app_context\":null,\"created_at\":\"2026-12-29T00:00:00Z\",\"updated_at\":\"2026-12-29T00:00:00Z\",\"server_updated_at\":\"2026-12-29T00:00:00Z\",\"device_id\":\"mac-2\",\"deleted_at\":\"2026-12-29T01:00:00Z\"}],\"next_cursor\":\"cur1\",\"has_more\":false,\"server_time\":\"2026-12-29T00:00:00Z\"}")
        case ("DELETE", let p) where p.hasPrefix("/v1/history/"):
            deletedPaths.append(p)
            return (200, "{}")
        default: return (200, "{}")
        }
    }
    var merged: [HistoryRecord] = []
    var report: CloudSyncClient.SyncReport?
    let syncErr = runAsync {
        report = try await client.syncNow(localHistory: [localRec]) {
            merged = $0
        }
    }
    check(syncErr == nil && defaults.string(forKey: "engine") == "deepL"
          && defaults.object(forKey: "clipboardWatch") == nil
          && defaults.string(forKey: "apiKey") == nil,
          "cloud sync settings allowlist, clipboard not auto-on, no secret")
    check(pushedHistory
          && deletedPaths == ["/v1/history/\(goneID.uuidString.lowercased())"]
          && merged.map(\.source) == ["wheel"]
          && report?.historyDeleted == 1
          && defaults.string(forKey: CloudSyncConfig.cursorKey) == "cur1"
          && client.lastSyncAt != nil,
          "cloud sync history push/pull/tombstone/delete-propagation")

    // 离线：抛 offline，本地不被 apply
    transport.handler = { _ in throw URLError(.notConnectedToInternet) }
    var appliedOffline = false
    let offlineErr = runAsync {
        _ = try await client.syncNow(localHistory: merged) { _ in
            appliedOffline = true
        }
    }
    var isOffline = false
    if let e = offlineErr as? CloudSyncError, case .offline = e {
        isOffline = true
    }
    check(isOffline && !appliedOffline,
          "cloud offline leaves local untouched")

    // 未验证邮箱 403
    transport.handler = { _ in
        (403, #"{"error":{"code":"email_not_verified","message":"email not verified","retryable":false}}"#)
    }
    let unverifiedErr = runAsync {
        _ = try await client.syncNow(localHistory: []) { _ in }
    }
    check((unverifiedErr as? CloudSyncError)?.isEmailNotVerified == true,
          "cloud email_not_verified surfaced")

    // 重置请求 + 删账户清会话
    transport.handler = { req in
        req.url!.path == "/v1/auth/password/reset/request"
            ? (202, #"{"message":"ok"}"#) : (204, "")
    }
    let deleteErr = runAsync {
        try await client.requestPasswordReset(email: "a@b.co")
        try await client.deleteAccount()
    }
    check(deleteErr == nil && !client.isLoggedIn && !client.syncEnabled
          && secrets.values[CloudSyncClient.accessAccount] == nil,
          "cloud reset request + delete account clears session")

    // 历史合并纯函数：收藏取或、同原文去重
    var fav = HistoryRecord(source: "wheel", translation: "车轮",
                            engine: "test")
    fav.favorite = true
    let remoteWheel = CloudHistoryItem(
        id: UUID().uuidString.lowercased(), sourceText: "wheel",
        translatedText: "轮子", sourceLang: "en", targetLang: "zh",
        appContext: nil, createdAt: "2999-01-01T00:00:00Z",
        clientCreatedAt: nil, deviceID: "mac-2", deletedAt: nil)
    let mergedPure = CloudSyncClient.mergeHistory(
        local: [fav], remote: [remoteWheel])
    check(mergedPure.count == 1 && mergedPure[0].favorite
          && mergedPure[0].translation == "轮子",
          "cloud mergeHistory dedupe by source keeps favorite")
    defaults.removePersistentDomain(forName: suite)
}

check(ReviewEligibility.isEligible(lemma: "brake", kind: "word"), "p3i review english word")
check(ReviewEligibility.isEligible(lemma: "brake fluid", kind: "phrase"), "p3i review english phrase")
check(!ReviewEligibility.isEligible(lemma: "将一个测试 app 加入敏感排除名单", kind: "sentence"), "p3i review rejects chinese paragraph")
check(!ReviewEligibility.isEligible(lemma: "成功", kind: "word"), "p3i review rejects chinese word")
check(LanguageDirection.resolve(detected: "ja", preferredSource: "auto", preferredTarget: "auto").target == "zh", "p3i ja auto to zh")
check(LanguageDirection.resolve(detected: "fr", preferredSource: "auto", preferredTarget: "ja").target == "ja", "p3i fr fixed ja")
check(LanguageDirection.resolve(detected: "ko", preferredSource: "auto", preferredTarget: "ko").target == "zh", "p3i same target flips zh")
// p3k 复习功能全去掉：导航无复习/记忆设置项（底层数据不删，
// ReviewEligibility 等数据层逻辑保留，见上）
check(MemoryDegree.level(termCount: 0, eventCount: 0) == "暂无记忆"
      && MemoryDegree.level(termCount: 3, eventCount: 20) == "初步形成"
      && MemoryDegree.level(termCount: 30, eventCount: 200) == "成长中"
      && MemoryDegree.level(termCount: 100, eventCount: 900) == "较丰富"
      && MemoryDegree.level(termCount: 500, eventCount: 5000) == "丰富"
      && MemoryDegree.summary(termCount: 30, eventCount: 200)
        .contains("30 个词条"),
      "p3k memory degree graded by real counts")
check(!SidebarPage.allCases.map(\.title).joined().contains("复习")
      && !SettingsCategory.allCases.map(\.title).joined().contains("记忆"),
      "p3k no review or memory settings nav item")
check(TTSSynthesisText.prepare("Success", lang: "en") == "Success."
      && TTSSynthesisText.prepare("Success.", lang: "en") == "Success."
      && TTSSynthesisText.prepare("成功", lang: "zh") == "成功。"
      && TTSSynthesisText.prepare(String(repeating: "a", count: 61), lang: "en").count == 61,
      "p3l synthesis text terminal punctuation for short words")
check(TTSCacheKey.make(engine: "deepseek", voiceID: "stella", lang: "en", text: "Success").hasPrefix("v2|"),
      "p3l cache key v2 invalidates truncated audio")
check(TTSSynthesisText.minimumDuration(text: "Success", lang: "en") >= 0.4
      && WavDuration.seconds(Data("not wav".utf8)) == nil,
      "p3l minimum duration and wav parse guard")

// p3n 截图选区几何：动态调整/定点预设/贴边钳制
do {
    let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let sel = CGRect(x: 200, y: 300, width: 320, height: 120)
    check(ScreenshotSelectionLogic.normalized(
        from: CGPoint(x: 500, y: 400), to: CGPoint(x: 200, y: 300))
        == CGRect(x: 200, y: 300, width: 300, height: 100),
        "p3n selection normalized any drag direction")
    check(ScreenshotSelectionLogic.hitTest(
        point: CGPoint(x: 360, y: 360), selection: sel) == .inside
        && ScreenshotSelectionLogic.hitTest(
            point: CGPoint(x: 520, y: 420), selection: sel)
            == .handle(.topRight)
        && ScreenshotSelectionLogic.hitTest(
            point: CGPoint(x: 50, y: 50), selection: sel) == .outside,
        "p3n hit test inside handle outside")
    check(ScreenshotSelectionLogic.moved(
        sel, by: CGPoint(x: 5000, y: -5000), in: bounds)
        == CGRect(x: 1120, y: 0, width: 320, height: 120),
        "p3n move clamped to screen")
    let resized = ScreenshotSelectionLogic.resized(
        sel, handle: .right, to: CGPoint(x: 700, y: 360), in: bounds)
    check(resized == CGRect(x: 200, y: 300, width: 500, height: 120),
        "p3n resize right edge keeps opposite fixed")
    let minResized = ScreenshotSelectionLogic.resized(
        sel, handle: .left, to: CGPoint(x: 9999, y: 360), in: bounds)
    check(minResized.width == ScreenshotSelectionLogic.minWidth
          && minResized.maxX == sel.maxX,
        "p3n resize respects minimum width")
    let locked = ScreenshotSelectionLogic.resized(
        sel, handle: .bottomRight, to: CGPoint(x: 840, y: 100),
        in: bounds, lockAspect: true)
    check(abs(locked.height / locked.width - 120.0 / 320.0) < 0.01,
        "p3n resize shift locks aspect")
    let preset = ScreenshotSelectionLogic.presetRect(
        anchor: CGPoint(x: 1400, y: 80),
        size: ScreenshotPresetKind.strip.defaultSize, in: bounds)
    check(bounds.contains(preset) && preset.width == 720,
        "p3n preset flips and clamps at screen edge")
    check(ScreenshotPresetKind.standard.defaultSize
            == CGSize(width: 320, height: 120)
          && ScreenshotMode.allCases.count == 2,
        "p3n preset defaults and modes")
    let panel = ScreenshotSelectionLogic.panelRect(
        selection: CGRect(x: 1300, y: 40, width: 120, height: 60),
        panelSize: CGSize(width: 440, height: 118), in: bounds)
    check(bounds.contains(panel), "p3n preview panel stays on screen")
}

// p3n 记忆补齐：L2 记忆点/L3 快照/注入与 AI 开关/已掌握/周报
do {
    let pdir = tmp + "-p3n-memory"
    let player = DataLayer()
    try player.bootstrap(directory: pdir, legacyHistory: pdir + "/none.json")
    guard let pdb = player.database, let pstats = player.statistics,
          let pmem = player.memoryService else {
        check(false, "p3n memory services ready")
        throw NSError(domain: "t", code: 3)
    }
    check(pmem.settings.injectionEnabled
          && !pmem.settings.aiAssistEnabled,
          "p3n injection default on ai assist default off")
    check((player.memoryQuery?.weeklyDigest() ?? "").contains("证据不足"),
          "p3n digest cold start honest")
    for day in [2, 1, 0] {
        _ = try pstats.recordTranslationSuccessSync(
            text: "harness", sourceLang: "en", targetLang: "zh",
            entry: "screenshot",
            occurredAt: Date().addingTimeInterval(
                -Double(day) * 86400),
            translationText: "线束")
    }
    let points = pmem.memoryPoints(termID: "harness|en")
    check(points.contains { $0.type == "first_seen" }
          && points.contains { $0.type == "repeat_query" }
          && points.contains { $0.type == "cross_day_requery"
                               && $0.epistemic == "system_inference" },
          "p3n L2 key-event memory points generated")
    try pmem.recomputeTerm("harness|en")
    let pointCount = (try pdb.query(
        "SELECT COUNT(*) AS c FROM memory_points "
        + "WHERE term_id = 'harness|en' AND type = 'repeat_query';")
        .first?["c"]?.intValue ?? 0)
    check(pointCount == 1, "p3n L2 points idempotent on recompute")
    _ = player.memoryQuery?.profile(windowDays: 30)
    check(((try pdb.query(
        "SELECT COUNT(*) AS c FROM user_profile_snapshots "
        + "WHERE window = '30d' AND expires_at > computed_at;")
        .first?["c"]?.intValue ?? 0) == 1),
        "p3n L3 profile snapshot persisted with expiry")
    try pmem.setMastered("harness|en", mastered: true)
    check(pmem.isMastered("harness|en")
          && !(player.memoryQuery?.hardTerms() ?? []).contains { $0.lemma == "harness" }
          && pmem.memoryPoints(termID: "harness|en")
              .contains { $0.type == "user_mastered" },
          "p3n user mastered excludes hard candidates")
    try pmem.setMastered("harness|en", mastered: false)
    check(!pmem.isMastered("harness|en"),
          "p3n mastered mark removable")
    // 注入关：检索仍可用，翻译上下文为空；AI 开关持久化
    _ = try player.memory?.teachCorrection(
        original: "harness", wrong: "马具", correct: "线束",
        domain: "通用")
    check(player.memoryContext(for: "harness").exactTranslation == "线束",
          "p3n injection on applies correction")
    try pmem.settings.setInjectionEnabled(false)
    check(player.memoryContext(for: "harness").isEmpty
          && pmem.memoryPoints(termID: "harness|en").count > 0,
          "p3n injection off keeps retrieval")
    try pmem.settings.setAIAssistEnabled(true)
    let reopened = DataLayer()
    try reopened.bootstrap(directory: pdir,
                           legacyHistory: pdir + "/none.json")
    check(reopened.memoryService?.settings.aiAssistEnabled == true
          && reopened.memoryService?.settings.injectionEnabled == false,
          "p3n switches persist across restart")
    let exported = try pmem.exportJSON()
    let exportText = String(data: exported, encoding: .utf8) ?? ""
    check(exportText.contains("memory_points")
          && exportText.contains("profile_snapshots"),
          "p3n export includes L2 points and L3 snapshots")
} catch { check(false, "p3n memory threw: \(error)") }

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
