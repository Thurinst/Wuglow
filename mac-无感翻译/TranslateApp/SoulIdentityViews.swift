import AppKit
import UniformTypeIdentifiers

/// AI 个性化：Wuglow 的灵魂（Soul）与产品身份（Identity）页。
/// 视觉基准：wuglow-identity-memory-soul-prototype.html（p2k 还原）。
/// Soul = 稳定规则 + 大白话可调项（不暴露 Prompt 编辑）；
/// Identity = 只读产品定义。两者都不存用户画像（那是 Memory）。

private func pageTitle(_ text: String, badge: String,
                       planned: Bool = false,
                       readonly: Bool = false) -> NSView {
    let label = DesignSystem.pageTitle(text)
    let b = DesignSystem.badge(badge, planned: planned, readonly: readonly)
    let row = NSStackView(views: [label, b])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 9
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
}

private func wrappingLabel(_ text: String, font: NSFont,
                           color: NSColor) -> NSTextField {
    DesignSystem.wrappingLabel(text, font: font, color: color)
}

/// 卡片：标题行（可带徽标）+ 内容纵向堆叠，满宽伸缩
private func protoCard(_ title: String, badge: String? = nil,
                       planned: Bool = false,
                       _ views: [NSView]) -> NSView {
    var head: [NSView] = [DesignSystem.cardTitle(title)]
    if let badge { head.append(DesignSystem.badge(badge, planned: planned)) }
    let headRow = NSStackView(views: head)
    headRow.orientation = .horizontal
    headRow.alignment = .centerY
    headRow.spacing = 8
    headRow.translatesAutoresizingMaskIntoConstraints = false
    return DesignSystem.card(
        DesignSystem.cardStack(head: headRow, views: views))
}

/// 页面骨架：标题+描述固定，内容区独立滚动，内距 30，任意缩放自适应
private func scrollingPage(title: NSView, desc: String,
                           body: NSStackView) -> NSView {
    let container = NSView()
    container.translatesAutoresizingMaskIntoConstraints = false
    let descLabel = DesignSystem.pageDescription(desc)
    let scroll = NSScrollView()
    DesignSystem.configureScrollView(scroll, bottomInset: 24)
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.translatesAutoresizingMaskIntoConstraints = false
    body.orientation = .vertical
    body.alignment = .leading
    body.spacing = 16
    body.translatesAutoresizingMaskIntoConstraints = false
    let doc = DesignSystem.FlippedDocumentView()
    doc.translatesAutoresizingMaskIntoConstraints = false
    doc.addSubview(body)
    scroll.documentView = doc
    container.addSubview(title)
    container.addSubview(descLabel)
    container.addSubview(scroll)
    NSLayoutConstraint.activate([
        title.topAnchor.constraint(equalTo: container.topAnchor, constant: 26),
        title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 30),
        title.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -30),
        descLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
        descLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 30),
        descLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -30),
        scroll.topAnchor.constraint(equalTo: descLabel.bottomAnchor, constant: 16),
        scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        body.topAnchor.constraint(equalTo: doc.topAnchor),
        body.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 30),
        body.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -30),
        // p2o：body 高度只由内容决定，绝不等于 doc 高度。旧写法
        // body.bottom == doc.bottom 且 doc >= 视口，内容矮于视口时
        // stack 被迫拉高，NSStackView 把多余高度塞给某个 arranged
        // view（截图页演示区被撑、按钮/grid 与演示重叠，切页反复
        // 重建后帧更乱）。doc 改为 >= body+24 保证可滚动范围。
        body.bottomAnchor.constraint(lessThanOrEqualTo: doc.bottomAnchor, constant: -24),
        doc.heightAnchor.constraint(greaterThanOrEqualTo: body.heightAnchor, constant: 24),
        doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        doc.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor),
    ])
    body.distribution = .fill
    for view in body.arrangedSubviews {
        view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        // 纵向不许被 stack 拉伸/压缩：每块高度 = 自身内容高度
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.required, for: .vertical)
    }
    DesignSystem.preventIntrinsicStretch(body)
    return container
}

