import AVFoundation
import CryptoKit

extension Notification.Name {
    /// p2z 回退可见：DeepSeek 未能按所选引擎播放、改用系统语音时发出，
    /// userInfo["message"] 为明示文案；弹窗/主窗口/设置状态行据此显示，
    /// 不再静默切换发音体系。
    static let speechDidFallbackToSystem =
        Notification.Name("com.pudding.wuganfanyi.speechFallback")
    /// A1 实际引擎：每次朗读真正开始播放时发出（系统/DeepSeek/回退），
    /// userInfo["message"] 明示文案、["isFallback"] 是否回退；
    /// 成功朗读以新文案覆盖旧错误提示，不静默切换。
    static let speechDidUseEngine =
        Notification.Name("com.pudding.wuganfanyi.speechActualEngine")
}

/// 全局共享朗读器：系统语音（AVSpeechSynthesizer）与 DeepSeek 官方 TTS 二选一。
/// 朗读统计按喇叭点击次数计（用户 2026-12-21 定）：手动点击即记录，
/// 不论播放完成/打断；自动朗读与预热/试听非点击不计。
/// 计数口径与引擎无关：DeepSeek 请求失败回退系统语音时不重复计数，
/// 播放完成只记学习信号（recordPlaybackCompleted），不重复计点击。
final class SpeechService: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = SpeechService()

    private let synthesizer = AVSpeechSynthesizer()
    private var currentText: String?
    private var voiceCache: [String: AVSpeechSynthesisVoice] = [:]
    private var didPrewarm = false
    // DeepSeek TTS：下载中的请求与正在播放的音频；generation 防过期结果串话
    private var ttsTask: URLSessionDataTask?
    private var audioPlayer: AVAudioPlayer?
    private var generation = 0
    // p2n 单飞闸门 + 当前 utterance 身份：旧回调不得清新状态；
    // stop 后延迟入队，避免 stopSpeaking 异步取消与新 utterance 竞态
    // （真机现象：brake 读成 bre、ba、brake 三段重启）。
    private var gate = SpeechGate()
    private var activeUtterance: AVSpeechUtterance?
    private var activeGateID = 0
    private var lastCancelAt: Date?
    private var pendingStart: DispatchWorkItem?
    // p2v DeepSeek 已合成音频缓存（内存+落盘）：生成式 TTS 每次重新
    // 合成发音会漂移（brake 每次读法不同），同文本同音色复用同一份
    private var ttsMemoryCache: [String: Data] = [:]
    private var ttsMemoryOrder: [String] = [] // LRU，最近使用在末尾

    private func cacheInMemory(_ key: String, _ data: Data) {
        ttsMemoryCache[key] = data
        ttsMemoryOrder.removeAll { $0 == key }
        ttsMemoryOrder.append(key)
        for evict in TTSCachePolicy.evictions(order: ttsMemoryOrder) {
            ttsMemoryCache.removeValue(forKey: evict)
            ttsMemoryOrder.removeAll { $0 == evict }
        }
    }
    private func memoryCached(_ key: String) -> Data? {
        guard let data = ttsMemoryCache[key] else { return nil }
        ttsMemoryOrder.removeAll { $0 == key }
        ttsMemoryOrder.append(key)
        return data
    }

    /// 回退明示（主线程发通知，界面状态行显示本次实际来源）
    private func surfaceFallback(_ reason: SpeechFallbackReason) {
        guard reason.shouldSurface else { return }
        surfaceActual(engine: "system", fallback: reason)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .speechDidFallbackToSystem, object: nil,
                userInfo: ["message": reason.userMessage,
                           "reason": reason.rawValue])
        }
    }

    /// A1 实际引擎明示：每次成功开始播放都发，覆盖上次错误提示。
    private func surfaceActual(engine: String,
                               fallback: SpeechFallbackReason? = nil) {
        let msg = SpeechRouting.actualEngineMessage(
            engine: engine,
            accent: TranslateSettings.shared.englishAccent,
            fallback: fallback)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .speechDidUseEngine, object: nil,
                userInfo: ["message": msg, "engine": engine,
                           "isFallback": fallback != nil])
        }
    }

    /// p2z 缓存失效入口：统计落盘缓存（文件数/字节），设置页展示。
    func ttsCacheStats() -> (fileCount: Int, totalBytes: Int64) {
        guard let dir = ttsCacheURL(key: "x")?.deletingLastPathComponent(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey])
        else { return (0, 0) }
        let wavs = files.filter { $0.pathExtension == "wav" }
        let bytes = wavs.reduce(Int64(0)) {
            $0 + Int64((try? $1.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return (wavs.count, bytes)
    }

    /// 清除全部 DeepSeek 缓存音频（内存+落盘）：首次合成若读错，
    /// 清除后下次朗读重新合成（联网收费），不再长期复用错误音频。
    /// 返回删除的落盘文件数；不影响历史/记忆/计数。
    @discardableResult
    func clearTTSCache() -> Int {
        ttsMemoryCache.removeAll()
        ttsMemoryOrder.removeAll()
        guard let dir = ttsCacheURL(key: "x")?.deletingLastPathComponent(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)
        else { return 0 }
        var removed = 0
        for f in files where f.pathExtension == "wav" {
            if (try? FileManager.default.removeItem(at: f)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// A2 单条重新生成：绕缓存重新合成，成功才替换旧音频
    /// （fetch 仅成功时写缓存），失败保留旧音频并明示。
    /// 不记朗读点击、不碰历史/记忆/统计。仅 DeepSeek 路径有意义：
    /// 英文单词/短语走系统语音无缓存，直接明示无需重生成。
    func regenerateAudio(text: String, language: String,
                         completion: @escaping (Bool, String) -> Void) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = language.hasPrefix("zh") ? "zh" : "en"
        guard !normalized.isEmpty else {
            completion(false, "没有可重新生成的读音"); return
        }
        if SpeechRouting.shouldUseSystemVoice(text: normalized, lang: lang) {
            completion(false, "英文单词/短语用系统语音朗读，无缓存音频需重新生成")
            return
        }
        let settings = TranslateSettings.shared
        guard settings.speechEngine == "deepseek",
              !settings.resolvedDeepSeekTTSKey.isEmpty else {
            completion(false, "当前未使用 DeepSeek 语音，无缓存音频需重新生成")
            return
        }
        stop()
        let gen = generation
        let cacheLang = lang == "en" ? settings.englishAccent.locale : lang
        fetchDeepSeekAudio(text: normalized, voiceID: settings.deepSeekVoice,
                           lang: cacheLang, allowCache: false) { [weak self] data in
            guard let self else { return }
            // 已被新朗读 supersede：新音频已成功替换缓存，但不抢播
            if self.generation != gen {
                completion(data != nil,
                           data != nil ? "已重新生成读音并替换旧音频"
                                       : "重新生成失败，已保留旧音频")
                return
            }
            if let data, self.playAudio(data) {
                self.surfaceActual(engine: "deepseek")
                completion(true, "已重新生成读音并替换旧音频")
            } else if data != nil {
                completion(false, "新音频播放失败，已保留旧音频")
            } else {
                completion(false, "重新生成失败，已保留旧音频")
            }
        }
    }

    private struct PendingPlayback {
        let utterance: AVSpeechUtterance? // 系统语音才有；DeepSeek 为 nil
        let text: String
        let kind: PlaybackKind
        let gateID: Int
        let trigger: String
        let entry: String
        var startedAt = Date() // 实际开始播放时刻（DeepSeek 下载完成后重置）
        let lang: String
    }
    private var pending: PendingPlayback?

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// 可选音色列表：按语言前缀（zh/en）过滤系统已安装语音，
    /// 高品质（premium/enhanced）在前，同品质按名称排序。设置页下拉用。
    static func availableVoices(languagePrefix: String) -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(languagePrefix) }
            .sorted {
                if $0.quality.rawValue != $1.quality.rawValue {
                    return $0.quality.rawValue > $1.quality.rawValue
                }
                return $0.name.localizedCompare($1.name) == .orderedAscending
            }
    }

    /// p2x 英文音色按口音精确过滤（美式只列 en-US、英式只列 en-GB），
    /// 排序确定性：品质降序、同品质 identifier 升序，
    /// 默认音色不随系统默认地区漂移。
    static func availableEnglishVoices(
        accent: EnglishAccent) -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { accent.matches(voiceLanguage: $0.language) }
            .sorted {
                if $0.quality.rawValue != $1.quality.rawValue {
                    return $0.quality.rawValue > $1.quality.rawValue
                }
                return $0.identifier < $1.identifier
            }
    }

    /// 音色下拉显示名：名称（语言代码 · 品质），如「婷婷（zh-CN · 增强）」
    static func voiceDisplayName(_ voice: AVSpeechSynthesisVoice) -> String {
        let quality: String
        switch voice.quality {
        case .premium: quality = " · 优质"
        case .enhanced: quality = " · 增强"
        default: quality = ""
        }
        return "\(voice.name)（\(voice.language)\(quality)）"
    }

    private func voice(for language: String) -> AVSpeechSynthesisVoice? {
        // 用户在设置里选的音色优先（中英文分开）；音色被卸载/语言不匹配时回退。
        // p2x 英文：所选音色必须属于当前口音（en-US/en-GB），
        // 否则按口音确定性选最优已装音色（品质→identifier），
        // 无已装音色才回退 AVSpeechSynthesisVoice(language: 口音 locale)。
        let isChinese = language.hasPrefix("zh")
        let accent = TranslateSettings.shared.englishAccent
        let preferredID = isChinese
            ? TranslateSettings.shared.chineseVoiceID
            : TranslateSettings.shared.englishVoiceID
        let cacheKey = language + "|" + (preferredID ?? "")
            + (isChinese ? "" : "|" + accent.locale)
        if let cached = voiceCache[cacheKey] { return cached }
        var resolved: AVSpeechSynthesisVoice?
        if let id = preferredID,
           let v = AVSpeechSynthesisVoice(identifier: id),
           isChinese ? v.language.hasPrefix("zh")
                     : accent.matches(voiceLanguage: v.language) {
            resolved = v
        } else if isChinese {
            resolved = AVSpeechSynthesisVoice(language: language)
        } else {
            resolved = Self.availableEnglishVoices(accent: accent).first
                ?? AVSpeechSynthesisVoice(language: accent.locale)
        }
        if let v = resolved { voiceCache[cacheKey] = v }
        return resolved
    }

    /// 设置页试听（系统音色）：用指定音色（nil=系统默认）读一句样例，不记任何统计
    func previewVoice(identifier: String?, language: String) {
        let sample = language.hasPrefix("zh")
            ? "你好，这是中文朗读的音色试听。"
            : "Hello, this is a preview of the English voice."
        let (id, shouldStart) = gate.begin(
            key: "preview|" + language + "|" + sample,
            estimatedSeconds: Double(sample.count) * 0.35)
        guard shouldStart else { return }
        let hadSystemUtterance = cancelPlayback()
        currentText = sample // 不设 pending，不计数
        scheduleStart(id: id, afterCancellingSystem: hadSystemUtterance) { [weak self] in
            self?.speakWithSystemVoice(sample, language: language,
                                       voiceIdentifier: identifier, gateID: id)
        }
    }

    /// 设置页试听（DeepSeek 音色 stella/tide）：不记任何统计；
    /// 无 Key/请求失败时回退系统语音试听，不静默无声。
    func previewDeepSeekVoice(_ voiceID: String) {
        let sample = "你好，这是 DeepSeek 语音试听。Hello, this is a DeepSeek voice preview."
        let (id, shouldStart) = gate.begin(
            key: "preview|deepseek|" + voiceID + "|" + sample,
            estimatedSeconds: Double(sample.count) * 0.35 + 15)
        guard shouldStart else { return }
        let hadSystemUtterance = cancelPlayback()
        currentText = sample
        let gen = generation
        scheduleStart(id: id, afterCancellingSystem: hadSystemUtterance) { [weak self] in
            guard let self else { return }
            self.fetchDeepSeekAudio(text: sample, voiceID: voiceID, lang: "zh") { [weak self] data in
                guard let self, self.generation == gen, self.gate.isActive(id: id)
                else { return }
                if let data, self.playAudio(data) { return }
                self.surfaceFallback(.previewFailed)
                self.speakWithSystemVoice(sample, language: "zh-CN",
                                          voiceIdentifier: nil, gateID: id)
            }
        }
    }

    /// 朗读；trigger=manual（点喇叭）时点击即统计，auto 单独记 trigger=auto。
    /// kind 原文/译文独立。引擎按设置：DeepSeek 失败/无 Key/超长自动回退系统语音，
    /// 回退不重复计数（计数只在入口记一次）。
    func speak(_ text: String, language: String,
               kind: PlaybackKind = .translation,
               trigger: String = "manual", entry: String = "unknown") {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let lang = language.hasPrefix("zh") ? "zh" : "en"
        // p2u 点击即重读：同文本再点也打断从头读，计数照记；
        // 防碎读靠 cancelPlayback 身份清理+250ms 取消屏障+pending 取消。
        // 旧实现靠 synthesizer.isSpeaking 判忙：utterance 已入队未开读时
        // isSpeaking 可能为 false，连点便叠入队列；且旧 utterance 的
        // didCancel 按 speechString 清 currentText，会误清新请求状态，
        // 于是同一词被反复打断重启（bre、ba、brake）。
        // key 归一化：原文/译文同词、大小写/尾标点差异视为同一朗读，
        // 交替点击不互相 supersede 截断（kind 只用于统计）
        let keyText = normalized.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .。!！?？;；,，"))
        let key = "\(lang)|\(keyText)"
        let settings0 = TranslateSettings.shared
        // p2x 英文单词确定性：单词强制系统语音按所选口音读，
        // 不走 DeepSeek 生成式合成（无 locale、发音会漂移）；
        // 长句/中文仍按引擎设置，DeepSeek 靠音频缓存复用同一份。
        let forceSystem = SpeechRouting.shouldUseSystemVoice(
            text: normalized, lang: lang)
        let willDeepSeek = !forceSystem
            && settings0.speechEngine == "deepseek"
            && normalized.count <= 2000
            && !settings0.resolvedDeepSeekTTSKey.isEmpty
        let (id, shouldStart) = gate.begin(
            key: key,
            estimatedSeconds: Double(normalized.count) * 0.35
                + (willDeepSeek ? 15 : 2))
        if !shouldStart {
            // 点击事实照记（手动），播放不重启；自动朗读不重复记
            if trigger == "manual" {
                DataLayer.shared.recordPlaybackClick(
                    text: normalized, kind: kind, trigger: trigger,
                    entry: entry, lang: lang)
            }
            return
        }
        let hadSystemUtterance = cancelPlayback()
        currentText = normalized
        // 点击计数：手动点喇叭即记一次；自动播放单独记 trigger=auto，不冒充点击
        if trigger == "manual" || trigger == "auto" {
            DataLayer.shared.recordPlaybackClick(
                text: normalized, kind: kind, trigger: trigger,
                entry: entry, lang: lang)
        }
        let settings = TranslateSettings.shared
        // 超长文本不走 DeepSeek（接口上限 10000 计费字符且按字收费、延迟大），直接系统语音
        let useDeepSeek = !forceSystem
            && settings.speechEngine == "deepseek"
            && normalized.count <= 2000
            && !settings.resolvedDeepSeekTTSKey.isEmpty
        // 缓存键语言带口音 locale：切口音不复用另一口音请求过的音频
        let cacheLang = lang == "en" ? settings.englishAccent.locale : lang
        // p2z：选了 DeepSeek 却因无 Key/超长走系统语音 = 回退，须明示；
        // 单词强制系统语音是既定路线（设置页已说明），不发提示
        let upfrontFallback = SpeechFallback.reason(
            engineIsDeepSeek: settings.speechEngine == "deepseek",
            forceSystemWord: forceSystem,
            hasKey: !settings.resolvedDeepSeekTTSKey.isEmpty,
            textCount: normalized.count)
        let gen = generation
        scheduleStart(id: id, afterCancellingSystem: hadSystemUtterance) { [weak self] in
            guard let self, self.gate.isActive(id: id) else { return }
            if useDeepSeek {
                self.pending = PendingPlayback(
                    utterance: nil, text: normalized,
                    kind: kind, gateID: id, trigger: trigger,
                    entry: entry, lang: lang)
                self.fetchDeepSeekAudio(
                    text: normalized,
                    voiceID: settings.deepSeekVoice, lang: cacheLang) { [weak self] data in
                    guard let self, self.generation == gen,
                          self.gate.isActive(id: id) else { return }
                    if let data, self.playAudio(data) {
                        self.pending?.startedAt = Date()
                        self.surfaceActual(engine: "deepseek")
                        return
                    }
                    // 失败先重试一次再回退：偶发失败直接回退系统语音会
                    // 与平时 DeepSeek 发音完全不同（一致性问题一部分）
                    self.fetchDeepSeekAudio(
                        text: normalized,
                        voiceID: settings.deepSeekVoice, lang: cacheLang,
                        allowCache: false) { [weak self] retryData in
                        guard let self, self.generation == gen,
                              self.gate.isActive(id: id) else { return }
                        if let retryData, self.playAudio(retryData) {
                            self.pending?.startedAt = Date()
                            self.surfaceActual(engine: "deepseek")
                            return
                        }
                        self.pending = nil
                        // 回退可见：有音频却播不出 vs 请求失败分开明示
                        self.speakWithSystemVoice(
                            normalized, language: language, voiceIdentifier: nil,
                            kind: kind, trigger: trigger, entry: entry, gateID: id,
                            fallbackReason: retryData != nil
                                ? .playbackFailed : .requestFailed)
                    }
                    return
                }
            } else {
                self.speakWithSystemVoice(
                    normalized, language: language, voiceIdentifier: nil,
                    kind: kind, trigger: trigger, entry: entry, gateID: id,
                    fallbackReason: upfrontFallback)
            }
        }
    }

    /// 取消当前播放/下载但保留 gate 的新请求。返回是否刚取消过系统
    /// utterance（已入队未开读也算）：stopSpeaking 是异步的，紧接着
    /// 入队新 utterance 会被旧取消竞态打断，调用方须短延迟再入队。
    @discardableResult
    private func cancelPlayback() -> Bool {
        generation += 1
        pendingStart?.cancel()
        pendingStart = nil
        pending = nil
        ttsTask?.cancel()
        ttsTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        // 只在确有系统 utterance 时才 stop：空闲/刚读完/DeepSeek 播放时
        // 无条件 stop 的异步取消会打在紧接着入队的新词中段（Succe 截断）。
        // 先清身份再 stop，同步 didCancel 回调不得清新请求闸门。
        let had = activeUtterance != nil
        if had {
            activeUtterance = nil
            lastCancelAt = Date()
            synthesizer.stopSpeaking(at: .immediate)
        }
        return had
    }

    /// 入队新朗读：刚取消过系统 utterance 时延迟等取消落定，
    /// 否则立即开始。延迟期间再点（同/不同文本）或 stop 会取消本
    /// work item，只播最后一次，不叠播不碎读。
    private func scheduleStart(id: Int, afterCancellingSystem: Bool,
                               _ start: @escaping () -> Void) {
        // 取消屏障：距上次 stopSpeaking 不足 250ms 一律延迟剩余时间，
        // supersede 继承剩余延迟不归零（150ms 窗内二次点击曾绕过屏障）
        var delay: TimeInterval = 0
        if let last = lastCancelAt {
            delay = max(0, 0.25 - Date().timeIntervalSince(last))
        }
        guard delay > 0.01 else { start(); return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.gate.isActive(id: id) else { return }
            self.pendingStart = nil
            start()
        }
        pendingStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 系统语音播放本体。kind/trigger/entry 为 nil 时是试听，不设 pending、不记完成信号；
    /// 正常朗读时设 pending 以便完成时记学习信号。点击计数不在这里记（入口已记）。
    private func speakWithSystemVoice(_ text: String, language: String,
                                      voiceIdentifier: String?,
                                      kind: PlaybackKind? = nil,
                                      trigger: String? = nil, entry: String? = nil,
                                      gateID: Int = 0,
                                      fallbackReason: SpeechFallbackReason? = nil) {
        let utter = AVSpeechUtterance(string: text)
        // 固定语言地区/速率/音调/音量：调用方传 en/zh 简写时不让
        // 系统按当前默认地区漂移，同文本每次同一发音参数
        let canonical = language.hasPrefix("zh") ? "zh-CN"
            : TranslateSettings.shared.englishAccent.locale
        if let id = voiceIdentifier, let v = AVSpeechSynthesisVoice(identifier: id) {
            utter.voice = v
        } else {
            utter.voice = voice(for: canonical)
        }
        utter.rate = 0.5
        utter.pitchMultiplier = 1.0
        utter.volume = 1.0
        if let kind, let trigger, let entry {
            pending = PendingPlayback(utterance: utter, text: text,
                                      kind: kind, gateID: gateID,
                                      trigger: trigger, entry: entry,
                                      lang: language.hasPrefix("zh") ? "zh" : "en")
        }
        activeUtterance = utter
        activeGateID = gateID
        synthesizer.speak(utter)
        // A1：正常朗读明示实际引擎（试听 kind=nil 不刷状态行）；
        // 回退时文案含原因，成功朗读覆盖上次错误提示
        if kind != nil {
            if let fallbackReason {
                surfaceFallback(fallbackReason)
            } else {
                surfaceActual(engine: "system")
            }
        }
    }

    /// DeepSeek 官方 TTS：POST /v1/tools/tts，voice_id=stella/tide，返回 WAV。
    /// 完成回调在主线程；任何失败（无 Key/网络/非 200/空数据）回调 nil 由调用方回退。
    private func ttsCacheURL(key: String) -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("无感翻译/TTSCache", isDirectory: true)
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(digest + ".wav")
    }

    private func fetchDeepSeekAudio(text: String, voiceID: String, lang: String,
                                    allowCache: Bool = true,
                                    completion: @escaping (Data?) -> Void) {
        let cacheKey = TTSCacheKey.make(
            engine: "deepseek", voiceID: voiceID, lang: lang, text: text)
        if allowCache {
            if let cached = memoryCached(cacheKey) {
                completion(cached); return
            }
            if let url = ttsCacheURL(key: cacheKey),
               let data = try? Data(contentsOf: url), data.count > 44,
               data.prefix(4) == Data("RIFF".utf8) {
                cacheInMemory(cacheKey, data)
                completion(data); return
            }
        }
        let key = TranslateSettings.shared.resolvedDeepSeekTTSKey
        guard !key.isEmpty,
              let url = URL(string: "https://api.deepseek.com/v1/tools/tts") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["text": Self.accentVariantText(text, lang: lang),
                                   "voice_id": voiceID == "tide" ? "tide" : "stella",
                                   "format": "wav"]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        var task: URLSessionDataTask!
        task = URLSession.shared.dataTask(with: req) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                if self?.ttsTask === task { self?.ttsTask = nil }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                // 只接受 200 且像 WAV（RIFF 头）的数据，错误 JSON 不当音频播
                if status == 200, let data, data.count > 44,
                   data.prefix(4) == Data("RIFF".utf8) {
                    // 合成成功即缓存：之后同文本同音色播同一份音频，
                    // 发音不再每次漂移，也不再重复计费/等待
                    self?.cacheInMemory(cacheKey, data)
                    if let url = self?.ttsCacheURL(key: cacheKey) {
                        try? FileManager.default.createDirectory(
                            at: url.deletingLastPathComponent(),
                            withIntermediateDirectories: true)
                        try? data.write(to: url, options: .atomic)
                        self?.pruneTTSCache()
                    }
                    completion(data)
                } else {
                    completion(nil)
                }
            }
        }
        ttsTask = task
        task.resume()
    }

    /// 缓存上限：最多 300 个文件，超限删最旧（按修改时间）
    private func pruneTTSCache() {
        guard let dir = ttsCacheURL(key: "x")?.deletingLastPathComponent(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        guard files.count > 300 else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return a < b
        }
        for f in sorted.prefix(files.count - 300) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// p3i DeepSeek 无口音参数的可用办法：按口音转换英美拼写变体
    /// （colour/color 等）再合成，缓存键已含口音 locale 分开存；
    /// 效果弱于本地音色，设置页明示。词/短语仍走本地保证区别。
    static func accentVariantText(_ text: String, lang: String) -> String {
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
    /// 播放 DeepSeek 返回的 WAV；解码/播放失败返回 false 由调用方回退系统语音
    private func playAudio(_ data: Data) -> Bool {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            audioPlayer = player // 先登记身份，delegate 回调按身份核对
            guard player.prepareToPlay(), player.play() else {
                if audioPlayer === player { audioPlayer = nil }
                return false
            }
            return true
        } catch {
            return false
        }
    }

    func stop() {
        // 清待播放状态（计数已在点击时完成，打断不影响已记次数）；
        // generation 递增使在途 DeepSeek 请求结果作废，Esc/关闭立即生效。
        // gate.stop 不设重播短窗：停下后立刻再点可马上重读。
        gate.stop()
        cancelPlayback()
        currentText = nil
    }

    func prewarm() {
        guard !didPrewarm else { return }
        didPrewarm = true
        _ = voice(for: TranslateSettings.shared.englishAccent.locale)
        _ = voice(for: "zh-CN")
        // p2n：不再入队静音 utterance 预热——队列里留着 utterance 会与
        // 第一次真实朗读的 stop/入队竞态；只预解析音色对象
    }

    // MARK: AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        // 点击计数已在点击时完成；完成只记学习信号，不重复计点击
        // 只认当前 utterance 身份：旧 utterance 的迟到回调不得清新状态
        guard activeUtterance === utterance else { return }
        activeUtterance = nil
        if let p = pending, p.utterance === utterance {
            recordCompleted(p)
            pending = nil
        }
        currentText = nil
        gate.finish(id: activeGateID)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        guard activeUtterance === utterance else { return }
        activeUtterance = nil
        if pending?.utterance === utterance { pending = nil }
        currentText = nil
        gate.finish(id: activeGateID)
    }

    // MARK: AVAudioPlayerDelegate（DeepSeek 音频）

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard audioPlayer === player else { return } // 旧播放器回调忽略
        if flag, let p = pending, p.utterance == nil {
            recordCompleted(p)
        }
        let gid = pending?.gateID ?? activeGateID
        if pending?.utterance == nil { pending = nil }
        audioPlayer = nil
        currentText = nil
        gate.finish(id: gid)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        // 解码中途出错：按未完成处理，不记完成信号（点击计数已记，不回滚）
        guard audioPlayer === player else { return }
        let gid = pending?.gateID ?? activeGateID
        if pending?.utterance == nil { pending = nil }
        audioPlayer = nil
        currentText = nil
        gate.finish(id: gid)
    }

    private func recordCompleted(_ p: PendingPlayback) {
        if p.trigger == "manual" {
            DataLayer.shared.recordPlaybackCompleted(
                text: p.text, kind: p.kind, entry: p.entry,
                durationMs: Int64(Date().timeIntervalSince(p.startedAt) * 1000),
                lang: p.lang)
        }
    }
}
