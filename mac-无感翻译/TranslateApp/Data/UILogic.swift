import Foundation

/// UI 重构的纯逻辑层（Foundation only，可单测）：
/// 删除确认文案、朗读音色选择与禁用判定、
/// 统计下钻映射、侧边栏页面定义、Soul 可调偏好模型。
/// 表现层（AppKit）只渲染这里的状态，不另发明规则。

// MARK: 侧边栏导航

/// 设置分类（p3k 定版）：左导航「设置」分组内四个同级大项——
/// 通用（含开机自启/状态栏/快捷键/划词触发）、翻译服务
/// （API + 朗读音色选择）、数据与备份、账户与同步；
/// 关于在分组末尾。记忆与隐私不再是设置项，内嵌「我的记忆」页。
enum SettingsCategory: String, CaseIterable {
    case general, translation, data, account
    var title: String {
        switch self {
        case .general: return "通用"
        case .translation: return "翻译服务"
        case .data: return "数据与备份"
        case .account: return "账户与同步"
        }
    }
    /// 只有含 Key/接口/模型文本框的翻译服务页需要保存按钮；
    /// 开关、下拉、快捷键改完立即生效，不在其他页放保存钮。
    var needsSaveButton: Bool { self == .translation }
}

enum SidebarPage: String, CaseIterable {
    case translate, popup, screenshot, statistics, memory, identity
    case settings, translationSettings, dataSettings, accountSettings, about
    /// 原型 9 页 + 设置大项 3 个（翻译服务/数据与备份/账户与同步）

    var title: String {
        switch self {
        case .translate: return "主窗口"
        case .popup: return "划词弹窗"
        case .screenshot: return "截图翻译"
        case .statistics: return "使用统计"
        case .memory: return "记忆与灵魂"
        case .identity: return "产品身份"
        case .settings: return "通用"
        case .translationSettings: return "翻译服务"
        case .dataSettings: return "数据与备份"
        case .accountSettings: return "账户与同步"
        case .about: return "关于"
        }
    }

    /// SF Symbol（统一线性图标，同一粗细）
    var symbol: String {
        switch self {
        case .translate: return "arrow.left.arrow.right"
        case .popup: return "cursorarrow"
        case .screenshot: return "viewfinder"
        case .statistics: return "chart.bar"
        case .memory: return "sparkles"
        case .identity: return "person.text.rectangle"
        case .settings: return "slider.horizontal.3"
        case .translationSettings: return "globe"
        case .dataSettings: return "externaldrive"
        case .accountSettings: return "person.crop.circle"
        case .about: return "info.circle"
        }
    }

    /// 设置页族：共用 SettingsWindowController 内容视图，按分类显隐卡片
    var settingsCategory: SettingsCategory? {
        switch self {
        case .settings: return .general
        case .translationSettings: return .translation
        case .dataSettings: return .data
        case .accountSettings: return .account
        default: return nil
        }
    }
    /// p3k 设置四项同级大项，不缩进（保留属性供导航行高/缩进判定）
    var isSettingsSubitem: Bool { false }

    /// AI 个性化分组（记忆/灵魂/身份），侧边栏以分组标题呈现
    var isPersonalization: Bool {
        self == .memory || self == .identity
    }

    /// p3c 强修：主窗口最小宽高，内容页不得把窗口缩到窄窗。
    static let minWindowWidth: CGFloat = 1080
    static let minWindowHeight: CGFloat = 640
    /// 侧栏固定 216 图标+文字，任何窗口宽都不折叠（p3b 真机仍窄窗图标栏）。
    static let expandedWidth: CGFloat = 216
    static let collapsedWidth: CGFloat = 216

    static func sidebarWidth(windowWidth: CGFloat) -> CGFloat {
        expandedWidth
    }

    /// 把任意窗口尺寸钳到最小宽高以上（切页/恢复窄帧时用）。
    static func clampedWindowSize(_ size: NSSize) -> NSSize {
        NSSize(width: max(size.width, minWindowWidth),
               height: max(size.height, minWindowHeight))
    }
}

// MARK: 删除确认

