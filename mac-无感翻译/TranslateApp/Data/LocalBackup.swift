import Foundation
import CryptoKit
import Compression

/// 本地备份 V1（阶段 C）：导出 / 导入 / 回滚核心。
/// 格式权威：docs/BACKUP_FORMAT_SPEC.md；产品语义：docs/LOCAL_BACKUP_V1.md。
/// 本文件只依赖 Foundation + SQLite（经 Database），可在数据层单测中运行；
/// UI（设置页）负责保存/打开面板、确认弹窗与导入后刷新。
///
/// 安全口径：
/// - 机密（apiKey/deepLKey/deepSeekTTSKey/secretConfigured_*）永不进备份；
///   导入包中出现机密键名整包拒绝。
/// - 校验（ZIP 结构/manifest/SHA256SUMS/载荷）全部只读完成前零写入；
///   写入前先建回滚点，执行失败自动恢复回滚点。
/// - ZIP 写入用 store（无压缩，合法 ZIP）；读取支持 store 与 deflate。

enum BackupError: Error, CustomStringConvertible {
    case invalid(String)
    case io(String)
    var description: String {
        switch self {
        case .invalid(let m): return m
        case .io(let m): return m
        }
    }
}

enum BackupCategory: String, CaseIterable {
    case database, history, settings, markdown
}

enum BackupStrategy: String {
    case replace   // 覆盖恢复
    case merge     // 合并导入（只追加、不删除本机已有）
    case skip      // 本类别保持不变
}

/// 导入计划：每类别独立策略（模式 A=全 replace，B=全 merge，
/// C=选择性逐类别勾选，见 LOCAL_BACKUP_V1.md §4）。
struct BackupPlan {
    var database: BackupStrategy = .merge
    var history: BackupStrategy = .merge
    var settings: BackupStrategy = .merge
    /// 覆盖导入含 clipboardWatch=true 时须二次确认；false=该键落 false。
    var clipboardWatchConfirmed = false
    static var replaceAll: BackupPlan {
        BackupPlan(database: .replace, history: .replace, settings: .replace)
    }
    static var mergeAll: BackupPlan { BackupPlan() }
    func strategy(for c: BackupCategory) -> BackupStrategy {
        switch c {
        case .database: return database
        case .history: return history
        case .settings: return settings
        case .markdown: return .skip
        }
    }
}

struct BackupPreview {
    var backupID: String
    var createdAt: String
    var appVersion: String
    var schemaVersion: Int
    var included: [BackupCategory: Bool]
    var eventCount: Int
    var termCount: Int
    var glossaryCount: Int
    var correctionCount: Int
    var historyCount: Int
    var favoriteCount: Int
    var settingsKeyCount: Int
    var warnings: [String]
    /// 暂存目录（已校验解压）；导入后由调用方 cleanup。
    var stagingDirectory: String
    var sourceName: String
    func summaryText() -> String {
        var lines = ["备份时间：\(createdAt)（UTC）",
                     "来源版本：\(appVersion)，schema v\(schemaVersion)"]
        if included[.database] == true {
            lines.append("记忆库：事件 \(eventCount) · 词条 \(termCount)"
                + " · 术语 \(glossaryCount) · 纠错 \(correctionCount)")
        }
        if included[.history] == true {
            lines.append("历史：\(historyCount) 条（收藏 \(favoriteCount)）")
        }
        if included[.settings] == true {
            lines.append("设置：\(settingsKeyCount) 项")
        }
        lines.append("不含 API Key、TTS 缓存与系统权限，恢复后需重新填写 Key。")
        if !warnings.isEmpty {
            lines.append("警告：" + warnings.joined(separator: "；"))
        }
        return lines.joined(separator: "\n")
    }
}

struct BackupReport {
    var lines: [String] = []
    var rollbackDirectory: String?
    var needsKeys: [String] = []
    var text: String { lines.joined(separator: "\n") }
}

struct RollbackPoint {
    var directory: String
    var createdAt: String
    var reason: String
}

// MARK: - settings 允许清单（单一常量表，导出/导入共用，fail-closed）

enum BackupSettings {
    struct Key {
        var name: String
        var type: String            // bool | string | double
        var allowed: [String]?      // 枚举字符串取值域
    }
    static let allowlist: [Key] = [
        Key(name: "engine", type: "string",
            allowed: ["googleFree", "openAI", "deepL"]),
        Key(name: "apiBaseURL", type: "string", allowed: nil),
        Key(name: "model", type: "string", allowed: nil),
        Key(name: "engineEnabled_googleFree", type: "bool", allowed: nil),
        Key(name: "engineEnabled_openAI", type: "bool", allowed: nil),
        Key(name: "engineEnabled_deepL", type: "bool", allowed: nil),
        Key(name: "autoDetect", type: "bool", allowed: nil),
        Key(name: "fixedSource", type: "string",
            allowed: ["auto", "zh", "en", "zh-CN"]),
        Key(name: "fixedTarget", type: "string",
            allowed: ["auto", "zh", "en", "zh-CN"]),
        Key(name: "autoTranslateOnSelect", type: "bool", allowed: nil),
        Key(name: "dragSelectEnabled", type: "bool", allowed: nil),
        Key(name: "doubleClickSelectEnabled", type: "bool", allowed: nil),
        Key(name: "showOriginal", type: "bool", allowed: nil),
        Key(name: "popupShowExplanation", type: "bool", allowed: nil),
        Key(name: "showPopButton", type: "bool", allowed: nil),
        Key(name: "recordSelectionHistory", type: "bool", allowed: nil),
        Key(name: "clipboardWatch", type: "bool", allowed: nil),
        Key(name: "clipboardFallback", type: "bool", allowed: nil),
        Key(name: "autoSpeak", type: "bool", allowed: nil),
        Key(name: "speechEngine", type: "string",
            allowed: ["system", "deepseek", "edge", "api"]),
        Key(name: "voiceSelectionID", type: "string", allowed: nil),
        Key(name: "discoveredAPIVoicesJSON", type: "string",
            allowed: nil),
        Key(name: "discoveredVoicesBaseURL", type: "string",
            allowed: nil),
        Key(name: "speechVoice_zh", type: "string", allowed: nil),
        Key(name: "speechVoice_en", type: "string", allowed: nil),
        Key(name: "englishAccent", type: "string",
            allowed: ["en-US", "en-GB"]),
        Key(name: "deepSeekVoice", type: "string",
            allowed: ["stella", "tide"]),
        Key(name: "launchAtLogin", type: "bool", allowed: nil),
        Key(name: "showStatusBarName", type: "bool", allowed: nil),
        Key(name: "autoCheckForUpdates", type: "bool", allowed: nil),
        Key(name: "hotkey_selection", type: "string", allowed: nil),
        Key(name: "hotkey_input", type: "string", allowed: nil),
        Key(name: "hotkey_screenshot", type: "string", allowed: nil),
        Key(name: "hotkey_silentOCR", type: "string", allowed: nil),
        Key(name: "soul_accuracy_first", type: "bool", allowed: nil),
        Key(name: "soul_keep_terminology", type: "bool", allowed: nil),
        Key(name: "soul_show_alternatives", type: "bool", allowed: nil),
        Key(name: "soul_formal_style", type: "bool", allowed: nil),
        Key(name: "soul_explain_when_needed", type: "bool", allowed: nil),
        Key(name: "soul_use_memory", type: "bool", allowed: nil),
    ]
    static var allowedNames: Set<String> { Set(allowlist.map(\.name)) }
    static func isSecretKey(_ name: String) -> Bool {
        name == "apiKey" || name == "deepLKey" || name == "deepSeekTTSKey"
            || name.hasPrefix("secretConfigured_")
    }

    /// 从 defaults 收集允许清单内实际存在的键；发现机密明文残留只警告不导出。
    static func collect(from defaults: UserDefaults)
        -> (values: [String: [String: Any]], warnings: [String]) {
        var out: [String: [String: Any]] = [:]
        var warnings: [String] = []
        for key in allowlist {
            guard let raw = defaults.object(forKey: key.name) else { continue }
            switch key.type {
            case "bool":
                if let v = raw as? Bool {
                    out[key.name] = ["type": "bool", "value": v]
                }
            case "double":
                if let v = raw as? Double {
                    out[key.name] = ["type": "double", "value": v]
                }
            default:
                if let v = raw as? String {
                    out[key.name] = ["type": "string", "value": v]
                }
            }
        }
        for secret in ["apiKey", "deepLKey", "deepSeekTTSKey"]
        where defaults.string(forKey: secret)?.isEmpty == false {
            warnings.append("本机存在 \(secret) 明文残留，未导出，建议重新保存 Key 以迁入钥匙串")
        }
        return (out, warnings)
    }