private func pin(_ page: NSView, in host: NSView) {
    host.addSubview(page)
    NSLayoutConstraint.activate([
        page.topAnchor.constraint(equalTo: host.topAnchor),
        page.leadingAnchor.constraint(equalTo: host.leadingAnchor),
        page.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        page.bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
}

// MARK: Soul

final class SoulPageView: NSView {
    private var prefs = SoulPreferences.default
    private var segs: [String: DesignSystem.ProtoSegmentedControl] = [:]
    private var switches: [String: DesignSystem.ProtoSwitch] = [:]
    private let previewLabel = wrappingLabel(
        "", font: .systemFont(ofSize: 13), color: DesignSystem.protoText)
    private let statusLabel = wrappingLabel(
        "", font: DesignSystem.hintFont, color: DesignSystem.mutedText)

    /// 说话方式 seg 行：(字段, 标题, 说明, 左选项(false), 右选项(true))
    private static let segFields: [(String, String, String, String, String)] = [
        ("showAlternatives", "解释多少", "只给译文，还是顺带讲清为什么",
         "只给译文", "均衡解释"),
        ("keepTerminology", "术语还是大白话", "专业词优先，还是先让人看懂",
         "通俗易懂", "专业术语"),
        ("accuracyFirst", "英文缩略词", "IVI、ASPICE 这类词保留原文，还是译成中文",
         "译成中文", "保留原文"),
        ("formalStyle", "语气", "解释和提示用什么口吻",
         "温和鼓励", "直接务实"),
    ]
    private static let switchFields: [(String, String, String)] = [
        ("useMemory", "从我的纠正里学习",
         "你改过的译法，以后同语境直接采用"),
        ("explainWhenNeeded", "主动提醒待确认记忆",
         "有新的推断记忆时，在主窗口轻轻提示一次，不弹窗打断"),
    ]

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        load()
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    private func load() {
        let d = UserDefaults.standard
        for (field, key) in SoulPreferences.keys where d.object(forKey: key) != nil {
            prefs.setValue(d.bool(forKey: key), for: field)
        }
    }

    private func save() {
        let d = UserDefaults.standard
        for (field, key) in SoulPreferences.keys {
            d.set(prefs.value(for: field), forKey: key)
        }
        previewLabel.stringValue =
            "原文：Turn down the volume on the IVI.\n\n"
            + "发动车之前，先把车机（IVI）的音量调小。\n"
            + "volume 在汽车语境优先译「音量」，不是「容量」。\n\n"
            + "当前策略：" + prefs.previewText
    }

    private func segRow(_ item: (String, String, String, String, String)) -> NSView {
        let seg = DesignSystem.ProtoSegmentedControl(labels: [item.3, item.4])
        seg.target = self
        seg.action = #selector(segChanged(_:))
        seg.identifier = NSUserInterfaceItemIdentifier(item.0)
        seg.selectedSegment = prefs.value(for: item.0) ? 1 : 0
        seg.segmentDistribution = .fillEqually
        seg.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        seg.translatesAutoresizingMaskIntoConstraints = false
        seg.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        segs[item.0] = seg
        // 与设置页同一 set-row 骨架：控件固定右列、与标题顶对齐
        return DesignSystem.setRow(item.1, item.2, seg)
    }

    private func switchRow(_ item: (String, String, String)) -> NSView {
        let sw = DesignSystem.ProtoSwitch()
        sw.identifier = NSUserInterfaceItemIdentifier(item.0)
        sw.state = prefs.value(for: item.0) ? .on : .off
        sw.target = self
        sw.action = #selector(switchChanged(_:))
        switches[item.0] = sw
        return DesignSystem.setRow(item.1, item.2, sw)
    }

    private func build() {
        let speakCard = protoCard("说话方式", Self.segFields.map { segRow($0) })
        let learnCard = protoCard("学习与提醒",
                                  Self.switchFields.map { switchRow($0) } + [
            DesignSystem.mutedTextLabel(
                "待确认提醒在记忆页处理；推断记忆确认前不生效。"),
        ])
        let previewCard = protoCard("效果预览", [
            previewLabel,
            DesignSystem.mutedTextLabel(
                "预览随左侧设置实时变化；保存即时生效，对应导出文件 STYLE.md。"),
        ])
        var principleViews: [NSView] = [
            DesignSystem.detailRow("规则版本", "Soul v\(SoulRules.version) · 当前生效"),
        ]
        principleViews += SoulRules.corePrinciples.prefix(4).map {
            DesignSystem.mutedTextLabel("• \($0)")
        }
        let versionCard = protoCard("版本", principleViews)
        let saveBtn = DesignSystem.protoButton(
            "保存灵魂设置", primary: true, target: self,
            action: #selector(saveSoul))
        let previewCard2 = protoCard("效果预览", [
            previewLabel,
            DesignSystem.mutedTextLabel(
                "预览随左侧设置实时变化；保存后写入 STYLE.md 并生成新版本。"),
            saveBtn,
        ])
        _ = previewCard
        let leftCol = DesignSystem.vStack([speakCard, learnCard], spacing: 16)
        let rightCol = DesignSystem.vStack([previewCard2, versionCard], spacing: 16)
        let grid = DesignSystem.grid2(leftCol, rightCol)

        let reset = DesignSystem.protoButton(
            "恢复默认", target: self, action: #selector(resetDefaults))
        let exportBtn = DesignSystem.protoButton(
            "导出 STYLE.md", target: self, action: #selector(exportStyleMD))
        let importBtn = DesignSystem.protoButton(
            "导入…", target: self, action: #selector(importStyleMD))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let btnRow = NSStackView(views: [reset, exportBtn, importBtn, spacer])
        btnRow.orientation = .horizontal
        btnRow.spacing = 10
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        let body = NSStackView(views: [grid, btnRow, statusLabel])
        let page = scrollingPage(
            title: pageTitle("人设（灵魂）", badge: "代码已实现，真机未验"),
            desc: "灵魂 = 它怎么说话、怎么在几个译法之间取舍。不用写提示词，"
                + "下面每一项都是大白话，改完立刻预览效果。对应导出文件 STYLE.md。",
            body: body)
        pin(page, in: self)
        save()
    }

    @objc private func saveSoul() {
        save()
        statusLabel.stringValue = "已保存灵魂设置并生效。"
    }

    private func refreshControls() {
        for (field, seg) in segs {
            seg.selectedSegment = prefs.value(for: field) ? 1 : 0
        }
        for (field, sw) in switches {
            sw.state = prefs.value(for: field) ? .on : .off
        }
    }

    @objc private func segChanged(_ sender: DesignSystem.ProtoSegmentedControl) {
        guard let field = sender.identifier?.rawValue else { return }
        prefs.setValue(sender.selectedSegment == 1, for: field)
        save()
    }

    @objc private func switchChanged(_ sender: DesignSystem.ProtoSwitch) {
        guard let field = sender.identifier?.rawValue else { return }
        prefs.setValue(sender.state == .on, for: field)
        save()
    }

    @objc private func resetDefaults() {
        let alert = NSAlert()
        alert.messageText = "恢复默认规则？"
        alert.informativeText = "说话方式恢复出厂默认，你的记忆不受影响。"
        alert.addButton(withTitle: "确认恢复默认")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        prefs = .default
        refreshControls()
        save()
        statusLabel.stringValue = "已恢复默认规则，记忆未受影响。"
    }

    @objc private func exportStyleMD() {
        save()
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/无感翻译/TranslationMemory")
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("STYLE.md")
        let md = "# STYLE\n\n规则版本 \(SoulRules.version)\n\n当前策略：\(prefs.previewText)\n"
        try? md.write(to: url, atomically: true, encoding: .utf8)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func importStyleMD() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.message = "选择此前导出的 STYLE.md，导入前先预览差异"
        guard panel.runModal() == .OK, let url = panel.url,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return }
        var imported = prefs
        if text.contains("准确性优先") { imported.accuracyFirst = true }
        if text.contains("流畅优先") { imported.accuracyFirst = false }
        if text.contains("保留专业术语") { imported.keepTerminology = true }
        if text.contains("显示其他译法") { imported.showAlternatives = true }
        if text.contains("正式表达") { imported.formalStyle = true }
        if text.contains("自然口语") { imported.formalStyle = false }
        if text.contains("必要时补充解释") { imported.explainWhenNeeded = true }
        imported.useMemory = !text.contains("不使用个人记忆")
        let alert = NSAlert()
        alert.messageText = "导入这份 STYLE.md？"
        alert.informativeText = "导入后策略：\(imported.previewText)"
        alert.addButton(withTitle: "确认导入")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        prefs = imported
        refreshControls()
        save()
        statusLabel.stringValue = "已导入 STYLE.md 并生效。"
    }
}

// MARK: Identity

final class IdentityPageView: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    private func identityNavRow() -> NSView {
        let a = DesignSystem.protoButton("去调灵魂 ›", small: true,
            target: self, action: #selector(goSoul))
        let b = DesignSystem.protoButton("去看记忆 ›", small: true,
            target: self, action: #selector(goMemory))
        let row = NSStackView(views: [a, b, NSView()])
        row.orientation = .horizontal; row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }
    @objc private func goSoul() {
        NotificationCenter.default.post(
            name: Notification.Name("wuglow.showPage"), object: "soul")
    }
    @objc private func goMemory() {
        NotificationCenter.default.post(
            name: Notification.Name("wuglow.showPage"), object: "memory")
    }
    private func build() {
        let iconView = NSImageView(image: NSApp.applicationIconImage)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 96).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 96).isActive = true
        let name = DesignSystem.truncatingLabel(
            "\(ProductIdentity.nameZH) \(ProductIdentity.nameEN)",
            font: .systemFont(ofSize: 22, weight: .bold),
            color: DesignSystem.protoText)
        name.alignment = .center
        let sub = DesignSystem.mutedTextLabel(
            "\(ProductIdentity.positioning) · 越用越懂你的个人翻译助手", size: 13.5)
        sub.alignment = .center
        let summary = DesignSystem.mutedTextLabel(
            "划词、截图、主窗口即译；行为沉淀为可查看、可修改、可撤销的个人记忆。"
            + "它服务于你一个人，不把你的数据变成别人的资产。")
        summary.alignment = .center
        let hero = NSStackView(views: [iconView, name, sub, summary])
        hero.orientation = .vertical
        hero.alignment = .centerX
        hero.spacing = 8
        hero.translatesAutoresizingMaskIntoConstraints = false
        summary.widthAnchor.constraint(lessThanOrEqualToConstant: 640).isActive = true

        let isCard = protoCard("它是什么", [
            DesignSystem.detailRow("个人翻译助手", "记忆只属于当前用户"),
            DesignSystem.detailRow("本地优先", "记忆库在本机，导出 .md 可读"),
            DesignSystem.detailRow("可解释", "每次用记忆都能答「为什么」"),
            DesignSystem.detailRow("可撤销", "记忆可拒绝、可删除、同步 .md"),
        ])
        let notCard = protoCard("它不是什么", [
            DesignSystem.detailRow("不是云端画像服务", "不上传行为换推荐"),
            DesignSystem.detailRow("不是水平判定器", "无证据不判定掌握程度"),
            DesignSystem.detailRow("不是系统接管者", "永不困住键盘与屏幕"),
            DesignSystem.detailRow("不是黑箱", "推断标注推断，不冒充事实"),
        ])
        let grid = DesignSystem.grid2(isCard, notCard)
        func lockRow(_ t: String, _ d: String) -> NSView {
            DesignSystem.setRow(t, d, DesignSystem.badge("锁定", readonly: true))
        }
        let linesCard = protoCard("不可改写的底线", badge: "只读", [
            lockRow("系统安全优先于翻译",
                    "Esc / 右键 / 超时随时退出，弹窗与遮罩永不叠加困住用户"),
            lockRow("推断不冒充事实",
                    "系统猜的必须标注来源与可信度，确认前不压过词典首义"),
            lockRow("记忆属于用户",
                    "可查看依据、可修改、可拒绝、可删除；删除级联并同步 .md"),
            lockRow("敏感内容不落盘",
                    "敏感 App 名单内复制不触发、不发送、不写入任何持久化"),
            lockRow("统计不编造",
                    "只记真实事件；自动朗读与手动点击分开，失败不计数"),
        ])
        let bundleID = Bundle.main.bundleIdentifier ?? "com.pudding.wuganfanyi"
        let infoCard = protoCard("身份信息", [
            DesignSystem.detailRow("产品名 / 英文名",
                                   "\(ProductIdentity.nameZH) / \(ProductIdentity.nameEN)"),
            DesignSystem.detailRow("Identity 版本", "Identity v1.0 · 随 App 版本发布"),
            DesignSystem.detailRow("Bundle ID", "\(bundleID)（改名不变）"),
            DesignSystem.detailRow("数据位置",
                                   "~/Library/Application Support/无感翻译/"),
            DesignSystem.mutedTextLabel(
                "想调整说话方式去「Wuglow 的灵魂」；想管理它记住的事去「我的记忆」。"
                + "这一页没有编辑按钮，是故意的。"),
            identityNavRow(),
        ])
        let body = NSStackView(views: [hero, grid, linesCard, infoCard])
        let page = scrollingPage(
            title: pageTitle(SidebarPage.identity.title, badge: "只读",
                             readonly: true),
            desc: "这是 Wuglow 的出厂定义：它是谁、守什么底线。用户设置、灵魂调整"
                + "和记忆学习都不能改写这一页——能改的只有产品新版本。",
            body: body)
        pin(page, in: self)
    }
}

// MARK: 划词 / 截图 / 关于（原型演示卡 + 真实入口）

/// 截图演示渐变区：蓝→青渐变 + 选框 + 结果胶囊（纯演示，不截屏）
private final class GradientDemoView: NSView {
    private let grad = CAGradientLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        grad.colors = [
            NSColor(red: 0.05, green: 0.35, blue: 0.75, alpha: 1).cgColor,
            NSColor(red: 0.10, green: 0.75, blue: 0.70, alpha: 1).cgColor,
        ]
        grad.startPoint = CGPoint(x: 0, y: 1)
        grad.endPoint = CGPoint(x: 1, y: 0)
        grad.cornerRadius = DesignSystem.cardRadius
        // p2o：渐变作 sublayer，不替换 root layer。旧写法 layer = grad
        // 后在 layout 里改 root layer frame，AppKit 在换父视图/切页时
        // 会重置 root layer 几何，渐变绘制位置与 view frame 脱节，
        // 看起来按钮/grid 压在演示区上。
        layer?.cornerRadius = DesignSystem.cardRadius
        layer?.masksToBounds = true
        layer?.addSublayer(grad)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 340).isActive = true
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        func demoLabel(_ text: String, size: CGFloat,
                       weight: NSFont.Weight = .regular) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.font = .systemFont(ofSize: size, weight: weight)
            l.textColor = .white
            l.translatesAutoresizingMaskIntoConstraints = false
            return l
        }
        let dash = demoLabel("Dashboard Settings", size: 15, weight: .semibold)
        let sel = NSView()
        sel.wantsLayer = true
        sel.layer?.borderWidth = 1.25
        sel.layer?.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
        sel.layer?.cornerRadius = DesignSystem.rowRadius
        sel.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        sel.translatesAutoresizingMaskIntoConstraints = false
        let line1 = demoLabel("Brake fluid level: LOW", size: 17, weight: .semibold)
        let line2 = demoLabel("Please service soon", size: 14)
        let capsule = DesignSystem.DynamicColorView()
        capsule.wantsLayer = true
        capsule.layer?.cornerRadius = 15; capsule.layer?.masksToBounds = true
        capsule.dynamicBackground = DesignSystem.cardBackground
        let capsuleLabel = NSTextField(
            labelWithString: "制动液液位：低，请尽快保养 · 本地识别")
        capsuleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        capsuleLabel.textColor = DesignSystem.protoText
        capsuleLabel.translatesAutoresizingMaskIntoConstraints = false
        capsule.addSubview(capsuleLabel)
        capsule.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            capsuleLabel.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            capsuleLabel.leadingAnchor.constraint(
                equalTo: capsule.leadingAnchor, constant: 14),
            capsuleLabel.trailingAnchor.constraint(
                equalTo: capsule.trailingAnchor, constant: -14),
            capsule.heightAnchor.constraint(equalToConstant: 30),
        ])
        for v in [dash, sel, line1, line2, capsule] { addSubview(v) }
        NSLayoutConstraint.activate([
            dash.topAnchor.constraint(equalTo: topAnchor, constant: 28),
            dash.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            sel.topAnchor.constraint(equalTo: dash.bottomAnchor, constant: 36),
            sel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            sel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -120),
            sel.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
            sel.heightAnchor.constraint(equalToConstant: 96),
            line1.topAnchor.constraint(equalTo: sel.topAnchor, constant: 16),
            line1.leadingAnchor.constraint(equalTo: sel.leadingAnchor, constant: 16),
            line2.topAnchor.constraint(equalTo: line1.bottomAnchor, constant: 8),
            line2.leadingAnchor.constraint(equalTo: sel.leadingAnchor, constant: 16),
            capsule.topAnchor.constraint(equalTo: sel.bottomAnchor, constant: 18),
            capsule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            capsule.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
    override func layout() {
        super.layout()
        grad.frame = bounds
    }
}

final class FeaturePageView: NSView {
    enum Kind { case popup, screenshot, about }
    private let kind: Kind
    private let demoPopup = PopupWindow()
    private let statusLabel = wrappingLabel(
        "", font: DesignSystem.hintFont, color: DesignSystem.mutedText)

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        switch kind {
        case .popup: buildPopup()
        case .screenshot: buildScreenshot()
        case .about: buildAbout()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    private func finish(title: String, badge: String, desc: String,
                        views: [NSView]) {
        let body = NSStackView(views: views + [statusLabel])
        let page = scrollingPage(
            title: pageTitle(title, badge: badge), desc: desc, body: body)
        pin(page, in: self)
    }

    private func buttonRow(_ buttons: [NSButton]) -> NSStackView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: buttons + [spacer])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        // p2o：按钮行独立定高，永远在演示区下方占自己一行，不重叠
        row.heightAnchor.constraint(equalToConstant: 34).isActive = true
        row.setContentHuggingPriority(.required, for: .vertical)
        row.setContentCompressionResistancePriority(.required, for: .vertical)
        return row
    }

    // 划词页：例句演示卡（brake 高亮 + 340 弹窗演示）+ grid2
    private func buildPopup() {
        let sentence = NSTextField(labelWithString: "")
        let full = "When the driver presses the brake pedal, the system "
            + "checks the brake fluid level and warns if the volume "
            + "of fluid is too low."
        let attr = NSMutableAttributedString(
            string: full,
            attributes: [.font: NSFont.systemFont(ofSize: 15),
                         .foregroundColor: DesignSystem.protoText])
        if let r = full.range(of: "brake") {
            attr.addAttributes(
                [.backgroundColor: DesignSystem.accent.withAlphaComponent(0.35),
                 .font: NSFont.systemFont(ofSize: 15, weight: .semibold)],
                range: NSRange(r, in: full))
        }
        sentence.attributedStringValue = attr
        sentence.lineBreakMode = .byWordWrapping
        sentence.usesSingleLineMode = false
        sentence.cell?.wraps = true
        sentence.maximumNumberOfLines = 0
        sentence.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sentence.translatesAutoresizingMaskIntoConstraints = false

        // 340 宽弹窗演示
        let close = DesignSystem.truncatingLabel(
            "✕", font: .systemFont(ofSize: 12), color: DesignSystem.mutedText)
        let closeSpacer = NSView()
        closeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let closeRow = NSStackView(views: [closeSpacer, close])
        closeRow.orientation = .horizontal
        closeRow.translatesAutoresizingMaskIntoConstraints = false
        let word = DesignSystem.truncatingLabel(
            "brake", font: .systemFont(ofSize: 19, weight: .bold),
            color: DesignSystem.protoText)
        let phon = DesignSystem.mutedTextLabel("/breɪk/ · 名词")
        let trans = DesignSystem.bodyText("制动器；刹车", size: 14.5)
        let ctxRow = NSStackView(views: [
            DesignSystem.mutedTextLabel("汽车语境常用译法"),
            DesignSystem.badge("语境译法规划中", planned: true),
        ])
        ctxRow.orientation = .horizontal
        ctxRow.alignment = .centerY
        ctxRow.spacing = 8
        ctxRow.translatesAutoresizingMaskIntoConstraints = false
        let speakO = DesignSystem.protoButton(
            "🔊 原文", small: true, target: self,
            action: #selector(demoSpeakOriginal))
        let speakT = DesignSystem.protoButton(
            "🔊 译文", small: true, target: self,
            action: #selector(demoSpeakTranslation))
        let copy = DesignSystem.protoButton(
            "⧉ 复制", small: true, target: self, action: #selector(demoCopy))
        let star = DesignSystem.protoButton(
            "☆", small: true, target: self, action: #selector(showDemoPopup))
        let popupBtns = NSStackView(views: [speakO, speakT, copy, star])
        popupBtns.orientation = .horizontal
        popupBtns.distribution = .fillEqually
        popupBtns.spacing = 8
        popupBtns.translatesAutoresizingMaskIntoConstraints = false
        let popupStack = DesignSystem.vStack(
            [closeRow, word, phon, trans, ctxRow, popupBtns], spacing: 8)
        let popupCard = DesignSystem.card(popupStack)
        popupCard.widthAnchor.constraint(equalToConstant: 340).isActive = true
        let popupWrap = NSStackView(views: [popupCard])
        popupWrap.orientation = .horizontal
        popupWrap.alignment = .centerY
        popupWrap.translatesAutoresizingMaskIntoConstraints = false

        let sentenceCol = DesignSystem.vStack([
            sentence,
            DesignSystem.mutedTextLabel(
                "↑ 在任意应用里选中单词，右侧弹窗出现；长文本自动换行并限高滚动。"),
        ], spacing: 12)
        let demoRow = NSStackView(views: [sentenceCol, popupCard])
        demoRow.orientation = .horizontal
        demoRow.alignment = .centerY
        demoRow.spacing = 24
        demoRow.translatesAutoresizingMaskIntoConstraints = false
        _ = popupWrap
        let demoCard = DesignSystem.card(demoRow)
        let trigger = protoCard("触发方式", badge: "已实现", [
            DesignSystem.bodyText(
                "拖拽划词 / 双击选词可分别开关；先出「译」小按钮，点按才翻译；"
                + "剪贴板兜底核对选区完整性。"),
        ])
        let safety = protoCard("安全退出", badge: "已实现", [
            DesignSystem.bodyText(
                "Esc 全局 + 本地双监听、右键取消、超时自动消失、菜单「紧急取消」。"
                + "弹窗永不抢焦点困住系统。"),
        ])
        let demo = DesignSystem.protoButton(
            "演示划词弹窗", primary: true, target: self,
            action: #selector(showDemoPopup))
        finish(title: SidebarPage.popup.title, badge: "已实现",
               desc: "在任何 App 划词或双击，毛玻璃小弹窗就地出现；Esc 或点外部"
                   + "立即关闭，绝不困住用户（P0 安全红线）。",
               views: [demoCard, DesignSystem.grid2(trigger, safety),
                       buttonRow([demo])])
    }

    // 截图页：渐变演示区 340 高 + grid2
    private func buildScreenshot() {
        let demo = GradientDemoView()
        let start = DesignSystem.protoButton(
            "开始截图翻译", primary: true, target: self,
            action: #selector(startScreenshot))
        let silent = DesignSystem.protoButton(
            "开始静默 OCR", target: self, action: #selector(startSilentOCR))
        let mutex = protoCard("单会话互斥", badge: "已实现", [
            DesignSystem.bodyText(
                "截图进行中再按快捷键无效；遮罩 30 秒超时；识别 20 秒超时；"
                + "过期结果丢弃。框选时按 Esc、右键可取消。"),
        ])
        let modes = protoCard("三模式", badge: "规划中", planned: true, [
            DesignSystem.bodyText(
                "冻结选区 / 动态选区 / 定点预设为规划功能，尚未实现；"
                + "当前交付截图翻译与静默 OCR 真实入口，快捷键 ⌥S / ⌥⇧S。"),
        ])
        finish(title: SidebarPage.screenshot.title, badge: "已实现",
               desc: "⌥S 框选任意区域，本地 OCR 识别后就地出译文，图片不上传。"
                   + "重复按 ⌥S 不叠加变暗，Esc 随时取消。",
               views: [demo, buttonRow([start, silent]),
                       DesignSystem.grid2(mutex, modes)])
    }

    // 关于页（原型 demo 数值，p2q）：hero padding-top 36、logo 96
    // margin-bottom 16、标题 26、版本 margin-top 6、说明限宽 460
    // margin-top 14、按钮 margin-top 20 gap 8、detail 卡限宽 560
    // margin-top 26 居中。删除锁行不加（机主已废除锁）。
    // 居中全部用 centerX 约束钉死，不用 spacer stack（旧写法 spacer
    // 不等宽，detail 卡右偏）。
    private func buildAbout() {
        let iconView = NSImageView(image: NSApp.applicationIconImage)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let name = DesignSystem.truncatingLabel(
            "无感翻译 Wuglow",
            font: .systemFont(ofSize: 26, weight: .bold),
            color: DesignSystem.protoText)
        name.alignment = .center
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "未知"
        let ver = DesignSystem.mutedTextLabel(
            "版本 \(v)（开发版 · 开发包 2.3.0-p3m）· Personal AI Translation Assistant",
            size: 13.5)
        ver.alignment = .center
        let desc = DesignSystem.mutedTextLabel(
            "越用越懂你的个人翻译助手：划词、截图、主窗口即译，行为沉淀为"
            + "可查看、可修改、可撤销的个人记忆。")
        desc.alignment = .center
        let update = DesignSystem.protoButton(
            AppUpdater.shared.updateAvailable ? "检查更新 new" : "检查更新", primary: true, target: self,
            action: #selector(checkUpdates))
        let github = DesignSystem.protoButton(
            "GitHub", target: self, action: #selector(openGitHub))
        for b in [update, github] {
            b.widthAnchor.constraint(
                greaterThanOrEqualToConstant: 118).isActive = true
            b.heightAnchor.constraint(equalToConstant: 38).isActive = true
            b.font = .systemFont(ofSize: 13.5, weight: .semibold)
        }
        let btns = NSStackView(views: [update, github])
        btns.orientation = .horizontal
        btns.alignment = .centerY
        btns.spacing = 8
        btns.translatesAutoresizingMaskIntoConstraints = false

        let bundleID = Bundle.main.bundleIdentifier ?? "com.pudding.wuganfanyi"
        let infoHead = NSView()
        infoHead.identifier = NSUserInterfaceItemIdentifier("noHead")
        infoHead.translatesAutoresizingMaskIntoConstraints = false
        infoHead.heightAnchor.constraint(equalToConstant: 0).isActive = true
        let info = DesignSystem.card(DesignSystem.cardStack(
            head: infoHead, views: [
                DesignSystem.detailRow("Bundle ID", "\(bundleID)（改名不变）"),
                DesignSystem.detailRow("数据位置",
                                       "~/Library/Application Support/无感翻译/"),
                DesignSystem.detailRow("开源协议", "MIT"),
            ]))
        let perm = DesignSystem.protoButton(
            "检查辅助功能权限", target: self, action: #selector(checkPermission))
        statusLabel.alignment = .center

        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        for view in [iconView, name, ver, desc, btns, info, perm,
                     statusLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        let infoWidth = info.widthAnchor.constraint(equalToConstant: 560)
        infoWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: body.topAnchor, constant: 36),
            iconView.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 96),
            iconView.heightAnchor.constraint(equalToConstant: 96),
            name.topAnchor.constraint(
                equalTo: iconView.bottomAnchor, constant: 16),
            name.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            name.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            name.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            ver.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 6),
            ver.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            ver.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            ver.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            desc.topAnchor.constraint(equalTo: ver.bottomAnchor, constant: 14),
            desc.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            desc.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            desc.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            desc.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            btns.topAnchor.constraint(equalTo: desc.bottomAnchor, constant: 20),
            btns.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            info.topAnchor.constraint(equalTo: btns.bottomAnchor, constant: 26),
            info.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            infoWidth,
            info.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            info.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            perm.topAnchor.constraint(equalTo: info.bottomAnchor, constant: 16),
            perm.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            statusLabel.topAnchor.constraint(
                equalTo: perm.bottomAnchor, constant: 10),
            statusLabel.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            statusLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            statusLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            body.bottomAnchor.constraint(
                equalTo: statusLabel.bottomAnchor),
        ])
        let scroll = NSScrollView()
        DesignSystem.configureScrollView(scroll, bottomInset: 24)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = DesignSystem.FlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(body)
        scroll.documentView = doc
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            body.topAnchor.constraint(equalTo: doc.topAnchor),
            body.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 30),
            body.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -30),
            body.bottomAnchor.constraint(
                lessThanOrEqualTo: doc.bottomAnchor, constant: -24),
            doc.heightAnchor.constraint(
                greaterThanOrEqualTo: body.heightAnchor, constant: 24),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            doc.heightAnchor.constraint(
                greaterThanOrEqualTo: scroll.contentView.heightAnchor),
        ])
    }

    @objc private func showDemoPopup() {
        demoPopup.show(original: "brake", near: NSEvent.mouseLocation)
        demoPopup.showResult("制动器；刹车（演示译法）")
        statusLabel.stringValue =
            "演示弹窗已打开：可朗读、复制、点「📌 置顶」固定；置顶后点别处不消失，按 Esc 关闭。"
    }
    @objc private func demoSpeakOriginal() {
        SpeechService.shared.speak("brake", language: "en-US",
                                   kind: .original, trigger: "manual",
                                   entry: "popup")
    }
    @objc private func demoSpeakTranslation() {
        SpeechService.shared.speak("制动器；刹车", language: "zh-CN",
                                   kind: .translation, trigger: "manual",
                                   entry: "popup")
    }
    @objc private func demoCopy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("制动器；刹车", forType: .string)
        statusLabel.stringValue = "已复制演示译法。"
    }
    @objc private func startScreenshot() { ScreenshotOCR.shared.start(silent: false) }
    @objc private func startSilentOCR() { ScreenshotOCR.shared.start(silent: true) }
    @objc private func checkUpdates() { AppUpdater.shared.checkForUpdates() }
    @objc private func openGitHub() {
        if let url = URL(string: "https://github.com/Thurinst/Wuglow") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func checkPermission() {
        statusLabel.stringValue = AXIsProcessTrusted()
            ? "辅助功能权限已开启。"
            : "辅助功能权限未开启：请到系统设置 → 隐私与安全性 → 辅助功能中勾选无感翻译。"
    }
}

// MARK: 人设 / 记忆双卡（p3k）

/// 渐变卡：红（人设）/ 蓝（记忆），整卡可点进详情。
private final class GradientCardView: NSView {
    var onClick: (() -> Void)?
    var isSelectedCard = false { didSet { needsDisplay = true } }
    private let colors: [NSColor]
    init(colors: [NSColor]) {
        self.colors = colors
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: r, xRadius: 18, yRadius: 18)
        NSGradient(colors: colors)?.draw(in: path, angle: -35)
        if isSelectedCard {
            NSColor.white.withAlphaComponent(0.95).setStroke()
            path.lineWidth = 2.5
            path.stroke()
        }
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

private func cardLabel(_ text: String, size: CGFloat,
                       weight: NSFont.Weight = .regular) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = .white
    label.lineBreakMode = .byWordWrapping
    label.maximumNumberOfLines = 2
    label.translatesAutoresizingMaskIntoConstraints = false
    label.setContentCompressionResistancePriority(.defaultLow,
                                                  for: .horizontal)
    return label
}

/// 记忆与灵魂页：顶部人设（红）/ 记忆（蓝）双卡，点卡进详情；
/// 详情内保留原灵魂设置与记忆页全部功能。记忆程度与更新时间
/// 取真实记忆条目/事件数据，无数据如实显示。
final class PersonaMemoryPageView: NSView {
    private let memoryContent: NSView
    private var soulContent: SoulPageView?
    private let detailContainer = NSView()
    private let personaCard = GradientCardView(colors: [
        NSColor(calibratedRed: 1.00, green: 0.36, blue: 0.38, alpha: 1),
        NSColor(calibratedRed: 0.78, green: 0.10, blue: 0.24, alpha: 1),
    ])
    private let memoryCard = GradientCardView(colors: [
        NSColor(calibratedRed: 0.24, green: 0.52, blue: 0.98, alpha: 1),
        NSColor(calibratedRed: 0.10, green: 0.28, blue: 0.82, alpha: 1),
    ])
    private let personaSubtitle = cardLabel("", size: 12.5)
    private let personaFooter = cardLabel("", size: 11.5)
    private let memorySubtitle = cardLabel("记忆程度：加载中…", size: 12.5)
    private let memoryFooter = cardLabel("", size: 11.5)
    private var showingPersona = false

    init(memoryContent: NSView) {
        self.memoryContent = memoryContent
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
        select(persona: false)
        refreshCards()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    private func fillCard(_ card: GradientCardView, symbol: String,
                          title: String, subtitle: NSTextField,
                          footer: NSTextField) {
        // p3m 图标左、文字右两端对齐，不靠左挤
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol,
                             accessibilityDescription: title)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: 26, weight: .semibold)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 34).isActive = true
        let titleLabel = cardLabel(title, size: 16, weight: .bold)
        titleLabel.alignment = .right
        subtitle.alignment = .right
        footer.alignment = .right
        let textStack = NSStackView(views: [titleLabel, subtitle, footer])
        textStack.orientation = .vertical
        textStack.alignment = .trailing
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, spacer, textStack])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(
                equalTo: card.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(
                equalTo: card.trailingAnchor, constant: -18),
            stack.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            stack.topAnchor.constraint(
                greaterThanOrEqualTo: card.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(
                lessThanOrEqualTo: card.bottomAnchor, constant: -10),
        ])
    }

    private func build() {
        let speakCard = protoCard("说话方式", Self.segFields.map { segRow($0) })
        let learnCard = protoCard("学习与提醒",
                                  Self.switchFields.map { switchRow($0) } + [
            DesignSystem.mutedTextLabel(
                "待确认提醒在记忆页处理；推断记忆确认前不生效。"),
        ])
        let previewCard = protoCard("效果预览", [
            previewLabel,
            DesignSystem.mutedTextLabel(
                "预览随左侧设置实时变化；保存即时生效，对应导出文件 STYLE.md。"),
        ])
        var principleViews: [NSView] = [
            DesignSystem.detailRow("规则版本", "Soul v\(SoulRules.version) · 当前生效"),
        ]
        principleViews += SoulRules.corePrinciples.prefix(4).map {
            DesignSystem.mutedTextLabel("• \($0)")
        }
        let versionCard = protoCard("版本", principleViews)
        let saveBtn = DesignSystem.protoButton(
            "保存灵魂设置", primary: true, target: self,
            action: #selector(saveSoul))
        let previewCard2 = protoCard("效果预览", [
            previewLabel,
            DesignSystem.mutedTextLabel(
                "预览随左侧设置实时变化；保存后写入 STYLE.md 并生成新版本。"),
            saveBtn,
        ])
        _ = previewCard
        let leftCol = DesignSystem.vStack([speakCard, learnCard], spacing: 16)
        let rightCol = DesignSystem.vStack([previewCard2, versionCard], spacing: 16)
        let grid = DesignSystem.grid2(leftCol, rightCol)

        let reset = DesignSystem.protoButton(
            "恢复默认", target: self, action: #selector(resetDefaults))
        let exportBtn = DesignSystem.protoButton(
            "导出 STYLE.md", target: self, action: #selector(exportStyleMD))
        let importBtn = DesignSystem.protoButton(
            "导入…", target: self, action: #selector(importStyleMD))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let btnRow = NSStackView(views: [reset, exportBtn, importBtn, spacer])
        btnRow.orientation = .horizontal
        btnRow.spacing = 10
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        let body = NSStackView(views: [grid, btnRow, statusLabel])
        let page = scrollingPage(
            title: pageTitle("人设（灵魂）", badge: "代码已实现，真机未验"),
            desc: "灵魂 = 它怎么说话、怎么在几个译法之间取舍。不用写提示词，"
                + "下面每一项都是大白话，改完立刻预览效果。对应导出文件 STYLE.md。",
            body: body)
        pin(page, in: self)
        save()
    }

    @objc private func saveSoul() {
        save()
        statusLabel.stringValue = "已保存灵魂设置并生效。"
    }

    private func refreshControls() {
        for (field, seg) in segs {
            seg.selectedSegment = prefs.value(for: field) ? 1 : 0
        }
        for (field, sw) in switches {
            sw.state = prefs.value(for: field) ? .on : .off
        }
    }

    @objc private func segChanged(_ sender: DesignSystem.ProtoSegmentedControl) {
        guard let field = sender.identifier?.rawValue else { return }
        prefs.setValue(sender.selectedSegment == 1, for: field)
        save()
    }

    @objc private func switchChanged(_ sender: DesignSystem.ProtoSwitch) {
        guard let field = sender.identifier?.rawValue else { return }
        prefs.setValue(sender.state == .on, for: field)
        save()
    }

    @objc private func resetDefaults() {
        let alert = NSAlert()
        alert.messageText = "恢复默认规则？"
        alert.informativeText = "说话方式恢复出厂默认，你的记忆不受影响。"
        alert.addButton(withTitle: "确认恢复默认")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        prefs = .default
        refreshControls()
        save()
        statusLabel.stringValue = "已恢复默认规则，记忆未受影响。"
    }

    @objc private func exportStyleMD() {
        save()
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/无感翻译/TranslationMemory")
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("STYLE.md")
        let md = "# STYLE\n\n规则版本 \(SoulRules.version)\n\n当前策略：\(prefs.previewText)\n"
        try? md.write(to: url, atomically: true, encoding: .utf8)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func importStyleMD() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.message = "选择此前导出的 STYLE.md，导入前先预览差异"
        guard panel.runModal() == .OK, let url = panel.url,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return }
        var imported = prefs
        if text.contains("准确性优先") { imported.accuracyFirst = true }
        if text.contains("流畅优先") { imported.accuracyFirst = false }
        if text.contains("保留专业术语") { imported.keepTerminology = true }
        if text.contains("显示其他译法") { imported.showAlternatives = true }
        if text.contains("正式表达") { imported.formalStyle = true }
        if text.contains("自然口语") { imported.formalStyle = false }
        if text.contains("必要时补充解释") { imported.explainWhenNeeded = true }
        imported.useMemory = !text.contains("不使用个人记忆")
        let alert = NSAlert()
        alert.messageText = "导入这份 STYLE.md？"
        alert.informativeText = "导入后策略：\(imported.previewText)"
        alert.addButton(withTitle: "确认导入")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        prefs = imported
        refreshControls()
        save()
        statusLabel.stringValue = "已导入 STYLE.md 并生效。"
    }
}

// MARK: Identity

final class IdentityPageView: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    private func identityNavRow() -> NSView {
        let a = DesignSystem.protoButton("去调灵魂 ›", small: true,
            target: self, action: #selector(goSoul))
        let b = DesignSystem.protoButton("去看记忆 ›", small: true,
            target: self, action: #selector(goMemory))
        let row = NSStackView(views: [a, b, NSView()])
        row.orientation = .horizontal; row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }
    @objc private func goSoul() {
        NotificationCenter.default.post(
            name: Notification.Name("wuglow.showPage"), object: "soul")
    }
    @objc private func goMemory() {
        NotificationCenter.default.post(
            name: Notification.Name("wuglow.showPage"), object: "memory")
    }
    private func build() {
        let iconView = NSImageView(image: NSApp.applicationIconImage)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 96).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 96).isActive = true
        let name = DesignSystem.truncatingLabel(
            "\(ProductIdentity.nameZH) \(ProductIdentity.nameEN)",
            font: .systemFont(ofSize: 22, weight: .bold),
            color: DesignSystem.protoText)
        name.alignment = .center
        let sub = DesignSystem.mutedTextLabel(
            "\(ProductIdentity.positioning) · 越用越懂你的个人翻译助手", size: 13.5)
        sub.alignment = .center
        let summary = DesignSystem.mutedTextLabel(
            "划词、截图、主窗口即译；行为沉淀为可查看、可修改、可撤销的个人记忆。"
            + "它服务于你一个人，不把你的数据变成别人的资产。")
        summary.alignment = .center
        let hero = NSStackView(views: [iconView, name, sub, summary])
        hero.orientation = .vertical
        hero.alignment = .centerX
        hero.spacing = 8
        hero.translatesAutoresizingMaskIntoConstraints = false
        summary.widthAnchor.constraint(lessThanOrEqualToConstant: 640).isActive = true

        let isCard = protoCard("它是什么", [
            DesignSystem.detailRow("个人翻译助手", "记忆只属于当前用户"),
            DesignSystem.detailRow("本地优先", "记忆库在本机，导出 .md 可读"),
            DesignSystem.detailRow("可解释", "每次用记忆都能答「为什么」"),
            DesignSystem.detailRow("可撤销", "记忆可拒绝、可删除、同步 .md"),
        ])
        let notCard = protoCard("它不是什么", [
            DesignSystem.detailRow("不是云端画像服务", "不上传行为换推荐"),
            DesignSystem.detailRow("不是水平判定器", "无证据不判定掌握程度"),
            DesignSystem.detailRow("不是系统接管者", "永不困住键盘与屏幕"),
            DesignSystem.detailRow("不是黑箱", "推断标注推断，不冒充事实"),
        ])
        let grid = DesignSystem.grid2(isCard, notCard)
        func lockRow(_ t: String, _ d: String) -> NSView {
            DesignSystem.setRow(t, d, DesignSystem.badge("锁定", readonly: true))
        }
        let linesCard = protoCard("不可改写的底线", badge: "只读", [
            lockRow("系统安全优先于翻译",
                    "Esc / 右键 / 超时随时退出，弹窗与遮罩永不叠加困住用户"),
            lockRow("推断不冒充事实",
                    "系统猜的必须标注来源与可信度，确认前不压过词典首义"),
            lockRow("记忆属于用户",
                    "可查看依据、可修改、可拒绝、可删除；删除级联并同步 .md"),
            lockRow("敏感内容不落盘",
                    "敏感 App 名单内复制不触发、不发送、不写入任何持久化"),
            lockRow("统计不编造",
                    "只记真实事件；自动朗读与手动点击分开，失败不计数"),
        ])
        let bundleID = Bundle.main.bundleIdentifier ?? "com.pudding.wuganfanyi"
        let infoCard = protoCard("身份信息", [
            DesignSystem.detailRow("产品名 / 英文名",
                                   "\(ProductIdentity.nameZH) / \(ProductIdentity.nameEN)"),
            DesignSystem.detailRow("Identity 版本", "Identity v1.0 · 随 App 版本发布"),
            DesignSystem.detailRow("Bundle ID", "\(bundleID)（改名不变）"),
            DesignSystem.detailRow("数据位置",
                                   "~/Library/Application Support/无感翻译/"),
            DesignSystem.mutedTextLabel(
                "想调整说话方式去「Wuglow 的灵魂」；想管理它记住的事去「我的记忆」。"
                + "这一页没有编辑按钮，是故意的。"),
            identityNavRow(),
        ])
        let body = NSStackView(views: [hero, grid, linesCard, infoCard])
        let page = scrollingPage(
            title: pageTitle(SidebarPage.identity.title, badge: "只读",
                             readonly: true),
            desc: "这是 Wuglow 的出厂定义：它是谁、守什么底线。用户设置、灵魂调整"
                + "和记忆学习都不能改写这一页——能改的只有产品新版本。",
            body: body)
        pin(page, in: self)
    }
}

// MARK: 划词 / 截图 / 关于（原型演示卡 + 真实入口）

/// 截图演示渐变区：蓝→青渐变 + 选框 + 结果胶囊（纯演示，不截屏）
private final class GradientDemoView: NSView {
    private let grad = CAGradientLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        grad.colors = [
            NSColor(red: 0.05, green: 0.35, blue: 0.75, alpha: 1).cgColor,
            NSColor(red: 0.10, green: 0.75, blue: 0.70, alpha: 1).cgColor,
        ]
        grad.startPoint = CGPoint(x: 0, y: 1)
        grad.endPoint = CGPoint(x: 1, y: 0)
        grad.cornerRadius = DesignSystem.cardRadius
        // p2o：渐变作 sublayer，不替换 root layer。旧写法 layer = grad
        // 后在 layout 里改 root layer frame，AppKit 在换父视图/切页时
        // 会重置 root layer 几何，渐变绘制位置与 view frame 脱节，
        // 看起来按钮/grid 压在演示区上。
        layer?.cornerRadius = DesignSystem.cardRadius
        layer?.masksToBounds = true
        layer?.addSublayer(grad)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 340).isActive = true
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        func demoLabel(_ text: String, size: CGFloat,
                       weight: NSFont.Weight = .regular) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.font = .systemFont(ofSize: size, weight: weight)
            l.textColor = .white
            l.translatesAutoresizingMaskIntoConstraints = false
            return l
        }
        let dash = demoLabel("Dashboard Settings", size: 15, weight: .semibold)
        let sel = NSView()
        sel.wantsLayer = true
        sel.layer?.borderWidth = 1.25
        sel.layer?.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
        sel.layer?.cornerRadius = DesignSystem.rowRadius
        sel.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        sel.translatesAutoresizingMaskIntoConstraints = false
        let line1 = demoLabel("Brake fluid level: LOW", size: 17, weight: .semibold)
        let line2 = demoLabel("Please service soon", size: 14)
        let capsule = DesignSystem.DynamicColorView()
        capsule.wantsLayer = true
        capsule.layer?.cornerRadius = 15; capsule.layer?.masksToBounds = true
        capsule.dynamicBackground = DesignSystem.cardBackground
        let capsuleLabel = NSTextField(
            labelWithString: "制动液液位：低，请尽快保养 · 本地识别")
        capsuleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        capsuleLabel.textColor = DesignSystem.protoText
        capsuleLabel.translatesAutoresizingMaskIntoConstraints = false
        capsule.addSubview(capsuleLabel)
        capsule.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            capsuleLabel.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            capsuleLabel.leadingAnchor.constraint(
                equalTo: capsule.leadingAnchor, constant: 14),
            capsuleLabel.trailingAnchor.constraint(
                equalTo: capsule.trailingAnchor, constant: -14),
            capsule.heightAnchor.constraint(equalToConstant: 30),
        ])
        for v in [dash, sel, line1, line2, capsule] { addSubview(v) }
        NSLayoutConstraint.activate([
            dash.topAnchor.constraint(equalTo: topAnchor, constant: 28),
            dash.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            sel.topAnchor.constraint(equalTo: dash.bottomAnchor, constant: 36),
            sel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            sel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -120),
            sel.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
            sel.heightAnchor.constraint(equalToConstant: 96),
            line1.topAnchor.constraint(equalTo: sel.topAnchor, constant: 16),
            line1.leadingAnchor.constraint(equalTo: sel.leadingAnchor, constant: 16),
            line2.topAnchor.constraint(equalTo: line1.bottomAnchor, constant: 8),
            line2.leadingAnchor.constraint(equalTo: sel.leadingAnchor, constant: 16),
            capsule.topAnchor.constraint(equalTo: sel.bottomAnchor, constant: 18),
            capsule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            capsule.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
    override func layout() {
        super.layout()
        grad.frame = bounds
    }
}

