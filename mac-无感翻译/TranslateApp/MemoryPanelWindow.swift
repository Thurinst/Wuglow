import AppKit
import UniformTypeIdentifiers

/// 记忆面板 V1：本地检索与用户控制入口。
/// 数据只经 MemoryQueryService / MemoryService（业务服务层），UI 不碰数据库；
/// 查询走后台队列 + 代次号防过期覆盖，不阻塞主线程（P0 红线）。

/// 一键纠错对话框（弹窗/主窗口/记忆面板共用）：改译法 + 选领域，
/// 保存即用户指定记忆（corrections+glossary），下次翻译优先（注入为总步骤 3）。
enum TeachUI {
    static func promptCorrection(original: String, current: String,
                                 completion: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = "纠正译法"
        alert.informativeText = "「\(LongTextLayout.truncated(original, limit: 60))」以后按你改的译法记（可按领域区分）。这是你明确指定的记忆，优先级最高。"
        let field = NSTextField(string: current)
        field.placeholderString = "正确的译法"
        let fieldBox = DesignSystem.fieldContainer(field)
        fieldBox.translatesAutoresizingMaskIntoConstraints = true
        fieldBox.frame = NSRect(x: 0, y: 36, width: 300, height: 30)
        let domainPopup = DesignSystem.ProtoPopUpButton(
            frame: NSRect(x: 0, y: 0, width: 300, height: 30), pullsDown: false)
        domainPopup.addItems(withTitles: DataLayer.shared.domainNames)
        domainPopup.selectItem(withTitle: DataLayer.shared.currentDomainName)
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 66))
        accessory.addSubview(fieldBox)
        accessory.addSubview(domainPopup)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "记住这个译法")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let correct = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !correct.isEmpty else { return }
        let domain = domainPopup.titleOfSelectedItem ?? "通用"
        DataLayer.shared.teachCorrection(original: original, wrong: current,
                                         correct: correct, domain: domain) { ok in
            if ok { completion(correct) }
        }
    }
}


/// 记忆页：点词条看详情 → 确认/纠正译法 → 记忆与隐私设置
/// （p3k 内嵌）→ 管理导出删除。高级统计收进折叠区。
/// p3k 复习功能全去掉：不再展示复习区/加入/到期入口，
/// 底层复习数据与事件不删。
/// 全页内部滚动；长文本只在详情滚动区换行，表格截断，禁止撑窗。
/// 记忆词条行（p2x）：底色与主题同色系（偶行 card / 奇行 card2），
/// 选中 accent 浅底、按下更亮；不用系统交替色/表头（黄框色差）。
private final class MemoryRowView: DesignSystem.PressableRowView {
    var isOddRow = false
    override var isEmphasized: Bool { get { false } set {} }
    override func drawBackground(in dirtyRect: NSRect) {
        if isPressed { drawPressedBackground(); return }
        let color = isSelected
            ? DesignSystem.accent.withAlphaComponent(0.22)
            : (isOddRow ? DesignSystem.card2Background
                        : DesignSystem.cardBackground)
        color.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1),
                     xRadius: DesignSystem.rowRadius,
                     yRadius: DesignSystem.rowRadius).fill()
    }
    override func drawSelection(in dirtyRect: NSRect) {
        drawBackground(in: dirtyRect)
    }
}