/// 删除只用确认弹窗防误操作，不再显示锁、不要求连点版本号解锁。
enum DeleteConfirmation {
    static func message(for title: String) -> String {
        switch title {
        case "删除": return "确定删除这条历史记录吗？删除后无法恢复。"
        case "清空": return "确定清空全部历史记录吗？收藏的生词会保留。"
        case "删除选中词条": return "确定删除选中词条及其全部记录吗？删除后无法恢复。"
        case "删除历史": return "确定删除事件日志与翻译历史吗？词条聚合会保留。"
        case "清空全部记忆": return "确定清空全部记忆吗？删除后无法恢复。"
        default: return "确定执行「\(title)」吗？删除后无法恢复。"
        }
    }
}

// MARK: 朗读音色选择（p3k：单一下拉合并引擎与音色）

/// 音色选择单一下拉（p3k）：系统音色 / DeepSeek 海星 / 暗潮 /
/// 贝壳 / 白浪。DeepSeek 官方 TTS API 只有 stella（海星，女声）
/// 与 tide（暗潮，男声）两个 voice_id；贝壳、白浪是 DeepSeek App
/// 内音色，官方 API 未开放、无 voice_id，列出但禁用不可选，
/// 不得编造 id 猜测调用。无 DeepSeek Key 时海星/暗潮同样禁用。
enum VoiceSelection: String, CaseIterable {
    case system
    case deepSeekStella = "stella"
    case deepSeekTide = "tide"
    case deepSeekShell = "shell-unavailable"
    case deepSeekWave = "wave-unavailable"

    /// 下拉显示名；无 Key 时 DeepSeek 可用音色标注需先添加 Key。
    func title(hasDeepSeekKey: Bool) -> String {
        switch self {
        case .system: return "系统音色"
        case .deepSeekStella:
            return "DeepSeek · 海星 stella（女声）"
                + (hasDeepSeekKey ? "" : "（需先添加 DeepSeek Key）")
        case .deepSeekTide:
            return "DeepSeek · 暗潮 tide（男声）"
                + (hasDeepSeekKey ? "" : "（需先添加 DeepSeek Key）")
        case .deepSeekShell: return "DeepSeek · 贝壳（官方 API 未开放）"
        case .deepSeekWave: return "DeepSeek · 白浪（官方 API 未开放）"
        }
    }

    /// 是否可选：系统恒可选；海星/暗潮须有 Key；贝壳/白浪永不可选。
    func isSelectable(hasDeepSeekKey: Bool) -> Bool {
        switch self {
        case .system: return true
        case .deepSeekStella, .deepSeekTide: return hasDeepSeekKey
        case .deepSeekShell, .deepSeekWave: return false
        }
    }

    var isDeepSeek: Bool { self != .system }
    /// DeepSeek 官方 voice_id；系统与未开放音色为 nil（不编造）。
    var deepSeekVoiceID: String? {
        switch self {
        case .deepSeekStella: return "stella"
        case .deepSeekTide: return "tide"
        case .system, .deepSeekShell, .deepSeekWave: return nil
        }
    }

    /// 旧偏好（speechEngine + deepSeekVoice）映射到单一下拉选中项，
    /// 升级不丢用户已选音色。
    static func fromStored(engine: String, deepSeekVoice: String)
        -> VoiceSelection {
        guard engine == "deepseek" else { return .system }
        return deepSeekVoice == "tide" ? .deepSeekTide : .deepSeekStella
    }

    /// 写回旧偏好键（speechEngine / deepSeekVoice）；未开放音色
    /// 不得写入，调用方须先判 isSelectable。
    var storedEngine: String { isDeepSeek ? "deepseek" : "system" }
}

// MARK: 朗读单飞闸门（p2n：防 bre/ba/brake 式重复重启）

/// 纯逻辑单飞闸门：同一文本朗读中/刚读完短窗内再触发不重启播放
/// （点击计数由调用方照记）；不同文本 supersede 旧请求；
/// 旧请求的完成/取消回调（id 不匹配）不得清掉新请求状态。
/// active 有估算过期时间，防 delegate 回调丢失后永久卡死不能再读。
struct SpeechGate {
    private(set) var activeID = 0
    private(set) var activeKey: String?
    private var activeExpiresAt: Date?
    private var lastFinishedKey: String?
    private var lastFinishedAt: Date?
    // p2u 机主定版：点击即重读——同文本正在读/刚读完再点都打断重启，
    // 不再有防连点短窗。防碎读靠 SpeechService 取消屏障+pending 取消，
    // 不靠吞点击。