    /// 校验 settings.json 内容：机密键整包拒绝；清单外键/非法枚举跳过+警告。
    static func validate(_ dict: [String: Any])
        throws -> (values: [String: [String: Any]], warnings: [String]) {
        var out: [String: [String: Any]] = [:]
        var warnings: [String] = []
        let byName = Dictionary(uniqueKeysWithValues: allowlist.map { ($0.name, $0) })
        for (name, raw) in dict {
            if isSecretKey(name) {
                throw BackupError.invalid(
                    "备份 settings 含机密键 \(name)，整包拒绝（正常导出永不包含）")
            }
            guard let spec = byName[name] else {
                warnings.append("忽略未知设置键 \(name)")
                continue
            }
            guard let entry = raw as? [String: Any],
                  let type = entry["type"] as? String, type == spec.type,
                  let value = entry["value"] else {
                warnings.append("跳过格式不符的设置键 \(name)")
                continue
            }
            switch spec.type {
            case "bool":
                guard value is Bool else {
                    warnings.append("跳过类型不符的设置键 \(name)"); continue
                }
            case "double":
                guard value is NSNumber else {
                    warnings.append("跳过类型不符的设置键 \(name)"); continue
                }
            default:
                guard let s = value as? String else {
                    warnings.append("跳过类型不符的设置键 \(name)"); continue
                }
                if let allowed = spec.allowed, !allowed.contains(s) {
                    warnings.append("跳过取值非法的设置键 \(name)=\(s)")
                    continue
                }
                if name.hasPrefix("hotkey_") {
                    let parts = s.split(separator: ",")
                    guard parts.count == 2, UInt16(parts[0]) != nil,
                          UInt(parts[1]) != nil else {
                        warnings.append("跳过无法解析的快捷键 \(name)")
                        continue
                    }
                }
            }
            out[name] = ["type": type, "value": value]
        }
        return (out, warnings)
    }

    /// 应用设置。replace：清单键按备份有无写/删；merge：只补缺失，
    /// clipboardWatch 不自动补入 true。返回报告行。
    @discardableResult
    static func apply(_ values: [String: [String: Any]],
                      strategy: BackupStrategy,
                      clipboardWatchConfirmed: Bool,
                      to defaults: UserDefaults) -> [String] {
        var applied: [String] = []
        var skipped: [String] = []
        for key in allowlist {
            let entry = values[key.name]
            switch strategy {
            case .replace:
                if let entry, let value = entry["value"] {
                    if key.name == "clipboardWatch",
                       (value as? Bool) == true, !clipboardWatchConfirmed {
                        defaults.set(false, forKey: key.name)
                        skipped.append("clipboardWatch（未确认监听，落为关）")
                    } else {
                        defaults.set(value, forKey: key.name)
                        applied.append(key.name)
                    }
                } else {
                    defaults.removeObject(forKey: key.name)
                }
            case .merge:
                guard let entry, let value = entry["value"] else { continue }
                if defaults.object(forKey: key.name) != nil {
                    skipped.append(key.name)
                } else if key.name == "clipboardWatch",
                          (value as? Bool) == true {
                    skipped.append("clipboardWatch（合并模式不自动开启监听）")
                } else {
                    defaults.set(value, forKey: key.name)
                    applied.append(key.name)
                }
            case .skip:
                break
            }
        }
        return ["设置\(strategy == .replace ? "覆盖" : "合并")：写入 "
            + "\(applied.count) 项"
            + (skipped.isEmpty ? "" : "，跳过 \(skipped.joined(separator: "、"))")]
    }
}

// MARK: - ZIP（store 写 / store+deflate 读，含安全上限）

enum ZipArchive {
    struct Entry { var path: String; var data: Data }

    static func write(entries: [Entry], to path: String) throws {
        var out = Data()
        var central = Data()
        func u16(_ v: Int) -> Data {
            var x = UInt16(v).littleEndian
            return Data(bytes: &x, count: 2)
        }
        func u32(_ v: Int) -> Data {
            var x = UInt32(v).littleEndian
            return Data(bytes: &x, count: 4)
        }
        for entry in entries {
            let name = Data(entry.path.utf8)
            let crc = crc32(entry.data)
            let offset = out.count
            var local = Data()
            local += u32(0x04034b50); local += u16(20); local += u16(0x0800)
            local += u16(0)                       // store
            local += u16(0); local += u16(0x21)   // time/date 1980-01-01
            local += u32(Int(crc))
            local += u32(entry.data.count); local += u32(entry.data.count)
            local += u16(name.count); local += u16(0)
            local += name; local += entry.data
            out += local
            var cen = Data()
            cen += u32(0x02014b50); cen += u16(20); cen += u16(20)
            cen += u16(0x0800); cen += u16(0)
            cen += u16(0); cen += u16(0x21)
            cen += u32(Int(crc))
            cen += u32(entry.data.count); cen += u32(entry.data.count)
            cen += u16(name.count)
            cen += u16(0); cen += u16(0); cen += u16(0); cen += u16(0)
            cen += u32(0)                         // external attrs
            cen += u32(offset)
            cen += name
            central += cen
        }
        let centralOffset = out.count
        out += central
        var end = Data()
        end += u32(0x06054b50); end += u16(0); end += u16(0)
        end += u16(entries.count); end += u16(entries.count)
        end += u32(central.count); end += u32(centralOffset); end += u16(0)
        out += end
        do { try out.write(to: URL(fileURLWithPath: path), options: .atomic) }
        catch { throw BackupError.io("写入 ZIP 失败：\(error.localizedDescription)") }
    }

