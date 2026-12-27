import AppKit
import AVFoundation

/// 真实划词弹窗（方案 B 第一批，2026-12-27）：按已确认 Demo `.pop` 重建默认态骨架。
/// Demo: wuglow-identity-memory-soul-prototype.html MD5 33ad1c9ab283e0128df8db5a0eff3355
/// 340 宽（窄屏 max-width 收缩）、padding 16×18、圆角 14、--card 实色+1px --border、
/// 关闭钮绝对定位右上 10/12 22 圆、原文 19 粗、译文 14.5/1.6、操作行 .btn.small。
/// 解释/追问/置顶/纠正/对照逻辑保留，入口与展开态待机主确认，本批不进默认态。
final class PopupWindow: NSPanel {
    private let originalLabel = NSTextField(labelWithString: "")
    private let resultLabel = NSTextField(labelWithString: "")
    /// 底部小灰字：平时显示引擎名，复制后短暂显示「已复制 ✓」，出错时显示错误信息
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    var currentTranslation = ""
    /// 当前原文（朗读原文用；就算原文行隐藏了也能读）
    private var currentOriginal = ""
    /// 当前引擎名（复制反馈消失后恢复显示它）
    private var currentEngineName = ""
    private var pinned = false
    /// 多引擎对照区：主结果之外的其他引擎译文，纵向排列
    private let alternatesStack = NSStackView()
    private var pinButton: NSButton!
    private var copyButton: NSButton!
    private var favoriteButton: NSButton!
    /// Demo 弹窗宽：所有尺寸入口共用，禁止 show/resize 再改回 380
    static let demoWidth: CGFloat = 340
    /// 主纵向容器（存下来，后面按实际内容量它的高度来调窗口）
    private let contentStack = NSStackView()
    private let bodyStack = NSStackView()
    private let bodyScroll = NSScrollView()
    private var bodyHeightConstraint: NSLayoutConstraint?
    /// Esc 监听（全局+本地常驻）：弹窗不抢焦点时按键去别的 App 靠全局；
    /// 点过弹窗按钮后本 App 激活、全局监听收不到，靠本地。两者都只在可见时动作。
    private var escMonitor: Any?
    private var escLocalMonitor: Any?
    private var clickMonitor: Any?
    private var clickLocalMonitor: Any?
    // P1 豆包式：解释区、继续提问、带字操作按钮
    private let explanationLabel = NSTextField(labelWithString: "")
    private let explanationTitle = NSTextField(labelWithString: "解释")
    private let followUpField = NSTextField(string: "")
    private let followUpRow = NSStackView()
    private var explainButton: NSButton!
    private var currentExplanation = ""
    private var explainTask: Task<Void, Never>?
    private var followUpTask: Task<Void, Never>?
    private var generation = 0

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
        // 底部小灰字：单行，超长截断，不挤占按钮
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .tertiaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.usesSingleLineMode = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.isSelectable = false
        statusLabel.isEditable = false
        statusLabel.backgroundColor = .clear
        statusLabel.isBordered = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        // 扩展功能按钮仅保留逻辑引用，入口设计待确认，不进默认态布局
        explainButton = textButton(title: "解释", action: #selector(toggleExplanation))
        pinButton = textButton(title: "📌 置顶", action: #selector(togglePin))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.isDisplayedWhenStopped = false

        // Demo 操作行：🔊 原文 / 🔊 译文 / ⧉ 复制 / ☆（.btn.small，gap 8）
        let speakOrigButton = DesignSystem.protoButton("🔊 原文", small: true, target: self, action: #selector(speakOriginal))
        let speakButton = DesignSystem.protoButton("🔊 译文", small: true, target: self, action: #selector(speakTranslation))
        copyButton = DesignSystem.protoButton("⧉ 复制", small: true, target: self, action: #selector(copyTranslation))
        favoriteButton = DesignSystem.protoButton("☆", small: true, target: self, action: #selector(toggleFavorite))
        favoriteButton.toolTip = "收藏"
        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actionSpacer.translatesAutoresizingMaskIntoConstraints = false
        let actions = NSStackView(views: [speakOrigButton, speakButton, copyButton, favoriteButton, actionSpacer, spinner])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false

        alternatesStack.orientation = .vertical
        alternatesStack.alignment = .leading
        alternatesStack.spacing = 6
        alternatesStack.isHidden = true
        alternatesStack.translatesAutoresizingMaskIntoConstraints = false

        // 长原文/译文/对照在弹窗内部滚动，窗口宽固定、高度封顶，不冲出屏幕
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 8
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        makeLabel(explanationLabel, font: .systemFont(ofSize: 13), color: .labelColor)
        explanationTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        explanationTitle.textColor = .secondaryLabelColor
        explanationTitle.translatesAutoresizingMaskIntoConstraints = false
        explanationTitle.isHidden = true
        explanationLabel.isHidden = true
        // 默认态只有原文+译文；音标/语境无可靠数据源不编造（缺失排版见设计稿）
        [originalLabel, resultLabel].forEach { bodyStack.addArrangedSubview($0) }
        bodyStack.spacing = 8
        let bodyDoc = DesignSystem.FlippedDocumentView()
        bodyDoc.translatesAutoresizingMaskIntoConstraints = false
        bodyDoc.addSubview(bodyStack)
        bodyScroll.documentView = bodyDoc
        DesignSystem.configureScrollView(bodyScroll, bottomInset: 12)
        bodyScroll.borderType = .noBorder
        bodyScroll.drawsBackground = false
        bodyScroll.translatesAutoresizingMaskIntoConstraints = false
        bodyHeightConstraint = bodyScroll.heightAnchor.constraint(
            equalToConstant: 80)
        bodyHeightConstraint?.isActive = true
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: bodyDoc.topAnchor),
            bodyStack.leadingAnchor.constraint(equalTo: bodyDoc.leadingAnchor),
            bodyStack.trailingAnchor.constraint(equalTo: bodyDoc.trailingAnchor),
            bodyStack.bottomAnchor.constraint(equalTo: bodyDoc.bottomAnchor),
            originalLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor, constant: -34), // 右上关闭钮占位
            resultLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
        ])

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 8
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        followUpField.placeholderString = "继续提问"
        followUpField.font = .systemFont(ofSize: 13)
        followUpField.target = self
        followUpField.action = #selector(sendFollowUp)
        followUpField.translatesAutoresizingMaskIntoConstraints = false
        followUpField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let sendButton = textButton(title: "➤", action: #selector(sendFollowUp))
        sendButton.toolTip = "发送追问"
        followUpRow.orientation = .horizontal
        followUpRow.alignment = .centerY
        followUpRow.spacing = 6
        followUpRow.addArrangedSubview(followUpField)
        followUpRow.addArrangedSubview(sendButton)
        followUpRow.translatesAutoresizingMaskIntoConstraints = false
        [bodyScroll, actions].forEach { contentStack.addArrangedSubview($0) }
        contentStack.setCustomSpacing(8, after: bodyScroll)
        effect.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 16),
            contentStack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            contentStack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            contentStack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -16),
            bodyScroll.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            actions.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
        ])
        // Demo .pop .x：绝对定位右上 top10/right12，22 圆 card2 底
        let closeButton = trafficCloseButton()
        container.addSubview(closeButton)
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            closeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
        ])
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

    /// Demo 关闭钮：22 圆、card2 底、muted ✕
    private func trafficCloseButton() -> NSButton {
        let raw = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭") ?? NSImage()
        let img = raw.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)) ?? raw
        let b = NSButton(image: img, target: self, action: #selector(closePopup))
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

    /// 底部圆形操作按钮：36pt，图标 16pt，好点
    private func iconButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let raw = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) ?? NSImage()
        let img = raw.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)) ?? raw
        let b = NSButton(image: img, target: self, action: action)
        b.bezelStyle = .circular
        b.toolTip = tooltip
        b.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            b.widthAnchor.constraint(equalToConstant: 36),
            b.heightAnchor.constraint(equalToConstant: 36),
        ])
        return b
    }

    /// 带文字操作按钮（豆包式：🔊原文/🔊译文/⧉复制）
    private func textButton(title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.font = .systemFont(ofSize: 12.5)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }

    @objc private func toggleExplanation() {
        TranslateSettings.shared.popupShowExplanation.toggle()
        refreshExplanationVisibility()
        if TranslateSettings.shared.popupShowExplanation { fetchExplanationIfNeeded() }
    }

    private func refreshExplanationVisibility() {
        // 第一批：解释/追问入口与展开态待机主确认，默认态不展开（逻辑保留）
        explanationTitle.isHidden = true
        explanationLabel.isHidden = true
        followUpRow.isHidden = true
    }

    private func fetchExplanationIfNeeded() {
        // 入口未确认前不自动生成/展开，避免默认态被扩展区撑开
        guard false, TranslateSettings.shared.popupShowExplanation,
              TranslateSettings.shared.hasAPIKeyConfigured,
              !currentOriginal.isEmpty, !currentTranslation.isEmpty,
              currentExplanation.isEmpty else { return }
        let gen = generation
        let orig = currentOriginal, trans = currentTranslation
        explanationTitle.isHidden = false
        explanationLabel.isHidden = false
        explanationLabel.stringValue = "正在生成解释…"
        resizeToContent()
        explainTask?.cancel()
        explainTask = Task { [weak self] in
            do {
                let text = try await TranslationService.shared.explain(
                    original: orig, translation: trans)
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.currentExplanation = text
                    self.refreshExplanationVisibility()
                }
            } catch {
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.explanationLabel.stringValue = "解释生成失败：\(error.localizedDescription)"
                    self.resizeToContent()
                }
            }
        }
    }

    @objc private func sendFollowUp() {
        let q = followUpField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !currentOriginal.isEmpty else { return }
        followUpField.stringValue = ""
        let gen = generation
        let orig = currentOriginal, trans = currentTranslation, expl = currentExplanation
        statusLabel.stringValue = "正在回答…"
        followUpTask?.cancel()
        followUpTask = Task { [weak self] in
            do {
                let ans = try await TranslationService.shared.askFollowUp(
                    original: orig, translation: trans, explanation: expl, question: q)
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.currentExplanation = (expl.isEmpty ? "" : expl + "\n\n")
                        + "问：\(q)\n答：\(ans)"
                    TranslateSettings.shared.popupShowExplanation = true
                    self.statusLabel.stringValue = self.currentEngineName
                    self.refreshExplanationVisibility()
                }
            } catch {
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.statusLabel.stringValue = "追问失败：\(error.localizedDescription)"
                }
            }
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
    @objc private func teachCorrection() {
        guard !currentOriginal.isEmpty, !currentTranslation.isEmpty else { return }
        TeachUI.promptCorrection(original: currentOriginal,
                                 current: currentTranslation) { [weak self] correct in
            guard let self else { return }
            self.currentTranslation = correct
            self.setResultText(correct)
            self.statusLabel.stringValue = "已记住这个译法 ✓"
        }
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
        pinButton.title = pinned ? "📌 已置顶" : "📌 置顶"
        pinButton.contentTintColor = pinned ? .controlAccentColor : nil
        pinButton.toolTip = pinned ? "已置顶（点别处不消失，Esc 仍可关闭）" : "置顶（点别处不消失，Esc 仍可关闭）"
        statusLabel.stringValue = pinned ? "已置顶" : currentEngineName
    }
    @objc private func closePopup() { SpeechService.shared.stop(); orderOut(nil) }

    /// Esc 关闭：停朗读并关弹窗（截图会话有自己的 Esc 监听，互不影响）
    private func dismissByEsc() { SpeechService.shared.stop(); orderOut(nil) }

    /// 对外隐藏：右键出菜单、切换 App 等场景调用
    func hide() { orderOut(nil) }
    /// 右键菜单等外部场景：置顶时不消失（紧急取消仍走 hide 强关）
    func hideIfNotPinned() { if !pinned { orderOut(nil) } }
    var isPinned: Bool { pinned }

    override func cancelOperation(_ sender: Any?) { SpeechService.shared.stop(); orderOut(nil) }

    /// Demo 340，窄屏按 max-width: calc(100% - 40px) 收缩
    static func popupWidth() -> CGFloat {
        let visible = NSScreen.main?.visibleFrame.width ?? demoWidth
        return min(demoWidth, max(260, visible - 40))
    }

    func show(original: String, near mouse: NSPoint) {
        generation += 1
        explainTask?.cancel(); followUpTask?.cancel()
        currentExplanation = ""
        followUpField.stringValue = ""
        currentTranslation = ""
        currentOriginal = original
        alternatesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        alternatesStack.isHidden = true
        originalLabel.stringValue = TranslateSettings.shared.showOriginal ? original : ""
        originalLabel.isHidden = !TranslateSettings.shared.showOriginal
        setResultText("正在翻译…")
        currentEngineName = TranslateSettings.shared.engine.displayName
        statusLabel.stringValue = currentEngineName
        spinner.startAnimation(nil)
        copyButton.title = "⧉ 复制"
        refreshFavoriteButton()
        refreshExplanationVisibility()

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

    /// 按内容调高：正文区封顶 360 内部滚动，窗口总高封顶 500 且不超可见区。
    private func resizeToContent() {
        contentView?.layoutSubtreeIfNeeded()
        let bodyH = min(360, max(40, bodyStack.fittingSize.height))
        bodyHeightConstraint?.constant = bodyH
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
        spinner.stopAnimation(nil)
        setResultText(text)
        currentEngineName = engineName
        statusLabel.stringValue = engineName
        refreshFavoriteButton()
        // 新一次翻译先清掉上次的对照区
        alternatesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        alternatesStack.isHidden = true
        resizeToContent()
        fetchExplanationIfNeeded()
    }

    /// 多引擎对照：主结果之外的引擎译文纵向排列在主结果下方
    func showAlternates(_ items: [(title: String, text: String)]) {
        guard !items.isEmpty else { return }
        alternatesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in items {
            let label = NSTextField(labelWithString: "\(item.title)：\(item.text)")
            label.font = .systemFont(ofSize: 12.5)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byWordWrapping
            label.usesSingleLineMode = false
            label.cell?.wraps = true
            label.preferredMaxLayoutWidth = Self.demoWidth - 36
            label.maximumNumberOfLines = 0
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.isSelectable = true
            label.isEditable = false
            label.backgroundColor = .clear
            label.isBordered = false
            label.translatesAutoresizingMaskIntoConstraints = false
            alternatesStack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: alternatesStack.widthAnchor).isActive = true
        }
        // 对照区入口/展开态待确认：数据已备好，第一批默认态不展开
        alternatesStack.isHidden = true
    }

    func showError(_ message: String) {
        spinner.stopAnimation(nil)
        setResultText("翻译失败，请检查网络或 API Key 设置")
        statusLabel.stringValue = message
        resizeToContent()
    }
}
