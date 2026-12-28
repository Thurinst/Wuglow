import AppKit
import AVFoundation

/// 真实划词弹窗（方案 B 第一批 p2s + 方案 A 展开 p2y + p2z 收尾，2026-12-28）。
/// Demo: wuglow-identity-memory-soul-prototype.html MD5 33ad1c9ab283e0128df8db5a0eff3355
/// 默认态：340 宽（窄屏收缩）、padding 16×18、圆角 14、--card 实色+1px --border、
/// 关闭钮绝对定位右上 10/12 22 圆、原文 19 粗、译文 14.5/1.6、操作行 .btn.small
/// （🔊原文/🔊译文/⧉复制/☆/···，☆ 留操作行、··· 在末尾）。
/// 展开态（p2y）：点 ··· 同卡向下生长、宽 340 不变，分隔线下依次
/// 解释（置顶钮右置）/纠正译法输入+保存/继续提问/多引擎对照（点行切换主译文），
/// 再点 ··· 收起。解释/追问/置顶/纠正/对照全部复用既有逻辑与服务。
/// 深浅色切换即时刷新（p2y）：外观变化通知 + 容器 viewDidChangeEffectiveAppearance
/// 双路触发 refreshAppearance，重绘动态色与关闭钮底，不需重开弹窗。
/// P0 不变：Esc 全局+本地关闭、未置顶点外关闭、置顶 Esc 仍关、
/// 不 makeKey 抢焦点（仅点击输入框时 panel 自身成 key，不激活本 App）、
/// 连续触发 show() 全量重置不叠窗、边缘避让与限高滚动保留。
final class PopupWindow: NSPanel {
    private let originalLabel = NSTextField(labelWithString: "")
    private let resultLabel = NSTextField(labelWithString: "")
    /// 音标/词性行（本地词典，缺失隐藏不留空白）
    private let lexiconLabel = NSTextField(labelWithString: "")
    /// 底部小灰字：平时显示引擎名，出错/操作反馈时显示对应文案
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    var currentTranslation = ""
    /// 当前原文（朗读原文用；就算原文行隐藏了也能读）
    private var currentOriginal = ""
    /// 当前引擎名（复制反馈消失后恢复显示它）
    private var currentEngineName = ""
    /// 译文行当前展示文本（外观刷新时按新外观重设 attributed 颜色）
    private var currentDisplayText = ""
    private var pinned = false
    private var expanded = false
    private var hasResult = false
    /// 多引擎对照数据：主结果之外的引擎译文（含「为什么这样译」说明行）
    private var alternates: [(title: String, text: String)] = []
    private var selectedAlternateTitle: String?
    private let alternatesStack = NSStackView()
    private let alternatesTitle = NSTextField(labelWithString: "多引擎对照")
    private var pinButton: NSButton!
    private var copyButton: NSButton!
    private var favoriteButton: NSButton!
    private var expandButton: NSButton!
    private var closeButton: NSButton!
    private let pinMarker = NSTextField(labelWithString: "📌")
    /// Demo 弹窗宽：所有尺寸入口共用，禁止 show/resize 再改回 380
    static let demoWidth: CGFloat = 340
    private let contentStack = NSStackView()
    private let bodyStack = NSStackView()
    private let bodyScroll = NSScrollView()
    private var bodyHeightConstraint: NSLayoutConstraint?
    private let expandStack = NSStackView()
    private let expandScroll = NSScrollView()
    private var expandHeightConstraint: NSLayoutConstraint?
    /// Esc 监听（全局+本地常驻）：弹窗不抢焦点时按键去别的 App 靠全局；
    /// 点过弹窗按钮后本 App 激活、全局监听收不到，靠本地。两者都只在可见时动作。
    private var escMonitor: Any?
    private var escLocalMonitor: Any?
    private var clickMonitor: Any?
    private var clickLocalMonitor: Any?
    private var themeObserver: NSObjectProtocol?
    private var fallbackObserver: NSObjectProtocol?
    /// p2z 回退明示行：默认隐藏，DeepSeek 回退系统语音时在操作行下显示
    private let fallbackLabel = NSTextField(labelWithString: "")
    // 展开区：解释 / 纠正 / 继续提问
    private let explanationLabel = NSTextField(labelWithString: "")
    private let explanationTitle = NSTextField(labelWithString: "解释")
    private let correctionTitle = NSTextField(labelWithString: "纠正译法")
    private let correctionField = NSTextField(string: "")
    private var correctionSaveButton: NSButton!
    private var explanationGenerateButton: NSButton!
    private var correctionSaving = false
    private let followUpTitle = NSTextField(labelWithString: "继续提问")
    private let followUpField = NSTextField(string: "")
    private var followUpSendButton: NSButton!
    private let followUpAnswerLabel = NSTextField(labelWithString: "")
    private var currentExplanation = ""
    private var explainLoading = false
    private var explanationError = ""
    private var explainTask: Task<Void, Never>?
    private var followUpTask: Task<Void, Never>?
    private var followUpSending = false
    private var regenerateButton: NSButton!
    private var generation = 0