    /// 读取并做结构安全校验：路径穿越/绝对路径/符号链接/重复条目/
    /// 超限（单文件 2GiB、合计 4GiB、文件数 64、压缩比 100:1）整包拒绝。
    static func read(path: String) throws -> [Entry] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            throw BackupError.invalid("无法读取备份文件")
        }
        func u16(_ off: Int) -> Int {
            Int(data[off]) | Int(data[off + 1]) << 8
        }
        func u32(_ off: Int) -> Int {
            Int(data[off]) | Int(data[off + 1]) << 8
                | Int(data[off + 2]) << 16 | Int(data[off + 3]) << 24
        }
        guard data.count >= 22 else {
            throw BackupError.invalid("备份文件过小，不是有效 ZIP")
        }
        // 找 End Of Central Directory（自尾部回扫，容忍注释）
        var eocd = -1
        var i = data.count - 22
        while i >= 0 && i >= data.count - 22 - 65536 {
            if u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else {
            throw BackupError.invalid("不是有效 ZIP（缺中央目录）")
        }
        let count = u16(eocd + 10)
        guard count <= 64 else {
            throw BackupError.invalid("备份文件条目过多（\(count) > 64），拒绝")
        }
        var pos = u32(eocd + 16)
        var entries: [Entry] = []
        var seen = Set<String>()
        var total = 0
        for _ in 0..<count {
            guard pos + 46 <= data.count, u32(pos) == 0x02014b50 else {
                throw BackupError.invalid("ZIP 中央目录损坏")
            }
            let method = u16(pos + 10)
            let crc = u32(pos + 16)
            let compSize = u32(pos + 20)
            let size = u32(pos + 24)
            let nameLen = u16(pos + 28)
            let extraLen = u16(pos + 30)
            let commentLen = u16(pos + 32)
            let extAttrs = u32(pos + 38)
            let localOffset = u32(pos + 42)
            guard pos + 46 + nameLen <= data.count,
                  let name = String(bytes: data[(pos + 46)..<(pos + 46 + nameLen)],
                                    encoding: .utf8) else {
                throw BackupError.invalid("ZIP 条目名损坏")
            }
            pos += 46 + nameLen + extraLen + commentLen
            if name.hasSuffix("/") { continue }   // 目录条目忽略
            guard !name.hasPrefix("/"), !name.contains(".."),
                  !name.contains("\\") else {
                throw BackupError.invalid("备份含非法路径 \(name)，整包拒绝")
            }
            // Unix 符号链接：external attrs 高 16 位文件类型 0o120000
            if (extAttrs >> 16) & 0o170000 == 0o120000 {
                throw BackupError.invalid("备份含符号链接 \(name)，整包拒绝")
            }
            guard seen.insert(name).inserted else {
                throw BackupError.invalid("备份含重复条目 \(name)，整包拒绝")
            }
            guard size <= 2 * 1024 * 1024 * 1024 else {
                throw BackupError.invalid("备份条目 \(name) 超过 2GiB 上限，拒绝")
            }
            total += size
            guard total <= 4 * 1024 * 1024 * 1024 else {
                throw BackupError.invalid("备份解压总大小超过 4GiB 上限，拒绝")
            }
            if compSize > 0, size / max(compSize, 1) > 100 {
                throw BackupError.invalid("备份条目 \(name) 压缩比异常，拒绝")
            }
            // 本地头定位数据
            guard localOffset + 30 <= data.count,
                  u32(localOffset) == 0x04034b50 else {
                throw BackupError.invalid("ZIP 本地头损坏（\(name)）")
            }
            let lNameLen = u16(localOffset + 26)
            let lExtraLen = u16(localOffset + 28)
            let dataStart = localOffset + 30 + lNameLen + lExtraLen
            guard dataStart + compSize <= data.count else {
                throw BackupError.invalid("ZIP 数据截断（\(name)）")
            }
            let payload = data[dataStart..<(dataStart + compSize)]
            let raw: Data
            switch method {
            case 0:
                raw = Data(payload)
            case 8:
                raw = try inflate(Data(payload), expected: size, name: name)
            default:
                throw BackupError.invalid("不支持的 ZIP 压缩方法 \(method)（\(name)）")
            }
            guard raw.count == size, Int(crc32(raw)) == crc else {
                throw BackupError.invalid("ZIP 条目 \(name) 校验失败（CRC/大小）")
            }
            entries.append(Entry(path: name, data: raw))
        }
        return entries
    }

    private static func inflate(_ data: Data, expected: Int,
                                name: String) throws -> Data {
        if expected == 0 { return Data() }
        var out = Data(count: expected)
        let written: Int = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    expected,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expected else {
            throw BackupError.invalid("ZIP 条目 \(name) 解压失败")
        }
        return out
    }

    static func crc32(_ data: Data) -> UInt32 {
        var table: [UInt32] = []
        for n in 0..<256 {
            var c = UInt32(n)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
            table.append(c)
        }
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 备份服务

final class BackupService {
    let dataDirectory: String          // TranslationMemory/
    let historyPath: String            // history.json
    let defaults: UserDefaults
    var appVersion: String
    /// 活库（导出快照用；导入替换前调用方须先关闭活库，见 DataLayer）。
    var liveDatabase: Database?
    /// markdown 现场重生成（导出）；导入后重生成由调用方 DataLayer 负责。
    var markdownProvider: (() -> [(name: String, content: String)])?

    static let expectedTables: [String] = [
        "meta", "lexemes", "word_forms", "parts_of_speech", "senses",
        "word_form_relations", "context_instances", "behavior_events",
        "word_statistics", "word_learning_status", "translation_history",
        "domains", "glossary", "corrections", "user_preferences",
        "memory_records", "translation_cache", "term_state",
        "term_contexts", "memory_points", "user_profile_snapshots",
        "review_schedule", "excluded_apps", "client_quota",
    ]

    init(dataDirectory: String, historyPath: String,
         defaults: UserDefaults = .standard, appVersion: String = "2.3.0") {
        self.dataDirectory = dataDirectory
        self.historyPath = historyPath
        self.defaults = defaults
        self.appVersion = appVersion
    }

    var databasePath: String { dataDirectory + "/memory.db" }
    var rollbackRoot: String { dataDirectory + "/rollback" }

    private func isoNow(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f.string(from: date)
    }

    private func jsonData(_ obj: Any) throws -> Data {
        do {
            return try JSONSerialization.data(
                withJSONObject: obj, options: [.sortedKeys, .prettyPrinted])
        } catch { throw BackupError.io("JSON 序列化失败") }
    }

    private func count(_ db: Database, _ table: String) -> Int {
        let rows = (try? db.query("SELECT COUNT(*) AS c FROM \(table);")) ?? []
        return Int(rows.first?["c"]?.intValue ?? 0)
    }

    // MARK: 导出

    /// 导出到 destination（.zip）。类别可取消；至少含 database/history/settings 之一。
    /// 成品 ZIP 自校验（按导入校验只读跑一遍）通过才原子落位，失败不留半成品。
    func export(to destination: String,
                include: Set<BackupCategory> = Set(BackupCategory.allCases))
        throws -> BackupReport {
        guard include.contains(.database) || include.contains(.history)
                || include.contains(.settings) else {
            throw BackupError.invalid("至少选择一个类别导出")
        }
        let fm = FileManager.default
        let tmp = NSTemporaryDirectory() + "wuglow-backup-\(UUID().uuidString)"
        try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: tmp) }
        var payloads: [String: Data] = [:]
        var contents: [String: Any] = [:]
        var report = BackupReport()
        var schemaVersion = Schema.currentVersion

        if include.contains(.database) {
            guard let db = liveDatabase else {
                throw BackupError.invalid("数据层未就绪，无法导出记忆库")
            }
            let snap = tmp + "/memory.db"
            _ = try db.backup(to: snap)
            let check = Database(path: snap)
            try check.open()
            try check.integrityCheck()
            schemaVersion = try check.schemaVersion()
            let events = count(check, "behavior_events")
            let terms = count(check, "word_forms")
            let gloss = count(check, "glossary")
            let corr = count(check, "corrections")
            check.close()
            payloads["database/memory.db"] = try Data(
                contentsOf: URL(fileURLWithPath: snap))
            contents["database"] = ["included": true, "event_count": events,
                "term_count": terms, "glossary_count": gloss,
                "correction_count": corr]
            report.lines.append("记忆库：事件 \(events) · 词条 \(terms)"
                + " · 术语 \(gloss) · 纠错 \(corr)")
        } else {
            contents["database"] = ["included": false]
        }

        if include.contains(.history) {
            let data = (try? Data(contentsOf: URL(fileURLWithPath: historyPath)))
                ?? Data("[]".utf8)
            let records = try decodeHistory(data)
            payloads["history/history.json"] = data
            contents["history"] = ["included": true,
                "record_count": records.count,
                "favorite_count": records.filter(\.favorite).count]
            report.lines.append("历史：\(records.count) 条"
                + "（收藏 \(records.filter(\.favorite).count)）")
        } else {
            contents["history"] = ["included": false]
        }

        if include.contains(.settings) {
            let (values, warnings) = BackupSettings.collect(from: defaults)
            payloads["settings/settings.json"] = try jsonData(values)
            contents["settings"] = ["included": true, "key_count": values.count]
            report.lines.append("设置：\(values.count) 项")
            report.lines += warnings
        } else {
            contents["settings"] = ["included": false]
        }

        if include.contains(.markdown), let files = markdownProvider?() {
            for file in files {
                payloads["markdown/\(file.name)"] = Data(file.content.utf8)
            }
            contents["markdown"] = ["included": true]
        } else {
            contents["markdown"] = ["included": false]
        }

        let filesMeta: [[String: Any]] = payloads.keys.sorted().map { path in
            ["path": path, "size": payloads[path]!.count,
             "sha256": ZipArchive.sha256(payloads[path]!)]
        }
        let manifest: [String: Any] = [
            "format": "wuglow-backup",
            "backup_format_version": 1,
            "backup_id": UUID().uuidString,
            "created_at": isoNow(),
            "app": ["name": "无感翻译", "name_en": "Wuglow",
                    "bundle_id": "com.pudding.wuganfanyi",
                    "version": appVersion, "build": appVersion,
                    "platform": "macOS"],
            "schema_version": schemaVersion,
            "encryption": ["type": "none"],
            "contents": contents,
            "excluded": ["api_keys", "tts_cache", "system_permissions"],
            "files": filesMeta,
        ]
        let manifestData = try jsonData(manifest)
        var sums: [(String, Data)] = [("manifest.json", manifestData)]
        sums += payloads.keys.sorted().map { ($0, payloads[$0]!) }
        let sumsText = sums.sorted { $0.0 < $1.0 }
            .map { "\(ZipArchive.sha256($0.1))  \($0.0)" }
            .joined(separator: "\n") + "\n"
        var entries = [ZipArchive.Entry(path: "manifest.json", data: manifestData),
                       ZipArchive.Entry(path: "SHA256SUMS",
                                        data: Data(sumsText.utf8))]
        entries += payloads.keys.sorted().map {
            ZipArchive.Entry(path: $0, data: payloads[$0]!)
        }
        let tmpZip = tmp + "/backup.zip"
        try ZipArchive.write(entries: entries, to: tmpZip)
        // 自校验：成品按导入校验流水线只读跑一遍
        let preview = try validate(zipPath: tmpZip)
        try? fm.removeItem(atPath: preview.stagingDirectory)
        // 原子落位（同卷 rename；跨卷 copy 后删临时）
        if fm.fileExists(atPath: destination) {
            try fm.removeItem(atPath: destination)
        }
        do { try fm.moveItem(atPath: tmpZip, toPath: destination) }
        catch { try fm.copyItem(atPath: tmpZip, toPath: destination) }
        let size = (try? fm.attributesOfItem(atPath: destination)[.size]
            as? NSNumber)?.int64Value ?? 0
        report.lines.insert("已导出备份：\(destination)（\(size) 字节）", at: 0)
        report.lines.append("不含 API Key：恢复到新机后需重新填写。")
        report.lines.append("备份含历史原文，请妥善保管。")
        return report
    }

    func decodeHistory(_ data: Data) throws -> [HistoryRecord] {
        do { return try JSONDecoder().decode([HistoryRecord].self, from: data) }
        catch { throw BackupError.invalid("history.json 无法解析，整包拒绝") }
    }

    // MARK: 校验 + 预览（只读，零写入本机数据）

    func validate(zipPath: String) throws -> BackupPreview {
        let entries = try ZipArchive.read(path: zipPath)
        let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0.data) })
        guard let manifestData = byPath["manifest.json"] else {
            throw BackupError.invalid("备份缺 manifest.json，不是 Wuglow 备份")
        }
        guard let sumsData = byPath["SHA256SUMS"],
              let sumsText = String(data: sumsData, encoding: .utf8) else {
            throw BackupError.invalid("备份缺 SHA256SUMS，拒绝导入")
        }
        guard let manifest = (try? JSONSerialization.jsonObject(
                with: manifestData)) as? [String: Any] else {
            throw BackupError.invalid("manifest.json 无法解析")
        }
        guard manifest["format"] as? String == "wuglow-backup" else {
            throw BackupError.invalid("不是 Wuglow 备份格式")
        }
        let formatVersion = (manifest["backup_format_version"] as? NSNumber)?.intValue ?? -1
        guard formatVersion >= 1 else {
            throw BackupError.invalid("manifest 缺 backup_format_version")
        }
        guard formatVersion <= 1 else {
            throw BackupError.invalid(
                "备份格式 v\(formatVersion) 高于本机支持，请先升级 App")
        }
        if let enc = manifest["encryption"] as? [String: Any],
           let type = enc["type"] as? String, type != "none" {
            throw BackupError.invalid("备份为加密格式（\(type)），请升级 App 后导入")
        }
        let schemaVersion = (manifest["schema_version"] as? NSNumber)?.intValue ?? -1
        guard schemaVersion >= 1 else {
            throw BackupError.invalid("manifest 缺 schema_version")
        }
        guard schemaVersion <= Schema.currentVersion else {
            throw BackupError.invalid(
                "备份 schema v\(schemaVersion) 高于本机 v\(Schema.currentVersion)，请先升级 App")
        }
        var warnings: [String] = []
        // SHA256SUMS 双重校验（覆盖除自身外全部文件，含 manifest）
        var sums: [String: String] = [:]
        for line in sumsText.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else {
                throw BackupError.invalid("SHA256SUMS 格式损坏")
            }
            sums[String(parts[1]).trimmingCharacters(in: .whitespaces)]
                = String(parts[0])
        }
        for entry in entries where entry.path != "SHA256SUMS" {
            guard let expect = sums[entry.path] else {
                // 清单外未知文件：忽略+警告（不得冒充已知路径，见下 files 核对）
                warnings.append("忽略清单外文件 \(entry.path)")
                continue
            }
            guard ZipArchive.sha256(entry.data) == expect else {
                throw BackupError.invalid("文件 \(entry.path) 哈希不符，整包拒绝")
            }
        }
        // manifest files 与实际集合/大小/哈希三方一致（未知文件除外）
        let knownPaths: Set<String> = ["database/memory.db",
            "history/history.json", "settings/settings.json",
            "markdown/MEMORY.md", "markdown/STYLE.md", "markdown/PROFILE.md"]
        guard let filesMeta = manifest["files"] as? [[String: Any]] else {
            throw BackupError.invalid("manifest 缺 files 清单")
        }
        var listed = Set<String>()
        for meta in filesMeta {
            guard let path = meta["path"] as? String,
                  let size = (meta["size"] as? NSNumber)?.intValue,
                  let sha = meta["sha256"] as? String,
                  let data = byPath[path] else {
                throw BackupError.invalid("manifest files 与归档不一致，整包拒绝")
            }
            guard data.count == size, ZipArchive.sha256(data) == sha else {
                throw BackupError.invalid("文件 \(path) 与 manifest 记录不符，整包拒绝")
            }
            listed.insert(path)
        }
        for entry in entries
        where entry.path != "manifest.json" && entry.path != "SHA256SUMS"
            && !listed.contains(entry.path) {
            if knownPaths.contains(entry.path) {
                throw BackupError.invalid(
                    "归档含未登记的已知路径 \(entry.path)，整包拒绝")
            }
            if !warnings.contains(where: { $0.contains(entry.path) }) {
                warnings.append("忽略清单外文件 \(entry.path)")
            }
        }
        let contents = manifest["contents"] as? [String: Any] ?? [:]
        func included(_ c: String) -> Bool {
            ((contents[c] as? [String: Any])?["included"] as? Bool) ?? false
        }
        func metaCount(_ c: String, _ k: String) -> Int {
            (((contents[c] as? [String: Any])?[k]) as? NSNumber)?.intValue ?? 0
        }
        var inc: [BackupCategory: Bool] = [:]
        for c in BackupCategory.allCases { inc[c] = included(c.rawValue) }
        guard inc[.database] == true || inc[.history] == true
                || inc[.settings] == true else {
            throw BackupError.invalid("备份不含任何可导入类别")
        }
        // 解压到暂存区后做载荷校验（仍零写入本机数据）
        let staging = dataDirectory + "/import-staging-\(UUID().uuidString)"
        let fm = FileManager.default
        try fm.createDirectory(atPath: staging, withIntermediateDirectories: true)
        do {
            for entry in entries where listed.contains(entry.path)
                || entry.path == "manifest.json" {
                let dest = staging + "/" + entry.path
                try fm.createDirectory(
                    atPath: (dest as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true)
                try entry.data.write(to: URL(fileURLWithPath: dest))
            }
            var preview = BackupPreview(
                backupID: manifest["backup_id"] as? String ?? "",
                createdAt: manifest["created_at"] as? String ?? "",
                appVersion: ((manifest["app"] as? [String: Any])?["version"]
                    as? String) ?? "?",
                schemaVersion: schemaVersion, included: inc,
                eventCount: 0, termCount: 0, glossaryCount: 0,
                correctionCount: 0, historyCount: 0, favoriteCount: 0,
                settingsKeyCount: 0, warnings: warnings,
                stagingDirectory: staging,
                sourceName: (zipPath as NSString).lastPathComponent)
            if inc[.settings] == true {
                guard let data = byPath["settings/settings.json"],
                      let dict = (try? JSONSerialization.jsonObject(with: data))
                        as? [String: Any] else {
                    throw BackupError.invalid("settings.json 无法解析，整包拒绝")
                }
                let (values, w) = try BackupSettings.validate(dict)
                preview.settingsKeyCount = values.count
                preview.warnings += w
            }
            if inc[.history] == true {
                guard let data = byPath["history/history.json"] else {
                    throw BackupError.invalid("manifest 声称含 history 但文件缺失")
                }
                let records = try decodeHistory(data)
                guard records.count == metaCount("history", "record_count"),
                      records.filter(\.favorite).count
                        == metaCount("history", "favorite_count") else {
                    throw BackupError.invalid("历史条数与 manifest 不符，整包拒绝")
                }
                preview.historyCount = records.count
                preview.favoriteCount = records.filter(\.favorite).count
            }
            if inc[.database] == true {
                guard byPath["database/memory.db"] != nil else {
                    throw BackupError.invalid("manifest 声称含 database 但文件缺失")
                }
                let db = Database(path: staging + "/database/memory.db")
                try db.open()
                defer { db.close() }
                try db.integrityCheck()
                let v = try db.schemaVersion()
                guard v == schemaVersion else {
                    throw BackupError.invalid(
                        "库 schema v\(v) 与 manifest v\(schemaVersion) 不一致，整包拒绝")
                }
                // 低版本先在暂存区迁移到当前版本再继续（禁止污染本机后靠启动迁移）
                if v < Schema.currentVersion {
                    _ = try db.migrate(to: Schema.currentVersion,
                                       migrations: Schema.migrations)
                    try db.integrityCheck()
                }
                let tables = Set(((try? db.query(
                    "SELECT name FROM sqlite_master WHERE type='table';")) ?? [])
                    .compactMap { $0["name"]?.stringValue })
                let missing = Self.expectedTables.filter { !tables.contains($0) }
                guard missing.isEmpty else {
                    throw BackupError.invalid(
                        "备份库缺表 \(missing.joined(separator: "、"))，整包拒绝")
                }
                preview.eventCount = count(db, "behavior_events")
                preview.termCount = count(db, "word_forms")
                preview.glossaryCount = count(db, "glossary")
                preview.correctionCount = count(db, "corrections")
                if preview.eventCount != metaCount("database", "event_count") {
                    preview.warnings.append("事件计数与 manifest 有出入，以库内复核为准")
                }
            }
            // 磁盘空间预检：可用 ≥（现库+备份库）×2 + 50MB
            try checkDiskSpace(backupDBSize: byPath["database/memory.db"]?.count ?? 0)
            return preview
        } catch {
            try? fm.removeItem(atPath: staging)
            throw error
        }
    }

    private func checkDiskSpace(backupDBSize: Int) throws {
        let fm = FileManager.default
        let cur = (try? fm.attributesOfItem(atPath: databasePath)[.size]
            as? NSNumber)?.int64Value ?? 0
        var free = Int64.max
        if let attrs = try? fm.attributesOfFileSystem(forPath: dataDirectory),
           let s = attrs[.systemFreeSize] as? NSNumber {
            free = s.int64Value
        }
        let needed = (cur + Int64(backupDBSize)) * 2 + 50 * 1024 * 1024
        guard free >= needed else {
            throw BackupError.invalid(
                "磁盘空间不足：导入需约 \(needed / 1024 / 1024)MB，可用 \(free / 1024 / 1024)MB")
        }
    }

    func cleanupPreview(_ preview: BackupPreview) {
        try? FileManager.default.removeItem(atPath: preview.stagingDirectory)
    }
}