final class FeaturePageView: NSView {
    enum Kind { case popup, screenshot, about }
    private let kind: Kind
    private let demoPopup = PopupWindow()
    private let statusLabel = wrappingLabel(
        "", font: DesignSystem.hintFont, color: DesignSystem.mutedText)

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        switch kind {
        case .popup: buildPopup()
        case .screenshot: buildScreenshot()
        case .about: buildAbout()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    private func finish(title: String, badge: String, desc: String,
                        views: [NSView]) {
        let body = NSStackView(views: views + [statusLabel])
        let page = scrollingPage(
            title: pageTitle(title, badge: badge), desc: desc, body: body)
        pin(page, in: self)
    }

    private func buttonRow(_ buttons: [NSButton]) -> NSStackView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: buttons + [spacer])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        // p2o：按钮行独立定高，永远在演示区下方占自己一行，不重叠
        row.heightAnchor.constraint(equalToConstant: 34).isActive = true
        row.setContentHuggingPriority(.required, for: .vertical)
        row.setContentCompressionResistancePriority(.required, for: .vertical)
        return row
    }

    // 划词页：例句演示卡（brake 高亮 + 340 弹窗演示）+ grid2
    private func buildPopup() {
        let sentence = NSTextField(labelWithString: "")
        let full = "When the driver presses the brake pedal, the system "
            + "checks the brake fluid level and warns if the volume "
            + "of fluid is too low."
        let attr = NSMutableAttributedString(
            string: full,
            attributes: [.font: NSFont.systemFont(ofSize: 15),
                         .foregroundColor: DesignSystem.protoText])
        if let r = full.range(of: "brake") {
            attr.addAttributes(
                [.backgroundColor: DesignSystem.accent.withAlphaComponent(0.35),
                 .font: NSFont.systemFont(ofSize: 15, weight: .semibold)],
                range: NSRange(r, in: full))
        }
        sentence.attributedStringValue = attr
        sentence.lineBreakMode = .byWordWrapping
        sentence.usesSingleLineMode = false
        sentence.cell?.wraps = true
        sentence.maximumNumberOfLines = 0
        sentence.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sentence.translatesAutoresizingMaskIntoConstraints = false

        // 340 宽弹窗演示
        let close = DesignSystem.truncatingLabel(
            "✕", font: .systemFont(ofSize: 12), color: DesignSystem.mutedText)
        let closeSpacer = NSView()
        closeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let closeRow = NSStackView(views: [closeSpacer, close])
        closeRow.orientation = .horizontal
        closeRow.translatesAutoresizingMaskIntoConstraints = false
        let word = DesignSystem.truncatingLabel(
            "brake", font: .systemFont(ofSize: 19, weight: .bold),
            color: DesignSystem.protoText)
        let phon = DesignSystem.mutedTextLabel("/breɪk/ · 名词")
        let trans = DesignSystem.bodyText("制动器；刹车", size: 14.5)
        let ctxRow = NSStackView(views: [
            DesignSystem.mutedTextLabel("汽车语境常用译法"),
            DesignSystem.badge("语境译法规划中", planned: true),
        ])
        ctxRow.orientation = .horizontal
        ctxRow.alignment = .centerY
        ctxRow.spacing = 8
        ctxRow.translatesAutoresizingMaskIntoConstraints = false
        let speakO = DesignSystem.protoButton(
            "🔊 原文", small: true, target: self,
            action: #selector(demoSpeakOriginal))
        let speakT = DesignSystem.protoButton(
            "🔊 译文", small: true, target: self,
            action: #selector(demoSpeakTranslation))
        let copy = DesignSystem.protoButton(
            "⧉ 复制", small: true, target: self, action: #selector(demoCopy))
        let star = DesignSystem.protoButton(
            "☆", small: true, target: self, action: #selector(showDemoPopup))
        let popupBtns = NSStackView(views: [speakO, speakT, copy, star])
        popupBtns.orientation = .horizontal
        popupBtns.distribution = .fillEqually
        popupBtns.spacing = 8
        popupBtns.translatesAutoresizingMaskIntoConstraints = false
        let popupStack = DesignSystem.vStack(
            [closeRow, word, phon, trans, ctxRow, popupBtns], spacing: 8)
        let popupCard = DesignSystem.card(popupStack)
        popupCard.widthAnchor.constraint(equalToConstant: 340).isActive = true
        let popupWrap = NSStackView(views: [popupCard])
        popupWrap.orientation = .horizontal
        popupWrap.alignment = .centerY
        popupWrap.translatesAutoresizingMaskIntoConstraints = false

        let sentenceCol = DesignSystem.vStack([
            sentence,
            DesignSystem.mutedTextLabel(
                "↑ 在任意应用里选中单词，右侧弹窗出现；长文本自动换行并限高滚动。"),
        ], spacing: 12)
        let demoRow = NSStackView(views: [sentenceCol, popupCard])
        demoRow.orientation = .horizontal
        demoRow.alignment = .centerY
        demoRow.spacing = 24
        demoRow.translatesAutoresizingMaskIntoConstraints = false
        _ = popupWrap
        let demoCard = DesignSystem.card(demoRow)
        let trigger = protoCard("触发方式", badge: "已实现", [
            DesignSystem.bodyText(
                "拖拽划词 / 双击选词可分别开关；先出「译」小按钮，点按才翻译；"
                + "剪贴板兜底核对选区完整性。"),
        ])
        let safety = protoCard("安全退出", badge: "已实现", [
            DesignSystem.bodyText(
                "Esc 全局 + 本地双监听、右键取消、超时自动消失、菜单「紧急取消」。"
                + "弹窗永不抢焦点困住系统。"),
        ])
        let demo = DesignSystem.protoButton(
            "演示划词弹窗", primary: true, target: self,
            action: #selector(showDemoPopup))
        finish(title: SidebarPage.popup.title, badge: "已实现",
               desc: "在任何 App 划词或双击，毛玻璃小弹窗就地出现；Esc 或点外部"
                   + "立即关闭，绝不困住用户（P0 安全红线）。",
               views: [demoCard, DesignSystem.grid2(trigger, safety),
                       buttonRow([demo])])
    }

    // 截图页：渐变演示区 340 高 + grid2
    private func buildScreenshot() {
        let demo = GradientDemoView()
        let start = DesignSystem.protoButton(
            "开始截图翻译", primary: true, target: self,
            action: #selector(startScreenshot))
        let silent = DesignSystem.protoButton(
            "开始静默 OCR", target: self, action: #selector(startSilentOCR))
        let mutex = protoCard("单会话互斥", badge: "已实现", [
            DesignSystem.bodyText(
                "截图进行中再按快捷键无效；遮罩 30 秒超时；识别 20 秒超时；"
                + "过期结果丢弃。框选时按 Esc、右键可取消。"),
        ])
        let modes = protoCard("三模式", badge: "规划中", planned: true, [
            DesignSystem.bodyText(
                "冻结选区 / 动态选区 / 定点预设为规划功能，尚未实现；"
                + "当前交付截图翻译与静默 OCR 真实入口，快捷键 ⌥S / ⌥⇧S。"),
        ])
        finish(title: SidebarPage.screenshot.title, badge: "已实现",
               desc: "⌥S 框选任意区域，本地 OCR 识别后就地出译文，图片不上传。"
                   + "重复按 ⌥S 不叠加变暗，Esc 随时取消。",
               views: [demo, buttonRow([start, silent]),
                       DesignSystem.grid2(mutex, modes)])
    }

    // 关于页（原型 demo 数值，p2q）：hero padding-top 36、logo 96
    // margin-bottom 16、标题 26、版本 margin-top 6、说明限宽 460
    // margin-top 14、按钮 margin-top 20 gap 8、detail 卡限宽 560
    // margin-top 26 居中。删除锁行不加（机主已废除锁）。
    // 居中全部用 centerX 约束钉死，不用 spacer stack（旧写法 spacer
    // 不等宽，detail 卡右偏）。
    private func buildAbout() {
        let iconView = NSImageView(image: NSApp.applicationIconImage)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let name = DesignSystem.truncatingLabel(
            "无感翻译 Wuglow",
            font: .systemFont(ofSize: 26, weight: .bold),
            color: DesignSystem.protoText)
        name.alignment = .center
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "未知"
        let ver = DesignSystem.mutedTextLabel(
            "版本 \(v)（开发版 · 开发包 2.3.0-p3m）· Personal AI Translation Assistant",
            size: 13.5)
        ver.alignment = .center
        let desc = DesignSystem.mutedTextLabel(
            "越用越懂你的个人翻译助手：划词、截图、主窗口即译，行为沉淀为"
            + "可查看、可修改、可撤销的个人记忆。")
        desc.alignment = .center
        let update = DesignSystem.protoButton(
            AppUpdater.shared.updateAvailable ? "检查更新 new" : "检查更新", primary: true, target: self,
            action: #selector(checkUpdates))
        let github = DesignSystem.protoButton(
            "GitHub", target: self, action: #selector(openGitHub))
        for b in [update, github] {
            b.widthAnchor.constraint(
                greaterThanOrEqualToConstant: 118).isActive = true
            b.heightAnchor.constraint(equalToConstant: 38).isActive = true
            b.font = .systemFont(ofSize: 13.5, weight: .semibold)
        }
        let btns = NSStackView(views: [update, github])
        btns.orientation = .horizontal
        btns.alignment = .centerY
        btns.spacing = 8
        btns.translatesAutoresizingMaskIntoConstraints = false

        let bundleID = Bundle.main.bundleIdentifier ?? "com.pudding.wuganfanyi"
        let infoHead = NSView()
        infoHead.identifier = NSUserInterfaceItemIdentifier("noHead")
        infoHead.translatesAutoresizingMaskIntoConstraints = false
        infoHead.heightAnchor.constraint(equalToConstant: 0).isActive = true
        let info = DesignSystem.card(DesignSystem.cardStack(
            head: infoHead, views: [
                DesignSystem.detailRow("Bundle ID", "\(bundleID)（改名不变）"),
                DesignSystem.detailRow("数据位置",
                                       "~/Library/Application Support/无感翻译/"),
                DesignSystem.detailRow("开源协议", "MIT"),
            ]))
        let perm = DesignSystem.protoButton(
            "检查辅助功能权限", target: self, action: #selector(checkPermission))
        statusLabel.alignment = .center

        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        for view in [iconView, name, ver, desc, btns, info, perm,
                     statusLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        let infoWidth = info.widthAnchor.constraint(equalToConstant: 560)
        infoWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: body.topAnchor, constant: 36),
            iconView.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 96),
            iconView.heightAnchor.constraint(equalToConstant: 96),
            name.topAnchor.constraint(
                equalTo: iconView.bottomAnchor, constant: 16),
            name.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            name.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            name.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            ver.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 6),
            ver.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            ver.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            ver.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            desc.topAnchor.constraint(equalTo: ver.bottomAnchor, constant: 14),
            desc.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            desc.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            desc.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            desc.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            btns.topAnchor.constraint(equalTo: desc.bottomAnchor, constant: 20),
            btns.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            info.topAnchor.constraint(equalTo: btns.bottomAnchor, constant: 26),
            info.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            infoWidth,
            info.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            info.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            perm.topAnchor.constraint(equalTo: info.bottomAnchor, constant: 16),
            perm.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            statusLabel.topAnchor.constraint(
                equalTo: perm.bottomAnchor, constant: 10),
            statusLabel.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            statusLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: body.leadingAnchor),
            statusLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: body.trailingAnchor),
            body.bottomAnchor.constraint(
                equalTo: statusLabel.bottomAnchor),
        ])
        let scroll = NSScrollView()
        DesignSystem.configureScrollView(scroll, bottomInset: 24)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = DesignSystem.FlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(body)
        scroll.documentView = doc
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            body.topAnchor.constraint(equalTo: doc.topAnchor),
            body.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 30),
            body.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -30),
            body.bottomAnchor.constraint(
                lessThanOrEqualTo: doc.bottomAnchor, constant: -24),
            doc.heightAnchor.constraint(
                greaterThanOrEqualTo: body.heightAnchor, constant: 24),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            doc.heightAnchor.constraint(
                greaterThanOrEqualTo: scroll.contentView.heightAnchor),
        ])
    }

    @objc private func showDemoPopup() {
        demoPopup.show(original: "brake", near: NSEvent.mouseLocation)
        demoPopup.showResult("制动器；刹车（演示译法）")
        statusLabel.stringValue =
            "演示弹窗已打开：可朗读、复制、点「📌 置顶」固定；置顶后点别处不消失，按 Esc 关闭。"
    }
    @objc private func demoSpeakOriginal() {
        SpeechService.shared.speak("brake", language: "en-US",
                                   kind: .original, trigger: "manual",
                                   entry: "popup")
    }
    @objc private func demoSpeakTranslation() {
        SpeechService.shared.speak("制动器；刹车", language: "zh-CN",
                                   kind: .translation, trigger: "manual",
                                   entry: "popup")
    }
    @objc private func demoCopy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("制动器；刹车", forType: .string)
        statusLabel.stringValue = "已复制演示译法。"
    }
    @objc private func startScreenshot() { ScreenshotOCR.shared.start(silent: false) }
    @objc private func startSilentOCR() { ScreenshotOCR.shared.start(silent: true) }
    @objc private func checkUpdates() { AppUpdater.shared.checkForUpdates() }
    @objc private func openGitHub() {
        if let url = URL(string: "https://github.com/Thurinst/Wuglow") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func checkPermission() {
        statusLabel.stringValue = AXIsProcessTrusted()
            ? "辅助功能权限已开启。"
            : "辅助功能权限未开启：请到系统设置 → 隐私与安全性 → 辅助功能中勾选无感翻译。"
    }
}

