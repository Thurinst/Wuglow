import AppKit
import UniformTypeIdentifiers
import ServiceManagement

/// 快捷键录制按钮：点一下进入录制，再按任意组合键即保存（Esc 取消）
private final class HotkeyRecordButton: DesignSystem.ProtoButton {
    var hotkeyAction: HotkeyAction = .selection
    private var monitor: Any?
    private var recording = false

    func configure(action: HotkeyAction) {
        hotkeyAction = action
        target = self
        self.action = #selector(startRecording)
        isBordered = false
        smallBtn = true
        font = .systemFont(ofSize: 13, weight: .semibold)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 140).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        updateTitle()
    }

    func updateTitle() {
        title = TranslateSettings.shared.hotkeyDescription(for: hotkeyAction)
    }

    @objc private func startRecording() {
        if recording { cancelRecording(); return }
        recording = true
        title = "按下快捷键…（Esc 取消）"
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            if event.keyCode == 53 { // Esc
                self.cancelRecording()
                return nil
            }
            // 纯修饰键（Cmd/Shift/Option/Ctrl/Fn）不算快捷键
            let ignored: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
            if ignored.contains(event.keyCode) { return nil }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            TranslateSettings.shared.setHotkey(event.keyCode, modifiers: mods, for: self.hotkeyAction)
            HotkeyManager.shared.reload()
            self.stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        updateTitle()
    }

    private func cancelRecording() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        updateTitle()
    }
}

/// 设置窗口：Apple HIG 风格，分四个标签页：通用 / 翻译服务 / 快捷键 / 关于
final class SettingsWindowController: NSWindowController, NSTextFieldDelegate {
    // MARK: 通用
    private let launchCheck = DesignSystem.ProtoSwitch()
    private let autoUpdateCheck = DesignSystem.ProtoSwitch()
    private let statusBarNameCheck = DesignSystem.ProtoSwitch()
    private let autoCheck = DesignSystem.ProtoSwitch()
    private let dragSelectCheck = DesignSystem.ProtoSwitch()
    private let doubleClickSelectCheck = DesignSystem.ProtoSwitch()
    private let popButtonCheck = DesignSystem.ProtoSwitch()
    private let recordHistoryCheck = DesignSystem.ProtoSwitch()
    private let clipboardWatchCheck = DesignSystem.ProtoSwitch()
    private let autoSpeakCheck = DesignSystem.ProtoSwitch()
    // 朗读音色：中英文分开选，第一项「系统默认」（identifier=nil），其余与 popup 顺序一一对应
    private let chineseVoicePopup = DesignSystem.ProtoPopUpButton()
    private let englishVoicePopup = DesignSystem.ProtoPopUpButton()
    // p2x 英文发音口音：美式 en-US（默认）/ 英式 en-GB
    private let englishAccentPopup = DesignSystem.ProtoPopUpButton()
    private var appliedAccent: EnglishAccent = .american
    private var chineseVoiceIDs: [String?] = [nil]
    private var englishVoiceIDs: [String?] = [nil]
    // 朗读引擎：系统语音 / DeepSeek 官方 TTS（stella 女声 / tide 男声）
    private let speechEnginePopup = DesignSystem.ProtoPopUpButton()
    private let deepSeekVoicePopup = DesignSystem.ProtoPopUpButton()
    private let deepSeekKeyField = NSSecureTextField(string: "")
    private let showOriginalCheck = DesignSystem.ProtoSwitch()
    private let popupExplainCheck = DesignSystem.ProtoSwitch()
    private let clipboardCheck = DesignSystem.ProtoSwitch()

    // MARK: 翻译服务
    private let enginePopup = DesignSystem.ProtoPopUpButton()
    private let googleCheck = DesignSystem.ProtoSwitch()
    private let deepLCheck = DesignSystem.ProtoSwitch()
    private let aiCheck = DesignSystem.ProtoSwitch()
    private let apiBaseField = NSTextField(string: "")
    private let apiKeyField = NSSecureTextField(string: "")
    private let modelField = NSTextField(string: "")
    private let deepLKeyField = NSSecureTextField(string: "")
    private let targetPopup = DesignSystem.ProtoPopUpButton()

    // MARK: 快捷键
    private var hotkeyButtons: [HotkeyRecordButton] = []
    // 本地记忆三开关：采集/检索真实生效；AI 辅助规划中，禁用不伪装
    private let showReviewSwitch = DesignSystem.ProtoSwitch()
    private var settingsCards: [(SettingsCategory, NSView)] = []
    private var pageTitleView: NSView?
    private var pageDescLabel: NSTextField?
    private var saveButtonRow: NSView?
    private(set) var currentCategory: SettingsCategory = .general
    private let memoryCollectSwitch = DesignSystem.ProtoSwitch()
    private let memoryRetrievalSwitch = DesignSystem.ProtoSwitch()
    private let aiAssistSwitch = DesignSystem.ProtoSwitch()
    private var rootView: NSView?
    // 钥匙串惰性读取（下一批）：打开/构建设置页不读机密，字段先空着；
    // 只有用户输入（dirty）或点「显示/编辑」异步读回后改动才保存，
    // 留空保持原 Key 不变，绝不因未读而把已存 Key 清掉。
    private var dirtySecrets: Set<String> = []
    private var loadedSecrets: [String: String] = [:]
    private let revealSecretsBtn = DesignSystem.protoButton(
        "显示/编辑已保存的 Key（需钥匙串授权）", small: true)
    private let secretStatusLabel = NSTextField(labelWithString: "")
    // 朗读动态行（§4.9）：没添加 DeepSeek Key 时整行不出现
    private var speechEngineRow: NSView?
    // p2z TTS 缓存失效入口 + 回退明示状态行
    private let ttsCacheLabel = DesignSystem.mutedTextLabel("")
    private let backupStatusLabel = DesignSystem.mutedTextLabel("")
    // 账户与云同步（阶段 E）：状态只读非机密标记，打开设置页不读钥匙串
    private let cloudClient = CloudSyncClient()
    private let cloudServerField = NSTextField(string: "")
    private let cloudEmailField = NSTextField(string: "")
    private let cloudPasswordField = NSSecureTextField(string: "")
    private let cloudSyncSwitch = DesignSystem.ProtoSwitch()
    private let cloudStatusLabel = DesignSystem.mutedTextLabel("")
    private var cloudBusy = false
    private let speechStatusLabel = DesignSystem.mutedTextLabel("")
    private var deepSeekVoiceRow: NSView?
    private var deepSeekHintLabel: NSTextField?
    /// 嵌入侧边栏壳时取内容视图（独立窗口仍可用）
    var embeddableContentView: NSView? { rootView }
    func refresh() { loadValues() }