extension BackupService {
    // MARK: 回滚点

    /// 导入前自动快照本机现状；失败抛错（调用方中止导入，不带病写入）。
    /// 保留最近 3 个，更旧的在新回滚点成功后清理。
    @discardableResult
    func createRollbackPoint(reason: String) throws -> String {
        let fm = FileManager.default
        let stamp = isoNow().replacingOccurrences(of: ":", with: "-")
        let dir = rollbackRoot + "/" + stamp + "-" + String(UUID().uuidString.prefix(8))
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        do {
            if let db = liveDatabase {
                _ = try db.backup(to: dir + "/memory.db")
            } else if fm.fileExists(atPath: databasePath) {
                try fm.copyItem(atPath: databasePath, toPath: dir + "/memory.db")
            }
            if fm.fileExists(atPath: historyPath) {
                try fm.copyItem(atPath: historyPath, toPath: dir + "/history.json")
            }
            let (values, _) = BackupSettings.collect(from: defaults)
            try jsonData(values).write(
                to: URL(fileURLWithPath: dir + "/settings.json"))
            let meta: [String: Any] = ["created_at": isoNow(),
                "reason": reason, "app_version": appVersion,
                "schema_version": Schema.currentVersion]
            try jsonData(meta).write(
                to: URL(fileURLWithPath: dir + "/rollback.json"))
        } catch {
            try? fm.removeItem(atPath: dir)
            throw BackupError.io("回滚点生成失败，已中止导入：\(error)")
        }
        pruneRollbackPoints(keep: 3)
        return dir
    }