    /// 尝试开始一次朗读。返回 (请求 id, 是否应真正播放)。
    /// shouldStart=false 时 id 为当前 active id（或 0），调用方不得播放。
    mutating func begin(key: String, estimatedSeconds: TimeInterval,
                        now: Date = Date()) -> (id: Int, shouldStart: Bool) {
        // 同文本也 supersede：新 id 使旧回调失效，调用方 cancelPlayback
        // 打断旧播放后从头读（哪怕正在读 10 秒长句也立即重来）。
        activeID += 1
        activeKey = key
        activeExpiresAt = now.addingTimeInterval(max(3, min(900, estimatedSeconds)))
        return (activeID, true)
    }

    /// 播放完成/取消：仅当前 active 请求可清状态，旧回调直接忽略。
    mutating func finish(id: Int, now: Date = Date()) {
        guard id == activeID, let key = activeKey else { return }
        lastFinishedKey = key
        lastFinishedAt = now
        activeKey = nil
        activeExpiresAt = nil
    }

    /// 用户主动停止（Esc/关闭/紧急取消）：清 active 且不设重播短窗，
    /// 停下后立刻再点应能马上重读。
    mutating func stop() {
        activeKey = nil
        activeExpiresAt = nil
        lastFinishedKey = nil
        lastFinishedAt = nil
    }

    func isActive(id: Int) -> Bool { activeKey != nil && id == activeID }
    var hasActive: Bool { activeKey != nil }
}

enum ReviewEligibility {
    /// p3i 复习只收英文词/短语（≤4词、≤40字、含字母、无长中文段落）
    static func isEligible(lemma: String, kind: String) -> Bool {
        let t = lemma.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 40 else { return false }
        let cjk = t.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }.count
        guard cjk == 0 else { return false }
        let words = t.split(whereSeparator: { $0.isWhitespace })
        guard words.count <= 4, t.contains(where: { $0.isLetter && $0.isASCII }) else { return false }
        return kind == "word" || kind == "phrase" || words.count <= 4
    }
}
enum SpeechRouting {
    /// p3k 路由：选系统音色全部系统语音；选 DeepSeek 音色全部走
    /// DeepSeek（含英文单词/短语，不再强制系统）；无 Key/超长回退
    /// 系统并明示（SpeechFallback）。
    static func useDeepSeek(selection: VoiceSelection, hasKey: Bool,
                            textCount: Int) -> Bool {
        selection.deepSeekVoiceID != nil && hasKey && textCount <= 2000
    }
    /// 实际引擎明示文案：设置与实际不得静默不一致（无口音字样）。
    static func actualEngineMessage(engine: String,
                                    fallback: SpeechFallbackReason?) -> String {
        if let fallback { return fallback.userMessage }
        return engine == "deepseek"
            ? "本次朗读：DeepSeek 语音（在线）"
            : "本次朗读：系统语音"
    }
}

// MARK: TTS 音频缓存键（p2v：同文本同音色发音一致）

/// DeepSeek 是生成式 TTS：同一文本每次重新合成，发音/语调会漂移
/// （真机视频 brake 每次读法不同）。已合成音频按
/// 引擎+音色+语言+归一化文本缓存复用，之后每次点击播同一份音频。
enum TTSCacheKey {
    /// A2：保留大小写（US/us 不同读音不得碰撞），仅去首尾空白；
    /// 引擎+音色+语言（en/zh，不含口音）+原文共同决定键；
    /// p3k 前带 locale 的旧缓存自然失效、不删文件。
    static func make(engine: String, voiceID: String, lang: String, text: String) -> String {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // p3l 缓存键升 v2：旧合成对无标点孤立短词尾音被吞
        // （Success 读成 succe），坏音频已落盘复用；升版使旧缓存
        // 自然失效重新合成，不删用户文件。
        return ["v2", engine, voiceID, lang, normalized].joined(separator: "|")
    }
}