final class MemoryPanelWindowController: NSWindowController,
    NSTableViewDataSource, NSTableViewDelegate {
    private let searchField = NSTextField()
    private let windowPopup = DesignSystem.ProtoPopUpButton()
    private let directionPopup = DesignSystem.ProtoPopUpButton()
    private let statusPopup = DesignSystem.ProtoPopUpButton()
    private let minFreqField = NSTextField()
    private let tableView = DesignSystem.PressableTableView()
    private let feedbackLabel = DesignSystem.wrappingLabel(
        "点一个词条，下方详情会显示原文、译法和朗读。",
        font: DesignSystem.hintFont, color: DesignSystem.mutedText)
    private let detailScroll: NSScrollView
    private let detailText: NSTextView
    private let profileScroll: NSScrollView
    private let profileText: NSTextView
    private let pageScroll = DesignSystem.PassthroughScrollView()
    // p2z 原型开关替代系统复选框（蓝勾系统色），标题走 setRow 左列
    private let collectCheck = DesignSystem.ProtoSwitch()
    private let retrievalCheck = DesignSystem.ProtoSwitch()
    private let injectionCheck = DesignSystem.ProtoSwitch()
    // p3n AI 辅助真开关：默认关，开启后才可手动生成候选
    private let aiAssistCheck = DesignSystem.ProtoSwitch()
    private let masteredButton = DesignSystem.protoButton("标记已掌握")
    private let excludedField = NSTextField()
    private let candidatePopup = DesignSystem.ProtoPopUpButton()
    private let candidateLabel = DesignSystem.wrappingLabel(
        "待确认候选：加载中…", font: DesignSystem.hintFont,
        color: DesignSystem.mutedText)
    private var candidates: [TeachCandidate] = []
    private let speakOriginalButton = DesignSystem.protoButton("🔊 原文")
    private let speakTranslationButton = DesignSystem.protoButton("🔊 译文")
    private let copyDetailButton = DesignSystem.protoButton("复制译法")
    private let correctDetailButton = DesignSystem.protoButton("纠正译法")
    private let regenerateDetailButton = DesignSystem.protoButton("重新生成读音")
    private let confirmDetailCandidateButton =
        DesignSystem.protoButton("暂无待确认候选")
    private let rejectDetailCandidateButton =
        DesignSystem.protoButton("拒绝（不再提醒）")
    private let candidateStatusLabel = DesignSystem.wrappingLabel(
        MemoryFlow.candidateStatusText(status: "none"),
        font: DesignSystem.hintFont, color: DesignSystem.mutedText)
    private let profileSummaryLabel = DesignSystem.mutedTextLabel(
        "加载中…")
    private var advancedStack: NSStackView?
    private var advancedButton: NSButton?
    private var rows: [TermState] = []
    private var selectedDetail: TermDetail?
    private var selectedCandidate: TeachCandidate?
    private var rootView: NSView?
    var embeddableContentView: NSView? { rootView }
    func refresh() {
        refreshSettings(); refreshCandidates(); runSearch()
    }
    private var selectedTermID: String?
    private var reloadGeneration = 0

    override init(window: NSWindow?) {
        let (ds, dt) = DesignSystem.scrollingText(height: 150)
        let (ps, pt) = DesignSystem.scrollingText(height: 110)
        detailScroll = ds; detailText = dt
        profileScroll = ps; profileText = pt
        super.init(window: window)
        buildUI()
        refreshSettings()
        refreshCandidates()
        runSearch()
    }

    required init?(coder: NSCoder) {
        let (ds, dt) = DesignSystem.scrollingText(height: 150)
        let (ps, pt) = DesignSystem.scrollingText(height: 110)
        detailScroll = ds; detailText = dt
        profileScroll = ps; profileText = pt
        super.init(coder: coder)
    }

    convenience init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                           styleMask: [.titled, .closable, .resizable],
                           backing: .buffered, defer: false)
        win.title = "记忆面板"
        win.minSize = NSSize(width: 520, height: 420)
        win.center()
        self.init(window: win)
    }

    private func stepTitle(_ index: Int, _ hint: String) -> NSView {
        let title = DesignSystem.sidebarTitle(MemoryFlow.steps[index])
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let label = DesignSystem.wrappingLabel(
            hint, font: DesignSystem.hintFont,
            color: DesignSystem.mutedText)
        let stack = NSStackView(views: [title, label])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    /// 按钮两列纵向排布：窄窗也不把文字截断成歧义词。
    private func buttonRow(_ buttons: [NSButton]) -> NSStackView {
        for b in buttons {
            // p2z 全部 ProtoButton：按下亮住；窄窗可压缩截断不撑宽
            b.cell?.lineBreakMode = .byTruncatingTail
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            b.setContentHuggingPriority(.required, for: .horizontal)
        }
        var rows: [NSView] = []
        var i = 0
        while i < buttons.count {
            let pair = Array(buttons[i..<min(i + 2, buttons.count)])
            let row = NSStackView(views: pair)
            row.orientation = .horizontal
            row.distribution = .fill
            row.spacing = DesignSystem.space8
            row.translatesAutoresizingMaskIntoConstraints = false
            rows.append(row)
            i += 2
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DesignSystem.space8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for row in rows {
            row.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        searchField.placeholderString = "搜索词条（留空看全部）"
        searchField.target = self
        searchField.action = #selector(runSearch)
        windowPopup.addItems(withTitles: ["全部时间", "近7天", "近30天", "近90天"])
        directionPopup.addItems(withTitles: ["全部方向", "英文→中文", "中文→英文"])
        statusPopup.addItems(withTitles: ["全部状态", "近期高发", "难记候选",
                                         "生词候选"])
        minFreqField.placeholderString = "最低次数"
        minFreqField.stringValue = "0"
        for popup in [windowPopup, directionPopup, statusPopup] {
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        minFreqField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let searchButton = DesignSystem.protoButton(
            "检索", small: true, target: self, action: #selector(runSearch))
        let searchBox = DesignSystem.fieldContainer(searchField)
        let searchRow = NSStackView(views: [searchBox, searchButton])
        searchRow.orientation = .horizontal
        searchRow.spacing = DesignSystem.space8
        searchRow.translatesAutoresizingMaskIntoConstraints = false
        let minFreqBox = DesignSystem.fieldContainer(minFreqField)
        minFreqBox.widthAnchor.constraint(equalToConstant: 92).isActive = true
        let filterRow = NSStackView(views: [windowPopup, directionPopup,
                                            statusPopup, minFreqBox])
        filterRow.orientation = .vertical
        filterRow.alignment = .leading
        filterRow.spacing = DesignSystem.space8
        filterRow.translatesAutoresizingMaskIntoConstraints = false
        let highButton = DesignSystem.protoButton(
            "高发词", small: true, target: self,
            action: #selector(showHighFrequency))
        let hardButton = DesignSystem.protoButton(
            "难记候选", small: true, target: self, action: #selector(showHard))
        let quickRow = buttonRow([highButton, hardButton])
        // 词条列表（截断）+ 详情（换行滚动）
        let columns: [(String, String, CGFloat, CGFloat)] = [
            ("lemma", "词条", 260, 140), ("translate", "查询", 72, 56),
            ("lang", "语言", 56, 44), ("days", "出现天数", 72, 56),
            ("tags", "分类标签", 150, 80),
        ]
        for (id, title, width, minWidth) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = minWidth
            col.maxWidth = id == "lemma" ? 10000 : 220
            tableView.addTableColumn(col)
        }
        DesignSystem.configureTable(tableView)
        tableView.dataSource = self
        tableView.delegate = self
        // p2x 黄框修复：关系统交替色/系统表头/系统表底，
        // 自绘表头 + 主题动态行色，整表装进圆角内框裁切。
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = .clear
        tableView.gridStyleMask = []
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.headerView = nil
        tableView.rowHeight = 28
        let tableScroll = DesignSystem.PassthroughScrollView()
        tableScroll.documentView = tableView
        DesignSystem.configureScrollView(tableScroll, bottomInset: 0)
        tableScroll.drawsBackground = false
        tableScroll.backgroundColor = .clear
        tableScroll.contentView.backgroundColor = .clear
        tableScroll.borderType = .noBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.heightAnchor.constraint(equalToConstant: 216).isActive = true
        tableScroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // 自绘表头行（与列同序，词条列伸缩、其余定宽近似列宽）
        func headerLabel(_ text: String, width: CGFloat?) -> NSTextField {
            let l = DesignSystem.truncatingLabel(
                text, font: .systemFont(ofSize: 11.5, weight: .semibold),
                color: DesignSystem.mutedText)
            if let width {
                l.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            return l
        }
        let headerRow = NSStackView(views: [
            headerLabel("词条", width: nil),
            headerLabel("查询", width: 72),
            headerLabel("语言", width: 56),
            headerLabel("出现天数", width: 72),
            headerLabel("分类标签", width: 150),
        ])
        headerRow.orientation = .horizontal
        headerRow.spacing = 0
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        let headerDivider = DesignSystem.DynamicColorView()
        headerDivider.dynamicBackground = DesignSystem.protoBorder
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        headerDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let tableInner = NSStackView(views: [headerRow, headerDivider,
                                             tableScroll])
        tableInner.orientation = .vertical
        tableInner.alignment = .leading
        tableInner.spacing = 6
        tableInner.translatesAutoresizingMaskIntoConstraints = false
        let tableCard = DesignSystem.DynamicColorView()
        tableCard.wantsLayer = true
        tableCard.dynamicBackground = DesignSystem.cardBackground
        tableCard.dynamicBorder = DesignSystem.protoBorder
        tableCard.layer?.borderWidth = DesignSystem.hairlineWidth
        tableCard.layer?.cornerRadius = DesignSystem.innerRadius
        tableCard.layer?.masksToBounds = true
        tableCard.translatesAutoresizingMaskIntoConstraints = false
        tableCard.addSubview(tableInner)
        NSLayoutConstraint.activate([
            tableInner.topAnchor.constraint(
                equalTo: tableCard.topAnchor, constant: 10),
            tableInner.leadingAnchor.constraint(
                equalTo: tableCard.leadingAnchor, constant: 10),
            tableInner.trailingAnchor.constraint(
                equalTo: tableCard.trailingAnchor, constant: -10),
            tableInner.bottomAnchor.constraint(
                equalTo: tableCard.bottomAnchor, constant: -10),
            headerRow.widthAnchor.constraint(
                equalTo: tableInner.widthAnchor),
            headerDivider.widthAnchor.constraint(
                equalTo: tableInner.widthAnchor),
            tableScroll.widthAnchor.constraint(
                equalTo: tableInner.widthAnchor),
        ])

        detailText.textContainerInset = NSSize(width: 10, height: 18)
        DesignSystem.configureScrollView(detailScroll, bottomInset: 28)
        detailText.string = "词条详情\n\n点下方任意词条，这里会直接同时显示原文、译法和朗读按钮。"
        speakOriginalButton.target = self
        speakOriginalButton.action = #selector(speakDetailOriginal)
        speakTranslationButton.target = self
        speakTranslationButton.action = #selector(speakDetailTranslation)
        copyDetailButton.target = self
        copyDetailButton.action = #selector(copyDetailTranslation)
        correctDetailButton.target = self
        correctDetailButton.action = #selector(correctDetail)
        regenerateDetailButton.target = self
        regenerateDetailButton.action = #selector(regenerateDetailAudio)
        regenerateDetailButton.toolTip = "单条重新合成 DeepSeek 读音，成功才替换旧音频"
        masteredButton.target = self
        masteredButton.action = #selector(toggleMastered)
        let detailButtons = buttonRow([speakOriginalButton, speakTranslationButton,
                                       copyDetailButton, correctDetailButton,
                                       regenerateDetailButton, masteredButton])
        let detailStack = NSStackView(views: [detailScroll, detailButtons])
        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = DesignSystem.space8
        detailStack.translatesAutoresizingMaskIntoConstraints = false
        let detailCard = DesignSystem.card(detailStack)

        // 候选确认收进「更多/管理记忆」，主页面不平铺
        confirmDetailCandidateButton.target = self
        confirmDetailCandidateButton.action = #selector(confirmSelectedCandidate)
        rejectDetailCandidateButton.target = self
        rejectDetailCandidateButton.action = #selector(rejectSelectedCandidate)
        let actionButtons = buttonRow([confirmDetailCandidateButton,
                                       rejectDetailCandidateButton])
        let candidateDest = DesignSystem.wrappingLabel(
            MemoryFlow.candidateDestination, font: DesignSystem.hintFont,
            color: DesignSystem.mutedText)
        candidatePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let confirmCandButton = DesignSystem.protoButton(
            "确认所选候选", small: true, target: self,
            action: #selector(confirmCandidate))
        let rejectCandButton = DesignSystem.protoButton(
            "拒绝所选候选（不再提醒）", small: true, target: self,
            action: #selector(rejectCandidate))
        let candidateButtons = buttonRow([confirmCandButton, rejectCandButton])
        let candidateStack = NSStackView(views: [candidateStatusLabel, actionButtons,
                                                 candidateDest, candidateLabel,
                                                 candidatePopup, candidateButtons])
        candidateStack.orientation = .vertical
        candidateStack.alignment = .leading
        candidateStack.spacing = DesignSystem.space8
        candidateStack.translatesAutoresizingMaskIntoConstraints = false
        let candidateCard = DesignSystem.card(candidateStack)

        // p3k 记忆与隐私内嵌本页（原设置独立项取消，功能不变）：
        // 本地自动记忆说明 + 采集/检索/AI 辅助三开关 + 敏感名单 + 删除数据
        collectCheck.target = self
        collectCheck.action = #selector(toggleCollect)
        retrievalCheck.target = self
        retrievalCheck.action = #selector(toggleRetrieval)
        injectionCheck.target = self
        injectionCheck.action = #selector(toggleInjection)
        aiAssistCheck.target = self
        aiAssistCheck.action = #selector(toggleAIAssist)
        excludedField.placeholderString = "排除 App 的 bundle id，如 com.apple.mail"
        excludedField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let excludeButton = DesignSystem.protoButton(
            "排除该 App", small: true, target: self,
            action: #selector(addExcludedApp))
        let excludeRow = NSStackView(
            views: [DesignSystem.fieldContainer(excludedField), excludeButton])
        excludeRow.orientation = .horizontal
        excludeRow.spacing = DesignSystem.space8
        excludeRow.translatesAutoresizingMaskIntoConstraints = false
        let deleteDataButton = GuardedDeleteButton(title: "删除…")
        deleteDataButton.onConfirm = { [weak self] in self?.clearAllMemory() }
        let memoryPrivacyStack = DesignSystem.vStack([
            DesignSystem.cardTitle("记忆与隐私"),
            DesignSystem.mutedTextLabel(
                "本地自动记忆由本机代码按规则整理查询、朗读与纠错，离线可用、"
                + "不依赖 AI、不联网、数据不离机。不开 AI 也有完整本地记忆；"
                + "AI 辅助只是可选的整理增强（默认关，手动触发）。"),
            DesignSystem.setRow(
                "记忆采集",
                "决定翻译/朗读/纠错行为是否写入本地记忆。关闭：不再记录"
                + "新行为，已有记忆保留，翻译照常发送与返回"
                + "（关采集 ≠ 不发送翻译请求）。",
                collectCheck),
            DesignSystem.setRow(
                "记忆检索",
                "决定已有记忆是否可被检索查看与导出。关闭：记忆仍"
                + "保存在本地，但面板查不到、翻译也不使用。",
                retrievalCheck),
            DesignSystem.setRow(
                "记忆注入翻译",
                "决定已确认术语/纠错是否注入翻译选义。关闭：仍可"
                + "检索查看记忆，但翻译不使用记忆译法。",
                injectionCheck),
            DesignSystem.setRow(
                "AI 辅助记忆",
                "默认关。开启后可手动点「用 AI 生成候选译法」，"
                + "候选须逐条确认才生效；关闭立即停止新的 AI 分析、"
                + "不删除已有记忆。关 AI 辅助 ≠ 关 AI 翻译；"
                + "关 AI 辅助 ≠ 关本地记忆。",
                aiAssistCheck),
            DesignSystem.setRow(
                "敏感 App 排除名单",
                "名单内 App 复制不触发、不发送、不写入任何持久化，"
                + "也不进入 AI 整理输入",
                excludeRow),
            DesignSystem.setRow(
                "删除数据",
                "清空全部记忆并同步 .md。点击删除弹确认弹窗，确认才"
                + "执行。关闭任一开关都不等于删除。",
                deleteDataButton),
        ], spacing: DesignSystem.space8)
        let memoryPrivacyCard = DesignSystem.card(memoryPrivacyStack)

        let deleteTermButton = GuardedDeleteButton(title: "删除选中词条")
        deleteTermButton.onConfirm = { [weak self] in self?.deleteSelectedTerm() }
        let exportButton = DesignSystem.protoButton(
            "导出记忆 JSON", small: true, target: self,
            action: #selector(exportMemory))
        let exportMdButton = DesignSystem.protoButton(
            "导出 .md 记忆", small: true, target: self,
            action: #selector(exportMarkdown))
        let exportRow = buttonRow([exportButton, exportMdButton])
        let deleteHistoryButton = GuardedDeleteButton(title: "删除历史")
        deleteHistoryButton.onConfirm = { [weak self] in self?.deleteHistory() }
        let clearButton = GuardedDeleteButton(title: "清空全部记忆")
        clearButton.onConfirm = { [weak self] in self?.clearAllMemory() }
        let dangerRow = NSStackView(views: [deleteTermButton, deleteHistoryButton,
                                            clearButton])
        dangerRow.orientation = .vertical
        dangerRow.alignment = .leading
        dangerRow.spacing = DesignSystem.space8
        dangerRow.translatesAutoresizingMaskIntoConstraints = false
        let profileButton = DesignSystem.protoButton(
            "查看画像概览", small: true, target: self,
            action: #selector(showProfile))
        profileText.string = "画像概览是弱信号统计，只在你主动查看时显示。"
        let moreTitle = DesignSystem.sidebarTitle("更多 / 管理记忆")
        let filterTitle = DesignSystem.wrappingLabel(
            "筛选与快捷查看（高发词 / 难记候选）",
            font: DesignSystem.hintFont, color: DesignSystem.mutedText)
        let candidateTitle = DesignSystem.wrappingLabel(
            "确认系统提议的译法", font: DesignSystem.hintFont,
            color: DesignSystem.mutedText)
        let advanced = NSStackView(views: [moreTitle, filterTitle,
                                           filterRow, quickRow,
                                           profileButton, profileScroll,
                                           dangerRow])
        advanced.orientation = .vertical
        advanced.alignment = .leading
        advanced.spacing = DesignSystem.space8
        advanced.translatesAutoresizingMaskIntoConstraints = false
        advanced.isHidden = true
        advancedStack = advanced
        let advButton = DesignSystem.protoButton(
            "更多 / 管理记忆", small: true, target: self,
            action: #selector(toggleAdvanced))
        advButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        advancedButton = advButton

        // 页尾留白 spacer：滚到底时最后一行/按钮与窗口底边之间留 ≥24pt，
        // 不只靠 contentInset（p2d 实测词条列表滚到底仍贴底被切）。
        let bottomSpacer = NSView()
        bottomSpacer.translatesAutoresizingMaskIntoConstraints = false
        bottomSpacer.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let pageTitle = DesignSystem.pageHeader("我的记忆", badge: "已实现")
        let pageHint = DesignSystem.pageDescription(
            "回答「系统记住了我什么、从哪来的、能不能信、如何影响翻译」。每条记忆可确认、修改、拒绝、删除；推断永远标注为推断，不冒充事实。")
        // 原型：三层 layers 卡（Identity 只读 / Soul 可调 / Memory 可确认删除）
        func layerRow(_ name: String, _ desc: String,
                      _ badge: String, planned: Bool = false,
                      readonly: Bool = false) -> NSView {
            let t = DesignSystem.truncatingLabel(
                name, font: .systemFont(ofSize: 13.5, weight: .semibold),
                color: DesignSystem.protoText)
            let d = DesignSystem.mutedTextLabel(desc)
            let texts = DesignSystem.vStack([t, d], spacing: 2)
            let row = NSStackView(views: [
                texts, DesignSystem.badge(badge, planned: planned,
                                          readonly: readonly)])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 12
            row.translatesAutoresizingMaskIntoConstraints = false
            return row
        }
        // 徽标保持胶囊宽靠左，不被 vStack 满宽拉成整条
        func badgeLine(_ badge: NSView) -> NSView {
            let row = NSStackView(views: [badge, NSView()])
            row.orientation = .horizontal
            row.spacing = 0
            row.translatesAutoresizingMaskIntoConstraints = false
            return row
        }
        func layerCard(_ icon: String, _ name: String, _ desc: String,
                       _ badge: String, planned: Bool = false,
                       readonly: Bool = false) -> NSView {
            DesignSystem.card(DesignSystem.vStack([
                DesignSystem.truncatingLabel(
                    icon, font: .systemFont(ofSize: 18),
                    color: DesignSystem.accent),
                DesignSystem.wrappingLabel(
                    name, font: .systemFont(ofSize: 14.5, weight: .semibold),
                    color: DesignSystem.protoText),
                DesignSystem.mutedTextLabel(desc),
                badgeLine(DesignSystem.badge(badge, planned: planned,
                                             readonly: readonly)),
            ], spacing: 8))
        }
        let layersRow = NSStackView(views: [
            layerCard("▦", "产品身份 Identity",
                      "Wuglow 是谁、守什么底线。产品定义，改不了。",
                      "🔒 只读 ›", readonly: true),
            layerCard("✦", "Wuglow 的灵魂 Soul",
                      "它怎么说话、怎么取舍译法。你可以调，有版本，可恢复默认。",
                      "你可调 ›"),
            layerCard("⛁", "我的记忆 Memory",
                      "它记住的关于你的事。每条带来源与可信度，你说了算。",
                      "你可确认 / 删除"),
        ])
        layersRow.orientation = .horizontal
        layersRow.alignment = .top
        layersRow.distribution = .fillEqually
        layersRow.spacing = 16
        layersRow.translatesAutoresizingMaskIntoConstraints = false
        let layersCard = layersRow
        _ = layerRow
        // 本地自动 / AI 辅助 grid2（AI 规划中，不伪装已实现）
        let localCard = DesignSystem.card(DesignSystem.vStack([
            DesignSystem.cardTitle("本地自动记忆"),
            badgeLine(DesignSystem.badge("运行中 · 默认开")),
            DesignSystem.bodyText(
                "由本机代码按规则整理查询、朗读与纠错，离线可用、不依赖 AI、不联网。"
                + "不用开 AI，Wuglow 也会记住——本地记忆是基础，AI 只是可选的整理增强。"),
            DesignSystem.mutedTextLabel(
                "采集与检索开关在下方「更多 / 管理记忆」，设置页亦可调整。"),
        ], spacing: 10))
        let aiGenButton = DesignSystem.protoButton("用 AI 生成候选译法")
        aiGenButton.target = self
        aiGenButton.action = #selector(generateAICandidates)
        let aiCard = DesignSystem.card(DesignSystem.vStack([
            DesignSystem.cardTitle("AI 辅助记忆"),
            badgeLine(DesignSystem.badge("已实现 · 手动触发")),
            DesignSystem.bodyText(
                "点按钮后把高频词条（仅词条本身）发给你配置的 AI 服务商，"
                + "提议默认译法进入「待你确认」，你确认后才生效；不点不发送。"
                + "关 AI 辅助 ≠ 关 AI 翻译，也 ≠ 关本地记忆。"),
            aiGenButton,
        ], spacing: 10))
        let memoryGrid = DesignSystem.grid2(localCard, aiCard)
        // 来源徽标四类严格区分
        // 四徽标两行排布：单行 intrinsic 约 560pt 会撑宽整页、
        // 挤压左侧导航（p2k 真机导航变窄根因之一）
        func badgePair(_ a: NSView, _ b: NSView) -> NSStackView {
            let row = NSStackView(views: [a, b, NSView()])
            row.orientation = .horizontal
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            return row
        }
        let badgeRow = NSStackView(views: [
            badgePair(DesignSystem.badge("来源：本地规则生成"),
                      DesignSystem.badge("来源：AI 辅助推断（规划中）", planned: true)),
            badgePair(DesignSystem.badge("来源：用户明确指定"),
                      DesignSystem.badge("来源：用户确认", readonly: true)),
        ])
        badgeRow.orientation = .vertical
        badgeRow.alignment = .leading
        badgeRow.spacing = 8
        badgeRow.translatesAutoresizingMaskIntoConstraints = false
        let sourceCard = DesignSystem.card(DesignSystem.vStack([
            DesignSystem.cardTitle("来源徽标（四类严格区分）"),
            badgeRow,
            DesignSystem.mutedTextLabel(
                "本地规则：本机代码按行为计数/规则整理，离线不联网；"
                + "AI 推断：手动生成、确认后才生效；用户指定优先级最高；"
                + "用户确认保留原来源依据。推断永远标注为推断，不冒充事实。"),
        ], spacing: 10))
        let profileCard = DesignSystem.card(DesignSystem.vStack([
            DesignSystem.cardTitle("系统对你的了解"),
            badgeLine(DesignSystem.badge("真实数据 · 弱信号")),
            profileSummaryLabel,
        ], spacing: 10))
        let aiSuggestCard = DesignSystem.card(DesignSystem.vStack([
            DesignSystem.cardTitle("待确认 AI 建议"),
            badgeLine(DesignSystem.badge("确认后才生效")),
            DesignSystem.mutedTextLabel(
                "AI 提议的译法在上方「待你确认」里逐条确认/拒绝；"
                + "确认前不生效、不影响翻译，AI 不得直接改写记忆。"),
        ], spacing: 10))
        let pendingTitle = DesignSystem.cardTitle("待你确认")
        let stepTitleView = stepTitle(
            0, "搜索或点一行词条，下方详情会显示原文、译法和朗读。")
        let stack = NSStackView(views: [
            pageTitle, pageHint, layersCard, memoryGrid, sourceCard,
            profileCard, pendingTitle,
            feedbackLabel,
            stepTitleView,
            searchRow, tableCard, detailCard, // 列表先于详情，首屏可见
            candidateTitle, candidateCard, aiSuggestCard, exportRow,
            memoryPrivacyCard,
            advButton, advanced, bottomSpacer,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DesignSystem.space12
        stack.translatesAutoresizingMaskIntoConstraints = false

        DesignSystem.configureScrollView(pageScroll, bottomInset: 36)
        pageScroll.drawsBackground = false
        pageScroll.borderType = .noBorder
        pageScroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = DesignSystem.FlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        pageScroll.documentView = doc
        // 外层容器底部留白：页面滚动视口下沿距窗口底 ≥24pt，
        // 词条列表容器不可能铺到窗口下沿（p2d 实测超出 49px 被裁，p2e 修复）。
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(pageScroll)
        content.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: content.topAnchor),
            container.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            pageScroll.topAnchor.constraint(equalTo: container.topAnchor),
            pageScroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pageScroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pageScroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
            doc.widthAnchor.constraint(equalTo: pageScroll.contentView.widthAnchor),
            doc.heightAnchor.constraint(greaterThanOrEqualTo: pageScroll.contentView.heightAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 26),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 30),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -30),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: doc.bottomAnchor, constant: -60),
            doc.heightAnchor.constraint(greaterThanOrEqualTo: stack.heightAnchor, constant: 86),
        ])
        // 所有区块满宽且可压缩：长文本只能换行/滚动，不能撑宽页面
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        for (card, inner) in [(detailCard, detailStack),
                              (candidateCard, candidateStack)] {
            inner.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -40).isActive = true
            for view in inner.arrangedSubviews {
                view.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
            }
        }
        for view in advanced.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: advanced.widthAnchor).isActive = true
        }
        DesignSystem.preventIntrinsicStretch(stack)
        // 防竖向压缩：doc 高度只设了 >= clip，若 stack 各区块可被压扁，
        // 求解器会把 doc 压到 clip 高、内容溢出贴底且滚不到最后一行
        // （p2d 实测 AXTable 铺到窗口下沿被切）。区块竖向抗压缩拉高，
        // doc 必须按内容全高生长，页面才能真正滚到底留白。
        stack.distribution = .fill
        stack.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        stack.setContentHuggingPriority(.required, for: .vertical)
        for view in stack.arrangedSubviews {
            view.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        }
        tableCard.setContentCompressionResistancePriority(.required, for: .vertical)
        updateDetailButtons()
        rootView = container
        // A1 记忆页实际引擎接收端：朗读/回退明示到反馈行，成功覆盖旧提示
        NotificationCenter.default.addObserver(
            forName: .speechDidUseEngine, object: nil, queue: .main
        ) { [weak self] note in
            if let msg = note.userInfo?["message"] as? String {
                self?.setFeedback(msg)
            }
        }
    }

    @objc private func toggleAdvanced() {
        let show = advancedStack?.isHidden ?? true
        advancedStack?.isHidden = !show
        advancedButton?.title = show ? "收起更多 / 管理记忆" : "更多 / 管理记忆"
    }

    private func setFeedback(_ text: String) {
        feedbackLabel.stringValue = text
    }

    // MARK: 候选确认

    private func refreshCandidates() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            try? DataLayer.shared.memory?.generateCandidates()
            let pending = DataLayer.shared.memory?.pendingCandidates() ?? []
            let taught = DataLayer.shared.memory?.glossaryList(limit: 5) ?? []
            let profile = DataLayer.shared.memoryQuery?.profile(windowDays: nil)
            DispatchQueue.main.async {
                guard let self else { return }
                self.candidates = pending
                self.candidatePopup.removeAllItems()
                if pending.isEmpty {
                    self.candidatePopup.addItem(withTitle: "暂无待确认候选")
                } else {
                    self.candidatePopup.addItems(withTitles: pending.map {
                        LongTextLayout.truncated($0.summary, limit: 70)
                    })
                }
                let taughtText = taught.isEmpty ? "暂无已教译法"
                    : taught.map {
                        "\(LongTextLayout.truncated($0.term, limit: 30))→"
                        + "\(LongTextLayout.truncated($0.translation, limit: 30))"
                        + ($0.domain.isEmpty ? "" : "(\($0.domain))")
                    }.joined(separator: "、")
                if let profile {
                    self.profileSummaryLabel.stringValue =
                        profile.evidenceSummary
                        + "。推断均为弱信号，不判定水平；无证据不编造。"
                }
                self.candidateLabel.stringValue =
                    "待确认候选 \(pending.count) 条。已记住的译法：\(taughtText)"
            }
        }
    }

    private func finishCandidateAction(ok: Bool, success: String) {
        setFeedback(ok ? success : "没有可处理的待确认候选，未做任何修改。")
        refreshCandidates()
        if let termID = selectedTermID { loadDetail(termID: termID) }
        runSearch()
    }

    @objc private func generateAICandidates() {
        guard DataLayer.shared.memoryService?.settings
                .aiAssistEnabled == true else {
            setFeedback("AI 辅助记忆未开启：先在下方「记忆与隐私」"
                        + "打开开关，再手动生成候选。")
            return
        }
        let terms = Array(rows.prefix(20).map(\.lemma).filter { !$0.isEmpty })
        guard !terms.isEmpty else {
            setFeedback("暂无词条可生成候选，先翻译一些词。"); return
        }
        setFeedback("正在请 AI 提议候选译法…")
        Task { [weak self] in
            do {
                let pairs = try await TranslationService.shared
                    .suggestMemoryCandidates(terms: terms)
                var added = 0
                for (term, tr) in pairs {
                    let obj: [String: Any] = ["term": term,
                        "translation": tr, "domain": ""]
                    if let data = try? JSONSerialization.data(
                        withJSONObject: obj),
                       let json = String(data: data, encoding: .utf8),
                       (try? DataLayer.shared.memory?.addCandidate(
                           kind: "term_translation", content: json,
                           confidence: 0.5, sourceEventIDs: [])) != nil {
                        added += 1
                    }
                }
                await MainActor.run {
                    self?.setFeedback(added > 0
                        ? "AI 提议了 \(added) 条候选，在「待你确认」逐条确认后生效。"
                        : "AI 未给出可用候选，未做任何修改。")
                    self?.refreshCandidates()
                }
            } catch {
                await MainActor.run {
                    self?.setFeedback("生成失败：请先在翻译服务配置 AI Key 后重试。")
                }
            }
        }
    }

    @objc private func confirmCandidate() {
        let idx = candidatePopup.indexOfSelectedItem
        guard idx >= 0, idx < candidates.count else {
            setFeedback("暂无待确认候选：同一译法多次出现后系统才会提议。")
            return
        }
        let candidate = candidates[idx]
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = (try? DataLayer.shared.memory?
                .confirmCandidate(id: candidate.id)) ?? false
            DispatchQueue.main.async {
                self?.finishCandidateAction(
                    ok: ok,
                    success: "已确认：「\(LongTextLayout.truncated(candidate.term, limit: 40))」"
                        + "→「\(LongTextLayout.truncated(candidate.translation, limit: 40))」"
                        + "已进入已记住的译法，以后优先使用。")
            }
        }
    }

    @objc private func rejectCandidate() {
        let idx = candidatePopup.indexOfSelectedItem
        guard idx >= 0, idx < candidates.count else {
            setFeedback("暂无待确认候选可拒绝。")
            return
        }
        let candidate = candidates[idx]
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = (try? DataLayer.shared.memory?
                .rejectCandidate(id: candidate.id)) ?? false
            DispatchQueue.main.async {
                self?.finishCandidateAction(
                    ok: ok, success: "已拒绝该提议，系统不会再提。")
            }
        }
    }

    @objc private func confirmSelectedCandidate() {
        guard let candidate = selectedCandidate else {
            setFeedback(MemoryFlow.candidateStatusText(status: "none"))
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = (try? DataLayer.shared.memory?
                .confirmCandidate(id: candidate.id)) ?? false
            DispatchQueue.main.async {
                self?.finishCandidateAction(
                    ok: ok,
                    success: "已确认并进入已记住的译法，以后翻译优先使用。")
            }
        }
    }

    @objc private func rejectSelectedCandidate() {
        guard let candidate = selectedCandidate else {
            setFeedback("这个词条没有待确认提议可拒绝。")
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = (try? DataLayer.shared.memory?
                .rejectCandidate(id: candidate.id)) ?? false
            DispatchQueue.main.async {
                self?.finishCandidateAction(
                    ok: ok, success: "已拒绝该提议，系统不会再提。")
            }
        }
    }

    // MARK: 查询与详情

    private var windowDays: Int? {
        switch windowPopup.indexOfSelectedItem {
        case 1: return 7
        case 2: return 30
        case 3: return 90
        default: return nil
        }
    }

    private func load(_ work: @escaping (MemoryQueryService) -> [TermState],
                      detail: String? = nil) {
        reloadGeneration += 1
        let generation = reloadGeneration
        setFeedback("加载词条中…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = DataLayer.shared.memoryQuery.map(work) ?? []
            DispatchQueue.main.async {
                guard self.reloadGeneration == generation else { return }
                self.rows = result
                self.tableView.reloadData()
                self.setFeedback(detail ?? (result.isEmpty
                    ? "暂无记忆词条。翻译几次后，这里会出现你查过的词条。"
                    : "共 \(result.count) 个词条。点一行看详情，再确认或纠正译法。"))
                // 刷新后尽量保留原选中词条的详情，不让用户重新找
                if let termID = self.selectedTermID,
                   let row = result.firstIndex(where: { $0.termID == termID }) {
                    self.tableView.selectRowIndexes(
                        IndexSet(integer: row), byExtendingSelection: false)
                }
            }
        }
    }

    @objc private func runSearch() {
        var query = MemorySearchQuery()
        query.text = searchField.stringValue
        query.windowDays = windowDays
        query.minTranslateCount = Int64(minFreqField.integerValue)
        switch directionPopup.indexOfSelectedItem {
        case 1: query.sourceLang = "en"; query.targetLang = "zh"
        case 2: query.sourceLang = "zh"; query.targetLang = "en"
        default: break
        }
        query.status = ["all", "high_frequency", "hard_candidate",
                        "new_candidate"][max(0, statusPopup.indexOfSelectedItem)]
        load { $0.search(query) }
    }

    @objc private func showHighFrequency() {
        let days = windowDays ?? 7
        load { $0.highFrequencyTerms(windowDays: days, minContexts: 1) }
    }

    @objc private func showHard() {
        let days = windowDays ?? 30
        load { $0.hardTerms(windowDays: days) }
    }

    @objc private func showProfile() {
        let days = windowDays ?? 30
        profileText.string = "加载画像概览中…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let profile = DataLayer.shared.memoryQuery?.profile(windowDays: days)
            let digest = DataLayer.shared.memoryService?.weeklyDigest() ?? "" 
            DispatchQueue.main.async {
                guard let self, let profile else {
                    self?.profileText.string = "画像概览暂不可用。"
                    return
                }
                let sources = profile.topSources
                    .map { "\($0.source) \($0.count)" }.joined(separator: "、")
                let directions = profile.directionCounts
                    .sorted { $0.value > $1.value }
                    .map { "\($0.key) \($0.value)" }.joined(separator: "、")
                self.profileText.string =
                    "近 \(days) 天画像概览（弱信号，不代表能力判定）\n"
                    + "\(profile.evidenceSummary)\n"
                    + "原文点击 \(profile.playOriginalClick)、译文点击 \(profile.playTranslationClick)、"
                    + "自动播放 \(profile.autoPlayCount)\n"
                    + "来源：\(sources.isEmpty ? "无" : sources)\n"
                    + "方向：\(directions.isEmpty ? "无" : directions)\n"
                    + "置信度：\(String(format: "%.2f", profile.confidence))\n\n"
                    + "本地周报摘要（不推送）：\n\(digest)"
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView,
                   viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count, let id = tableColumn?.identifier.rawValue
        else { return nil }
        let st = rows[row]
        let text: String
        switch id {
        case "lemma": text = LongTextLayout.truncated(st.lemma, limit: 60)
        case "lang": text = st.lang == "zh" ? "中文" : (st.lang == "en" ? "英文" : st.lang)
        case "translate": text = "\(st.windowTranslateCount)"
        case "days": text = "\(st.distinctDays)"
        case "tags": text = LongTextLayout.truncated(
            st.tags.joined(separator: ", "), limit: 40)
        default: text = ""
        }
        let field = DesignSystem.truncatingLabel(
            text, font: DesignSystem.secondaryButtonFont,
            color: DesignSystem.protoText)
        field.toolTip = st.lemma
        let cell = NSView()
        cell.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(
                equalTo: cell.leadingAnchor, constant: 8),
            field.trailingAnchor.constraint(
                equalTo: cell.trailingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView,
                   rowViewForRow row: Int) -> NSTableRowView? {
        let view = MemoryRowView()
        view.isOddRow = row % 2 == 1
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        guard row >= 0, row < rows.count else { return }
        selectedTermID = rows[row].termID
        loadDetail(termID: rows[row].termID)
    }

    private func loadDetail(termID: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var detail = DataLayer.shared.memoryQuery?.termDetail(termID: termID)
            if detail != nil {
                detail?.presentation =
                    DataLayer.shared.memoryService?.presentation(termID: termID)
                    ?? TermPresentation()
            }
            let status = DataLayer.shared.memory?.candidateStatus(termID: termID)
                ?? "none"
            let candidate = DataLayer.shared.memory?.pendingCandidate(termID: termID)
            DispatchQueue.main.async {
                guard let self, self.selectedTermID == termID else { return }
                self.selectedDetail = detail
                self.selectedCandidate = candidate
                guard let detail else {
                    self.detailText.string = "这个词条详情暂不可用（记忆检索可能已关闭）。"
                    self.updateDetailButtons(status: status)
                    return
                }
                let apps = detail.contexts
                    .map { "\($0.app.isEmpty ? "未知App" : $0.app) ×\($0.count)" }
                    .joined(separator: "、")
                let translation = detail.presentation.translation.isEmpty
                    ? "暂无可用译法（先翻译一次，或点「纠正译法」直接指定）"
                    : detail.presentation.translation
                self.detailText.string =
                    "词条详情\n\n原文：\(detail.state.lemma)\n\n"
                    + "译法：\(translation)\n"
                    + "译法来源：\(detail.presentation.source.isEmpty ? "暂无" : detail.presentation.source)\n"
                    + "上下文：\(detail.presentation.context.isEmpty ? (apps.isEmpty ? "无" : apps) : detail.presentation.context)\n"
                    + "出现过的 App：\(apps.isEmpty ? "无" : apps)\n\n"
                    + "记录：\(detail.evidenceSummary)\n"
                    + "分类标签（系统按查词情况自动打的分类，如高发/难记）：\(detail.state.tags.isEmpty ? "无" : detail.state.tags.joined(separator: ", "))\n"
                    + "下一步：确认或纠正译法。"
                self.candidateStatusLabel.stringValue =
                    MemoryFlow.candidateStatusText(status: status)
                self.updateDetailButtons(status: status)
            }
        }
    }

    private func updateDetailButtons(status: String = "none") {
        let hasDetail = selectedDetail != nil
        let hasTranslation = !(selectedDetail?.presentation.translation.isEmpty ?? true)
        speakOriginalButton.isEnabled = hasDetail
        masteredButton.isEnabled = hasDetail
        if let termID = selectedTermID {
            masteredButton.title = DataLayer.shared.memoryService?
                .isMastered(termID) == true ? "取消已掌握" : "标记已掌握"
        }
        speakTranslationButton.isEnabled = hasTranslation
        copyDetailButton.isEnabled = hasTranslation
        correctDetailButton.isEnabled = hasDetail
        regenerateDetailButton.isEnabled = hasTranslation
        confirmDetailCandidateButton.title =
            MemoryFlow.candidateButtonTitle(status: status)
        confirmDetailCandidateButton.isEnabled =
            status == "pending" && selectedCandidate != nil
        rejectDetailCandidateButton.isEnabled =
            status == "pending" && selectedCandidate != nil
    }

    private var detailOriginalLang: String {
        selectedDetail?.state.lang == "zh" ? "zh-CN" : "en-US"
    }
    private var detailTranslationLang: String {
        selectedDetail?.state.lang == "zh" ? "en-US" : "zh-CN"
    }

    @objc private func speakDetailOriginal() {
        guard let detail = selectedDetail else { return }
        SpeechService.shared.speak(detail.state.lemma,
                                   language: detailOriginalLang,
                                   kind: .original, trigger: "manual",
                                   entry: "memory")
    }

    @objc private func speakDetailTranslation() {
        guard let detail = selectedDetail,
              !detail.presentation.translation.isEmpty else { return }
        SpeechService.shared.speak(detail.presentation.translation,
                                   language: detailTranslationLang,
                                   kind: .translation, trigger: "manual",
                                   entry: "memory")
    }

    @objc private func regenerateDetailAudio() {
        guard let detail = selectedDetail,
              !detail.presentation.translation.isEmpty else { return }
        regenerateDetailButton.isEnabled = false
        setFeedback("正在重新生成读音…")
        SpeechService.shared.regenerateAudio(
            text: detail.presentation.translation,
            language: detailTranslationLang) { [weak self] _, msg in
            self?.regenerateDetailButton.isEnabled = true
            self?.setFeedback(msg)
        }
    }

    @objc private func copyDetailTranslation() {
        guard let detail = selectedDetail,
              !detail.presentation.translation.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(detail.presentation.translation,
                                       forType: .string)
        setFeedback("已复制译法。")
    }

    @objc private func correctDetail() {
        guard let detail = selectedDetail else { return }
        TeachUI.promptCorrection(original: detail.state.lemma,
                                 current: detail.presentation.translation) {
            [weak self] correct in
            self?.setFeedback("已记住你指定的译法，以后优先使用。")
            if let termID = self?.selectedTermID {
                self?.loadDetail(termID: termID)
            }
            self?.refreshCandidates()
            _ = correct
        }
    }

    // MARK: 第四步 管理

    private func refreshSettings() {
        guard let settings = DataLayer.shared.memoryService?.settings else {
            setFeedback("记忆数据层未就绪（数据库异常时翻译不受影响）。")
            return
        }
        collectCheck.state = settings.collectEnabled ? .on : .off
        retrievalCheck.state = settings.retrievalEnabled ? .on : .off
        injectionCheck.state = settings.injectionEnabled ? .on : .off
        aiAssistCheck.state = settings.aiAssistEnabled ? .on : .off
        if !settings.excludedApps.isEmpty {
            excludedField.placeholderString =
                "已排除：\(settings.excludedApps.sorted().joined(separator: ", "))"
            DesignSystem.stylePlaceholder(excludedField)
        }
    }

    @objc private func toggleCollect() {
        let on = collectCheck.state == .on
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? DataLayer.shared.memoryService?.settings.setCollectEnabled(on)
            DispatchQueue.main.async {
                self?.setFeedback(on ? "记忆采集已开启。" : "记忆采集已关闭，不再写入新记忆。")
            }
        }
    }

    @objc private func toggleRetrieval() {
        let on = retrievalCheck.state == .on
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? DataLayer.shared.memoryService?.settings.setRetrievalEnabled(on)
            DispatchQueue.main.async {
                self?.setFeedback(on ? "允许检索记忆已开启。" : "已关闭检索记忆，翻译不再使用已有记忆。")
                self?.refresh()
            }
        }
    }

    @objc private func toggleInjection() {
        let on = injectionCheck.state == .on
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? DataLayer.shared.memoryService?.settings
                .setInjectionEnabled(on)
            DispatchQueue.main.async {
                self?.setFeedback(on ? "记忆注入翻译已开启。"
                    : "已关闭记忆注入：仍可检索查看，翻译不使用记忆。")
            }
        }
    }

    @objc private func toggleAIAssist() {
        let on = aiAssistCheck.state == .on
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? DataLayer.shared.memoryService?.settings
                .setAIAssistEnabled(on)
            DispatchQueue.main.async {
                self?.setFeedback(on
                    ? "AI 辅助记忆已开启：点「用 AI 生成候选译法」"
                      + "手动触发，确认后才生效。"
                    : "AI 辅助记忆已关闭，本地记忆不受影响。")
            }
        }
    }

    @objc private func toggleMastered() {
        guard let termID = selectedTermID,
              let service = DataLayer.shared.memoryService else {
            setFeedback("先选中一个词条。")
            return
        }
        let target = !service.isMastered(termID)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? service.setMastered(termID, mastered: target)
            DispatchQueue.main.async {
                self?.setFeedback(target
                    ? "已标记已掌握，不再列入难记候选。"
                    : "已取消已掌握标记。")
                self?.loadDetail(termID: termID)
                self?.runSearch()
            }
        }
    }

    @objc private func addExcludedApp() {
        let app = excludedField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty else {
            setFeedback("先填写要排除的 App bundle id。")
            return
        }
        confirm(title: "排除该 App？",
                message: "此后在该 App 中复制不自动翻译、不记录翻译行为，并删除已记录的该 App 事件。手动划词/截图仍可翻译但不采集。关闭记忆采集只停止写入本地记忆，不会停止翻译请求发送。") {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                try? DataLayer.shared.memoryService?.addExcludedApp(app)
                DispatchQueue.main.async {
                    self?.excludedField.stringValue = ""
                    self?.setFeedback("已排除该 App。")
                    self?.refreshSettings()
                    self?.runSearch()
                }
            }
        }
    }

    private func deleteSelectedTerm() {
        guard let termID = selectedTermID else {
            setFeedback("先在第二步选中一个词条。")
            return
        }
        setFeedback("正在删除该词条的全部事件与统计…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? DataLayer.shared.memoryService?.deleteTerm(termID)
            _ = DataLayer.shared.exportMemoryMarkdown()
            DispatchQueue.main.async {
                self?.selectedTermID = nil
                self?.selectedDetail = nil
                self?.detailText.string = "词条已删除。点其他词条看详情。"
                self?.updateDetailButtons()
                self?.setFeedback("选中词条已删除。")
                self?.runSearch()
            }
        }
    }

    private func deleteHistory() {
        setFeedback("正在删除事件日志与翻译历史（词条聚合保留）…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? DataLayer.shared.memoryService?.deleteHistory()
            _ = DataLayer.shared.exportMemoryMarkdown()
            DispatchQueue.main.async {
                self?.setFeedback("历史已删除，词条聚合保留。")
                self?.runSearch()
            }
        }
    }

    private func clearAllMemory() {
        setFeedback("正在清空全部记忆…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? DataLayer.shared.memoryService?.deleteAllMemory()
            _ = DataLayer.shared.exportMemoryMarkdown()
            DispatchQueue.main.async {
                self?.selectedTermID = nil
                self?.selectedDetail = nil
                self?.detailText.string = "全部记忆已清空。"
                self?.updateDetailButtons()
                self?.setFeedback("全部记忆已清空。")
                self?.refreshCandidates()
                self?.runSearch()
            }
        }
    }

    @objc private func exportMemory() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "无感翻译记忆导出.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let data = try? DataLayer.shared.memoryService?.exportJSON()
            DispatchQueue.main.async {
                if let data {
                    try? data.write(to: url)
                    self?.setFeedback("已导出到 \(url.path)")
                } else {
                    self?.setFeedback("导出失败：数据层未就绪。")
                }
            }
        }
    }

    @objc private func exportMarkdown() {
        setFeedback("正在生成 .md 记忆…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let paths = DataLayer.shared.exportMemoryMarkdown()
            DispatchQueue.main.async {
                guard let self else { return }
                if let paths, let first = paths.first {
                    self.setFeedback(
                        "已生成 MEMORY.md / STYLE.md / PROFILE.md："
                        + (first as NSString).deletingLastPathComponent)
                    NSWorkspace.shared.activateFileViewerSelecting(
                        paths.map { URL(fileURLWithPath: $0) })
                } else {
                    self.setFeedback("生成失败：数据层未就绪。")
                }
            }
        }
    }

    private func confirm(title: String, message: String,
                         action: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "确认")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { action() }
    }
}