    func listRollbackPoints() -> [RollbackPoint] {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(atPath: rollbackRoot)) ?? [])
            .sorted(by: >)
        return dirs.map { name in
            let dir = rollbackRoot + "/" + name
            var created = name
            var reason = ""
            if let data = try? Data(contentsOf: URL(
                    fileURLWithPath: dir + "/rollback.json")),
               let meta = (try? JSONSerialization.jsonObject(with: data))
                    as? [String: Any] {
                created = meta["created_at"] as? String ?? name
                reason = meta["reason"] as? String ?? ""
            }
            return RollbackPoint(directory: dir, createdAt: created,
                                 reason: reason)
        }
    }

    private func pruneRollbackPoints(keep: Int) {
        let points = listRollbackPoints()
        for extra in points.dropFirst(keep) {
            try? FileManager.default.removeItem(atPath: extra.directory)
        }
    }

    /// 恢复回滚点（本身先对当前状态再做一个回滚点，可反悔的反悔）。
    /// 调用方须先关闭活库，恢复后重新 bootstrap。
    func restoreRollbackPoint(_ point: RollbackPoint) throws -> BackupReport {
        var report = BackupReport()
        let safety = try createRollbackPoint(
            reason: "恢复回滚点 \(point.createdAt) 前的现状")
        liveDatabase?.close()   // 快照后关活库再替换文件
        report.rollbackDirectory = safety
        do {
            try applyRollbackFiles(from: point.directory)
        } catch {
            try? applyRollbackFiles(from: safety)
            throw BackupError.invalid(
                "回滚失败，已恢复操作前状态：\(error)。回滚点保留在 \(point.directory)")
        }
        report.lines.append("已恢复到 \(point.createdAt)（\(point.reason)）")
        report.lines.append("恢复前状态已另存回滚点，可再次恢复回来。")
        return report
    }

    private func applyRollbackFiles(from dir: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir + "/memory.db") {
            for suffix in ["", "-wal", "-shm"] {
                try? fm.removeItem(atPath: databasePath + suffix)
            }
            try fm.copyItem(atPath: dir + "/memory.db", toPath: databasePath)
            let check = Database(path: databasePath)
            try check.open()
            defer { check.close() }
            try check.integrityCheck()
        }
        if fm.fileExists(atPath: dir + "/history.json") {
            let data = try Data(contentsOf: URL(
                fileURLWithPath: dir + "/history.json"))
            try data.write(to: URL(fileURLWithPath: historyPath),
                           options: .atomic)
        }
        if let data = try? Data(contentsOf: URL(
                fileURLWithPath: dir + "/settings.json")),
           let dict = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any],
           let (values, _) = try? BackupSettings.validate(dict) {
            BackupSettings.apply(values, strategy: .replace,
                                 clipboardWatchConfirmed: true, to: defaults)
        }
    }

    // MARK: 导入执行

    /// 执行导入。调用方须先关闭活库（DataLayer.prepareForBackupImport），
    /// 成功/失败后都重新 bootstrap。任一步失败自动恢复回滚点。
    func performImport(preview: BackupPreview, plan: BackupPlan)
        throws -> BackupReport {
        var report = BackupReport()
        let modeName = plan.database == .replace && plan.history == .replace
            && plan.settings == .replace ? "覆盖恢复"
            : (plan.database == .merge && plan.history == .merge
               && plan.settings == .merge ? "合并导入" : "选择性导入")
        let rollback = try createRollbackPoint(
            reason: "导入 \(preview.sourceName)（\(modeName)）前")
        report.rollbackDirectory = rollback
        liveDatabase?.close()   // 回滚点快照后关活库再替换文件
        let staging = preview.stagingDirectory
        let fm = FileManager.default
        do {
            // 1) 暂存区备好新库（合并在现库副本上做，不直接改活库文件）
            var newDBPath: String?
            if preview.included[.database] == true,
               plan.database != .skip {
                let srcDB = staging + "/database/memory.db"
                if plan.database == .replace {
                    newDBPath = srcDB
                    report.lines.append("记忆库：覆盖恢复（事件 "
                        + "\(preview.eventCount) · 词条 \(preview.termCount)）")
                } else {
                    let work = staging + "/merged.db"
                    if fm.fileExists(atPath: databasePath) {
                        try fm.copyItem(atPath: databasePath, toPath: work)
                    } else {
                        try fm.copyItem(atPath: srcDB, toPath: work)
                    }
                    if fm.fileExists(atPath: databasePath) {
                        let stats = try Self.mergeDatabase(
                            sourcePath: srcDB, intoPath: work)
                        report.lines.append("记忆库合并：" + stats)
                    } else {
                        report.lines.append("记忆库：本机无库，直接采用备份库")
                    }
                    newDBPath = work
                }
                let check = Database(path: newDBPath!)
                try check.open()
                try check.integrityCheck()
                check.close()
            }
            // 2) 暂存区备好新历史
            var newHistory: Data?
            if preview.included[.history] == true, plan.history != .skip {
                let backupData = try Data(contentsOf: URL(
                    fileURLWithPath: staging + "/history/history.json"))
                if plan.history == .replace {
                    newHistory = backupData
                    report.lines.append("历史：覆盖恢复 \(preview.historyCount) 条"
                        + "（收藏 \(preview.favoriteCount)）")
                } else {
                    let local = (try? Data(contentsOf: URL(
                        fileURLWithPath: historyPath)))
                        .flatMap { try? decodeHistory($0) } ?? []
                    let backup = try decodeHistory(backupData)
                    let (merged, truncated) = Self.mergeHistory(
                        local: local, backup: backup)
                    newHistory = try JSONEncoder().encode(merged)
                    report.lines.append("历史合并：\(local.count) + "
                        + "\(backup.count) → \(merged.count) 条"
                        + (truncated > 0
                           ? "，超上限截断非收藏 \(truncated) 条" : ""))
                }
            }
            // 3) 原子切换：DB → history → settings
            if let newDBPath {
                for suffix in ["", "-wal", "-shm"] {
                    try? fm.removeItem(atPath: databasePath + suffix)
                }
                try fm.copyItem(atPath: newDBPath, toPath: databasePath)
                let check = Database(path: databasePath)
                try check.open()
                try check.integrityCheck()
                check.close()
            }
            if let newHistory {
                try fm.createDirectory(
                    atPath: (historyPath as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true)
                try newHistory.write(to: URL(fileURLWithPath: historyPath),
                                     options: .atomic)
            }
            if preview.included[.settings] == true, plan.settings != .skip {
                let data = try Data(contentsOf: URL(
                    fileURLWithPath: staging + "/settings/settings.json"))
                let dict = (try JSONSerialization.jsonObject(with: data))
                    as? [String: Any] ?? [:]
                let (values, _) = try BackupSettings.validate(dict)
                report.lines += BackupSettings.apply(
                    values, strategy: plan.settings,
                    clipboardWatchConfirmed: plan.clipboardWatchConfirmed,
                    to: defaults)
                report.needsKeys = Self.keysNeeded(afterSettings: values,
                                                   defaults: defaults)
            }
            // 未包含/跳过的类别明示保持不变
            for c in BackupCategory.allCases where c != .markdown {
                if preview.included[c] != true || plan.strategy(for: c) == .skip {
                    report.lines.append("\(c.rawValue)：保持不变")
                }
            }
            if !report.needsKeys.isEmpty {
                report.lines.append("待重新填写的 API Key："
                    + report.needsKeys.joined(separator: "、")
                    + "（备份不含 Key）")
            }
            report.lines.insert("\(modeName)完成。", at: 0)
            report.lines.append("回滚点：\(rollback)（保留最近 3 个，"
                + "可在设置页恢复到导入前状态）")
            return report
        } catch {
            // 自动回滚全部三处；回滚也失败则保留回滚点并给手动指引
            do {
                try applyRollbackFiles(from: rollback)
            } catch {
                throw BackupError.invalid(
                    "导入失败且自动回滚失败：\(error)。请手动从回滚点恢复：\(rollback)")
            }
            throw BackupError.invalid("导入失败，已恢复导入前状态：\(error)")
        }
    }

    /// 按备份 settings 推断所需 Key，本机无已配置标记时列入待补填。
    static func keysNeeded(afterSettings values: [String: [String: Any]],
                           defaults: UserDefaults) -> [String] {
        func str(_ k: String) -> String? {
            values[k]?["value"] as? String ?? defaults.string(forKey: k)
        }
        func configured(_ account: String) -> Bool {
            defaults.object(forKey: "secretConfigured_\(account)") as? Bool
                ?? false
        }
        var needs: [String] = []
        if str("engine") == "openAI", !configured("apiKey") {
            needs.append("AI API Key")
        }
        if str("engine") == "deepL", !configured("deepLKey") {
            needs.append("DeepL Key")
        }
        if str("speechEngine") == "deepseek",
           !configured("deepSeekTTSKey"), !configured("apiKey") {
            needs.append("DeepSeek TTS Key")
        }
        return needs
    }

    // MARK: history.json 合并（按原文对齐，收藏取或/计数取大/时间取新）

    static func mergeHistory(local: [HistoryRecord], backup: [HistoryRecord])
        -> (records: [HistoryRecord], truncated: Int) {
        var bySource: [String: HistoryRecord] = [:]
        var order: [String] = []
        for rec in local + backup {
            if var old = bySource[rec.source] {
                let newer = rec.date >= old.date ? rec : old
                old.translation = newer.translation
                old.engine = newer.engine
                old.sourceLang = newer.sourceLang
                old.targetLang = newer.targetLang
                old.date = max(old.date, rec.date)
                old.favorite = old.favorite || rec.favorite
                old.count = max(old.count, rec.count)
                bySource[rec.source] = old
            } else {
                bySource[rec.source] = rec
                order.append(rec.source)
            }
        }
        var merged = order.compactMap { bySource[$0] }
            .sorted { $0.date > $1.date }
        // id 冲突（同 id 不同原文）生成新 UUID
        var seenIDs = Set<UUID>()
        for i in merged.indices {
            if !seenIDs.insert(merged[i].id).inserted {
                merged[i].id = UUID()
                seenIDs.insert(merged[i].id)
            }
        }
        var truncated = 0
        if merged.count > HistoryStore.maxRecords {
            let favorites = merged.filter(\.favorite)
            let rest = merged.filter { !$0.favorite }
            let keepRest = max(0, HistoryStore.maxRecords - favorites.count)
            truncated = rest.count - min(keepRest, rest.count)
            merged = (favorites + Array(rest.prefix(keepRest)))
                .sorted { $0.date > $1.date }
        }
        return (merged, truncated)
    }
}