    convenience init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 720),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "无感翻译 — 设置"
        win.center()
        self.init(window: win)
        buildUI()
        loadValues()
    }

    // MARK: UI 搭建

    private func sectionHeader(_ title: String) -> NSView {
        let label = DesignSystem.truncatingLabel(
            title, font: .systemFont(ofSize: 13, weight: .semibold))
        let divider = DesignSystem.DynamicColorView()
        divider.dynamicBackground = DesignSystem.protoBorder
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let stack = NSStackView(views: [label, divider])
        stack.orientation = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func hint(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11)
        l.textColor = DesignSystem.mutedText
        l.lineBreakMode = .byWordWrapping
        l.usesSingleLineMode = false
        l.cell?.wraps = true
        l.maximumNumberOfLines = 0
        // 宽度由 tab 内容区决定（钉满 stack），长说明自动换行不撑窗
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    /// 字段行：左标签、右控件固定右列顶对齐（与 set-row 同骨架），
    /// 控件宽度首选 340、窄窗可收缩，位置不跟标签长短跑
    private func row(_ title: String, _ rawView: NSView) -> NSView {
        let label = DesignSystem.truncatingLabel(
            title, font: .systemFont(ofSize: 13.5, weight: .semibold),
            color: DesignSystem.protoText)
        // p2z 输入框走原型圆角容器，不露系统 bezel 直角框
        let view = (rawView as? NSTextField).map {
            DesignSystem.fieldContainer($0) } ?? rawView
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        container.addSubview(view)
        let width = view.widthAnchor.constraint(equalToConstant: 340)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            label.trailingAnchor.constraint(
                lessThanOrEqualTo: view.leadingAnchor, constant: -14),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            width,
            container.heightAnchor.constraint(
                greaterThanOrEqualTo: view.heightAnchor),
            container.heightAnchor.constraint(
                greaterThanOrEqualTo: label.heightAnchor),
        ])
        return container
    }

    private func tabView(label: String, views: [NSView]) -> NSTabViewItem {
        // 每页内部滚动：内容再长也不撑爆窗口，任意缩放自适应（§4.12）
        let container = NSView()
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        DesignSystem.configureScrollView(scroll, bottomInset: 24)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = DesignSystem.FlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: doc.bottomAnchor, constant: -24),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            doc.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor),
        ])
        // 说明文字宽度钉满内容区；所有控件可压缩，长说明/长选项只能换行或收缩
        DesignSystem.preventIntrinsicStretch(stack)
        // 防竖向压缩：doc 按内容全高生长，滚到底底部说明不贴边被切
        stack.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        for view in views {
            view.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        }
        for view in views {
            // 原型卡片内行项目满宽左对齐；短内容也不靠左下漂移
            if view is NSTextField || view is NSStackView {
                view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        let item = NSTabViewItem(identifier: label)
        item.label = label
        item.view = container
        return item
    }

    private func cloudButtonGroup(
        _ items: [(String, Selector)]) -> NSStackView {
        let buttons = items.map { title, action in
            DesignSystem.protoButton(title, small: true, target: self,
                                     action: action)
        }
        for b in buttons {
            b.translatesAutoresizingMaskIntoConstraints = false
            b.setContentCompressionResistancePriority(
                .defaultLow, for: .horizontal)
        }
        let g = NSStackView(views: buttons)
        g.orientation = .horizontal
        g.alignment = .centerY
        g.spacing = 8
        g.translatesAutoresizingMaskIntoConstraints = false
        return g
    }

    /// 原型 .set-row（DesignSystem.setRow）：标题+说明左、控件固定右列
    /// 与标题顶对齐、分隔线；开关为原型绿色 ProtoSwitch
    private func setRow(_ title: String, _ desc: String,
                        _ control: NSView) -> NSView {
        DesignSystem.setRow(title, desc, control)
    }

    private func settingsCard(_ title: String, badge: String? = nil,
                              planned: Bool = false,
                              _ views: [NSView]) -> NSView {
        var head: [NSView] = [DesignSystem.cardTitle(title)]
        if let badge {
            head.append(DesignSystem.badge(badge, planned: planned))
        }
        let headRow = NSStackView(views: head)
        headRow.orientation = .horizontal
        headRow.alignment = .centerY
        headRow.spacing = 8
        headRow.translatesAutoresizingMaskIntoConstraints = false
        return DesignSystem.card(
            DesignSystem.cardStack(head: headRow, views: views))
    }

    /// 英文音色下拉按口音精确过滤（美式只列 en-US、英式只列 en-GB）；
    /// 切口音后原音色不属于新口音则回落「系统默认（该口音）」。
    private func refillEnglishVoicePopup(accent: EnglishAccent,
                                         selecting preferred: String?) {
        englishVoicePopup.removeAllItems()
        englishVoicePopup.addItem(
            withTitle: "系统默认（\(accent.displayName)）")
        var ids: [String?] = [nil]
        for voice in SpeechService.availableEnglishVoices(accent: accent) {
            englishVoicePopup.addItem(
                withTitle: SpeechService.voiceDisplayName(voice))
            ids.append(voice.identifier)
        }
        englishVoiceIDs = ids
        englishVoicePopup.target = self
        englishVoicePopup.action = #selector(saveAll)
        DesignSystem.flexibleWidth(englishVoicePopup, preferred: 300)
        englishVoicePopup.selectItem(
            at: ids.firstIndex(of: preferred) ?? 0)
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        for check in [launchCheck, autoUpdateCheck, statusBarNameCheck,
                      autoCheck, dragSelectCheck, doubleClickSelectCheck,
                      popButtonCheck, recordHistoryCheck, clipboardWatchCheck,
                      autoSpeakCheck, showOriginalCheck, popupExplainCheck,
                      clipboardCheck] {
            check.target = self
            check.action = #selector(saveAll)
        }
        cloudSyncSwitch.target = self
        cloudSyncSwitch.action = #selector(toggleCloudSync)
        cloudServerField.placeholderString =
            CloudSyncConfig.placeholderBaseURL
        cloudEmailField.placeholderString = "you@example.com"
        cloudPasswordField.placeholderString = "8–128 位"
        for f in [cloudServerField, cloudEmailField, cloudPasswordField] {
            DesignSystem.flexibleWidth(f, preferred: 340)
        }
        showReviewSwitch.target = self
        showReviewSwitch.action = #selector(toggleShowReview)
        memoryCollectSwitch.target = self
        memoryCollectSwitch.action = #selector(toggleMemoryCollect)
        memoryRetrievalSwitch.target = self
        memoryRetrievalSwitch.action = #selector(toggleMemoryRetrieval)
        aiAssistSwitch.isEnabled = false
        aiAssistSwitch.state = .off

        func fillVoicePopup(_ popup: DesignSystem.ProtoPopUpButton, prefix: String) -> [String?] {
            popup.removeAllItems()
            popup.addItem(withTitle: "系统默认")
            var ids: [String?] = [nil]
            for voice in SpeechService.availableVoices(languagePrefix: prefix) {
                popup.addItem(withTitle: SpeechService.voiceDisplayName(voice))
                ids.append(voice.identifier)
            }
            popup.target = self
            popup.action = #selector(saveAll)
            DesignSystem.flexibleWidth(popup, preferred: 300)
            return ids
        }
        chineseVoiceIDs = fillVoicePopup(chineseVoicePopup, prefix: "zh")
        englishAccentPopup.addItems(
            withTitles: EnglishAccent.allCases.map(\.displayName))
        englishAccentPopup.target = self
        englishAccentPopup.action = #selector(saveAll)
        DesignSystem.flexibleWidth(englishAccentPopup, preferred: 220)
        appliedAccent = TranslateSettings.shared.englishAccent
        refillEnglishVoicePopup(accent: appliedAccent,
                                selecting: TranslateSettings.shared.englishVoiceID)
        let chinesePreviewBtn = DesignSystem.protoButton(
            "试听", small: true, target: self,
            action: #selector(previewChineseVoice))
        let englishPreviewBtn = DesignSystem.protoButton(
            "试听", small: true, target: self,
            action: #selector(previewEnglishVoice))
        speechEnginePopup.addItems(
            withTitles: ["系统语音（离线免费）", "DeepSeek 语音（联网收费）"])
        speechEnginePopup.target = self
        speechEnginePopup.action = #selector(saveAll)
        DesignSystem.flexibleWidth(speechEnginePopup, preferred: 300)
        deepSeekVoicePopup.addItems(withTitles: ["stella（女声）", "tide（男声）"])
        deepSeekVoicePopup.target = self
        deepSeekVoicePopup.action = #selector(saveAll)
        DesignSystem.flexibleWidth(deepSeekVoicePopup, preferred: 300)
        let deepSeekPreviewBtn = DesignSystem.protoButton(
            "试听", small: true, target: self,
            action: #selector(previewDeepSeekVoice))
        DesignSystem.flexibleWidth(deepSeekKeyField, preferred: 300)
        // 原型朗读行：标题+说明左、控件组固定右列顶对齐
        func controlGroup(_ views: [NSView]) -> NSStackView {
            for v in views {
                v.translatesAutoresizingMaskIntoConstraints = false
                v.setContentCompressionResistancePriority(
                    .defaultLow, for: .horizontal)
            }
            let g = NSStackView(views: views)
            g.orientation = .horizontal
            g.alignment = .centerY
            g.spacing = 8
            g.translatesAutoresizingMaskIntoConstraints = false
            return g
        }
        speechEngineRow = setRow(
            "朗读引擎",
            "当前仅系统语音（离线免费）。添加 DeepSeek Key 后，这里才会出现 "
            + "DeepSeek（联网收费，失败自动回退系统语音）",
            controlGroup([speechEnginePopup]))
        deepSeekVoiceRow = setRow(
            "DeepSeek 音色",
            "已添加 DeepSeek Key 后才出现：stella 女声 / tide 男声，"
            + "中英文通用，联网收费。DeepSeek 接口没有美式/英式"
            + "（locale）参数，下方口音设置对它不生效；英文单词"
            + "为保证发音确定，始终用系统语音按所选口音朗读，"
            + "长句用 DeepSeek 时复用缓存音频、每次同一份。",
            controlGroup([deepSeekVoicePopup, deepSeekPreviewBtn]))
        deepSeekHintLabel = hint(
            "DeepSeek 语音为官方 TTS（stella 女声 / tide 男声，中英文共用），"
            + "联网按字符收费，朗读文本会发送给 DeepSeek。Key 可留空：AI 接口本身"
            + "是 DeepSeek 时自动复用 AI Key；单独填写则优先用这里的（存 Keychain）。"
            + "无 Key 或请求失败时自动回退系统语音。")

        // ---- 翻译服务控件 ----
        enginePopup.addItems(
            withTitles: TranslateEngine.allCases.map { $0.displayName })
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        for check in [googleCheck, deepLCheck, aiCheck] {
            check.target = self
            check.action = #selector(engineChanged)
        }
        DesignSystem.flexibleWidth(apiBaseField, preferred: 340)
        DesignSystem.flexibleWidth(apiKeyField, preferred: 340)
        DesignSystem.flexibleWidth(modelField, preferred: 200)
        DesignSystem.flexibleWidth(deepLKeyField, preferred: 340)
        for f in [apiKeyField, deepLKeyField, deepSeekKeyField] {
            f.delegate = self
        }
        revealSecretsBtn.target = self
        revealSecretsBtn.action = #selector(revealSecrets)
        secretStatusLabel.font = .systemFont(ofSize: 12)
        secretStatusLabel.textColor = DesignSystem.mutedText
        secretStatusLabel.lineBreakMode = .byWordWrapping
        secretStatusLabel.maximumNumberOfLines = 0
        secretStatusLabel.setContentCompressionResistancePriority(
            .defaultLow, for: .horizontal)
        targetPopup.addItems(withTitles: [
            "自动（识别源语言→中文，中文→英文）", "固定译成中文", "固定译成英文",
            "固定译成日文", "固定译成韩文", "固定译成法文", "固定译成德文",
            "固定译成西班牙文", "固定译成俄文"])
        targetPopup.target = self
        targetPopup.action = #selector(saveAll)

        // ---- 快捷键 ----
        var hotkeyViews: [NSView] = [
            hint("点一下按钮，再按你想要的组合键即可修改，立即生效。"
                 + "全局快捷键不需要辅助功能权限。")]
        for action in HotkeyAction.allCases {
            let button = HotkeyRecordButton()
            button.configure(action: action)
            hotkeyButtons.append(button)
            hotkeyViews.append(setRow(action.title, "", button))
        }

        // ---- 卡片分组：顺序按原型 demo（机主 2026-12-27 重发文件核对）----
        // 划词触发 / 翻译服务（API）/ 朗读 / 本地自动记忆 / 记忆三开关 /
        // AI 辅助记忆（独立区域，规划中）/ 记忆与隐私（其他）/ 快捷键。
        // 原型没有的真实功能（启动与行为等）保留在对应卡后段或末尾，
        // 不删功能、不伪装规划中。
        let aiAuthBtn = DesignSystem.protoButton(
            "查看首次授权说明", small: true, target: self,
            action: #selector(showAIPlannedInfo))
        let aiOrganizeBtn = DesignSystem.protoButton(
            "立即整理（规划中）", small: true, target: self,
            action: #selector(showAIPlannedInfo))
        aiOrganizeBtn.isEnabled = false
        let aiLogBtn = DesignSystem.protoButton(
            "查看整理记录", small: true, target: self,
            action: #selector(showAIPlannedInfo))
        aiLogBtn.isEnabled = false
        let aiRevokeBtn = DesignSystem.protoButton(
            "撤销授权", small: true, target: self,
            action: #selector(showAIPlannedInfo))
        aiRevokeBtn.isEnabled = false
        let manageExcludedBtn = DesignSystem.protoButton(
            "管理名单", small: true, target: self,
            action: #selector(manageExcludedApps))
        let deleteDataBtn = GuardedDeleteButton(title: "删除…")
        deleteDataBtn.onConfirm = { [weak self] in self?.deleteAllData() }
        let cards: [NSView] = [
            // 通用归一起：开机自启/自动更新/状态栏名称（p2q 机主：开关分类、
            // 开机启动不要沉底）
            settingsCard("通用", [
                setRow("开机自启", "", launchCheck),
                setRow("在状态栏显示名称",
                       "图标旁显示「无感翻译」；状态栏菜单里也可勾选，两处同步",
                       statusBarNameCheck),
            ]),
            settingsCard("划词触发 · 触发方式", [
                setRow("划词翻译总开关",
                       "关掉则拖拽和双击选中都不翻译", autoCheck),
                setRow("拖拽划词选中时翻译",
                       "两个触发方式分别开关；单击不读选区。关掉则拖拽选中不翻译",
                       dragSelectCheck),
                setRow("双击选中时翻译",
                       "双击/三击选词也出「译」图标；关掉则双击选中不翻译",
                       doubleClickSelectCheck),
                setRow("复制翻译（默认关）",
                       "开启后复制的文本会发送给当前翻译引擎。敏感 App "
                       + "排除名单内的 App 中复制不自动翻译；来源靠前台 App "
                       + "近似判断，快速切窗可能误判。",
                       clipboardWatchCheck),
                setRow("点击「译」图标才翻译",
                       "划词后只显示小「译」图标，点一下才翻译；关掉则划词自动弹翻译",
                       popButtonCheck),
            ]),
            settingsCard("划词触发 · 弹窗与历史", [
                setRow("记录划词历史",
                       "每次划词翻译都保存到历史记录", recordHistoryCheck),
                setRow("弹窗里同时显示原文", "", showOriginalCheck),
                setRow("弹窗里翻译+解释同时呈现",
                       "需配置 AI 引擎；打开后弹窗点「···」展开自动生成解释，"
                       + "关闭则展开后手动点「生成解释」。Google/DeepL 机翻不生成解释。",
                       popupExplainCheck),
                setRow("Cmd+C 兜底",
                       "辅助功能读不到时用 Cmd+C 兜底核对选区（推荐开）",
                       clipboardCheck),
                hint("划词翻译需要系统权限：系统设置 → 隐私与安全性 → "
                     + "辅助功能，添加「无感翻译」并允许。"),
            ]),
            settingsCard("翻译服务（API）", [
                row("DeepSeek Key：", deepSeekKeyField),
                hint("未添加 Key：下方朗读只显示系统语音，不出现 DeepSeek "
                     + "引擎与音色。规则：朗读引擎与音色按已添加的 API 动态"
                     + "出现。没添加的 API 不显示、不占位、不灰置；以后接入"
                     + "其他支持语音的 API，添加其 Key 后自动出现对应引擎与"
                     + "音色，无需改设置页结构。正式版以 Keychain 中是否存在"
                     + "该 API 的 Key（或 AI 接口地址为该服务商时复用 AI Key）为准。"),
                deepSeekHintLabel!,
                row("主翻译引擎：", enginePopup),
                hint("主引擎的结果显示在悬浮窗最上方；其他已填 Key 的引擎会并行"
                     + "查询，结果对照显示在下方。"),
                setRow("Google 免费机翻", "无需 Key", googleCheck),
                setRow("DeepL API", "", deepLCheck),
                row("DeepL Key：", deepLKeyField),
                hint("DeepL Free Key 以 :fx 结尾，自动走免费接口。"),
                setRow("AI 大模型", "OpenAI 兼容接口", aiCheck),
                row("AI 接口地址：", apiBaseField),
                hint("OpenAI: https://api.openai.com/v1  "
                     + "DeepSeek: https://api.deepseek.com/v1  "
                     + "通义: https://dashscope.aliyuncs.com/compatible-mode/v1"),
                row("AI API Key：", apiKeyField),
                row("AI 模型：", modelField),
                hint("如 gpt-4o-mini、deepseek-chat、qwen-plus。自动识别时不会"
                     + "中译中/英译英：原文与目标同语言会自动翻转方向。"),
                row("目标语言：", targetPopup),
                revealSecretsBtn,
                secretStatusLabel,
                hint("打开设置页不会读取钥匙串：Key 输入框留空表示保持原 Key "
                     + "不变，输入新值才替换；点上方按钮才会向钥匙串请求读取。"),
            ]),
            settingsCard("朗读", [
                speechEngineRow!,
                setRow("英文发音",
                       "默认美式（en-US），可改英式（en-GB）。路由规则："
                       + "英文单词与 2~3 词短语始终按此口音用系统语音"
                       + "（发音确定）；英文长句选 DeepSeek 时按口音转换"
                       + "英美拼写变体再合成并分口音缓存（官方无口音参数，"
                       + "区别弱于本地音色）。弹窗显示实际引擎与口音。",
                       controlGroup([englishAccentPopup])),
                setRow("系统音色（中文 / 英文）",
                       "中英文分开选，可试听；英文只列所选口音音色。"
                       + "更多音色在 系统设置 → 辅助功能 → 朗读内容 下载",
                       controlGroup([chineseVoicePopup, chinesePreviewBtn,
                                     englishVoicePopup, englishPreviewBtn])),
                deepSeekVoiceRow!,
                setRow("翻译完成后自动朗读译文",
                       "自动朗读单独统计，不冒充手动点击", autoSpeakCheck),
                setRow("DeepSeek 音频缓存",
                       "已合成音频会缓存复用、发音一致；若某段首次合成"
                       + "读错，清除后下次朗读重新合成（联网收费）。"
                       + "清除不影响历史、记忆与统计。",
                       DesignSystem.protoButton(
                           "清除缓存重新合成", small: true, danger: true,
                           target: self, action: #selector(clearTTSCache))),
                ttsCacheLabel,
                speechStatusLabel,
            ]),
            settingsCard("本地自动记忆", badge: "运行中 · 默认开", [
                DesignSystem.mutedTextLabel(
                    "基础记忆由本机代码按规则整理查询、朗读与纠错，离线可用、"
                    + "不依赖 AI、不联网、数据不离机。不开 AI 也有完整本地记忆；"
                    + "AI 辅助只是可选的整理增强。采集开关关闭时不再写入新行为，"
                    + "已有记忆保留。"),
            ]),
            settingsCard("记忆三开关（彼此独立）", [
                setRow("显示今日复习", "默认关。关：记忆页不展示复习区（记录照常）；开：显示英文词/短语复习。", showReviewSwitch),
                setRow("记忆采集",
                       "决定翻译/朗读/纠错行为是否写入本地记忆。关闭：不再记录"
                       + "新行为，已有记忆保留，翻译照常发送与返回"
                       + "（关采集 ≠ 不发送翻译请求）。",
                       memoryCollectSwitch),
                setRow("记忆检索与应用",
                       "决定已有记忆是否被检索并用于选义、提示与导出。关闭："
                       + "记忆仍保存在本地，但不参与翻译；导出 .md 只生成说明、"
                       + "不导出词条。",
                       memoryRetrievalSwitch),
                setRow("AI 辅助记忆",
                       "规划中 · 原型，尚未实现，默认关。开启须先看首次授权说明；"
                       + "关闭立即停止新的 AI 分析、不删除已有记忆。"
                       + "关 AI 辅助 ≠ 关 AI 翻译；关 AI 辅助 ≠ 关本地记忆。",
                       aiAssistSwitch),
                hint("采集开 · 检索与应用开 · AI 辅助关（默认组合）"),
                hint("• 采集开 + 检索开 + AI 关（默认）：本地自动记忆完整工作，"
                     + "离线可用，无数据因记忆离机。"),
                hint("• 采集开 + 检索开 + AI 开：本地照常；AI 按节奏整理并产出"
                     + "待确认建议，确认后才生效。（AI 辅助规划中）"),
                hint("• 采集关 + 检索开 + AI 关：只用已有记忆，不再学新东西。"),
                hint("• 采集开 + 检索关 + AI 关：继续记录但不应用，适合排查"
                     + "是不是记忆影响了译法。"),
                hint("• 采集关 + 检索关 + AI 开：AI 无新输入、只能整理已有存量，"
                     + "不会持续学习。（AI 辅助规划中）"),
            ]),
            settingsCard("AI 辅助记忆（独立区域）", badge: "规划中 · 原型",
                         planned: true, [
                setRow("模型状态",
                       "规划中，尚未实现。尚未配置 AI 模型：开启前请先在上方"
                       + "「翻译服务（API）」配置；未配置时基础（本地）记忆"
                       + "照常工作，不受影响。已关闭 · 默认关。",
                       aiAuthBtn),
                hint("未开启。首次开启会逐项说明模型服务商、发送数据、是否离机、"
                     + "费用、保存与生效、取消方式，确认后才开启。"),
                hint("整理节奏：累积足够新行为、空闲时、手动「立即整理」或"
                     + "纠错后达到阈值才整理，不会每次翻译都调用 AI。"),
                aiOrganizeBtn,
                DesignSystem.cardTitle("隐私与数据边界"),
                hint("最小数据：只发送整理所需的最小摘要（词条、计数、语境标签、"
                     + "已有译法）。不默认上传完整翻译历史、私人文本原文、"
                     + "敏感 App 内容或整个记忆库；敏感 App 排除名单内的内容"
                     + "不采集、不发送、不进入整理输入。凡数据离机，授权说明会"
                     + "写明去向服务商；本地自动记忆不离机。"),
                setRow("整理记录",
                       "每次整理的时间、触发方式、发送数据类别、结果或失败原因"
                       + "都可查看。（规划中）",
                       aiLogBtn),
                setRow("撤销 AI 授权",
                       "立即停止后续 AI 分析；不删除已有记忆与待确认建议；"
                       + "再次开启需重新走授权说明。单条建议可在记忆页拒绝/撤销。"
                       + "（规划中）",
                       aiRevokeBtn),
            ]),
            settingsCard("记忆与隐私（其他）", [
                setRow("敏感 App 排除名单",
                       "名单内 App 复制不触发、不发送、不写入任何持久化，"
                       + "也不进入 AI 整理输入",
                       manageExcludedBtn),
                setRow("删除数据",
                       "删词条 / 删历史 / 清空记忆。点击删除弹确认弹窗，确认才"
                       + "执行，级联并同步 .md。关闭任一开关都不等于删除。",
                       deleteDataBtn),
            ]),
            settingsCard("备份与恢复", [
                setRow("导出备份",
                       "记忆库、历史与收藏、设置打包为一个 ZIP（不含 API Key、"
                       + "TTS 缓存与系统权限）。文件含历史原文，请妥善保管。",
                       DesignSystem.protoButton(
                           "导出备份…", small: true, target: self,
                           action: #selector(exportBackup))),
                setRow("导入备份",
                       "先只读校验并预览，再选覆盖恢复 / 合并导入 / 选择性导入。"
                       + "导入前自动建回滚点，失败自动恢复导入前状态。",
                       DesignSystem.protoButton(
                           "导入备份…", small: true, target: self,
                           action: #selector(importBackup))),
                setRow("恢复到导入前状态",
                       "回滚点保留最近 3 个；恢复本身也会先存一份现状，可反悔。",
                       DesignSystem.protoButton(
                           "查看回滚点…", small: true, target: self,
                           action: #selector(showRollbackPoints))),
                backupStatusLabel,
            ]),
            settingsCard("账户与云同步", badge: "默认关 · 可选", [
                hint("可选功能：登录后可把设置与翻译历史同步到你的账户，"
                     + "多台 Mac 共用。不同步记忆库，不上传 API Key；"
                     + "离线或服务器不可用时本地翻译、历史与记忆完全不受影响。"
                     + "登录令牌只存本机钥匙串。"),
                row("服务器地址", cloudServerField),
                setRow("保存服务器地址",
                       "默认是占位地址，未改成真实服务器前不会发送任何数据。"
                       + "须为 https（本机联调可用 http://localhost）。",
                       DesignSystem.protoButton(
                           "保存地址", small: true, target: self,
                           action: #selector(saveCloudServer))),
                row("邮箱", cloudEmailField),
                row("密码", cloudPasswordField),
                setRow("登录 / 注册",
                       "新用户先注册（密码 8–128 位），验证邮件会发到邮箱；"
                       + "未验证可登录查看状态，但同步会被服务器拒绝，"
                       + "点验证链接后即可同步。",
                       cloudButtonGroup([
                           ("登录", #selector(cloudLogin)),
                           ("注册", #selector(cloudRegister)),
                       ])),
                setRow("邮箱验证",
                       "没收到验证邮件可重发（有频率限制）；验证后点"
                       + "「刷新状态」确认。",
                       cloudButtonGroup([
                           ("重发验证邮件", #selector(cloudResendVerify)),
                           ("刷新状态", #selector(cloudRefreshMe)),
                       ])),
                setRow("忘记密码",
                       "先发重置邮件，再凭邮件中的令牌设置新密码；"
                       + "重置后所有设备需重新登录。",
                       cloudButtonGroup([
                           ("发送重置邮件", #selector(cloudResetRequest)),
                           ("凭令牌重置…", #selector(cloudResetConfirm)),
                       ])),
                setRow("云同步",
                       "开启后点「立即同步」手动同步设置与历史（不自动后台"
                       + "同步）。同步不开启剪贴板监听等敏感开关。",
                       cloudSyncSwitch),
                setRow("手动同步",
                       "拉取并推送设置与历史；失败只报状态，本地数据不改动。",
                       DesignSystem.protoButton(
                           "立即同步", small: true, target: self,
                           action: #selector(cloudSyncNow))),
                setRow("登出",
                       "吊销本机登录令牌；本机历史、记忆与设置保留。",
                       DesignSystem.protoButton(
                           "登出", small: true, target: self,
                           action: #selector(cloudLogout))),
                setRow("删除账户",
                       "立即删除服务器上的账户、设置与历史（不可恢复）；"
                       + "本机数据保留。需二次确认。",
                       DesignSystem.protoButton(
                           "删除账户…", small: true, target: self,
                           action: #selector(cloudDeleteAccount))),
                cloudStatusLabel,
            ]),
            settingsCard("快捷键", hotkeyViews),
        ]

        // p3j 设置信息架构：分类拆到左导航子项，本页一次只看一类；
        // 设置入口（通用）只显示通用卡，不再有顶部分类条。
        let cardCategories: [SettingsCategory] = [
            .general, .selection, .selection, .translation, .speech,
            .memory, .memory, .memory, .memory, .data, .account, .hotkeys]
        settingsCards = Array(zip(cardCategories, cards))
        let saveBtn = DesignSystem.protoButton(
            "保存 Key 与服务设置", primary: true, target: self,
            action: #selector(saveAll))
        saveBtn.keyEquivalent = "\r"
        let saveSpacer = NSView()
        saveSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [saveSpacer, saveBtn])
        buttonRow.orientation = .horizontal
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let pageTitle = DesignSystem.pageHeader("通用", badge: "已实现")
        pageTitleView = pageTitle
        let pageDesc = DesignSystem.pageDescription("")
        pageDescLabel = pageDesc
        saveButtonRow = buttonRow

        // 整页内滚：内距 30，卡片满宽伸缩，长说明换行不贴边
        let stack = NSStackView(views: [pageTitle, pageDesc] + cards
                                + [buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.setCustomSpacing(4, after: pageTitle)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        DesignSystem.configureScrollView(scroll, bottomInset: 24)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = DesignSystem.FlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scroll)
        content.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: content.topAnchor),
            container.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 26),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 30),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -30),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: doc.bottomAnchor, constant: -24),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            doc.heightAnchor.constraint(
                greaterThanOrEqualTo: scroll.contentView.heightAnchor),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        DesignSystem.preventIntrinsicStretch(stack)
        rootView = container
        showCategory(currentCategory)
        refreshTTSCacheLabel()
        // p2z 回退明示：试听/朗读改用系统语音时状态行写明实际来源
        NotificationCenter.default.addObserver(
            forName: .speechDidUseEngine, object: nil, queue: .main
        ) { [weak self] note in
            if let msg = note.userInfo?["message"] as? String {
                self?.speechStatusLabel.stringValue = msg
            }
        }
    }

    private func refreshTTSCacheLabel() {
        let stats = SpeechService.shared.ttsCacheStats()
        ttsCacheLabel.stringValue = TTSCacheSummary.text(
            fileCount: stats.fileCount, totalBytes: stats.totalBytes)
    }

    @objc private func clearTTSCache() {
        let stats = SpeechService.shared.ttsCacheStats()
        guard stats.fileCount > 0 else {
            speechStatusLabel.stringValue = "暂无缓存音频，无需清除。"
            return
        }
        let alert = NSAlert()
        alert.messageText = "清除 DeepSeek 音频缓存？"
        alert.informativeText = "将删除已缓存的 \(stats.fileCount) 段音频。"
            + "下次朗读同文本会重新合成（联网收费），发音可能与之前不同。"
            + "历史、记忆与统计不受影响。"
        alert.addButton(withTitle: "清除缓存")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let removed = SpeechService.shared.clearTTSCache()
        refreshTTSCacheLabel()
        speechStatusLabel.stringValue =
            "已清除 \(removed) 段缓存音频，下次朗读将重新合成。"
    }

    /// AI 辅助记忆规划中：只说明，不伪装已实现、不发请求
    @objc private func showAIPlannedInfo() {
        let alert = NSAlert()
        alert.messageText = "AI 辅助记忆（规划中）"
        alert.informativeText = "尚未实现，默认关。本地自动记忆照常工作、"
            + "离线可用。开启前会逐项说明模型服务商、发送数据、是否离机、"
            + "费用、保存与生效、取消方式，确认后才开启。"
        alert.runModal()
    }

    /// 敏感 App 排除名单：查看当前名单并添加（真实写入，与记忆页同一名单）
    @objc private func manageExcludedApps() {
        let current = DataLayer.shared.memoryService?.settings.excludedApps
            .sorted() ?? []
        let alert = NSAlert()
        alert.messageText = "敏感 App 排除名单"
        alert.informativeText = current.isEmpty
            ? "当前名单为空。输入要排除的 App bundle id 后点「添加排除」："
              + "此后在该 App 中复制不自动翻译、不记录，并删除已记录的该 App 事件。"
            : "已排除：\(current.joined(separator: ", "))\n"
              + "输入新的 App bundle id 后点「添加排除」。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "如 com.example.app"
        let fieldBox = DesignSystem.fieldContainer(field)
        fieldBox.translatesAutoresizingMaskIntoConstraints = true
        fieldBox.frame = NSRect(x: 0, y: 0, width: 320, height: 30)
        alert.accessoryView = fieldBox
        alert.addButton(withTitle: "添加排除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let app = field.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            try? DataLayer.shared.memoryService?.addExcludedApp(app)
        }
    }

    /// 删除数据：原位按钮点击弹确认弹窗（GuardedDeleteButton），
    /// 确认后清空记忆并同步 .md；无锁、无连点解锁
    private func deleteAllData() {
        DispatchQueue.global(qos: .utility).async {
            try? DataLayer.shared.memoryService?.deleteAllMemory()
            _ = DataLayer.shared.exportMemoryMarkdown()
        }
    }


    // MARK: 账户与云同步（阶段 E）

    /// 状态行只用非机密标记刷新，不读钥匙串、不发请求
    private func refreshCloudStatus(_ extra: String? = nil) {
        cloudServerField.stringValue = cloudClient.baseURLString
        if cloudEmailField.stringValue.isEmpty {
            cloudEmailField.stringValue = cloudClient.email
        }
        cloudSyncSwitch.state = cloudClient.syncEnabled ? .on : .off
        var lines: [String] = []
        if !cloudClient.isConfigured {
            lines.append("服务器未配置（占位地址），云同步不可用，"
                         + "本地功能不受影响。")
        } else if cloudClient.isLoggedIn {
            lines.append("已登录：\(cloudClient.email)"
                + (cloudClient.emailVerified
                   ? "（邮箱已验证）"
                   : "（邮箱未验证：请点验证邮件中的链接，验证前不能同步）"))
            if let last = cloudClient.lastSyncAt {
                let fmt = DateFormatter()
                fmt.dateStyle = .medium
                fmt.timeStyle = .short
                lines.append("上次同步：\(fmt.string(from: last))")
            } else {
                lines.append("尚未同步过。")
            }
        } else {
            lines.append("未登录。云同步默认关，不影响本地使用。")
        }
        if let extra { lines.append(extra) }
        cloudStatusLabel.stringValue = lines.joined(separator: "\n")
    }

    private func cloudRun(_ busyText: String,
                          _ work: @escaping () async throws -> String) {
        guard !cloudBusy else { return }
        cloudBusy = true
        cloudStatusLabel.stringValue = busyText
        Task { @MainActor in
            defer { self.cloudBusy = false }
            do {
                let done = try await work()
                self.refreshCloudStatus(done)
            } catch let e as CloudSyncError {
                self.refreshCloudStatus(e.userMessage)
            } catch {
                self.refreshCloudStatus(
                    "云同步失败：\(error)。本地数据未改动。")
            }
        }
    }

    @objc private func saveCloudServer() {
        let raw = cloudServerField.stringValue
        if cloudClient.saveServerURL(raw) {
            refreshCloudStatus(cloudClient.isConfigured
                ? "服务器地址已保存。"
                : "已保存占位地址：未配置真实服务器前不会发送任何数据。")
        } else {
            refreshCloudStatus(CloudSyncError.invalidServerURL.userMessage)
        }
    }

    @objc private func toggleCloudSync() {
        let on = cloudSyncSwitch.state == .on
        cloudClient.setSyncEnabled(on)
        refreshCloudStatus(on
            ? (cloudClient.isLoggedIn
               ? "云同步已开启，点「立即同步」手动同步。"
               : "云同步已开启；登录并验证邮箱后才能同步。")
            : "云同步已关闭，本地照常使用。")
    }

    @objc private func cloudRegister() {
        let email = cloudEmailField.stringValue
        let password = cloudPasswordField.stringValue
        cloudRun("正在注册…") { [cloudClient] in
            let resp = try await cloudClient.register(
                email: email, password: password)
            // 未验证可登录：顺带登录拿到令牌，方便重发/刷新验证状态
            _ = try? await cloudClient.login(
                email: email, password: password)
            return resp.emailVerified
                ? "注册成功，邮箱已验证，可开启同步。"
                : "注册成功，验证邮件已发送到 \(resp.email)："
                  + "请点邮件中的链接完成验证，验证前不能同步；"
                  + "本地功能不受影响。"
        }
    }

    @objc private func cloudLogin() {
        let email = cloudEmailField.stringValue
        let password = cloudPasswordField.stringValue
        cloudRun("正在登录…") { [cloudClient] in
            let tokens = try await cloudClient.login(
                email: email, password: password)
            return tokens.emailVerified
                ? "登录成功，邮箱已验证。"
                : "登录成功，但邮箱未验证：请点验证邮件中的链接，"
                  + "或点「重发验证邮件」。验证前不能同步。"
        }
    }

    @objc private func cloudResendVerify() {
        cloudRun("正在重发验证邮件…") { [cloudClient] in
            try await cloudClient.resendVerification()
            return "验证邮件已重发，请查收（注意垃圾箱）。"
        }
    }

    @objc private func cloudRefreshMe() {
        cloudRun("正在刷新账户状态…") { [cloudClient] in
            let me = try await cloudClient.me()
            return me.emailVerified
                ? "邮箱已验证，可以同步。"
                : "邮箱仍未验证：请点验证邮件中的链接后再刷新。"
        }
    }

    @objc private func cloudResetRequest() {
        let email = cloudEmailField.stringValue
        cloudRun("正在发送重置邮件…") { [cloudClient] in
            try await cloudClient.requestPasswordReset(email: email)
            return "若该邮箱已注册，重置邮件已发送；"
                + "拿到令牌后点「凭令牌重置…」。"
        }
    }

    @objc private func cloudResetConfirm() {
        let alert = NSAlert()
        alert.messageText = "凭令牌重置密码"
        alert.informativeText = "填入重置邮件中的令牌与新密码（8–128 位）。"
            + "重置后所有设备需重新登录。"
        let tokenField = NSTextField(
            frame: NSRect(x: 0, y: 34, width: 320, height: 24))
        tokenField.placeholderString = "重置令牌"
        let newPasswordField = NSSecureTextField(
            frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        newPasswordField.placeholderString = "新密码（8–128 位）"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 64))
        box.addSubview(tokenField)
        box.addSubview(newPasswordField)
        alert.accessoryView = box
        alert.addButton(withTitle: "重置密码")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let token = tokenField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let newPassword = newPasswordField.stringValue
        cloudRun("正在重置密码…") { [cloudClient] in
            try await cloudClient.confirmPasswordReset(
                token: token, newPassword: newPassword)
            return "密码已重置，本机已登出，请用新密码重新登录。"
        }
    }

    @objc private func cloudSyncNow() {
        cloudRun("正在同步…") { [cloudClient] in
            let report = try await cloudClient.syncNow(
                localHistory: HistoryStore.shared.records) { merged in
                DispatchQueue.main.async {
                    HistoryStore.shared.applySyncedRecords(merged)
                }
            }
            return report.text
        }
    }

    @objc private func cloudLogout() {
        cloudRun("正在登出…") { [cloudClient] in
            await cloudClient.logout()
            return "已登出，本机历史、记忆与设置保留。"
        }
    }

    @objc private func cloudDeleteAccount() {
        let alert = NSAlert()
        alert.messageText = "删除云同步账户？"
        alert.informativeText = "将立即删除服务器上的账户、已同步设置与历史，"
            + "不可恢复。本机历史、记忆与设置保留。"
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let confirm = NSAlert()
        confirm.messageText = "再次确认删除账户"
        confirm.informativeText = "删除后该邮箱的云端数据全部清除，"
            + "且无法撤销。确定删除？"
        confirm.addButton(withTitle: "删除账户")
        confirm.addButton(withTitle: "取消")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        cloudRun("正在删除账户…") { [cloudClient] in
            try await cloudClient.deleteAccount()
            return "账户已删除，云同步已关闭；本机数据保留。"
        }
    }

    // MARK: 本地备份（阶段 C）

    private func backupService() -> BackupService? {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "2.3.0"
        return DataLayer.shared.makeBackupService(appVersion: version)
    }

    private func showBackupAlert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    @objc private func exportBackup() {
        guard DataLayer.shared.isReady, let service = backupService() else {
            showBackupAlert("数据层未就绪", "记忆库尚未就绪，暂不能导出备份。")
            return
        }
        let confirm = NSAlert()
        confirm.messageText = "导出备份？"
        confirm.informativeText = "将包含记忆库、历史与收藏、设置与 Markdown "
            + "摘要；不含 API Key（恢复后需重新填写）、TTS 缓存与系统权限。"
            + "备份文件含历史原文，请妥善保管。"
        confirm.addButton(withTitle: "选择保存位置…")
        confirm.addButton(withTitle: "取消")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue =
            "Wuglow-Backup-\(fmt.string(from: Date())).zip"
        panel.directoryURL = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backupStatusLabel.stringValue = "正在导出备份…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let report = try service.export(to: url.path)
                UserDefaults.standard.set(
                    Date(), forKey: "lastBackupExportAt")
                DispatchQueue.main.async {
                    self?.backupStatusLabel.stringValue = report.text
                    self?.showBackupAlert("导出完成", report.text)
                }
            } catch {
                DispatchQueue.main.async {
                    self?.backupStatusLabel.stringValue = "导出失败：\(error)"
                    self?.showBackupAlert("导出失败", "\(error)")
                }
            }
        }
    }

    @objc private func importBackup() {
        guard DataLayer.shared.isReady, let service = backupService() else {
            showBackupAlert("数据层未就绪", "记忆库尚未就绪，暂不能导入备份。")
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backupStatusLabel.stringValue = "正在校验备份（只读）…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let preview = try service.validate(zipPath: url.path)
                DispatchQueue.main.async {
                    self?.confirmImport(service: service, preview: preview)
                }
            } catch {
                DispatchQueue.main.async {
                    self?.backupStatusLabel.stringValue = "校验拒绝：\(error)"
                    self?.showBackupAlert(
                        "备份校验未通过，本机数据未改动", "\(error)")
                }
            }
        }
    }

    /// 预览 + 三模式：每类别独立选合并（默认）/覆盖/跳过；
    /// 全合并=模式 B，全覆盖=模式 A，混合=选择性（模式 C）。
    private func confirmImport(service: BackupService,
                               preview: BackupPreview) {
        backupStatusLabel.stringValue = "校验通过，等待确认导入模式。"
        let alert = NSAlert()
        alert.messageText = "导入备份预览"
        alert.informativeText = preview.summaryText()
            + "\n\n合并导入只追加、不删除本机已有内容（删除不传播）；"
            + "覆盖恢复回到备份时刻。导入前自动建回滚点。"
        func strategyPopup(enabled: Bool) -> NSPopUpButton {
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 150, height: 26))
            popup.addItems(withTitles: ["合并导入", "覆盖恢复", "保持不变"])
            popup.isEnabled = enabled
            if !enabled { popup.selectItem(at: 2) }
            return popup
        }
        let dbPopup = strategyPopup(enabled: preview.included[.database] == true)
        let histPopup = strategyPopup(enabled: preview.included[.history] == true)
        let setPopup = strategyPopup(enabled: preview.included[.settings] == true)
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "记忆库"), dbPopup],
            [NSTextField(labelWithString: "历史与收藏"), histPopup],
            [NSTextField(labelWithString: "设置"), setPopup],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 10
        grid.frame = NSRect(x: 0, y: 0, width: 320, height: 96)
        alert.accessoryView = grid
        alert.addButton(withTitle: "开始导入")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else {
            service.cleanupPreview(preview)
            backupStatusLabel.stringValue = "已取消导入，本机数据未改动。"
            return
        }
        func strategy(_ popup: NSPopUpButton) -> BackupStrategy {
            switch popup.indexOfSelectedItem {
            case 1: return .replace
            case 2: return .skip
            default: return .merge
            }
        }
        var plan = BackupPlan(database: strategy(dbPopup),
                              history: strategy(histPopup),
                              settings: strategy(setPopup))
        // clipboardWatch=true 覆盖导入二次确认
        if plan.settings == .replace,
           let data = try? Data(contentsOf: URL(fileURLWithPath:
                preview.stagingDirectory + "/settings/settings.json")),
           let dict = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any],
           ((dict["clipboardWatch"] as? [String: Any])?["value"] as? Bool)
                == true {
            let ask = NSAlert()
            ask.messageText = "备份中复制翻译为开启状态"
            ask.informativeText = "导入后复制的文本会自动发送给当前翻译引擎。"
                + "是否开启？选「不开启」其余数据照常导入，该项落为关。"
            ask.addButton(withTitle: "开启复制翻译")
            ask.addButton(withTitle: "不开启")
            plan.clipboardWatchConfirmed =
                ask.runModal() == .alertFirstButtonReturn
        }
        backupStatusLabel.stringValue = "正在导入（已建回滚点）…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var message: String
            var title: String
            do {
                let report = try service.performImport(
                    preview: preview, plan: plan)
                title = "导入完成"
                message = report.text
            } catch {
                title = "导入未完成"
                message = "\(error)"
            }
            service.cleanupPreview(preview)
            DataLayer.shared.reloadAfterBackupImport()
            DispatchQueue.main.async {
                HistoryStore.shared.reloadFromDisk()
                self?.loadValues()
                self?.applyLaunchAtLogin()
                self?.backupStatusLabel.stringValue = message
                self?.showBackupAlert(title, message)
            }
        }
    }

    @objc private func showRollbackPoints() {
        guard let service = backupService() else {
            showBackupAlert("数据层未就绪", "暂无回滚点。")
            return
        }
        let points = service.listRollbackPoints()
        guard !points.isEmpty else {
            showBackupAlert("暂无回滚点", "导入备份前会自动创建回滚点（保留最近 3 个）。")
            return
        }
        let alert = NSAlert()
        alert.messageText = "恢复到导入前状态"
        alert.informativeText = "选择回滚点恢复。恢复前会先把当前状态另存一份，"
            + "可再次恢复回来。"
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26))
        popup.addItems(withTitles: points.map {
            "\($0.createdAt)  \($0.reason)" })
        alert.accessoryView = popup
        alert.addButton(withTitle: "恢复所选回滚点")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let point = points[popup.indexOfSelectedItem]
        backupStatusLabel.stringValue = "正在恢复回滚点…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var title = "已恢复"
            var message: String
            do {
                message = try service.restoreRollbackPoint(point).text
            } catch {
                title = "恢复未完成"
                message = "\(error)"
            }
            DataLayer.shared.reloadAfterBackupImport()
            DispatchQueue.main.async {
                HistoryStore.shared.reloadFromDisk()
                self?.loadValues()
                self?.applyLaunchAtLogin()
                self?.backupStatusLabel.stringValue = message
                self?.showBackupAlert(title, message)
            }
        }
    }

    @objc private func toggleShowReview() {
        TranslateSettings.shared.showReview = showReviewSwitch.state == .on
        NotificationCenter.default.post(
            name: Notification.Name("wuglow.showReviewChanged"), object: nil)
    }
    @objc private func toggleMemoryCollect() {
        let on = memoryCollectSwitch.state == .on
        DispatchQueue.global(qos: .utility).async {
            try? DataLayer.shared.memoryService?.settings.setCollectEnabled(on)
        }
    }

    @objc private func toggleMemoryRetrieval() {
        let on = memoryRetrievalSwitch.state == .on
        DispatchQueue.global(qos: .utility).async {
            try? DataLayer.shared.memoryService?.settings.setRetrievalEnabled(on)
        }
    }

    /// 左导航切到某设置分类时调用：只显该类卡片，标题/说明随类变，
    /// 保存按钮只在翻译服务页出现（其余开关/下拉/快捷键立即生效）。
    func showCategory(_ cat: SettingsCategory) {
        currentCategory = cat
        for (c, view) in settingsCards { view.isHidden = c != cat }
        saveButtonRow?.isHidden = !cat.needsSaveButton
        if let pageTitleView,
           let title = pageTitleView.subviews.compactMap({ $0 as? NSTextField })
               .first(where: { $0.font?.pointSize == 24 }) {
            title.stringValue = cat.title
        }
        pageDescLabel?.stringValue = Self.categoryDescription(cat)
        window?.title = "无感翻译 — \(cat.title)"
    }
    private static func categoryDescription(_ cat: SettingsCategory) -> String {
        switch cat {
        case .general: return "开机自启与状态栏显示。其余设置在左导航「设置」分组下分开。"
        case .selection: return "划词触发方式、弹窗呈现与历史记录，改完立即生效。"
        case .translation: return "翻译引擎、Key、接口地址与目标语言；改完点右下按钮保存。"
        case .speech: return "朗读引擎、美式/英式发音与音色，改完立即生效。"
        case .memory: return "本地记忆开关与隐私边界，彼此独立，关采集不等于不发送。"
        case .data: return "完整备份导出、导入恢复与回滚点，不登录也能用。"
        case .account: return "可选的邮箱账户与云同步；未配置服务器不发送任何数据。"
        case .hotkeys: return "点一下按钮，再按组合键即可修改，立即生效。"
        }
    }
    // MARK: 读写

    private func loadValues() {
        let s = TranslateSettings.shared
        enginePopup.selectItem(at: TranslateEngine.allCases.firstIndex(of: s.engine) ?? 0)
        apiBaseField.stringValue = s.apiBaseURL
        updateSecretPlaceholders()
        modelField.stringValue = s.model
        targetPopup.selectItem(at: ["auto","zh-CN","en","ja","ko","fr","de","es","ru"].firstIndex(of: s.fixedTarget) ?? 0)
        launchCheck.state = s.launchAtLogin ? .on : .off
        autoUpdateCheck.state = s.autoCheckForUpdates ? .on : .off
        statusBarNameCheck.state = s.showStatusBarName ? .on : .off
        autoCheck.state = s.autoTranslateOnSelect ? .on : .off
        dragSelectCheck.state = s.dragSelectEnabled ? .on : .off
        doubleClickSelectCheck.state = s.doubleClickSelectEnabled ? .on : .off
        popButtonCheck.state = s.showPopButton ? .on : .off
        recordHistoryCheck.state = s.recordSelectionHistory ? .on : .off
        clipboardWatchCheck.state = s.clipboardWatch ? .on : .off
        autoSpeakCheck.state = s.autoSpeak ? .on : .off
        showOriginalCheck.state = s.showOriginal ? .on : .off
        popupExplainCheck.state = s.popupShowExplanation ? .on : .off
        clipboardCheck.state = (UserDefaults.standard.object(forKey: "clipboardFallback") as? Bool ?? true) ? .on : .off
        // 所选音色已卸载时下拉回落「系统默认」显示（偏好值保留，朗读时自动回退）
        chineseVoicePopup.selectItem(at: chineseVoiceIDs.firstIndex(of: s.chineseVoiceID) ?? 0)
        englishAccentPopup.selectItem(
            at: EnglishAccent.allCases.firstIndex(of: s.englishAccent) ?? 0)
        if appliedAccent != s.englishAccent {
            appliedAccent = s.englishAccent
            refillEnglishVoicePopup(accent: s.englishAccent,
                                    selecting: s.englishVoiceID)
        } else {
            englishVoicePopup.selectItem(at: englishVoiceIDs.firstIndex(of: s.englishVoiceID) ?? 0)
        }
        speechEnginePopup.selectItem(at: s.speechEngine == "deepseek" ? 1 : 0)
        deepSeekVoicePopup.selectItem(at: s.deepSeekVoice == "tide" ? 1 : 0)
        googleCheck.state = s.isEngineEnabled(.googleFree) ? .on : .off
        deepLCheck.state = s.isEngineEnabled(.deepL) ? .on : .off
        aiCheck.state = s.isEngineEnabled(.openAI) ? .on : .off
        for b in hotkeyButtons { b.updateTitle() }
        showReviewSwitch.state = TranslateSettings.shared.showReview ? .on : .off
        if let settings = DataLayer.shared.memoryService?.settings {
            memoryCollectSwitch.state = settings.collectEnabled ? .on : .off
            memoryRetrievalSwitch.state = settings.retrievalEnabled ? .on : .off
        }
        updateFieldVisibility()
        // p3i 本地口音有效性明示：已装音色数为 0 时英式不会有区别，须下载
        let usCount = SpeechService.availableEnglishVoices(accent: .american).count
        let gbCount = SpeechService.availableEnglishVoices(accent: .british).count
        speechStatusLabel.stringValue = "本地音色：美式 en-US 已装 \(usCount) 个 · 英式 en-GB 已装 \(gbCount) 个"
            + (gbCount == 0 ? "（英式未装音色，美英听不出区别：系统设置→辅助功能→朗读内容下载英式音色）" : "")
        refreshTTSCacheLabel()
        refreshCloudStatus()
        if let last = UserDefaults.standard.object(
                forKey: "lastBackupExportAt") as? Date {
            let fmt = DateFormatter()
            fmt.dateStyle = .medium
            fmt.timeStyle = .short
            backupStatusLabel.stringValue =
                "上次导出：\(fmt.string(from: last))"
        }
    }

    private func updateFieldVisibility() {
        apiBaseField.isEnabled = aiCheck.state == .on
        apiKeyField.isEnabled = aiCheck.state == .on
        modelField.isEnabled = aiCheck.state == .on
        deepLKeyField.isEnabled = deepLCheck.state == .on
        // §4.9 动态语音：没添加 DeepSeek Key（专用或 AI 复用）时，
        // 朗读引擎与 DeepSeek 音色整行不出现、不占位；
        // 添加后自动出现；移除正在用的 Key 自动回退系统语音。
        // 只看非机密已配置标记，不为显示状态读钥匙串
        let providers = SpeechEngineAvailability.availableProviders(
            resolvedDeepSeekKey: TranslateSettings.shared
                .hasDeepSeekTTSKeyConfigured ? "configured" : "")
        let hasDeepSeek = providers.contains(.deepseek)
        // 原型：朗读引擎行常驻（无 Key 时只有系统语音一项），
        // DeepSeek 音色行添加 Key 后才出现
        speechEngineRow?.isHidden = false
        deepSeekVoiceRow?.isHidden = !hasDeepSeek
        deepSeekHintLabel?.isHidden = false
        let titles = hasDeepSeek
            ? providers.map(\.displayName) : ["系统语音"]
        if speechEnginePopup.itemTitles != titles {
            let selected = TranslateSettings.shared.speechEngine
            speechEnginePopup.removeAllItems()
            speechEnginePopup.addItems(withTitles: titles)
            speechEnginePopup.selectItem(
                at: hasDeepSeek && selected == "deepseek" ? 1 : 0)
        }
        if !hasDeepSeek && TranslateSettings.shared.speechEngine == "deepseek" {
            TranslateSettings.shared.speechEngine = "system"
            speechEnginePopup.selectItem(at: 0)
        }
        let useDeepSeek = hasDeepSeek
            && speechEnginePopup.indexOfSelectedItem == 1
        chineseVoicePopup.isEnabled = !useDeepSeek
        // 英文单词走系统语音，DeepSeek 引擎下口音/英文音色仍生效
        englishVoicePopup.isEnabled = true
        englishAccentPopup.isEnabled = true
        deepSeekVoicePopup.isEnabled = useDeepSeek
        deepSeekKeyField.isEnabled = true
    }

    @objc private func engineChanged() { updateFieldVisibility(); saveAll() }

    @objc private func checkPermission() {
        let ok = SelectionMonitor.checkAccessibilityPermission()
        let alert = NSAlert()
        alert.messageText = ok ? "辅助功能权限已开启 ✓" : "请在 系统设置 → 隐私与安全性 → 辅助功能 里勾选本 App"
        alert.runModal()
    }

    @objc private func checkForUpdates() { AppUpdater.shared.checkForUpdates() }

    @objc private func previewChineseVoice() {
        saveAll()
        SpeechService.shared.previewVoice(identifier: TranslateSettings.shared.chineseVoiceID,
                                          language: "zh-CN")
    }

    @objc private func previewEnglishVoice() {
        saveAll()
        SpeechService.shared.previewVoice(identifier: TranslateSettings.shared.englishVoiceID,
                                          language: TranslateSettings.shared.englishAccent.locale)
    }

    @objc private func previewDeepSeekVoice() {
        saveAll()
        SpeechService.shared.previewDeepSeekVoice(TranslateSettings.shared.deepSeekVoice)
    }

    @objc private func saveAll() {
        let s = TranslateSettings.shared
        s.engine = TranslateEngine.allCases[enginePopup.indexOfSelectedItem]
        s.apiBaseURL = apiBaseField.stringValue.trimmingCharacters(in: .whitespaces)
        let apiKeyResult = saveSecretIfEdited(
            account: "apiKey", field: apiKeyField) { s.saveAPIKey($0) }
        s.model = modelField.stringValue.trimmingCharacters(in: .whitespaces)
        let deepLKeyResult = saveSecretIfEdited(
            account: "deepLKey", field: deepLKeyField) { s.saveDeepLKey($0) }
        let deepSeekKeyResult = saveSecretIfEdited(
            account: "deepSeekTTSKey", field: deepSeekKeyField) {
            s.saveDeepSeekTTSKey($0) }
        let results = [apiKeyResult, deepLKeyResult, deepSeekKeyResult]
        if results.contains(where: { $0 != .success }) {
            // 保存失败：不落明文、不回读钥匙串（避免再次弹窗），
            // 输入框保留用户刚输入的值，按失败类型如实提示
            let alert = NSAlert()
            alert.messageText = "API Key 保存失败"
            if results.contains(.readbackMismatchRollbackFailed) {
                alert.informativeText = "Keychain 回读验证失败且恢复原 Key 失败，原 Key 可能已被覆盖。请重新填写并保存。"
            } else if results.contains(.readFailed) {
                alert.informativeText = "无法读取 macOS Keychain 中原有 Key，已取消保存以免覆盖。请稍后重试。"
            } else if results.contains(.readbackMismatchRolledBack) {
                alert.informativeText = "Keychain 回读验证失败，新 Key 未保存，已恢复原有 Key。请稍后重试。"
            } else {
                alert.informativeText = "无法写入 macOS Keychain，新 Key 未保存，原有 Key 保持不变。请稍后重试。"
            }
            alert.runModal()
        }
        s.fixedTarget = ["auto","zh-CN","en","ja","ko","fr","de","es","ru"][min(max(targetPopup.indexOfSelectedItem,0),8)]
        s.launchAtLogin = launchCheck.state == .on
        s.autoCheckForUpdates = autoUpdateCheck.state == .on
        s.showStatusBarName = statusBarNameCheck.state == .on
        NotificationCenter.default.post(name: Notification.Name("showStatusBarNameChanged"), object: nil)
        s.autoTranslateOnSelect = autoCheck.state == .on
        s.dragSelectEnabled = dragSelectCheck.state == .on
        s.doubleClickSelectEnabled = doubleClickSelectCheck.state == .on
        s.showPopButton = popButtonCheck.state == .on
        s.recordSelectionHistory = recordHistoryCheck.state == .on
        s.clipboardWatch = clipboardWatchCheck.state == .on
        s.autoSpeak = autoSpeakCheck.state == .on
        let accentIdx = englishAccentPopup.indexOfSelectedItem
        if EnglishAccent.allCases.indices.contains(accentIdx) {
            s.englishAccent = EnglishAccent.allCases[accentIdx]
        }
        if appliedAccent != s.englishAccent {
            // 切口音：先按新口音重填英文音色（原音色不匹配回落系统默认），
            // 再读选中值，避免把旧口音音色存回去
            appliedAccent = s.englishAccent
            refillEnglishVoicePopup(accent: s.englishAccent,
                                    selecting: s.englishVoiceID)
        }
        let zhIdx = chineseVoicePopup.indexOfSelectedItem
        if chineseVoiceIDs.indices.contains(zhIdx) { s.chineseVoiceID = chineseVoiceIDs[zhIdx] }
        let enIdx = englishVoicePopup.indexOfSelectedItem
        if englishVoiceIDs.indices.contains(enIdx) { s.englishVoiceID = englishVoiceIDs[enIdx] }
        s.speechEngine = (speechEnginePopup.numberOfItems > 1
            && speechEnginePopup.indexOfSelectedItem == 1)
            ? "deepseek" : "system"
        s.deepSeekVoice = deepSeekVoicePopup.indexOfSelectedItem == 1 ? "tide" : "stella"
        s.showOriginal = showOriginalCheck.state == .on
        s.popupShowExplanation = popupExplainCheck.state == .on
        s.setEngineEnabled(googleCheck.state == .on, for: .googleFree)
        s.setEngineEnabled(deepLCheck.state == .on, for: .deepL)
        s.setEngineEnabled(aiCheck.state == .on, for: .openAI)
        UserDefaults.standard.set(clipboardCheck.state == .on, forKey: "clipboardFallback")
        updateFieldVisibility()
        applyLaunchAtLogin()
    }

    // MARK: 钥匙串惰性读取（下一批）

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === apiKeyField { dirtySecrets.insert("apiKey") }
        if field === deepLKeyField { dirtySecrets.insert("deepLKey") }
        if field === deepSeekKeyField { dirtySecrets.insert("deepSeekTTSKey") }
    }

    private func updateSecretPlaceholders() {
        let s = TranslateSettings.shared
        func ph(_ configured: Bool) -> String {
            configured ? "已配置（留空保持不变，输入新值替换）"
                       : "未配置，输入 Key"
        }
        apiKeyField.placeholderString = ph(s.hasAPIKeyConfigured)
        deepLKeyField.placeholderString = ph(s.hasDeepLKeyConfigured)
        deepSeekKeyField.placeholderString = ph(
            s.isSecretConfigured(account: "deepSeekTTSKey",
                                 legacyKey: "deepSeekTTSKey"))
        for f in [apiKeyField, deepLKeyField, deepSeekKeyField] {
            DesignSystem.stylePlaceholder(f)
        }
    }

    /// 只有用户输入过、或读回后改动过的字段才写钥匙串；
    /// 未读未改一律跳过，留空绝不清除已存 Key。
    private func saveSecretIfEdited(
        account: String, field: NSSecureTextField,
        save: (String) -> SecretMigration.SaveResult
    ) -> SecretMigration.SaveResult {
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        let edited = SecretEditLogic.shouldSave(
            dirty: dirtySecrets.contains(account),
            loadedValue: loadedSecrets[account], currentValue: value)
        guard edited else { return .success }
        let result = save(value)
        if result == .success {
            dirtySecrets.remove(account)
            loadedSecrets[account] = value
            updateSecretPlaceholders()
        }
        return result
    }

    /// 用户明确点击才异步读钥匙串；被拒/取消静默降级，不重试弹窗。
    @objc private func revealSecrets() {
        revealSecretsBtn.isEnabled = false
        secretStatusLabel.stringValue = "正在读取钥匙串…"
        TranslateSettings.shared.loadSecretsForEditing { [weak self] values, failed in
            guard let self else { return }
            self.revealSecretsBtn.isEnabled = true
            if failed {
                self.secretStatusLabel.stringValue =
                    "钥匙串读取被拒绝或已取消，已静默降级：设置页可正常使用，留空保持原 Key 不变；需要时再点一次，或在弹窗里输入登录钥匙串密码并点「始终允许」。"
                return
            }
            self.loadedSecrets = values
            self.apiKeyField.stringValue = values["apiKey"] ?? ""
            self.deepLKeyField.stringValue = values["deepLKey"] ?? ""
            self.deepSeekKeyField.stringValue = values["deepSeekTTSKey"] ?? ""
            self.dirtySecrets.removeAll()
            self.secretStatusLabel.stringValue =
                "已读回保存的 Key，可直接编辑；改动后点保存生效，清空并保存则删除该 Key。"
            self.updateSecretPlaceholders()
            self.updateFieldVisibility()
        }
    }

    /// 开机自启：macOS 13+ SMAppService；未签名/临时签名可能注册失败，失败只忽略
    private func applyLaunchAtLogin() {
        if #available(macOS 13, *) {
            do {
                if TranslateSettings.shared.launchAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // 忽略：通常是临时签名导致无法注册，不影响主功能
            }
        }
    }
}