/// p3l 合成文本准备：DeepSeek 生成式 TTS 对无句末标点的孤立
/// 短词/短语易吞尾音（Success→succe、brake 发音漂移）。短文本
/// 无终止标点时补句号给合成留收尾停顿；长文本/已有标点不动。
enum TTSSynthesisText {
    static func prepare(_ text: String, lang: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 60 else { return t }
        let terminal: Set<Character> = [".", "!", "?", "。", "！", "？", "…", ";", "；", ":", "："]
        guard let last = t.last, !terminal.contains(last) else { return t }
        return t + (lang.hasPrefix("zh") ? "。" : ".")
    }
    /// 可接受的最短音频时长（秒）：明显短于此判合成截断，
    /// 不缓存并重试。英文按字母数、中文按字数保守估算，
    /// 避免误杀正常快读。
    static func minimumDuration(text: String, lang: String) -> Double {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if lang.hasPrefix("zh") {
            return max(0.35, Double(t.count) * 0.14)
        }
        let letters = t.filter { $0.isLetter }.count
        return max(0.4, Double(letters) / 18.0)
    }
}

/// WAV 时长解析（RIFF/fmt/data chunk），供截断校验；解析失败 nil。
enum WavDuration {
    static func seconds(_ data: Data) -> Double? {
        guard data.count > 44,
              data.prefix(4) == Data("RIFF".utf8) else { return nil }
        func u32(_ o: Int) -> Int {
            Int(data[o]) | Int(data[o+1]) << 8 | Int(data[o+2]) << 16 | Int(data[o+3]) << 24
        }
        var offset = 12
        var byteRate: Int?
        var dataBytes: Int?
        while offset + 8 <= data.count {
            let id = String(bytes: data[offset..<offset+4], encoding: .ascii) ?? ""
            let size = u32(offset + 4)
            if id == "fmt ", offset + 8 + 16 <= data.count {
                byteRate = u32(offset + 8 + 8)
            } else if id == "data" {
                dataBytes = min(size, data.count - offset - 8)
                break
            }
            offset += 8 + size + (size % 2)
        }
        guard let byteRate, byteRate > 0, let dataBytes else { return nil }
        return Double(dataBytes) / Double(byteRate)
    }
}

/// A2 内存缓存容量：最多 50 段，超限按最久未用淘汰（落盘不受影响）。
enum TTSCachePolicy {
    static let maxMemoryEntries = 50
    static func evictions(order: [String], limit: Int = maxMemoryEntries) -> [String] {
        order.count > limit ? Array(order.prefix(order.count - limit)) : []
    }
}


// MARK: TTS 回退可见 + 缓存失效（p2z）

/// DeepSeek 朗读未能按所选引擎播放、改用系统语音的原因。
/// 回退不得静默（TTS 审计结论）：界面据此明示本次实际来源。
enum SpeechFallbackReason: String {
    case requestFailed   // 无 Key/网络/非 200/非 WAV，重试后仍失败
    case playbackFailed  // 音频解码/播放失败
    case noKey           // 选了 DeepSeek 但无可用 Key
    case textTooLong     // 超 2000 字不走 DeepSeek
    case previewFailed   // 设置页 DeepSeek 试听失败

    var userMessage: String {
        switch self {
        case .requestFailed:
            return "DeepSeek 朗读失败，已改用系统语音"
        case .playbackFailed:
            return "DeepSeek 音频播放失败，已改用系统语音"
        case .noKey:
            return "未配置 DeepSeek Key，本次用系统语音朗读"
        case .textTooLong:
            return "文本较长，本次用系统语音朗读（DeepSeek 上限 2000 字）"
        case .previewFailed:
            return "DeepSeek 试听失败，已改用系统语音试听"
        }
    }

    /// 是否应向用户明示：全部明示。
    var shouldSurface: Bool { true }
}

/// 是否属于「选了 DeepSeek 却没走 DeepSeek」的回退（纯判定，可单测）。
/// 引擎本就是系统返回 nil。
enum SpeechFallback {
    static func reason(engineIsDeepSeek: Bool,
                       hasKey: Bool, textCount: Int) -> SpeechFallbackReason? {
        guard engineIsDeepSeek else { return nil }
        if textCount > 2000 { return .textTooLong }
        if !hasKey { return .noKey }
        return nil
    }
}

/// TTS 缓存统计文案（设置页缓存行）：文件数 + 占用，空缓存明示。
enum TTSCacheSummary {
    static func text(fileCount: Int, totalBytes: Int64) -> String {
        guard fileCount > 0 else { return "暂无缓存音频" }
        let mb = Double(totalBytes) / 1_048_576
        let size = mb >= 0.1
            ? String(format: "%.1f MB", mb)
            : "\(max(1, totalBytes / 1024)) KB"
        return "已缓存 \(fileCount) 段音频（\(size)），同文本复用同一份、发音一致"
    }
}