// MARK: 人设 / 记忆双卡（p3k）

/// 渐变卡：红（人设）/ 蓝（记忆），整卡可点进详情。
private final class GradientCardView: NSView {
    var onClick: (() -> Void)?
    var isSelectedCard = false { didSet { needsDisplay = true } }
    private let colors: [NSColor]
    init(colors: [NSColor]) {
        self.colors = colors
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: r, xRadius: 18, yRadius: 18)
        NSGradient(colors: colors)?.draw(in: path, angle: -35)
        if isSelectedCard {
            NSColor.white.withAlphaComponent(0.95).setStroke()
            path.lineWidth = 2.5
            path.stroke()
        }
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

private func cardLabel(_ text: String, size: CGFloat,
                       weight: NSFont.Weight = .regular) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = .white
    label.lineBreakMode = .byWordWrapping
    label.maximumNumberOfLines = 2
    label.translatesAutoresizingMaskIntoConstraints = false
    label.setContentCompressionResistancePriority(.defaultLow,
                                                  for: .horizontal)
    return label
}

/// 记忆与灵魂页：顶部人设（红）/ 记忆（蓝）双卡，点卡进详情；
/// 详情内保留原灵魂设置与记忆页全部功能。记忆程度与更新时间
/// 取真实记忆条目/事件数据，无数据如实显示。
final class PersonaMemoryPageView: NSView {
    private let memoryContent: NSView
    private var soulContent: SoulPageView?
    private let detailContainer = NSView()
    private let personaCard = GradientCardView(colors: [
        NSColor(calibratedRed: 1.00, green: 0.36, blue: 0.38, alpha: 1),
        NSColor(calibratedRed: 0.78, green: 0.10, blue: 0.24, alpha: 1),
    ])
    private let memoryCard = GradientCardView(colors: [
        NSColor(calibratedRed: 0.24, green: 0.52, blue: 0.98, alpha: 1),
        NSColor(calibratedRed: 0.10, green: 0.28, blue: 0.82, alpha: 1),
    ])
    private let personaSubtitle = cardLabel("", size: 12.5)
    private let personaFooter = cardLabel("", size: 11.5)
    private let memorySubtitle = cardLabel("记忆程度：加载中…", size: 12.5)
    private let memoryFooter = cardLabel("", size: 11.5)
    private var showingPersona = false

