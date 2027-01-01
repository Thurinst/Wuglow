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
    private var edgeTask: URLSessionWebSocketTask?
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
    private func surfaceActual(engine: String, voiceName: String? = nil,
                               fallback: SpeechFallbackReason? = nil) {
        let msg = SpeechRouting.actualEngineMessage(
            engine: engine, voiceName: voiceName, fallback: fallback)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .speechDidUseEngine, object: nil,
                userInfo: ["message": msg, "engine": engine,
                           "isFallback": fallback != nil])
        }
    }

    /// p2z 缓存失效入口：统计落盘缓存（wav+mp3 文件数/字节），设置页展示。
    func ttsCacheStats() -> (fileCount: Int, totalBytes: Int64) {
        guard let dir = ttsCacheURL(key: "x")?.deletingLastPathComponent(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey])
        else { return (0, 0) }
        let wavs = files.filter { ["wav", "mp3"].contains($0.pathExtension) }
        let bytes = wavs.reduce(Int64(0)) {
            $0 + Int64((try? $1.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return (wavs.count, bytes)
    }

    /// 清除全部在线语音缓存音频（内存+落盘，DeepSeek/Edge/API）：首次合成若读错，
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
        for f in files where ["wav", "mp3"].contains(f.pathExtension) {
            if (try? FileManager.default.removeItem(at: f)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// A2 单条重新生成：绕缓存重新合成，成功才替换旧音频
    /// （fetch 仅成功时写缓存），失败保留旧音频并明示。
    /// 不记朗读点击、不碰历史/记忆/统计。选系统音色时无缓存
    /// 音频，直接明示无需重生成。Edge/API/DeepSeek 均可重生成。
    func regenerateAudio(text: String, language: String,
                         completion: @escaping (Bool, String) -> Void) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = language.hasPrefix("zh") ? "zh" : "en"
        guard !normalized.isEmpty else {
            completion(false, "没有可重新生成的读音"); return
        }
        let settings = TranslateSettings.shared
        let entry = settings.selectedVoiceEntry
        let plan = SpeechRouting.plan(
            entry: entry,
            hasDeepSeekKey: !settings.resolvedDeepSeekTTSKey.isEmpty,
            hasAPIKey: !settings.apiKey.isEmpty,
            textCount: normalized.count)
        guard plan.engine != "system" else {
            completion(false, "当前未使用在线语音，无缓存音频需重新生成")
            return
        }
        let voiceID = plan.engine == "edge"
            ? EdgeVoiceRouting.resolvedVoiceID(
                selectedVoiceID: entry.voiceID, lang: lang)
            : entry.voiceID
        stop()
        let gen = generation
        fetchOnlineAudio(engine: plan.engine, text: normalized,
                         voiceID: voiceID, lang: lang,
                         allowCache: false) { [weak self] data in
            guard let self else { return }
            if self.generation != gen {
                completion(data != nil,
                           data != nil ? "已重新生成读音并替换旧音频"
                                       : "重新生成失败，已保留旧音频")
                return
            }
            if let data, self.playAudio(data) {
                self.surfaceActual(
                    engine: plan.engine,
                    voiceName: plan.engine == "edge"
                        ? EdgeVoiceRouting.displayName(voiceID: voiceID)
                        : entry.baseTitle)
                completion(true, "已重新生成读音并替换旧音频")
            } else if data != nil {
                completion(false, "新音频播放失败，已保留旧音频")
            } else {
                completion(false, "重新生成失败，已保留旧音频")
            }
        }
    }

    /// 新增 API 音色自动识别：OpenAI 官方用声明目录；其他 OpenAI
    /// 兼容服务依次探 {base}/audio/voices、{base}/voices（Bearer
    /// Key）。成功写入设置缓存并回调音色；失败回调明示文案，
    /// 不编造音色。调用方须是用户主动保存/点击识别时（会读 Key）。
    func discoverAPIVoices(
        completion: @escaping ([APIVoice], String?) -> Void) {
        let settings = TranslateSettings.shared
        let declared = APIVoiceDiscovery.declaredVoices(
            baseURL: settings.apiBaseURL)
        if !declared.isEmpty {
            settings.discoveredAPIVoices = declared
            completion(declared,
                       "已识别 \(declared.count) 个 API 音色，已加入音色列表")
            return
        }
        let key = settings.apiKey
        guard !key.isEmpty else {
            completion([], "未配置 API Key，无法识别 API 音色")
            return
        }
        let urls = APIVoiceDiscovery.candidateURLs(
            baseURL: settings.apiBaseURL)
        guard !urls.isEmpty else {
            completion([], "接口地址无效，无法识别 API 音色")
            return
        }
        func attempt(_ index: Int) {
            guard index < urls.count, let url = URL(string: urls[index])
            else {
                completion([], "该 API 未提供音色列表接口，未识别到音色"
                           + "（不影响翻译；Edge/DeepSeek/系统音色可用）")
                return
            }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            URLSession.shared.dataTask(with: req) { data, response, _ in
                DispatchQueue.main.async {
                    let status = (response as? HTTPURLResponse)?
                        .statusCode ?? 0
                    let voices = (status == 200 && data != nil)
                        ? APIVoiceDiscovery.parse(data!) : []
                    if voices.isEmpty {
                        attempt(index + 1)
                    } else {
                        settings.discoveredAPIVoices = voices
                        completion(voices,
                                   "已识别 \(voices.count) 个 API 音色，"
                                   + "已加入音色列表")
                    }
                }
            }.resume()
        }
        attempt(0)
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

    /// 系统默认音色（p3k：不再分中英文选音色、不按口音过滤）：
    /// 中文用系统默认 zh-CN 音色，英文用系统默认 en 音色。
    private func voice(for language: String) -> AVSpeechSynthesisVoice? {
        let key = language.hasPrefix("zh") ? "zh-CN" : "en"
        if let cached = voiceCache[key] { return cached }
        let resolved = AVSpeechSynthesisVoice(language: key)
            ?? AVSpeechSynthesisVoice.speechVoices()
                .first { $0.language.hasPrefix(key) }
        if let v = resolved { voiceCache[key] = v }
        return resolved
    }

    /// 设置页试听（系统音色）：系统默认音色读一句样例，不记任何统计
    func previewSystemVoice() {
        let sample = "你好，这是系统音色试听。Hello, this is a system voice preview."
        let (id, shouldStart) = gate.begin(
            key: "preview|system|" + sample,
            estimatedSeconds: Double(sample.count) * 0.35)
        guard shouldStart else { return }
        let hadSystemUtterance = cancelPlayback()
        currentText = sample // 不设 pending，不计数
        scheduleStart(id: id, afterCancellingSystem: hadSystemUtterance) { [weak self] in
            self?.speakWithSystemVoice(sample, language: "zh-CN",
                                       voiceIdentifier: nil, gateID: id)
        }
    }

    /// 设置页试听（在线音色 Edge/DeepSeek/API）：不记任何统计；
    /// 失败回退系统语音试听并明示，不静默无声。
    func previewVoice(_ entry: VoiceCatalogEntry) {
        let settings = TranslateSettings.shared
        let plan = SpeechRouting.plan(
            entry: entry,
            hasDeepSeekKey: !settings.resolvedDeepSeekTTSKey.isEmpty,
            hasAPIKey: !settings.apiKey.isEmpty, textCount: 40)
        guard plan.engine != "system" else {
            previewSystemVoice(); return
        }
        let isZh = entry.locale?.hasPrefix("zh") == true
            || plan.engine == "deepseek"
        let sample = isZh
            ? "你好，这是音色试听。"
            : "Hello, this is a voice preview."
        let lang = isZh ? "zh" : "en"
        let voiceID = plan.engine == "edge"
            ? EdgeVoiceRouting.resolvedVoiceID(
                selectedVoiceID: entry.voiceID, lang: lang)
            : entry.voiceID
        let (id, shouldStart) = gate.begin(
            key: "preview|\(entry.id)|" + sample,
            estimatedSeconds: Double(sample.count) * 0.35 + 15)
        guard shouldStart else { return }
        let hadSystemUtterance = cancelPlayback()
        currentText = sample
        let gen = generation
        let failReason: SpeechFallbackReason =
            plan.engine == "edge" ? .edgePreviewFailed
            : plan.engine == "api" ? .apiPreviewFailed : .previewFailed
        scheduleStart(id: id, afterCancellingSystem: hadSystemUtterance) { [weak self] in
            guard let self else { return }
            self.fetchOnlineAudio(engine: plan.engine, text: sample,
                                  voiceID: voiceID, lang: lang) { [weak self] data in
                guard let self, self.generation == gen,
                      self.gate.isActive(id: id) else { return }
                if let data, self.playAudio(data) { return }
                self.surfaceFallback(failReason)
                self.speakWithSystemVoice(sample, language: isZh ? "zh-CN" : "en",
                                          voiceIdentifier: nil, gateID: id)
            }
        }
    }

    /// 朗读；trigger=manual（点喇叭）时点击即统计，auto 单独记 trigger=auto。
    /// kind 原文/译文独立。引擎按所选音色：Edge 美英中文真音色 /
    /// DeepSeek stella·tide / API 自动识别音色 / 系统。Edge 非官方
    /// 端点失败、无 Key、超长一律回退系统语音并明示实际来源，
    /// 回退不重复计数（计数只在入口记一次）。
    func speak(_ text: String, language: String,
               kind: PlaybackKind = .translation,
               trigger: String = "manual", entry: String = "unknown") {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let lang = language.hasPrefix("zh") ? "zh" : "en"
        // p2u 点击即重读：同文本再点也打断从头读，计数照记；
        // 防碎读靠 cancelPlayback 身份清理+250ms 取消屏障+pending 取消。
        let keyText = normalized.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .。!！?？;；,，"))
        let key = "\(lang)|\(keyText)"
        let settings = TranslateSettings.shared
        let voiceEntry = settings.selectedVoiceEntry
        // hasAPIKey 只看非机密标记做路由预判，真正合成时才读 Key；
        // 标记与实际不一致时合成失败回退系统并明示。
        let plan = SpeechRouting.plan(
            entry: voiceEntry,
            hasDeepSeekKey: settings.hasDeepSeekVoiceKey,
            hasAPIKey: settings.hasAPIKeyConfigured,
            textCount: normalized.count)
        let (id, shouldStart) = gate.begin(
            key: key,
            estimatedSeconds: Double(normalized.count) * 0.35
                + (plan.engine != "system" ? 15 : 2))
        if !shouldStart {
            if trigger == "manual" {
                DataLayer.shared.recordPlaybackClick(
                    text: normalized, kind: kind, trigger: trigger,
                    entry: entry, lang: lang)
            }
            return
        }
        let hadSystemUtterance = cancelPlayback()
        currentText = normalized
        if trigger == "manual" || trigger == "auto" {
            DataLayer.shared.recordPlaybackClick(
                text: normalized, kind: kind, trigger: trigger,
                entry: entry, lang: lang)
        }
        let voiceID = plan.engine == "edge"
            ? EdgeVoiceRouting.resolvedVoiceID(
                selectedVoiceID: voiceEntry.voiceID, lang: lang)
            : voiceEntry.voiceID
        let voiceName = plan.engine == "edge"
            ? EdgeVoiceRouting.displayName(voiceID: voiceID)
            : voiceEntry.baseTitle
        let gen = generation
        scheduleStart(id: id, afterCancellingSystem: hadSystemUtterance) { [weak self] in
            guard let self, self.gate.isActive(id: id) else { return }
            guard plan.engine != "system" else {
                self.speakWithSystemVoice(
                    normalized, language: language, voiceIdentifier: nil,
                    kind: kind, trigger: trigger, entry: entry, gateID: id,
                    fallbackReason: plan.upfrontFallback)
                return
            }
            self.pending = PendingPlayback(
                utterance: nil, text: normalized,
                kind: kind, gateID: id, trigger: trigger,
                entry: entry, lang: lang)
            let failReason: SpeechFallbackReason =
                plan.engine == "edge" ? .edgeRequestFailed
                : plan.engine == "api" ? .apiRequestFailed
                : .requestFailed
            self.fetchOnlineAudio(
                engine: plan.engine, text: normalized,
                voiceID: voiceID, lang: lang) { [weak self] data in
                guard let self, self.generation == gen,
                      self.gate.isActive(id: id) else { return }
                if let data, self.playAudio(data) {
                    self.pending?.startedAt = Date()
                    self.surfaceActual(engine: plan.engine,
                                       voiceName: voiceName)
                    return
                }
                // 失败重试一次再回退（偶发失败直接回退会与平时
                // 在线发音完全不同）；重试绕缓存。
                self.fetchOnlineAudio(
                    engine: plan.engine, text: normalized,
                    voiceID: voiceID, lang: lang,
                    allowCache: false) { [weak self] retryData in
                    guard let self, self.generation == gen,
                          self.gate.isActive(id: id) else { return }
                    if let retryData, self.playAudio(retryData) {
                        self.pending?.startedAt = Date()
                        self.surfaceActual(engine: plan.engine,
                                           voiceName: voiceName)
                        return
                    }
                    self.pending = nil
                    self.speakWithSystemVoice(
                        normalized, language: language,
                        voiceIdentifier: nil,
                        kind: kind, trigger: trigger, entry: entry,
                        gateID: id,
                        fallbackReason: retryData != nil
                            ? .playbackFailed : failReason)
                }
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
        edgeTask?.cancel(with: .goingAway, reason: nil)
        edgeTask = nil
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
        // 固定速率/音调/音量；音色用系统默认（中文 zh-CN / 英文 en）
        let canonical = language.hasPrefix("zh") ? "zh-CN" : "en"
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
    private func ttsCacheURL(key: String, ext: String = "wav") -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("无感翻译/TTSCache", isDirectory: true)
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(digest + "." + ext)
    }

    /// 音频数据像不像可播音频：WAV 看 RIFF 头，MP3 看 ID3 或帧同步。
    private func looksLikeAudio(_ data: Data, ext: String) -> Bool {
        guard data.count > 44 else { return false }
        if ext == "wav" { return data.prefix(4) == Data("RIFF".utf8) }
        if data.prefix(3) == Data("ID3".utf8) { return true }
        let b = [UInt8](data.prefix(2))
        return b.count == 2 && b[0] == 0xFF && (b[1] & 0xE0) == 0xE0
    }

    private func cachedAudio(cacheKey: String, ext: String) -> Data? {
        if let cached = memoryCached(cacheKey) { return cached }
        if let url = ttsCacheURL(key: cacheKey, ext: ext),
           let data = try? Data(contentsOf: url),
           looksLikeAudio(data, ext: ext) {
            cacheInMemory(cacheKey, data)
            return data
        }
        return nil
    }

    private func storeCachedAudio(cacheKey: String, ext: String,
                                  data: Data) {
        cacheInMemory(cacheKey, data)
        if let url = ttsCacheURL(key: cacheKey, ext: ext) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            pruneTTSCache()
        }
    }

    /// 在线合成统一入口（Edge/DeepSeek/API）：同文本同音色复用
    /// 缓存音频、发音一致。完成回调主线程；失败回调 nil 由调用方
    /// 回退系统并明示。
    private func fetchOnlineAudio(engine: String, text: String,
                                  voiceID: String, lang: String,
                                  allowCache: Bool = true,
                                  completion: @escaping (Data?) -> Void) {
        switch engine {
        case "edge":
            fetchEdgeAudio(text: text, voiceID: voiceID, lang: lang,
                           allowCache: allowCache, completion: completion)
        case "api":
            fetchAPIAudio(text: text, voiceID: voiceID, lang: lang,
                          allowCache: allowCache, completion: completion)
        default:
            fetchDeepSeekAudio(text: text, voiceID: voiceID, lang: lang,
                               allowCache: allowCache, completion: completion)
        }
    }

    /// Edge TTS（非官方 read-aloud WebSocket 端点）：en-US/en-GB/
    /// zh-CN 真音色，无需 Key。端点可能限流或变更，任何失败回调
    /// nil 由调用方回退系统语音并明示，不静默切换。
    private func fetchEdgeAudio(text: String, voiceID: String,
                                lang: String, allowCache: Bool,
                                completion: @escaping (Data?) -> Void) {
        let cacheKey = TTSCacheKey.make(
            engine: "edge", voiceID: voiceID, lang: lang, text: text)
        if allowCache, let cached = cachedAudio(cacheKey: cacheKey,
                                                ext: "mp3") {
            completion(cached); return
        }
        let gec = SHA256.hash(data: Data(EdgeTTSProtocol.secMsGECInput(
            unixSeconds: Int64(Date().timeIntervalSince1970)).utf8))
            .map { String(format: "%02X", $0) }.joined()
        let connID = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        guard let url = URL(string: EdgeTTSProtocol.wsBase
            + "?TrustedClientToken=" + EdgeTTSProtocol.trustedClientToken
            + "&Sec-MS-GEC=" + gec
            + "&Sec-MS-GEC-Version=1-" + EdgeTTSProtocol.chromiumVersion
            + "&ConnectionId=" + connID) else {
            completion(nil); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold",
                     forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                     + "AppleWebKit/537.36 (KHTML, like Gecko) "
                     + "Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let task = URLSession.shared.webSocketTask(with: req)
        edgeTask = task
        var finished = false
        var audio = Data()
        func finish(_ data: Data?) {
            DispatchQueue.main.async { [weak self] in
                guard !finished else { return }
                finished = true
                if self?.edgeTask === task { self?.edgeTask = nil }
                task.cancel(with: .goingAway, reason: nil)
                if let data, self?.looksLikeAudio(data, ext: "mp3") == true {
                    self?.storeCachedAudio(cacheKey: cacheKey,
                                           ext: "mp3", data: data)
                    completion(data)
                } else {
                    completion(nil)
                }
            }
        }
        // 超时兜底：非官方端点无响应不得挂住朗读
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            finish(nil)
        }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = fmt.string(from: Date())
        task.resume()
        task.send(.string(EdgeTTSProtocol.configMessage(timestamp: ts))) { error in
            if error != nil { finish(nil); return }
            let ssml = EdgeTTSProtocol.buildSSML(
                text: TTSSynthesisText.prepare(text, lang: lang),
                voiceID: voiceID)
            task.send(.string(EdgeTTSProtocol.ssmlMessage(
                requestID: UUID().uuidString
                    .replacingOccurrences(of: "-", with: ""),
                timestamp: ts, ssml: ssml))) { error in
                if error != nil { finish(nil) }
            }
        }
        func receive() {
            task.receive { result in
                switch result {
                case .failure:
                    finish(audio.isEmpty ? nil : audio)
                case .success(let message):
                    switch message {
                    case .data(let frame):
                        if let bytes = EdgeTTSProtocol.audioPayload(
                            frame: frame) {
                            audio.append(bytes)
                        }
                        receive()
                    case .string(let str):
                        if str.contains("Path:turn.end") {
                            finish(audio.isEmpty ? nil : audio)
                        } else {
                            receive()
                        }
                    @unknown default:
                        receive()
                    }
                }
            }
        }
        receive()
    }

    /// API 音色合成（OpenAI 兼容 POST {base}/audio/speech）：
    /// voice 为自动识别到的音色 id；失败回调 nil 回退系统明示。
    private func fetchAPIAudio(text: String, voiceID: String,
                               lang: String, allowCache: Bool,
                               completion: @escaping (Data?) -> Void) {
        let settings = TranslateSettings.shared
        let cacheKey = TTSCacheKey.make(
            engine: "api:" + settings.apiBaseURL, voiceID: voiceID,
            lang: lang, text: text)
        if allowCache, let cached = cachedAudio(cacheKey: cacheKey,
                                                ext: "mp3") {
            completion(cached); return
        }
        var base = settings.apiBaseURL
            .trimmingCharacters(in: .whitespaces)
        while base.hasSuffix("/") { base.removeLast() }
        let key = settings.apiKey
        guard !key.isEmpty, let url = URL(string: base + "/audio/speech")
        else { completion(nil); return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": "tts-1", "voice": voiceID,
            "input": TTSSynthesisText.prepare(text, lang: lang),
            "response_format": "mp3"]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        var task: URLSessionDataTask!
        task = URLSession.shared.dataTask(with: req) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                if self?.ttsTask === task { self?.ttsTask = nil }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200, let data,
                   self?.looksLikeAudio(data, ext: "mp3") == true {
                    self?.storeCachedAudio(cacheKey: cacheKey,
                                           ext: "mp3", data: data)
                    completion(data)
                } else {
                    completion(nil)
                }
            }
        }
        ttsTask = task
        task.resume()
    }

    private func fetchDeepSeekAudio(text: String, voiceID: String, lang: String,
                                    allowCache: Bool = true,
                                    retriedShort: Bool = false,
                                    completion: @escaping (Data?) -> Void) {
        let cacheKey = TTSCacheKey.make(
            engine: "deepseek", voiceID: voiceID, lang: lang, text: text)
        if allowCache, let cached = cachedAudio(cacheKey: cacheKey,
                                                ext: "wav") {
            completion(cached); return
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
        // p3l 短词补句末标点防尾音被吞（Success→succe）
        let body: [String: Any] = ["text": TTSSynthesisText.prepare(text, lang: lang),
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
                    // p3l 时长校验：明显过短判合成截断，不缓存坏音频；
                    // 首次过短自动重新合成一次，仍短则播但不缓存，
                    // 下次点击再合成，不长期复用截断音频。
                    let dur = WavDuration.seconds(data)
                    let minDur = TTSSynthesisText.minimumDuration(
                        text: text, lang: lang)
                    if let dur, dur < minDur {
                        if !retriedShort, let self {
                            self.fetchDeepSeekAudio(
                                text: text, voiceID: voiceID, lang: lang,
                                allowCache: false, retriedShort: true,
                                completion: completion)
                            return
                        }
                        completion(data)
                        return
                    }
                    // 合成成功即缓存：之后同文本同音色播同一份音频，
                    // 发音不再每次漂移，也不再重复计费/等待
                    self?.storeCachedAudio(cacheKey: cacheKey,
                                           ext: "wav", data: data)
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
        _ = voice(for: "en")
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