// MARK: 统计下钻（UI_DESIGN §4.10，用户定版）

enum StatisticsDrilldown: String, CaseIterable {
    case translations
    case playOriginal
    case playTranslation
    case autoPlay

    var title: String {
        switch self {
        case .translations: return "翻译记录"
        case .playOriginal: return "听过原文的词"
        case .playTranslation: return "听过译文的词"
        case .autoPlay: return "自动朗读记录"
        }
    }

    var emptyText: String {
        switch self {
        case .translations: return "该时间窗内暂无翻译记录。"
        case .playOriginal: return "该时间窗内暂无原文朗读点击。"
        case .playTranslation: return "该时间窗内暂无译文朗读点击。"
        case .autoPlay: return "该时间窗内暂无自动朗读记录。"
        }
    }

    /// 明细数据源说明（同一数据源，不复制计数口径）
    var sourceNote: String {
        switch self {
        case .translations:
            return "与主窗口历史同一数据源，按当前时间窗筛选。"
        case .playOriginal, .playTranslation:
            return "按喇叭点击次数聚合，原文与译文分开；只陈述行为，不推断掌握程度。"
        case .autoPlay:
            return "自动朗读单独记录，不冒充手动点击。"
        }
    }
}

/// 下钻明细一行（词条/文本 · 次数或时间 · 附加信息）
struct DrilldownRow: Equatable {
    var text: String
    var detail: String
}

/// 记忆程度分级（p3k 人设/记忆双卡）：按真实记忆条目与事件量
/// 分级，不编造；无数据如实显示「暂无记忆」。
enum MemoryDegree {
    static func level(termCount: Int64, eventCount: Int64) -> String {
        if termCount <= 0 && eventCount <= 0 { return "暂无记忆" }
        if termCount < 10 { return "初步形成" }
        if termCount < 50 { return "成长中" }
        if termCount < 200 { return "较丰富" }
        return "丰富"
    }
    static func summary(termCount: Int64, eventCount: Int64) -> String {
        "记忆程度：\(level(termCount: termCount, eventCount: eventCount))"
            + " · \(termCount) 个词条 · \(eventCount) 个事件"
    }
}

// MARK: Soul 可调偏好（大白话设置项 ↔ 底层规则映射）

/// Soul 规则版本（随版本更新，不因一次翻译行为自动修改）
enum SoulRules {
    static let version = "1.0"
    static let corePrinciples: [String] = [
        "忠实于原文，不随意改变原意",
        "准确性优先于表面流畅",
        "结合上下文判断词义，不把一个词固定成一个意思",
        "不确定时明确表达不确定性，不编造专业解释",
        "优先采用你确认过的译法，其次你的偏好，再参考领域记忆",
        "自动推断永不覆盖你明确的设置",
        "不把私人文本随意写入长期记忆",
        "关闭记忆采集后，不再写入相关记忆",
    ]
}

/// 用户可调的翻译偏好（易懂设置项；底层规则不暴露 Prompt 编辑）
struct SoulPreferences: Equatable {
    /// 准确优先（true）/ 流畅优先（false）
    var accuracyFirst = true
    /// 保留专业术语与缩写原文
    var keepTerminology = true
    /// 不确定时显示其他可能译法
    var showAlternatives = true
    /// 正式（true）/ 口语（false）
    var formalStyle = false
    /// 需要时补充解释
    var explainWhenNeeded = true
    /// 翻译时使用个人记忆
    var useMemory = true

    static let `default` = SoulPreferences()

    /// 与 UserDefaults/偏好表的键映射（稳定键名，不随文案改）
    static let keys: [String: String] = [
        "accuracyFirst": "soul_accuracy_first",
        "keepTerminology": "soul_keep_terminology",
        "showAlternatives": "soul_show_alternatives",
        "formalStyle": "soul_formal_style",
        "explainWhenNeeded": "soul_explain_when_needed",
        "useMemory": "soul_use_memory",
    ]