    init(memoryContent: NSView) {
        self.memoryContent = memoryContent
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
        select(persona: false)
        refreshCards()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    private func fillCard(_ card: GradientCardView, symbol: String,
                          title: String, subtitle: NSTextField,
                          footer: NSTextField) {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol,
                             accessibilityDescription: title)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: 20, weight: .semibold)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        let titleLabel = cardLabel(title, size: 16, weight: .bold)
        let stack = NSStackView(views: [icon, titleLabel, subtitle, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(
                equalTo: card.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(
                equalTo: card.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(
                equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(
                lessThanOrEqualTo: card.bottomAnchor, constant: -14),
        ])
    }

    private func build() {
        fillCard(personaCard, symbol: "person.crop.circle.fill",
                 title: "人设", subtitle: personaSubtitle,
                 footer: personaFooter)
        fillCard(memoryCard, symbol: "brain.head.profile",
                 title: "记忆", subtitle: memorySubtitle,
                 footer: memoryFooter)
        // p3l 点击不切页：查看对应 MD 真实内容（人设 STYLE / 记忆 MEMORY）
        personaCard.onClick = { [weak self] in self?.showMarkdown(persona: true) }
        memoryCard.onClick = { [weak self] in self?.showMarkdown(persona: false) }
        let header = NSStackView(views: [personaCard, memoryCard])
        header.orientation = .horizontal
        header.distribution = .fillEqually
        header.spacing = 16
        header.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        addSubview(detailContainer)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(
                equalTo: topAnchor, constant: 20),
            header.leadingAnchor.constraint(
                equalTo: leadingAnchor, constant: 30),
            header.trailingAnchor.constraint(
                equalTo: trailingAnchor, constant: -30),
            header.heightAnchor.constraint(equalToConstant: 72),
            detailContainer.topAnchor.constraint(
                equalTo: header.bottomAnchor, constant: 8),
            detailContainer.leadingAnchor.constraint(
                equalTo: leadingAnchor),
            detailContainer.trailingAnchor.constraint(
                equalTo: trailingAnchor),
            detailContainer.bottomAnchor.constraint(
                equalTo: bottomAnchor),
        ])
        pin(memoryContent, in: detailContainer)
    }