    /// 非激活 panel 允许自身成 key（点纠正/追问输入框可打字），
    /// 但不激活本 App、不抢用户当前 App 的前台地位（P0）。
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 340, height: 150),
                   styleMask: [.nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // Demo .pop：--card 实色 + 1px --border + 圆角 14（非毛玻璃）
        let container = DesignSystem.DynamicColorView()
        container.wantsLayer = true
        container.layer?.cornerRadius = DesignSystem.cardRadius
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = DesignSystem.hairlineWidth
        container.dynamicBackground = DesignSystem.cardBackground
        container.dynamicBorder = DesignSystem.protoBorder
        container.autoresizingMask = [.width, .height]
        contentView = container
        let effect = container

        func makeLabel(_ label: NSTextField, font: NSFont, color: NSColor) {
            label.font = font
            label.textColor = color
            label.lineBreakMode = .byWordWrapping
            label.usesSingleLineMode = false
            label.cell?.wraps = true
            // Demo 内容宽 = 340 - 左右 padding 18×2
            label.preferredMaxLayoutWidth = Self.demoWidth - 36
            label.maximumNumberOfLines = 0
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.isSelectable = true
            label.isEditable = false
            label.backgroundColor = .clear
            label.isBordered = false
            label.translatesAutoresizingMaskIntoConstraints = false
        }
        makeLabel(originalLabel, font: .systemFont(ofSize: 19, weight: .bold), color: DesignSystem.protoText)
        makeLabel(resultLabel, font: .systemFont(ofSize: 14.5), color: DesignSystem.protoText)
        makeLabel(lexiconLabel, font: .systemFont(ofSize: 13), color: DesignSystem.mutedText)
        lexiconLabel.isHidden = true
        makeLabel(explanationLabel, font: .systemFont(ofSize: 13), color: DesignSystem.protoText)
        makeLabel(followUpAnswerLabel, font: .systemFont(ofSize: 13), color: DesignSystem.protoText)
        followUpAnswerLabel.isHidden = true
        for title in [explanationTitle, correctionTitle, followUpTitle, alternatesTitle] {
            title.font = .systemFont(ofSize: 12.5, weight: .semibold)
            title.textColor = DesignSystem.mutedText
            title.translatesAutoresizingMaskIntoConstraints = false
        }
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = DesignSystem.faintText
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.usesSingleLineMode = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.isSelectable = false
        statusLabel.isEditable = false
        statusLabel.backgroundColor = .clear
        statusLabel.isBordered = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.isDisplayedWhenStopped = false

        // Demo 操作行 + p2y 展开入口：🔊 原文 / 🔊 译文 / ⧉ 复制 / ☆ / ···
        let speakOrigButton = DesignSystem.protoButton("🔊 原文", small: true, target: self, action: #selector(speakOriginal))
        let speakButton = DesignSystem.protoButton("🔊 译文", small: true, target: self, action: #selector(speakTranslation))
        copyButton = DesignSystem.protoButton("⧉ 复制", small: true, target: self, action: #selector(copyTranslation))
        favoriteButton = DesignSystem.protoButton("☆", small: true, target: self, action: #selector(toggleFavorite))
        favoriteButton.toolTip = "收藏"
        expandButton = DesignSystem.protoButton("···", small: true, target: self, action: #selector(toggleExpanded))
        expandButton.toolTip = "展开"
        expandButton.isEnabled = false // 有译文后才可展开；加载/失败不出现展开区
        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actionSpacer.translatesAutoresizingMaskIntoConstraints = false
        let actions = NSStackView(views: [speakOrigButton, speakButton, copyButton,
                                           favoriteButton, expandButton,
                                           actionSpacer, spinner])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false

        // 长原文/译文在弹窗内部滚动，窗口宽固定、高度封顶，不冲出屏幕
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 8
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        [originalLabel, lexiconLabel, resultLabel].forEach { bodyStack.addArrangedSubview($0) }
        let bodyDoc = DesignSystem.FlippedDocumentView()
        bodyDoc.translatesAutoresizingMaskIntoConstraints = false
        bodyDoc.addSubview(bodyStack)
        bodyScroll.documentView = bodyDoc
        DesignSystem.configureScrollView(bodyScroll, bottomInset: 12)
        bodyScroll.borderType = .noBorder
        bodyScroll.drawsBackground = false
        bodyScroll.translatesAutoresizingMaskIntoConstraints = false
        bodyHeightConstraint = bodyScroll.heightAnchor.constraint(equalToConstant: 80)
        bodyHeightConstraint?.isActive = true
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: bodyDoc.topAnchor),
            bodyStack.leadingAnchor.constraint(equalTo: bodyDoc.leadingAnchor),
            bodyStack.trailingAnchor.constraint(equalTo: bodyDoc.trailingAnchor),
            bodyStack.bottomAnchor.constraint(equalTo: bodyDoc.bottomAnchor),
            originalLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor, constant: -34), // 右上关闭钮占位
            lexiconLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            resultLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
        ])

        // MARK: p2y 展开区（同卡向下，340 不变，限高滚动）
        let divider = DesignSystem.DynamicColorView()
        divider.dynamicBackground = DesignSystem.protoBorder
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        // 解释标题行：标题左、置顶钮右置
        pinButton = DesignSystem.protoButton("📌 置顶", small: true, target: self, action: #selector(togglePin))
        pinButton.toolTip = "置顶（点别处不消失，Esc 仍可关闭）"
        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerSpacer.translatesAutoresizingMaskIntoConstraints = false
        let explanationHeader = NSStackView(views: [explanationTitle, headerSpacer, pinButton])
        explanationHeader.orientation = .horizontal
        explanationHeader.alignment = .centerY
        explanationHeader.spacing = 8
        explanationHeader.translatesAutoresizingMaskIntoConstraints = false

        // 纠正译法：当前译法输入框 + 保存（写 corrections/glossary，同 TeachUI 逻辑）
        styleInput(correctionField, placeholder: "正确的译法")
        correctionField.target = self
        correctionField.action = #selector(saveCorrection)
        correctionSaveButton = DesignSystem.protoButton("保存", small: true, target: self, action: #selector(saveCorrection))
        let correctionRow = NSStackView(views: [
            DesignSystem.fieldContainer(correctionField, height: 28),
            correctionSaveButton])
        correctionRow.orientation = .horizontal
        correctionRow.alignment = .centerY
        correctionRow.spacing = 8
        correctionRow.translatesAutoresizingMaskIntoConstraints = false

        // 继续提问：输入框 + 发送，回答区在框下
        styleInput(followUpField, placeholder: "继续提问")
        followUpField.target = self
        followUpField.action = #selector(sendFollowUp)
        followUpSendButton = DesignSystem.protoButton("发送", small: true, target: self, action: #selector(sendFollowUp))
        let followUpRow = NSStackView(views: [
            DesignSystem.fieldContainer(followUpField, height: 28),
            followUpSendButton])
        followUpRow.orientation = .horizontal
        followUpRow.alignment = .centerY
        followUpRow.spacing = 8
        followUpRow.translatesAutoresizingMaskIntoConstraints = false
        let followUpSection = NSStackView(views: [followUpTitle, followUpRow, followUpAnswerLabel])
        followUpSection.orientation = .vertical
        followUpSection.alignment = .leading
        followUpSection.spacing = 8
        followUpSection.translatesAutoresizingMaskIntoConstraints = false

        // 多引擎对照：每行引擎名 + 译文，点行切换主译文
        alternatesStack.orientation = .vertical
        alternatesStack.alignment = .leading
        alternatesStack.spacing = 6
        alternatesStack.translatesAutoresizingMaskIntoConstraints = false
        let alternatesSection = NSStackView(views: [alternatesTitle, alternatesStack])
        alternatesSection.orientation = .vertical
        alternatesSection.alignment = .leading
        alternatesSection.spacing = 8
        alternatesSection.translatesAutoresizingMaskIntoConstraints = false
        alternatesSection.identifier = NSUserInterfaceItemIdentifier("popupAlternatesSection")

        explanationGenerateButton = DesignSystem.protoButton(
            "生成解释", small: true, target: self,
            action: #selector(generateExplanation))
        explanationGenerateButton.isHidden = true
        regenerateButton = DesignSystem.protoButton(
            "重新生成读音", small: true, target: self,
            action: #selector(regeneratePronunciation))
        regenerateButton.toolTip = "DeepSeek 长句/中文读音读错时单条重新合成，成功才替换旧音频"
        expandStack.orientation = .vertical
        expandStack.alignment = .leading
        expandStack.spacing = 10
        expandStack.translatesAutoresizingMaskIntoConstraints = false
        [divider, explanationHeader, explanationLabel, explanationGenerateButton,
         regenerateButton,
         correctionTitle, correctionRow, followUpSection, alternatesSection,
         statusLabel]
            .forEach { expandStack.addArrangedSubview($0) }
        expandStack.setCustomSpacing(12, after: divider)
        let expandDoc = DesignSystem.FlippedDocumentView()
        expandDoc.translatesAutoresizingMaskIntoConstraints = false
        expandDoc.addSubview(expandStack)
        expandScroll.documentView = expandDoc
        DesignSystem.configureScrollView(expandScroll, bottomInset: 4)
        expandScroll.borderType = .noBorder
        expandScroll.drawsBackground = false
        expandScroll.translatesAutoresizingMaskIntoConstraints = false
        expandScroll.isHidden = true
        expandHeightConstraint = expandScroll.heightAnchor.constraint(equalToConstant: 0)
        expandHeightConstraint?.isActive = true
        NSLayoutConstraint.activate([
            expandStack.topAnchor.constraint(equalTo: expandDoc.topAnchor),
            expandStack.leadingAnchor.constraint(equalTo: expandDoc.leadingAnchor),
            expandStack.trailingAnchor.constraint(equalTo: expandDoc.trailingAnchor),
            expandStack.bottomAnchor.constraint(equalTo: expandDoc.bottomAnchor),
            divider.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
            explanationHeader.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
            explanationLabel.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
            correctionTitle.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
            correctionRow.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
            followUpSection.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
            followUpRow.widthAnchor.constraint(equalTo: followUpSection.widthAnchor),
            followUpAnswerLabel.widthAnchor.constraint(equalTo: followUpSection.widthAnchor),
            alternatesSection.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
            alternatesStack.widthAnchor.constraint(equalTo: alternatesSection.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: expandStack.widthAnchor),
        ])

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 8
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        fallbackLabel.font = .systemFont(ofSize: 11.5)
        fallbackLabel.textColor = DesignSystem.protoAmber
        fallbackLabel.lineBreakMode = .byWordWrapping
        fallbackLabel.usesSingleLineMode = false
        fallbackLabel.cell?.wraps = true
        fallbackLabel.maximumNumberOfLines = 0
        fallbackLabel.preferredMaxLayoutWidth = Self.demoWidth - 36
        fallbackLabel.isHidden = true
        fallbackLabel.translatesAutoresizingMaskIntoConstraints = false
        [bodyScroll, actions, fallbackLabel, expandScroll]
            .forEach { contentStack.addArrangedSubview($0) }
        contentStack.setCustomSpacing(8, after: bodyScroll)
        contentStack.setCustomSpacing(12, after: actions)
        effect.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 16),
            contentStack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            contentStack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            contentStack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -16),
            bodyScroll.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            actions.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            expandScroll.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            fallbackLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
        ])
        // Demo .pop .x：绝对定位右上 top10/right12，22 圆 card2 底；
        // 置顶标记在关闭钮左侧，收起态也能看出已置顶
        closeButton = trafficCloseButton()
        container.addSubview(closeButton)
        pinMarker.font = .systemFont(ofSize: 11)
        pinMarker.isHidden = true
        pinMarker.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(pinMarker)
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            closeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            pinMarker.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            pinMarker.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
        ])

        // p2y 深浅即时刷新双路：容器外观变化回调 + 系统主题切换通知。
        // panel 非 key/应用非前台时前者未必触发，后者兜底；两者都只重绘不重开。
        container.onAppearanceChange = { [weak self] in self?.refreshAppearance() }
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main) { [weak self] _ in
            // 通知可能早于 effectiveAppearance 更新，下一轮再刷
            DispatchQueue.main.async { self?.refreshAppearance() }
        }

        fallbackObserver = NotificationCenter.default.addObserver(
            forName: .speechDidUseEngine, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.isVisible,
                  let msg = note.userInfo?["message"] as? String else { return }
            self.fallbackLabel.stringValue = msg
            self.fallbackLabel.isHidden = false
            self.resizeToContent()
        }

        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.isVisible, event.keyCode == 53 else { return }
            self.dismissByEsc()
        }
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.isVisible, event.keyCode == 53 else { return event }
            self.dismissByEsc()
            return nil // 吞掉 Esc，不让它再触发其他取消动作
        }
        // 未置顶默认点外关闭；置顶后点别处不消失
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, self.isVisible,
                  PopupLogic.shouldDismissOnOutsideClick(pinned: self.pinned),
                  !self.frame.contains(NSEvent.mouseLocation) else { return }
            self.hide()
        }
        clickLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self, self.isVisible, event.window !== self,
                  PopupLogic.shouldDismissOnOutsideClick(pinned: self.pinned) else { return event }
            self.hide()
            return event
        }
    }

    deinit {
        if let themeObserver {
            DistributedNotificationCenter.default().removeObserver(themeObserver)
        }
        if let fallbackObserver {
            NotificationCenter.default.removeObserver(fallbackObserver)
        }
    }

    /// 展开区输入框：p2z 原型圆角容器（fieldContainer）内嵌，
    /// 不再系统 roundedBezel；placeholder 色由容器包装时定版
    private func styleInput(_ field: NSTextField, placeholder: String) {
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 13)
        field.isEditable = true
        field.isSelectable = true
    }

    /// Demo 关闭钮：22 圆、card2 底、muted ✕。
    /// layer 底色是外观快照，refreshAppearance() 按当前外观重解析（p2y）。
    private func trafficCloseButton() -> NSButton {
        let raw = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭") ?? NSImage()
        let img = raw.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)) ?? raw
        let b = DesignSystem.PressablePlainButton(image: img, target: self, action: #selector(closePopup))
        b.isBordered = false
        b.toolTip = "关闭（Esc）"
        b.wantsLayer = true
        b.layer?.backgroundColor = DesignSystem.card2Background.cgColor
        b.layer?.cornerRadius = 11
        b.contentTintColor = DesignSystem.mutedText
        b.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            b.widthAnchor.constraint(equalToConstant: 22),
            b.heightAnchor.constraint(equalToConstant: 22),
        ])
        return b
    }

    // MARK: p2y 深浅色即时刷新

    /// 外观变化后原地重绘：动态色视图（卡底/边框/分隔线/对照行）靠
    /// viewDidChangeEffectiveAppearance 自刷，这里补 layer 快照（关闭钮底）
    /// 与 attributed/字段颜色，并递归标脏全部子视图。不重开、不改尺寸/位置。
    func refreshAppearance() {
        guard let contentView else { return }
        contentView.effectiveAppearance.performAsCurrentDrawingAppearance {
            closeButton?.layer?.backgroundColor = DesignSystem.card2Background.cgColor
            closeButton?.contentTintColor = DesignSystem.mutedText
            originalLabel.textColor = DesignSystem.protoText
            lexiconLabel.textColor = DesignSystem.mutedText
            explanationLabel.textColor = DesignSystem.protoText
            followUpAnswerLabel.textColor = DesignSystem.protoText
            for title in [explanationTitle, correctionTitle, followUpTitle, alternatesTitle] {
                title.textColor = DesignSystem.mutedText
            }
            statusLabel.textColor = DesignSystem.faintText
            fallbackLabel.textColor = DesignSystem.protoAmber
            pinMarker.textColor = DesignSystem.protoText
            spinner.appearance = contentView.effectiveAppearance
            invalidateShadow()
            for field in [correctionField, followUpField] {
                field.textColor = DesignSystem.protoText
                if let placeholder = field.placeholderString {
                    field.placeholderAttributedString = NSAttributedString(
                        string: placeholder,
                        attributes: [.font: NSFont.systemFont(ofSize: 13),
                                     .foregroundColor: DesignSystem.mutedText])
                }
            }
            if !currentDisplayText.isEmpty { setResultText(currentDisplayText) }
            markNeedsDisplay(contentView)
            contentView.displayIfNeeded()
        }
    }

    private func markNeedsDisplay(_ view: NSView) {
        view.needsDisplay = true
        view.subviews.forEach { markNeedsDisplay($0) }
    }

    // MARK: p2y 展开/收起

    @objc private func toggleExpanded() {
        guard PopupLogic.canExpand(hasResult: hasResult) else { return }
        expanded.toggle()
        if expanded {
            correctionField.stringValue = currentTranslation
            fetchExplanationIfNeeded()
        }
        refreshExpandVisibility()
        resizeToContent()
    }

    private func refreshExpandVisibility() {
        let sections = PopupLogic.expandSections(
            expanded: expanded, hasResult: hasResult,
            hasAlternates: !alternates.isEmpty)
        expandScroll.isHidden = !expanded
        expandButton.toolTip = expanded ? "收起" : "展开"
        let hasAI = TranslateSettings.shared.hasAPIKeyConfigured
        if !currentExplanation.isEmpty {
            explanationLabel.stringValue = currentExplanation
        } else if !explanationError.isEmpty {
            explanationLabel.stringValue = explanationError
        } else if explainLoading {
            explanationLabel.stringValue = "正在生成解释…"
        } else if !hasAI {
            explanationLabel.stringValue =
                "未配置 AI 引擎，解释不可用。在设置里添加 API Key 后，展开即可生成。"
        } else if !TranslateSettings.shared.popupShowExplanation {
            explanationLabel.stringValue =
                "解释未自动生成（设置「弹窗里翻译+解释同时呈现」可打开自动生成）。"
        } else {
            explanationLabel.stringValue = "展开后生成解释…"
        }
        explanationGenerateButton.title =
            explanationError.isEmpty ? "生成解释" : "重试解释"
        explanationGenerateButton.isHidden = !(
            expanded && hasAI && currentExplanation.isEmpty
            && !explainLoading
            && (!explanationError.isEmpty
                || !TranslateSettings.shared.popupShowExplanation))
        correctionField.isEnabled = hasResult && !correctionSaving
        correctionSaveButton.isEnabled = hasResult && !correctionSaving
        followUpField.isEnabled = hasAI && !followUpSending
        followUpSendButton.isEnabled = hasAI && !followUpSending
        followUpSendButton.title = followUpSending ? "发送中…" : "发送"
        followUpField.placeholderString = hasAI ? "继续提问" : "未配置 AI 引擎，继续提问不可用"
        DesignSystem.stylePlaceholder(followUpField)
        followUpAnswerLabel.isHidden = followUpAnswerLabel.stringValue.isEmpty
        if let section = expandStack.arrangedSubviews.first(where: {
            $0.identifier?.rawValue == "popupAlternatesSection"
        }) {
            section.isHidden = !sections.contains(.alternates)
        }
        alternatesTitle.stringValue = alternates.contains {
            PopupLogic.isSwitchableAlternate(title: $0.title)
        } ? "多引擎对照" : "为什么这样译"
        pinButton.title = pinned ? "📌 已置顶" : "📌 置顶"
        pinButton.toolTip = pinned
            ? "已置顶（点别处不消失，Esc 仍可关闭）"
            : "置顶（点别处不消失，Esc 仍可关闭）"
        pinMarker.isHidden = !pinned
    }

    @objc private func generateExplanation() {
        fetchExplanationIfNeeded(force: true)
        resizeToContent()
    }

    private func fetchExplanationIfNeeded(force: Bool = false) {
        // 仅 AI 引擎生成，无 AI 显示说明不硬凑。设置开=展开自动生成；
        // 设置关=展开区点「生成解释」手动生成（force），不改设置本身。
        // 只读非机密「已配置」标记判断入口，不为显示读钥匙串。
        guard expanded, hasResult,
              force || TranslateSettings.shared.popupShowExplanation,
              TranslateSettings.shared.hasAPIKeyConfigured,
              !currentOriginal.isEmpty, !currentTranslation.isEmpty,
              currentExplanation.isEmpty, !explainLoading else { return }
        let gen = generation
        let orig = currentOriginal, trans = currentTranslation
        explainLoading = true
        explanationError = ""
        refreshExpandVisibility()
        if isVisible { resizeToContent() }
        explainTask?.cancel()
        explainTask = Task { [weak self] in
            do {
                let text = try await TranslationService.shared.explain(
                    original: orig, translation: trans)
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.explainLoading = false
                    self.currentExplanation = text
                    self.refreshExpandVisibility()
                    if self.isVisible { self.resizeToContent() }
                }
            } catch {
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.explainLoading = false
                    // 主动取消（关窗/Esc/新划词）不显示生成失败
                    if !PopupLogic.isCancellation(error) {
                        self.explanationError =
                            "解释生成失败：\(error.localizedDescription)"
                    }
                    self.refreshExpandVisibility()
                    if self.isVisible { self.resizeToContent() }
                }
            }
        }
    }

    @objc private func sendFollowUp() {
        let q = followUpField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !currentOriginal.isEmpty, !followUpSending else { return }
        guard TranslateSettings.shared.hasAPIKeyConfigured else {
            followUpAnswerLabel.stringValue = "未配置 AI 引擎，继续提问不可用。"
            refreshExpandVisibility()
            resizeToContent()
            return
        }
        // 发送中保留输入、禁止重复提交；成功才清空，失败可改后重发
        followUpSending = true
        let gen = generation
        let orig = currentOriginal, trans = currentTranslation, expl = currentExplanation
        followUpAnswerLabel.stringValue = "正在回答…"
        refreshExpandVisibility()
        resizeToContent()
        followUpTask?.cancel()
        followUpTask = Task { [weak self] in
            do {
                let ans = try await TranslationService.shared.askFollowUp(
                    original: orig, translation: trans, explanation: expl, question: q)
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.followUpSending = false
                    self.followUpField.stringValue = ""
                    self.currentExplanation = (expl.isEmpty ? "" : expl + "\n\n")
                        + "问：\(q)\n答：\(ans)"
                    self.followUpAnswerLabel.stringValue = "问：\(q)\n答：\(ans)"
                    self.refreshExpandVisibility()
                    if self.isVisible { self.resizeToContent() }
                }
            } catch {
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.followUpSending = false
                    if PopupLogic.isCancellation(error) {
                        self.followUpAnswerLabel.stringValue = ""
                    } else {
                        self.followUpAnswerLabel.stringValue =
                            "追问失败：\(error.localizedDescription)（输入已保留，可重试）"
                    }
                    self.refreshExpandVisibility()
                    if self.isVisible { self.resizeToContent() }
                }
            }
        }
    }

    /// 纠正保存：同 TeachUI 逻辑（corrections+glossary，用户指定记忆），
    /// 只是入口从 alert 改为展开区内联输入框，领域用当前领域。
    @objc private func saveCorrection() {
        let correct = correctionField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasResult, !currentOriginal.isEmpty, !correct.isEmpty,
              !correctionSaving else { return }
        if correct == currentTranslation {
            statusLabel.stringValue = "已是当前译法"
            return
        }
        let gen = generation
        let orig = currentOriginal, wrong = currentTranslation
        correctionSaving = true
        refreshExpandVisibility()
        DataLayer.shared.teachCorrection(
            original: orig, wrong: wrong, correct: correct,
            domain: DataLayer.shared.currentDomainName) { [weak self] ok in
            guard let self, self.generation == gen,
                  self.currentOriginal == orig else { return }
            self.correctionSaving = false
            if ok {
                self.invalidateExplanation()
                self.currentTranslation = correct
                self.setResultText(correct)
                self.correctionField.stringValue = correct
                self.selectedAlternateTitle = nil
                self.rebuildAlternateRows()
                self.refreshFavoriteButton()
                self.statusLabel.stringValue = "已记住这个译法 ✓"
            } else {
                self.statusLabel.stringValue = "保存失败，请重试"
            }
            self.refreshExpandVisibility()
            if self.isVisible { self.resizeToContent() }
        }
    }

    /// 切换译文/纠正后旧解释失效，避免解释对应旧译文
    private func invalidateExplanation() {
        explainTask?.cancel(); explainTask = nil
        explainLoading = false
        currentExplanation = ""
        explanationError = ""
    }

    @objc private func regeneratePronunciation() {
        // 重新生成当前译文读音（DeepSeek 长句/中文）；结果明示到状态行
        guard !currentTranslation.isEmpty else { return }
        let target = TranslationService.shared.targetLanguage(for: currentOriginal)
        regenerateButton.isEnabled = false
        statusLabel.stringValue = "正在重新生成读音…"
        SpeechService.shared.regenerateAudio(
            text: currentTranslation,
            language: target == "en" ? "en-US" : "zh-CN") { [weak self] _, msg in
            self?.regenerateButton.isEnabled = true
            self?.statusLabel.stringValue = msg
            self?.fallbackLabel.stringValue = msg
            self?.fallbackLabel.isHidden = false
            if self?.isVisible == true { self?.resizeToContent() }
        }
    }

    @objc private func copyTranslation() {
        guard !currentTranslation.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(currentTranslation, forType: .string)
        copyButton.title = "✓ 已复制"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.copyButton.title = "⧉ 复制"
        }
    }
    @objc private func toggleFavorite() {
        guard !currentOriginal.isEmpty, !currentTranslation.isEmpty else { return }
        if HistoryStore.shared.records.first(where: { $0.source == currentOriginal }) == nil {
            let detected = TranslationService.shared.detectLanguage(of: currentOriginal)
            HistoryStore.shared.add(source: currentOriginal, translation: currentTranslation,
                engine: currentEngineName, sourceLang: detected,
                targetLang: TranslationService.shared.targetLanguage(for: currentOriginal))
        }
        guard let record = HistoryStore.shared.records.first(where: { $0.source == currentOriginal }) else { return }
        HistoryStore.shared.toggleFavorite(id: record.id)
        refreshFavoriteButton()
    }
    private func refreshFavoriteButton() {
        let fav = HistoryStore.shared.records.first { $0.source == currentOriginal }?.favorite ?? false
        favoriteButton.title = fav ? "★" : "☆"
        favoriteButton.toolTip = fav ? "取消收藏" : "收藏"
    }
    @objc private func speakOriginal() {
        guard !currentOriginal.isEmpty else { return }
        let detected = TranslationService.shared.detectLanguage(of: currentOriginal)
        SpeechService.shared.speak(currentOriginal, language: detected == "zh" ? "zh-CN" : "en-US", kind: .original, trigger: "manual", entry: "popup")
    }
    @objc private func speakTranslation() {
        guard !currentTranslation.isEmpty else { return }
        // 译文语言按实际翻译方向（自动翻转后与固定目标可能不同）
        let target = TranslationService.shared.targetLanguage(for: currentOriginal)
        SpeechService.shared.speak(currentTranslation, language: target == "en" ? "en-US" : "zh-CN", kind: .translation, trigger: "manual", entry: "popup")
    }
    @objc private func togglePin() {
        pinned.toggle()
        statusLabel.stringValue = pinned ? "已置顶" : currentEngineName
        refreshExpandVisibility()
    }
    /// 关闭/隐藏/Esc 统一取消解释/追问异步任务（主动取消不报错）
    private func cancelExpandTasks() {
        generation += 1
        explainTask?.cancel(); explainTask = nil
        followUpTask?.cancel(); followUpTask = nil
        explainLoading = false
        followUpSending = false
    }
    @objc private func closePopup() {
        cancelExpandTasks(); SpeechService.shared.stop(); orderOut(nil)
    }

    /// Esc 关闭：停朗读并关弹窗（截图会话有自己的 Esc 监听，互不影响）
    private func dismissByEsc() {
        cancelExpandTasks(); SpeechService.shared.stop(); orderOut(nil)
    }

    /// 对外隐藏：右键出菜单、切换 App 等场景调用
    func hide() { cancelExpandTasks(); orderOut(nil) }
    /// 右键菜单等外部场景：置顶时不消失（紧急取消仍走 hide 强关）
    func hideIfNotPinned() { if !pinned { hide() } }
    var isPinned: Bool { pinned }

    override func cancelOperation(_ sender: Any?) { dismissByEsc() }

    /// Demo 340，窄屏按 max-width: calc(100% - 40px) 收缩
    static func popupWidth() -> CGFloat {
        let visible = NSScreen.main?.visibleFrame.width ?? demoWidth
        return min(demoWidth, max(260, visible - 40))
    }

    func show(original: String, near mouse: NSPoint) {
        generation += 1
        explainTask?.cancel(); followUpTask?.cancel()
        explainLoading = false
        explanationError = ""
        correctionSaving = false
        currentExplanation = ""
        followUpField.stringValue = ""
        followUpAnswerLabel.stringValue = ""
        correctionField.stringValue = ""
        currentTranslation = ""
        fallbackLabel.stringValue = ""
        fallbackLabel.isHidden = true
        currentOriginal = original
        hasResult = false
        expanded = false
        pinned = false // 置顶仅当前弹窗，新划词自动重置
        followUpSending = false
        alternates = []
        selectedAlternateTitle = nil
        rebuildAlternateRows()
        expandButton.isEnabled = false
        originalLabel.stringValue = TranslateSettings.shared.showOriginal ? original : ""
        originalLabel.isHidden = !TranslateSettings.shared.showOriginal
        if let line = LexiconService.shared.displayLine(for: original) {
            lexiconLabel.stringValue = line
            lexiconLabel.isHidden = false
        } else {
            lexiconLabel.stringValue = ""
            lexiconLabel.isHidden = true
        }
        setResultText("正在翻译…")
        currentEngineName = TranslateSettings.shared.engine.displayName
        statusLabel.stringValue = currentEngineName
        spinner.startAnimation(nil)
        copyButton.title = "⧉ 复制"
        refreshFavoriteButton()
        refreshExpandVisibility()
        refreshAppearance()

        var frame = self.frame
        frame.size.width = Self.popupWidth()
        frame.size.height = 150
        var origin = NSPoint(x: mouse.x + 12, y: mouse.y - frame.height - 8)
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            if origin.x + frame.width > visible.maxX { origin.x = mouse.x - frame.width - 12 }
            if origin.y < visible.minY { origin.y = mouse.y + 12 }
        }
        alphaValue = 0
        setFrame(NSRect(origin: origin, size: frame.size), display: true)
        orderFrontRegardless()
        // 不 makeKey 抢键盘焦点（P0-2026-001）：nonactivatingPanel 只展示，
        // Esc 由全局监听关窗，用户当前 App 的键盘输入不受影响
        animator().alphaValue = 1
    }

    /// 按内容调高：正文区封顶 360（展开时 180 给展开区让位），
    /// 展开区限高滚动，窗口总高封顶 500 且不超可见区，宽恒 340。
    /// 顶边锚定生长，溢出可见区时夹回（边缘避让同默认态）。
    private func resizeToContent() {
        contentView?.layoutSubtreeIfNeeded()
        let bodyCap: CGFloat = expanded ? 180 : 360
        let bodyH = min(bodyCap, max(40, bodyStack.fittingSize.height))
        bodyHeightConstraint?.constant = bodyH
        if expanded {
            contentView?.layoutSubtreeIfNeeded()
            // 可用高 = 窗封顶 500 - 上下 padding 32 - 操作行 28 - 间距 20 - 正文
            let available = max(80, 500 - 32 - 28 - 20 - bodyH)
            expandHeightConstraint?.constant =
                min(expandStack.fittingSize.height, available)
        } else {
            expandHeightConstraint?.constant = 0
        }
        contentView?.layoutSubtreeIfNeeded()
        let contentH = contentStack.fittingSize.height + 32
        var h = min(500, max(120, contentH))
        let visible = (self.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        if h > visible.height, visible.height > 0 { h = visible.height }
        var f = frame
        f.size.width = Self.popupWidth()
        f.size.height = h
        f.origin.y = frame.origin.y + frame.height - h
        if visible.height > 0 {
            if f.origin.y < visible.minY { f.origin.y = visible.minY }
            if f.origin.y + h > visible.maxY { f.origin.y = visible.maxY - h }
            if f.origin.x + f.width > visible.maxX {
                f.origin.x = visible.maxX - f.width
            }
            if f.origin.x < visible.minX { f.origin.x = visible.minX }
        }
        setFrame(f, display: true, animate: true)
    }

    private func setResultText(_ text: String) {
        currentDisplayText = text
        let style = NSMutableParagraphStyle(); style.lineHeightMultiple = 1.6 / 1.2
        resultLabel.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 14.5),
            .foregroundColor: DesignSystem.protoText, .paragraphStyle: style])
    }
    func showResult(_ text: String) {
        showResult(text, engineName: TranslateSettings.shared.engine.displayName)
    }

    /// 带引擎名的结果（润色模式、多引擎对照时用）
    func showResult(_ text: String, engineName: String) {
        currentTranslation = text
        hasResult = true
        expandButton.isEnabled = true
        spinner.stopAnimation(nil)
        setResultText(text)
        currentEngineName = engineName
        statusLabel.stringValue = engineName
        correctionField.stringValue = text
        refreshFavoriteButton()
        // 新一次翻译先清掉上次的对照区
        alternates = []
        selectedAlternateTitle = nil
        rebuildAlternateRows()
        refreshExpandVisibility()
        resizeToContent()
        fetchExplanationIfNeeded()
    }

    /// 多引擎对照：主结果之外的引擎译文，展开区内纵向排列，点行切换。
    /// 「为什么这样译」是说明行不可切换，其余行点选即换主译文。
    func showAlternates(_ items: [(title: String, text: String)]) {
        guard !items.isEmpty else { return }
        alternates = items
        selectedAlternateTitle = nil
        rebuildAlternateRows()
        refreshExpandVisibility()
        if expanded, isVisible { resizeToContent() }
    }

    private func rebuildAlternateRows() {
        alternatesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, item) in alternates.enumerated() {
            let switchable = PopupLogic.isSwitchableAlternate(title: item.title)
            let row = AlternateRowView(
                engine: PopupLogic.alternateDisplayTitle(item.title),
                text: item.text, switchable: switchable,
                selected: selectedAlternateTitle == item.title) { [weak self] in
                self?.selectAlternate(at: index)
            }
            alternatesStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: alternatesStack.widthAnchor).isActive = true
        }
    }

    private func selectAlternate(at index: Int) {
        guard alternates.indices.contains(index) else { return }
        let item = alternates[index]
        guard PopupLogic.isSwitchableAlternate(title: item.title) else { return }
        invalidateExplanation()
        currentTranslation = item.text
        currentEngineName = item.title
        selectedAlternateTitle = item.title
        setResultText(item.text)
        correctionField.stringValue = item.text
        statusLabel.stringValue = "已切换到 \(PopupLogic.shortEngineName(title: item.title)) 译文"
        refreshFavoriteButton()
        rebuildAlternateRows()
        refreshExpandVisibility()
        resizeToContent()
    }

    func showError(_ message: String) {
        spinner.stopAnimation(nil)
        hasResult = false
        expanded = false // 失败展开区不出现
        expandButton.isEnabled = false
        setResultText("翻译失败，请检查网络或 API Key 设置")
        statusLabel.stringValue = message
        refreshExpandVisibility()
        resizeToContent()
    }
}