    func value(for field: String) -> Bool {
        switch field {
        case "accuracyFirst": return accuracyFirst
        case "keepTerminology": return keepTerminology
        case "showAlternatives": return showAlternatives
        case "formalStyle": return formalStyle
        case "explainWhenNeeded": return explainWhenNeeded
        case "useMemory": return useMemory
        default: return false
        }
    }

    mutating func setValue(_ value: Bool, for field: String) {
        switch field {
        case "accuracyFirst": accuracyFirst = value
        case "keepTerminology": keepTerminology = value
        case "showAlternatives": showAlternatives = value
        case "formalStyle": formalStyle = value
        case "explainWhenNeeded": explainWhenNeeded = value
        case "useMemory": useMemory = value
        default: break
        }
    }

    static var current: SoulPreferences {
        var p = SoulPreferences.default
        for (field,key) in keys where UserDefaults.standard.object(forKey:key) != nil {
            p.setValue(UserDefaults.standard.bool(forKey:key), for: field)
        }
        return p
    }
    /// 注入 AI 引擎系统提示（Google/DeepL 无提示词通道，不生效，界面如实说明）
    var promptSection: String {
        var r=["用户翻译偏好（灵魂规则）："]
        r.append(accuracyFirst ? "准确性优先，宁可生硬不改原意。" : "流畅优先，表达自然像母语。")
        if keepTerminology { r.append("保留专业术语与缩写原文或已确认译法。") }
        if showAlternatives { r.append("多义不确定时在译文后简短列出其他可能译法。") }
        r.append(formalStyle ? "使用正式表达。" : "使用自然口语表达。")
        if explainWhenNeeded { r.append("专业或易误解处补一句简短说明。") }
        return r.joined(separator:" ")
    }
    /// 一句话预览（设置页实时预览当前生效策略）
    var previewText: String {
        var parts: [String] = []
        parts.append(accuracyFirst ? "准确性优先" : "流畅优先")
        if keepTerminology { parts.append("保留专业术语") }
        if showAlternatives { parts.append("不确定时显示其他译法") }
        parts.append(formalStyle ? "正式表达" : "自然口语")
        if explainWhenNeeded { parts.append("必要时补充解释") }
        parts.append(useMemory ? "使用个人记忆" : "不使用个人记忆")
        return parts.joined(separator: " · ")
    }
}

/// Identity 产品定义（只读，随版本发布，不入用户数据库）
enum ProductIdentity {
    static let nameEN = "Wuglow"
    static let nameZH = "无感翻译"
    static let positioning = "Personal AI Translation Assistant"
    static let mission = "Translation that feels effortless."
    static let summary =
        "越用越懂你的个人 AI 翻译助手：翻译、记忆与偏好都在本地，"
        + "由你查看、确认与删除。"
}

// MARK: 记忆页任务流与长文本布局（纯逻辑，可单测）

enum MemoryFlow {
    static let steps = [
        "选词条看详情",
        "确认或纠正译法",
    ]
    static let moreTitle = "更多 / 管理记忆"
    static let candidateDestination =
        "确认后会进入已记住的译法（默认译法），以后翻译优先使用；拒绝后不再提议。"
    static func candidateButtonTitle(status: String) -> String {
        switch status {
        case "pending": return "确认设为默认译法"
        case "accepted": return "已是默认译法"
        case "rejected": return "已拒绝，不再提议"
        default: return "暂无待确认候选"
        }
    }
    static func candidateStatusText(status: String) -> String {
        switch status {
        case "pending": return "系统已提议这个译法，确认后进入已记住的译法。"
        case "accepted": return "这个译法已确认，已在已记住的译法里生效。"
        case "rejected": return "你已拒绝这个提议，系统不会再提。"
        default: return "暂无待确认候选：同一译法多次出现后系统才会提议；你也可以点「纠正译法」直接指定。"
        }
    }
}

enum LongTextLayout {
    /// 表格/列表只显示截断文本，完整内容进详情区换行滚动。
    static func truncated(_ text: String, limit: Int = 80) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " ")
        guard oneLine.count > limit else { return oneLine }
        return String(oneLine.prefix(max(1, limit - 1))) + "…"
    }
    /// 内容区可用宽度：窗口宽减页面内边距，永不为负、不随文本变长。
    static func contentWidth(windowWidth: CGFloat, pageInset: CGFloat = 30) -> CGFloat {
        max(0, windowWidth - pageInset * 2)
    }
    /// 控件首选宽不得超过内容区（窄窗时收缩而不是撑窗）。
    static func flexibleWidth(preferred: CGFloat, available: CGFloat,
                              minimum: CGFloat = 120) -> CGFloat {
        min(preferred, max(minimum, available))
    }
}

