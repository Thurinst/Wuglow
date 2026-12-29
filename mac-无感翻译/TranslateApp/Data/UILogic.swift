import Foundation

/// UI 重构的纯逻辑层（Foundation only，可单测）：
/// 删除确认文案、朗读引擎按已添加 API 动态出现判定、
/// 统计下钻映射、侧边栏页面定义、Soul 可调偏好模型。
/// 表现层（AppKit）只渲染这里的状态，不另发明规则。

// MARK: 侧边栏导航

/// 设置分类（p3j：从设置页顶部分类条拆到左导航子项，
/// 设置页本体只留「通用」，其余分类各自成页）。
enum SettingsCategory: String, CaseIterable {
    case general, selection, translation, speech, memory, data, account, hotkeys
    var title: String {
        switch self {
        case .general: return "通用"
        case .selection: return "划词与弹窗"
        case .translation: return "翻译服务"
        case .speech: return "朗读"
        case .memory: return "记忆与隐私"
        case .data: return "数据与备份"
        case .account: return "账户与同步"
        case .hotkeys: return "快捷键"
        }
    }
    /// 只有含 Key/接口/模型文本框的翻译服务页需要保存按钮；
    /// 开关、下拉、快捷键改完立即生效，不在其他页放保存钮。
    var needsSaveButton: Bool { self == .translation }
}

enum SidebarPage: String, CaseIterable {
    case translate, popup, screenshot, statistics, memory, soul, identity
    case settings, selectionSettings, translationSettings, speechSettings
    case memorySettings, dataSettings, accountSettings, hotkeySettings, about
    /// 原型 9 页 + p3j 设置子页 7 个（设置分组下缩进子项）

    var title: String {
        switch self {
        case .translate: return "主窗口"
        case .popup: return "划词弹窗"
        case .screenshot: return "截图翻译"
        case .statistics: return "使用统计"
        case .memory: return "我的记忆"
        case .soul: return "Wuglow 的灵魂"
        case .identity: return "产品身份"
        case .settings: return "通用"
        case .selectionSettings: return "划词与弹窗"
        case .translationSettings: return "翻译服务"
        case .speechSettings: return "朗读"
        case .memorySettings: return "记忆与隐私"
        case .dataSettings: return "数据与备份"
        case .accountSettings: return "账户与同步"
        case .hotkeySettings: return "快捷键"
        case .about: return "关于"
        }
    }

    /// SF Symbol（统一线性图标，同一粗细；逐个对应原型 SVG：
    /// 双向箭头 / 鼠标指针 / 取景框 / 柱状图 / 数据库 / 星芒 / 身份卡 / 滑杆 / 信息）
    var symbol: String {
        switch self {
        case .translate: return "arrow.left.arrow.right"
        case .popup: return "cursorarrow"
        case .screenshot: return "viewfinder"
        case .statistics: return "chart.bar"
        case .memory: return "cylinder.split.1x2"
        case .soul: return "sparkles"
        case .identity: return "person.text.rectangle"
        case .settings: return "slider.horizontal.3"
        case .selectionSettings: return "cursorarrow.click"
        case .translationSettings: return "globe"
        case .speechSettings: return "speaker.wave.2"
        case .memorySettings: return "lock.shield"
        case .dataSettings: return "externaldrive"
        case .accountSettings: return "person.crop.circle"
        case .hotkeySettings: return "keyboard"
        case .about: return "info.circle"
        }
    }

    /// 设置页族：共用 SettingsWindowController 内容视图，按分类显隐卡片
    var settingsCategory: SettingsCategory? {
        switch self {
        case .settings: return .general
        case .selectionSettings: return .selection
        case .translationSettings: return .translation
        case .speechSettings: return .speech
        case .memorySettings: return .memory
        case .dataSettings: return .data
        case .accountSettings: return .account
        case .hotkeySettings: return .hotkeys
        default: return nil
        }
    }
    /// 左导航缩进子项（通用为设置分组首项，不缩进）
    var isSettingsSubitem: Bool {
        settingsCategory != nil && self != .settings
    }