    private func select(persona: Bool) {
        showingPersona = persona
        personaCard.isSelectedCard = persona
        memoryCard.isSelectedCard = !persona
        if persona {
            if soulContent == nil {
                let soul = SoulPageView()
                soulContent = soul
                pin(soul, in: detailContainer)
            }
            soulContent?.isHidden = false
            memoryContent.isHidden = true
        } else {
            soulContent?.isHidden = true
            memoryContent.isHidden = false
        }
        refreshCards()
    }

    private var mdWindow: NSWindow?
    private func showMarkdown(persona: Bool) {
        let title = persona ? "人设 · STYLE.md" : "记忆 · MEMORY.md"
        let content = DataLayer.shared.markdownContent(persona: persona)
            ?? "记忆服务未就绪，暂无内容。"
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                           styleMask: [.titled, .closable, .resizable],
                           backing: .buffered, defer: false)
        win.title = title
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // p3m NSTextView 必须给初始 frame+容器跟随宽度，否则 sheet 里零尺寸空内容
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 500))
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        text.textColor = DesignSystem.protoText
        text.backgroundColor = DesignSystem.cardBackground
        text.string = content.isEmpty ? "（暂无内容）" : content
        text.textContainerInset = NSSize(width: 16, height: 16)
        text.minSize = NSSize(width: 0, height: 500)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                              height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(
            width: 640, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = text
        scroll.contentView.scroll(to: .zero)
        let editBtn = NSButton(title: persona ? "修改人设" : "管理记忆",
                               target: self, action: #selector(mdEdit))
        editBtn.tag = persona ? 1 : 0
        let closeBtn = NSButton(title: "关闭", target: self,
                                action: #selector(mdClose))
        let row = NSStackView(views: [editBtn, NSView(), closeBtn])
        row.orientation = .horizontal
        row.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(scroll); root.addSubview(row)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: row.topAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            row.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])
        win.contentView = root
        mdWindow = win
        if let parent = window {
            parent.beginSheet(win) { [weak self] _ in self?.mdWindow = nil }
        } else {
            win.center(); win.makeKeyAndOrderFront(nil)
        }
    }
    @objc private func mdClose() {
        if let win = mdWindow {
            if let parent = win.sheetParent { parent.endSheet(win) }
            else { win.close() }
        }
        mdWindow = nil
    }
    @objc private func mdEdit(_ sender: NSButton) {
        mdClose()
        select(persona: sender.tag == 1)
    }

    /// 刷新双卡真实数据：人设取当前 Soul 偏好；记忆程度/更新时间
    /// 取全时记忆画像（词条数/事件数/最近事件时间），无数据如实显示。
    func refreshCards() {
        let prefs = SoulPreferences.current
        let customized = prefs != SoulPreferences.default
        personaSubtitle.stringValue = customized
            ? "已设置人设：\(prefs.previewText)"
            : "已设置人设：默认人设（\(prefs.previewText)）"
        personaFooter.stringValue = "点此查看 STYLE.md"
        memoryFooter.stringValue = "点此查看 MEMORY.md"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let profile = DataLayer.shared.memoryQuery?
                .profile(windowDays: nil)
            DispatchQueue.main.async {
                guard let self else { return }
                guard let profile else {
                    self.memorySubtitle.stringValue =
                        "记忆程度：暂无数据（记忆服务未就绪）"
                    return
                }
                if profile.evidenceSummary == "记忆检索已关闭" {
                    self.memorySubtitle.stringValue =
                        "记忆程度：记忆检索已关闭，开启后显示"
                    return
                }
                let updated: String
                if let date = profile.lastUpdated {
                    let fmt = DateFormatter()
                    fmt.dateFormat = "yyyy-MM-dd HH:mm"
                    updated = "更新于 \(fmt.string(from: date))"
                } else {
                    updated = "暂无更新记录"
                }
                self.memorySubtitle.stringValue =
                    MemoryDegree.summary(termCount: profile.termCount,
                                         eventCount: profile.eventCount)
                    + "\n" + updated
            }
        }
    }
}