// MARK: 划词弹窗（P1 豆包式升级 + p2y 方案 A 展开）
enum PopupLogic {
    /// p2y 展开区四分区：解释（置顶右置）/纠正/继续提问/多引擎对照
    struct ExpandSections: OptionSet {
        let rawValue: Int
        static let explanation = ExpandSections(rawValue: 1 << 0)
        static let correction = ExpandSections(rawValue: 1 << 1)
        static let followUp = ExpandSections(rawValue: 1 << 2)
        static let alternates = ExpandSections(rawValue: 1 << 3)
    }
    /// 有译文才可展开；加载中/翻译失败展开区不出现（··· 禁用）
    static func canExpand(hasResult: Bool) -> Bool { hasResult }
    /// 展开且有译文：解释/纠正/继续提问恒在（无 AI 时区内显示说明/
    /// 禁用输入，不硬凑生成）；对照仅有其他引擎译文时出现
    static func expandSections(expanded: Bool, hasResult: Bool,
                               hasAlternates: Bool) -> ExpandSections {
        guard expanded, hasResult else { return [] }
        var sections: ExpandSections = [.explanation, .correction, .followUp]
        if hasAlternates { sections.insert(.alternates) }
        return sections
    }
    /// 「为什么这样译」是记忆说明行，点选不能把说明换成主译文
    static func isSwitchableAlternate(title: String) -> Bool {
        title != "为什么这样译" && title != "已教译法"
            && !title.hasSuffix("（失败）")
    }
    /// A3 对照行诚实化：已教译法/失败行明确标识，不冒充引擎独立结果。
    static func alternateDisplayTitle(_ title: String) -> String {
        title == "已教译法" ? "已教译法（记忆）" : title
    }
    /// 主动取消不算失败（关窗/Esc/新划词取消解释追问时不报错）。
    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError
            || (error as NSError).code == NSURLErrorCancelled
    }
    /// 对照行引擎短名：全名太长（Google 免费机翻…）会挤掉译文
    static func shortEngineName(title: String) -> String {
        if title.contains("Google") { return "Google" }
        if title.contains("DeepL") { return "DeepL" }
        if title.contains("AI") { return "AI" }
        if title == "为什么这样译" { return "为什么" }
        return title
    }
    /// AI 引擎已配置 = 有 AI API Key；Google/DeepL 不硬凑解释与追问
    static func aiConfigured(apiKey: String) -> Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    static func showsFollowUp(apiKey: String) -> Bool { aiConfigured(apiKey: apiKey) }
    static func showsExplanation(showExplanation: Bool, apiKey: String) -> Bool {
        showExplanation && aiConfigured(apiKey: apiKey)
    }
    /// 未置顶默认点外关闭；置顶后点别处不消失
    static func shouldDismissOnOutsideClick(pinned: Bool) -> Bool { !pinned }
    static func followUpContext(original: String, translation: String,
                                explanation: String, question: String) -> String {
        var parts = ["原文：\(original)", "译文：\(translation)"]
        if !explanation.isEmpty { parts.append("解释：\(explanation)") }
        parts.append("问题：\(question)")
        return parts.joined(separator: "\n")
    }
}

// MARK: 钥匙串惰性读取（下一批）
enum SecretEditLogic {
    /// 非机密已配置判断：只看标记/旧明文存在性，不读钥匙串机密。
    /// 存量兜底：标记缺失（nil，升级前用户）默认按已配置处理，
    /// 不误显示「未配置」；首次成功读取/保存后补标记，
    /// 明确清除或确认不存在时写 false，此后按标记为准。
    static func isConfigured(flag: Bool?, legacyValue: String?) -> Bool {
        if !(legacyValue ?? "").isEmpty { return true }
        return flag ?? true
    }
    /// 只有用户输入过、或读回后改动过才保存；未读未改留空不清除原 Key。
    static func shouldSave(dirty: Bool, loadedValue: String?,
                           currentValue: String) -> Bool {
        dirty || (loadedValue != nil && loadedValue != currentValue)
    }
}