    /// AI 个性化分组（记忆/灵魂/身份），侧边栏以分组标题呈现
    var isPersonalization: Bool {
        self == .memory || self == .soul || self == .identity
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

// MARK: 朗读引擎按已添加 API 动态出现（UI_DESIGN §4.9，用户定版）

/// 语音服务商注册表：服务商 → Key 判定 → 引擎名 → 音色列表。
/// 没添加 Key 的服务商不出现在设置里（不显示、不占位、不灰置）；
/// 翻译专用、无语音能力的 API 不产生朗读选项。
enum SpeechProvider: String, CaseIterable {
    case system
    case deepseek

    var displayName: String {
        switch self {
        case .system: return "系统语音（离线免费）"
        case .deepseek: return "DeepSeek 语音（联网收费）"
        }
    }

    var voices: [(id: String, title: String)] {
        switch self {
        case .system: return [] // 系统音色按语言另列（中/英文下拉）
        case .deepseek:
            return [("stella", "stella（女声）"), ("tide", "tide（男声）")]
        }
    }
}

enum SpeechEngineAvailability {
    /// 当前可用的朗读引擎：系统语音恒有；DeepSeek 仅当已有可用 Key
    /// （专用 Key，或 AI 接口为 DeepSeek 时复用 AI Key，
    /// 与 TranslateSettings.resolvedDeepSeekTTSKey 口径一致）才出现。
    static func availableProviders(resolvedDeepSeekKey: String)
        -> [SpeechProvider] {
        resolvedDeepSeekKey.isEmpty ? [.system] : [.system, .deepseek]
    }

    /// 选中引擎在可用列表里不存在时回退系统语音
    /// （移除正在用的 Key 后不留指向不存在引擎的选中状态）。
    static func resolvedSelection(preferred: String,
                                  resolvedDeepSeekKey: String)
        -> SpeechProvider {
        let available = availableProviders(
            resolvedDeepSeekKey: resolvedDeepSeekKey)
        if let p = SpeechProvider(rawValue: preferred),
           available.contains(p) {
            return p
        }
        return .system
    }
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

// MARK: 英文发音口音（p2x：美式默认 / 英式可选）

/// 英文发音口音：美式 en-US（默认）/ 英式 en-GB。
/// 系统语音按 locale 精确过滤；DeepSeek TTS 接口无 locale 参数，
/// 口音只对系统语音生效（设置页明示），英文单词强制走系统语音
/// 保证发音确定性，长句走 DeepSeek 时靠音频缓存复用同一份。
enum EnglishAccent: String, CaseIterable {
    case american = "en-US"
    case british = "en-GB"

    var locale: String { rawValue }
    var displayName: String {
        self == .american ? "美式（en-US）" : "英式（en-GB）"
    }
    /// 存量/未知值一律回落美式（默认口音）
    static func normalized(_ stored: String?) -> EnglishAccent {
        EnglishAccent(rawValue: stored ?? "") ?? .american
    }
    /// 系统音色 language 是否属于本口音（en-US / en-GB 精确匹配，
    /// en-AU 等其他地区不混入；下划线写法一并认）
    func matches(voiceLanguage: String) -> Bool {
        voiceLanguage.replacingOccurrences(of: "_", with: "-")
            .lowercased() == locale.lowercased()
    }
}


/// p3i DeepSeek 无口音参数的可用办法：按口音转换英美拼写变体
/// （colour/color 等）再合成，缓存键已含口音 locale 分开存；
/// 效果弱于本地音色，设置页明示。词/短语仍走本地保证区别。
/// 纯函数放 UILogic（Foundation only）以便数据层单测直接覆盖；
/// SpeechService.accentVariantText 仅作转发。
enum AccentVariantText {
    static func convert(_ text: String, lang: String) -> String {
        let pairs = [("color","colour"),("favorite","favourite"),("center","centre"),
            ("organize","organise"),("realize","realise"),("behavior","behaviour"),
            ("neighbor","neighbour"),("labor","labour"),("theater","theatre"),
            ("program","programme"),("check","cheque"),("gray","grey"),
            ("license","licence"),("practice","practise"),("traveling","travelling"),
            ("canceled","cancelled"),("modeling","modelling"),("fueling","fuelling")]
        var out = text
        for (us, uk) in pairs {
            if lang == "en-GB" {
                out = out.replacingOccurrences(of: us, with: uk)
                    .replacingOccurrences(of: us.capitalized, with: uk.capitalized)
            } else if lang == "en-US" {
                out = out.replacingOccurrences(of: uk, with: us)
                    .replacingOccurrences(of: uk.capitalized, with: us.capitalized)
            }
        }
        return out
    }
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
    /// 单个英文单词（字母/连字符/撇号，无空格）：发音须确定，
    /// 强制系统语音按所选口音读，不走生成式 DeepSeek 漂移合成。
    static func isSingleEnglishWord(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 40 else { return false }
        return t.allSatisfy {
            $0.isLetter && $0.isASCII || $0 == "-" || $0 == "'"
        } && t.contains { $0.isLetter }
    }
    /// A1：英文单词与 2~3 词短语走系统语音（确定性发音）；
    /// 4 词以上长句与中文按用户引擎配置。
    static func englishWordCount(_ text: String) -> Int? {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty,
              words.allSatisfy({ isSingleEnglishWord(String($0)) })
        else { return nil }
        return words.count
    }
    static func shouldUseSystemVoice(text: String, lang: String) -> Bool {
        // p3i 英文词/短语本地口音保证；长句可选 DeepSeek 在线（拼写变体+分口音缓存）
        guard lang == "en", let n = englishWordCount(text) else { return lang == "en" }
        return n <= 3
    }
    /// 实际引擎明示文案：设置与实际不得静默不一致。
    static func actualEngineMessage(engine: String, accent: EnglishAccent,
                                    fallback: SpeechFallbackReason?) -> String {
        if let fallback { return fallback.userMessage }
        return engine == "deepseek"
            ? "本次朗读：DeepSeek 语音（在线，无口音控制）"
            : "本次朗读：系统语音（\(accent.displayName)）"
    }
}

// MARK: TTS 音频缓存键（p2v：同文本同音色发音一致）

/// DeepSeek 是生成式 TTS：同一文本每次重新合成，发音/语调会漂移
/// （真机视频 brake 每次读法不同）。已合成音频按
/// 引擎+音色+语言+归一化文本缓存复用，之后每次点击播同一份音频。
enum TTSCacheKey {
    /// A2：保留大小写（US/us 不同读音不得碰撞），仅去首尾空白；
    /// 引擎+音色+语言（含口音 locale）+原文共同决定键。
    static func make(engine: String, voiceID: String, lang: String, text: String) -> String {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return [engine, voiceID, lang, normalized].joined(separator: "|")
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
/// 英文单词强制系统语音是既定确定性路线、设置页已明示，
/// 不算回退、不发提示，避免每读一词刷状态行。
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

    /// 是否应向用户明示：全部明示（单词强制系统语音不走本枚举）。
    var shouldSurface: Bool { true }
}

/// 是否属于「选了 DeepSeek 却没走 DeepSeek」的回退（纯判定，可单测）。
/// 单词强制系统语音返回 nil（既定路线）；引擎本就是系统返回 nil。
enum SpeechFallback {
    static func reason(engineIsDeepSeek: Bool, forceSystemWord: Bool,
                       hasKey: Bool, textCount: Int) -> SpeechFallbackReason? {
        guard engineIsDeepSeek, !forceSystemWord else { return nil }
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
        "第一步：今日复习",
        "第二步：选词条看详情，加入今日复习",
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