/// 多引擎对照行：引擎名 muted + 译文换行，card2 底圆角 9，
/// 可切换行按下亮住、松开在行内才切换；选中行 accent 边框 + ✓。
/// 底/边语义色存 NSColor、外观变化时重解析 layer（同 DynamicColorView
/// 口径；该类是 final 不能继承，故行内自带），深浅切换自刷不冻结。
private final class AlternateRowView: NSView {
    private let switchable: Bool
    private let selected: Bool
    private let onClick: () -> Void
    private var dynamicBackground: NSColor = DesignSystem.card2Background {
        didSet { needsDisplay = true }
    }
    private var dynamicBorder: NSColor = DesignSystem.protoBorder {
        didSet { needsDisplay = true }
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = dynamicBackground.cgColor
        layer?.borderColor = dynamicBorder.cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    init(engine: String, text: String, switchable: Bool,
         selected: Bool, onClick: @escaping () -> Void) {
        self.switchable = switchable
        self.selected = selected
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = DesignSystem.controlRadius
        layer?.masksToBounds = true
        layer?.borderWidth = selected ? 1.25 : DesignSystem.hairlineWidth
        dynamicBackground = DesignSystem.card2Background
        dynamicBorder = selected ? DesignSystem.accent : DesignSystem.protoBorder
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = switchable ? "点选切换为 \(engine) 译文" : nil

        let engineLabel = NSTextField(labelWithString: engine)
        engineLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        engineLabel.textColor = selected ? DesignSystem.accent : DesignSystem.mutedText
        engineLabel.lineBreakMode = .byTruncatingTail
        engineLabel.maximumNumberOfLines = 1
        engineLabel.isSelectable = false
        engineLabel.translatesAutoresizingMaskIntoConstraints = false
        let textLabel = NSTextField(labelWithString: text)
        textLabel.font = .systemFont(ofSize: 12.5)
        textLabel.textColor = DesignSystem.protoText
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.usesSingleLineMode = false
        textLabel.cell?.wraps = true
        textLabel.maximumNumberOfLines = 0
        textLabel.preferredMaxLayoutWidth = PopupWindow.demoWidth - 36 - 110
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textLabel.isSelectable = false
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        let checkLabel = NSTextField(labelWithString: "✓")
        checkLabel.font = .systemFont(ofSize: 12, weight: .bold)
        checkLabel.textColor = DesignSystem.accent
        checkLabel.isHidden = !selected
        checkLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(engineLabel)
        addSubview(textLabel)
        addSubview(checkLabel)
        NSLayoutConstraint.activate([
            engineLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            engineLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            engineLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 76),
            engineLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            textLabel.leadingAnchor.constraint(equalTo: engineLabel.trailingAnchor, constant: 8),
            textLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            textLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            textLabel.trailingAnchor.constraint(equalTo: checkLabel.leadingAnchor, constant: -4),
            checkLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            checkLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            checkLabel.widthAnchor.constraint(equalToConstant: 14),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override func mouseDown(with event: NSEvent) {
        guard switchable else { return }
        dynamicBackground = DesignSystem.pressedBackground
        displayIfNeeded()
    }
    override func mouseUp(with event: NSEvent) {
        guard switchable else { return }
        dynamicBackground = DesignSystem.card2Background
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) { onClick() }
    }
}