extension BackupService {
    // MARK: DB 合并（BACKUP_FORMAT_SPEC §7.2，单事务，幂等，只追加不删除）

    private static func rows(_ db: Database, _ table: String)
        -> [[String: DBValue]] {
        (try? db.query("SELECT * FROM \(table);")) ?? []
    }
    private static func columns(_ db: Database, _ table: String) -> [String] {
        ((try? db.query("PRAGMA table_info(\(table));")) ?? [])
            .compactMap { $0["name"]?.stringValue }
    }
    @discardableResult
    private static func insert(_ db: Database, _ table: String,
                               _ row: [String: DBValue],
                               cols: [String]) throws -> Int {
        let names = cols.joined(separator: ", ")
        let marks = cols.map { _ in "?" }.joined(separator: ", ")
        return try db.execute(
            "INSERT OR IGNORE INTO \(table)(\(names)) VALUES(\(marks));",
            cols.map { row[$0] ?? .null })
    }
    private static func s(_ row: [String: DBValue], _ k: String) -> String {
        row[k]?.stringValue ?? ""
    }
    private static func d(_ row: [String: DBValue], _ k: String) -> Double {
        row[k]?.doubleValue ?? 0
    }

    /// 把 source 库合并进 target 库文件（target 为现库副本）。
    /// 派生表不导入（调用方重算）；translation_cache 合并后清空。
    static func mergeDatabase(sourcePath: String, intoPath: String)
        throws -> String {
        let src = Database(path: sourcePath)
        try src.open()
        defer { src.close() }
        let dst = Database(path: intoPath)
        try dst.open()
        defer { dst.close() }
        var added: [String: Int] = [:]
        func bump(_ table: String, _ n: Int) { added[table, default: 0] += n }

        try dst.execute("PRAGMA foreign_keys=OFF;")
        try dst.transaction {
            // 词形五层先行对齐建映射
            var posMap: [String: String] = [:]
            let posCols = columns(dst, "parts_of_speech")
            for row in rows(src, "parts_of_speech") {
                let code = s(row, "code")
                if let local = rows(dst, "parts_of_speech")
                    .first(where: { s($0, "code") == code }) {
                    posMap[s(row, "id")] = s(local, "id")
                } else {
                    bump("parts_of_speech",
                         try insert(dst, "parts_of_speech", row, cols: posCols))
                    posMap[s(row, "id")] = s(row, "id")
                }
            }
            var lexemeMap: [String: String] = [:]
            let lexCols = columns(dst, "lexemes")
            var localLex = Dictionary(uniqueKeysWithValues:
                rows(dst, "lexemes").map { (s($0, "lemma"), s($0, "id")) })
            for row in rows(src, "lexemes") {
                if let id = localLex[s(row, "lemma")] {
                    lexemeMap[s(row, "id")] = id
                } else {
                    bump("lexemes", try insert(dst, "lexemes", row, cols: lexCols))
                    lexemeMap[s(row, "id")] = s(row, "id")
                    localLex[s(row, "lemma")] = s(row, "id")
                }
            }
            var formMap: [String: String] = [:]
            let formCols = columns(dst, "word_forms")
            var localForms: [String: [String: DBValue]] = [:]
            for r in rows(dst, "word_forms") {
                localForms[s(r, "lexeme_id") + "|" + s(r, "form")] = r
            }
            for var row in rows(src, "word_forms") {
                guard let lex = lexemeMap[s(row, "lexeme_id")] else { continue }
                row["lexeme_id"] = .text(lex)
                let key = lex + "|" + s(row, "form")
                if let local = localForms[key] {
                    formMap[s(row, "id")] = s(local, "id")
                    _ = try dst.execute(
                        "UPDATE word_forms SET first_seen_at = MIN(first_seen_at, ?), "
                        + "last_seen_at = MAX(last_seen_at, ?) WHERE id = ?;",
                        [.double(d(row, "first_seen_at")),
                         .double(d(row, "last_seen_at")), .text(s(local, "id"))])
                } else {
                    bump("word_forms",
                         try insert(dst, "word_forms", row, cols: formCols))
                    formMap[s(row, "id")] = s(row, "id")
                    localForms[key] = row
                }
            }
            var senseMap: [String: String] = [:]
            let senseCols = columns(dst, "senses")
            var localSenses: [String: [String: DBValue]] = [:]
            for r in rows(dst, "senses") {
                localSenses[[s(r, "form_id"), s(r, "pos_id"),
                             s(r, "sense_key"), s(r, "domain")]
                    .joined(separator: "|")] = r
            }
            for var row in rows(src, "senses") {
                guard let form = formMap[s(row, "form_id")],
                      let pos = posMap[s(row, "pos_id")] else { continue }
                row["form_id"] = .text(form); row["pos_id"] = .text(pos)
                let key = [form, pos, s(row, "sense_key"), s(row, "domain")]
                    .joined(separator: "|")
                if let local = localSenses[key] {
                    senseMap[s(row, "id")] = s(local, "id")
                    if s(local, "gloss").isEmpty, !s(row, "gloss").isEmpty {
                        _ = try dst.execute(
                            "UPDATE senses SET gloss = ? WHERE id = ?;",
                            [.text(s(row, "gloss")), .text(s(local, "id"))])
                    }
                } else {
                    bump("senses", try insert(dst, "senses", row, cols: senseCols))
                    senseMap[s(row, "id")] = s(row, "id")
                    localSenses[key] = row
                }
            }
            let relCols = columns(dst, "word_form_relations")
            for var row in rows(src, "word_form_relations") {
                guard let a = formMap[s(row, "form_id")],
                      let b = formMap[s(row, "related_form_id")] else { continue }
                row["form_id"] = .text(a); row["related_form_id"] = .text(b)
                bump("word_form_relations",
                     try insert(dst, "word_form_relations", row, cols: relCols))
            }
            // domains：enabled/is_custom 取或
            let domCols = columns(dst, "domains")
            var localDomains = Dictionary(uniqueKeysWithValues:
                rows(dst, "domains").map { (s($0, "name"), $0) })
            for row in rows(src, "domains") {
                if let local = localDomains[s(row, "name")] {
                    _ = try dst.execute(
                        "UPDATE domains SET enabled = MAX(enabled, ?), "
                        + "is_custom = MAX(is_custom, ?) WHERE id = ?;",
                        [.int(Int64(d(row, "enabled"))),
                         .int(Int64(d(row, "is_custom"))),
                         .text(s(local, "id"))])
                } else {
                    bump("domains", try insert(dst, "domains", row, cols: domCols))
                    localDomains[s(row, "name")] = row
                }
            }
            // glossary：用户纠错指定胜普通行；否则 updated_at 新者胜
            let gloCols = columns(dst, "glossary")
            var localGlo = Dictionary(uniqueKeysWithValues:
                rows(dst, "glossary").map {
                    (s($0, "term") + "|" + s($0, "domain"), $0) })
            for row in rows(src, "glossary") {
                let key = s(row, "term") + "|" + s(row, "domain")
                if let local = localGlo[key] {
                    let srcUser = s(row, "note") == "用户纠错指定"
                    let localUser = s(local, "note") == "用户纠错指定"
                    let srcWins = (srcUser && !localUser)
                        || (srcUser == localUser
                            && d(row, "updated_at") > d(local, "updated_at"))
                    if srcWins {
                        _ = try dst.execute(
                            "UPDATE glossary SET translation = ?, note = ?, "
                            + "priority = ?, is_abbreviation = ?, "
                            + "updated_at = ? WHERE id = ?;",
                            [.text(s(row, "translation")), .text(s(row, "note")),
                             .int(Int64(d(row, "priority"))),
                             .int(Int64(d(row, "is_abbreviation"))),
                             .double(d(row, "updated_at")),
                             .text(s(local, "id"))])
                        bump("glossary", 0)
                    }
                } else {
                    bump("glossary", try insert(dst, "glossary", row, cols: gloCols))
                    localGlo[key] = row
                }
            }
            // corrections：内容键查重
            let corCols = columns(dst, "corrections")
            var corKeys = Set(rows(dst, "corrections").map {
                [s($0, "original"), s($0, "wrong_translation"),
                 s($0, "correct_translation"), s($0, "context")]
                    .joined(separator: "|") })
            var dstIDs = Set(rows(dst, "corrections").map { s($0, "id") })
            for var row in rows(src, "corrections") {
                let key = [s(row, "original"), s(row, "wrong_translation"),
                           s(row, "correct_translation"), s(row, "context")]
                    .joined(separator: "|")
                if corKeys.contains(key) { continue }
                if dstIDs.contains(s(row, "id")) {
                    row["id"] = .text(UUID().uuidString)
                }
                bump("corrections",
                     try insert(dst, "corrections", row, cols: corCols))
                corKeys.insert(key)
            }
            // memory_records：内容键查重，confidence/use_count 取大
            let memCols = columns(dst, "memory_records")
            var localMem: [String: [String: DBValue]] = [:]
            for r in rows(dst, "memory_records") {
                localMem[[s(r, "kind"), s(r, "content"), s(r, "trust_level")]
                    .joined(separator: "|")] = r
            }
            var memIDs = Set(rows(dst, "memory_records").map { s($0, "id") })
            for var row in rows(src, "memory_records") {
                let key = [s(row, "kind"), s(row, "content"),
                           s(row, "trust_level")].joined(separator: "|")
                if let local = localMem[key] {
                    _ = try dst.execute(
                        "UPDATE memory_records SET confidence = MAX(confidence, ?), "
                        + "use_count = MAX(use_count, ?), "
                        + "last_used_at = MAX(COALESCE(last_used_at, 0), ?) "
                        + "WHERE id = ?;",
                        [.double(d(row, "confidence")),
                         .int(Int64(d(row, "use_count"))),
                         .double(d(row, "last_used_at")),
                         .text(s(local, "id"))])
                } else {
                    if memIDs.contains(s(row, "id")) {
                        row["id"] = .text(UUID().uuidString)
                    }
                    bump("memory_records",
                         try insert(dst, "memory_records", row, cols: memCols))
                    localMem[key] = row
                }
            }
            // memory_points：rejected > pending > accepted，防被拒候选复活
            func rank(_ status: String) -> Int {
                switch status {
                case "rejected": return 3
                case "pending": return 2
                default: return 1
                }
            }
            let mpCols = columns(dst, "memory_points")
            var localMP = Dictionary(uniqueKeysWithValues:
                rows(dst, "memory_points").map { (s($0, "memory_id"), $0) })
            var pendingKeys = Set(rows(dst, "memory_points")
                .filter { s($0, "status") == "pending" }
                .map { s($0, "term_id") + "|" + s($0, "type") })
            for row in rows(src, "memory_points") {
                if let local = localMP[s(row, "memory_id")] {
                    if rank(s(row, "status")) > rank(s(local, "status")) {
                        _ = try dst.execute(
                            "UPDATE memory_points SET status = ? "
                            + "WHERE memory_id = ?;",
                            [.text(s(row, "status")),
                             .text(s(local, "memory_id"))])
                    }
                } else if s(row, "status") == "pending",
                          pendingKeys.contains(
                            s(row, "term_id") + "|" + s(row, "type")) {
                    continue
                } else {
                    bump("memory_points",
                         try insert(dst, "memory_points", row, cols: mpCols))
                    localMP[s(row, "memory_id")] = row
                    if s(row, "status") == "pending" {
                        pendingKeys.insert(s(row, "term_id") + "|" + s(row, "type"))
                    }
                }
            }
            // excluded_apps 并集（先于事件：本机排除名单命中的备份事件跳过）
            let localExcluded = Set(rows(dst, "excluded_apps")
                .map { s($0, "app_context") })
            let exCols = columns(dst, "excluded_apps")
            var newlyExcluded: [String] = []
            for row in rows(src, "excluded_apps") {
                if localExcluded.contains(s(row, "app_context")) {
                    _ = try dst.execute(
                        "UPDATE excluded_apps SET created_at = "
                        + "MIN(created_at, ?) WHERE app_context = ?;",
                        [.double(d(row, "created_at")),
                         .text(s(row, "app_context"))])
                } else {
                    bump("excluded_apps",
                         try insert(dst, "excluded_apps", row, cols: exCols))
                    newlyExcluded.append(s(row, "app_context"))
                }
            }
            // behavior_events 只追加，form/sense 经映射，映射不到置 NULL
            let evCols = columns(dst, "behavior_events")
            var skippedExcluded = 0
            for var row in rows(src, "behavior_events") {
                if localExcluded.contains(s(row, "app_context")),
                   !s(row, "app_context").isEmpty {
                    skippedExcluded += 1
                    continue
                }
                row["form_id"] = formMap[s(row, "form_id")]
                    .map(DBValue.text) ?? .null
                row["sense_id"] = senseMap[s(row, "sense_id")]
                    .map(DBValue.text) ?? .null
                bump("behavior_events",
                     try insert(dst, "behavior_events", row, cols: evCols))
            }
            if skippedExcluded > 0 {
                added["排除名单跳过事件"] = skippedExcluded
            }
            // 新增排除项：删除本机已有命中事件（隐私从严）
            for app in newlyExcluded {
                let n = try dst.execute(
                    "DELETE FROM behavior_events WHERE app_context = ?;",
                    [.text(app)])
                if n > 0 { added["排除名单删除事件", default: 0] += n }
            }
            let ctxCols = columns(dst, "context_instances")
            for var row in rows(src, "context_instances") {
                row["sense_id"] = senseMap[s(row, "sense_id")]
                    .map(DBValue.text) ?? .null
                bump("context_instances",
                     try insert(dst, "context_instances", row, cols: ctxCols))
            }
            // translation_history：content_hash 去重，favorite 取或
            let thCols = columns(dst, "translation_history")
            var localTH = Dictionary(uniqueKeysWithValues:
                rows(dst, "translation_history").map {
                    (s($0, "content_hash"), $0) })
            for row in rows(src, "translation_history") {
                if let local = localTH[s(row, "content_hash")] {
                    _ = try dst.execute(
                        "UPDATE translation_history SET favorite = "
                        + "MAX(favorite, ?) WHERE id = ?;",
                        [.int(Int64(d(row, "favorite"))),
                         .text(s(local, "id"))])
                } else {
                    bump("translation_history",
                         try insert(dst, "translation_history", row, cols: thCols))
                    localTH[s(row, "content_hash")] = row
                }
            }
            // word_learning_status：favorite 取或，status 取进度高者
            func statusRank(_ v: String) -> Int {
                ["unseen": 0, "first_seen": 1, "learning": 2,
                 "mastered": 3][v] ?? 0
            }
            let wlCols = columns(dst, "word_learning_status")
            var localWL = Dictionary(uniqueKeysWithValues:
                rows(dst, "word_learning_status").map { (s($0, "form_id"), $0) })
            for var row in rows(src, "word_learning_status") {
                guard let form = formMap[s(row, "form_id")] else { continue }
                row["form_id"] = .text(form)
                if let local = localWL[form] {
                    let status = statusRank(s(row, "status"))
                        > statusRank(s(local, "status"))
                        ? s(row, "status") : s(local, "status")
                    let by = (s(row, "updated_by") == "user"
                              || s(local, "updated_by") == "user")
                        ? "user" : s(local, "updated_by")
                    _ = try dst.execute(
                        "UPDATE word_learning_status SET status = ?, "
                        + "favorite = MAX(favorite, ?), updated_by = ?, "
                        + "updated_at = MAX(updated_at, ?) WHERE form_id = ?;",
                        [.text(status), .int(Int64(d(row, "favorite"))),
                         .text(by), .double(d(row, "updated_at")),
                         .text(form)])
                } else {
                    bump("word_learning_status",
                         try insert(dst, "word_learning_status", row, cols: wlCols))
                    localWL[form] = row
                }
            }
            // review_schedule：updated_at 新者胜（整行）
            let rsCols = columns(dst, "review_schedule")
            var localRS = Dictionary(uniqueKeysWithValues:
                rows(dst, "review_schedule").map { (s($0, "term_id"), $0) })
            for row in rows(src, "review_schedule") {
                if let local = localRS[s(row, "term_id")] {
                    if d(row, "updated_at") > d(local, "updated_at") {
                        _ = try dst.execute(
                            "DELETE FROM review_schedule WHERE term_id = ?;",
                            [.text(s(row, "term_id"))])
                        _ = try insert(dst, "review_schedule", row, cols: rsCols)
                    }
                } else {
                    bump("review_schedule",
                         try insert(dst, "review_schedule", row, cols: rsCols))
                    localRS[s(row, "term_id")] = row
                }
            }
            // user_preferences：采集/检索取更严（任一关即关），其余本机优先
            let prefCols = columns(dst, "user_preferences")
            var localPref = Dictionary(uniqueKeysWithValues:
                rows(dst, "user_preferences").map { (s($0, "key"), $0) })
            for row in rows(src, "user_preferences") {
                let key = s(row, "key")
                if let local = localPref[key] {
                    if key == "memory_collect_enabled"
                        || key == "memory_retrieval_enabled" {
                        let stricter = (s(local, "value") == "1"
                                        && s(row, "value") == "1") ? "1" : "0"
                        _ = try dst.execute(
                            "UPDATE user_preferences SET value = ? WHERE key = ?;",
                            [.text(stricter), .text(key)])
                    }
                } else {
                    bump("user_preferences",
                         try insert(dst, "user_preferences", row, cols: prefCols))
                    localPref[key] = row
                }
            }
            // meta：版本号取大 +1 使缓存失效；legacy 任一为 1 即 1；其余本机优先
            var localMeta = Dictionary(uniqueKeysWithValues:
                rows(dst, "meta").map { (s($0, "key"), s($0, "value")) })
            for row in rows(src, "meta") {
                let key = s(row, "key")
                if key == "glossary_version" || key == "memory_version" {
                    let v = max(Int(localMeta[key] ?? "0") ?? 0,
                                Int(s(row, "value")) ?? 0) + 1
                    _ = try dst.execute(
                        "INSERT INTO meta(key, value) VALUES(?, ?) "
                        + "ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
                        [.text(key), .text(String(v))])
                    localMeta[key] = String(v)
                } else if key == "legacy_history_imported" {
                    if s(row, "value") == "1" || localMeta[key] == "1" {
                        _ = try dst.execute(
                            "INSERT INTO meta(key, value) VALUES(?, '1') "
                            + "ON CONFLICT(key) DO UPDATE SET value = '1';",
                            [.text(key)])
                    }
                } else if localMeta[key] == nil {
                    _ = try insert(dst, "meta", row,
                                   cols: columns(dst, "meta"))
                    localMeta[key] = s(row, "value")
                }
            }
            // 派生不信任：缓存清空（term_state 等由调用方 recomputeAllTerms 重算）
            _ = try dst.execute("DELETE FROM translation_cache;")
        }
        try dst.execute("PRAGMA foreign_keys=ON;")
        let parts = added.filter { $0.value > 0 }
            .sorted { $0.key < $1.key }
            .map { "\($0.key) +\($0.value)" }
        return parts.isEmpty ? "无新增（已是最新）" : parts.joined(separator: "，")
    }
}
