import AppKit

/// 无感翻译设计系统
///
/// 方向：Apple 原生 App + Things 3 / Linear 的克制、精致风格。
/// 不是换个配色，而是一套统一的视觉语言：所有页面、所有组件都按这里的定义来，不许各处各自发挥。
///
/// 原则（用户 2026-12-09 立的标准）：
/// - 颜色全部用语义色（labelColor / secondaryLabelColor / separatorColor / controlAccentColor 等），
///   深色与浅色模式自动适配，不写死十六进制，不搞自定义渐变。
/// - 字体全部用 SF 系统字体，层级分明：译文是主角（16pt），原文 15pt，列表标题 13pt，辅助信息 11pt。
///   字号、字重、行高三者一起定，不只定字号。
/// - 间距用 4pt 基线网格：4 / 8 / 12 / 16 / 20 / 24，有目的的留白，不留无意义的大面积空白。
/// - 圆角克制：输入区 8pt，按钮 6pt；不把所有内容都装进圆角卡片，不滥用玻璃拟态与投影。
/// - 图标统一用 SF Symbols，单色（次要色），同一页面同一粗细；只有主操作用 accent 色。
/// - 按钮分主次：全窗口只有一个主操作（accent 底 + 白字），其余都是安静的次要操作（无边框文字或图标按钮）。
/// - 状态要完整：空数据、加载中、错误、选中、禁用都有明确的视觉表现，不只做正常状态。
enum DesignSystem {
    // MARK: 间距（4pt 基线网格）
    static let space4: CGFloat = 4
    static let space8: CGFloat = 8
    static let space12: CGFloat = 12
    static let space16: CGFloat = 16
    static let space20: CGFloat = 20
    static let space24: CGFloat = 24

    // MARK: 尺寸
    /// 侧边栏宽度
    static let sidebarWidth: CGFloat = 216
    /// 图标按钮尺寸（28pt，好点）
    static let iconButtonSize: CGFloat = 28
    /// 图标按钮里的 SF Symbol 字号
    static let iconSymbolSize: CGFloat = 15
    /// 输入区固定高度；译文区自适应撑满剩余空间，是视觉主角
    static let inputHeight: CGFloat = 140
    static let outputMinHeight: CGFloat = 120
    /// 历史记录行高
    static let historyRowHeight: CGFloat = 52
    /// 输入区圆角（克制，不用大圆角卡片）
    static let fieldRadius: CGFloat = 10
    // p2x 圆角统一令牌：全 App 只用这五档，不再各处自定数值。
    // 卡片 14 / 卡内内框（表格、详情、输入）10 / 按钮控件 9 /
    // 小按钮与行选中 7~8 / 胶囊徽标按高一半。
    static let cardRadius: CGFloat = 14
    static let innerRadius: CGFloat = 10
    static let controlRadius: CGFloat = 9
    static let smallRadius: CGFloat = 7
    static let rowRadius: CGFloat = 8
    /// 描边统一细线宽（p2x：白色描边变细，配合 protoBorder alpha 降低）
    static let hairlineWidth: CGFloat = 0.75

    // MARK: 字体（SF 系统字体，字号 + 字重一起定）

    // MARK: 原型组件（p2k：与 HTML 同尺寸/字号/间距）
    static func badge(_ text: String, planned: Bool = false, readonly: Bool = false) -> NSView {
        // 胶囊容器+居中标签：NSTextField 固定高时文字靠上（p2q 机主标注），
        // 且 layer cgColor 是外观快照、切深浅色冻结。容器动态色+标签 centerY。
        let box = DynamicColorView(); box.wantsLayer = true
        box.layer?.cornerRadius = 9; box.layer?.masksToBounds = true
        box.dynamicBackground = readonly ? card2Background
            : (planned ? protoAmber : protoGreen).withAlphaComponent(0.16)
        if readonly || planned {
            box.layer?.borderWidth = hairlineWidth; box.dynamicBorder = protoBorder
        }
        let b = NSTextField(labelWithString: text)
        b.font = .systemFont(ofSize: 10.5, weight: .bold)
        b.textColor = readonly ? mutedText : (planned ? protoAmber : protoGreen)
        b.lineBreakMode = .byTruncatingTail; b.maximumNumberOfLines = 1
        b.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(b); box.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            b.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            b.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            b.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            box.heightAnchor.constraint(equalToConstant: 18),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return box
    }
    static func cardTitle(_ text: String) -> NSTextField {
        truncatingLabel(text, font: .systemFont(ofSize: 14.5, weight: .semibold), color: protoText)
    }
    static func bodyText(_ text: String, size: CGFloat = 13, color: NSColor? = nil) -> NSTextField {
        wrappingLabel(text, font: .systemFont(ofSize: size), color: color ?? protoText)
    }
    static func mutedTextLabel(_ text: String, size: CGFloat = 12.5) -> NSTextField {
        wrappingLabel(text, font: .systemFont(ofSize: size), color: mutedText)
    }

    /// 原型 --green #30d158（开关开启色）
    static var protoGreen: NSColor {
        NSColor(red: 0.188, green: 0.820, blue: 0.345, alpha: 1)
    }

    static var protoAmber: NSColor { NSColor(red: 1, green: 0.624, blue: 0.039, alpha: 1) } // --amber #ff9f0a
    static var protoRed: NSColor { NSColor(red: 1, green: 0.271, blue: 0.227, alpha: 1) } // --red #ff453a
    static var protoPurple: NSColor { NSColor(red: 0.749, green: 0.353, blue: 0.949, alpha: 1) } // --purple #bf5af2

    /// 原型 .switch：44×26、开启绿 #30d158、关 card2 底+边框、白圆钮 20。
    /// NSSwitch 是系统蓝且不可改色，与 demo 不一致，故自绘；
    /// 接口与 NSSwitch 对齐（state/target/action/isEnabled），
    /// 程序设 state 不触发 action，点击才触发。
    final class ProtoSwitch: NSControl {
        var state: NSControl.StateValue = .off {
            didSet {
                needsDisplay = true
                setAccessibilityValue(state == .on ? 1 : 0)
            }
        }
        override var isEnabled: Bool {
            didSet { needsDisplay = true }
        }
        override var intrinsicContentSize: NSSize { NSSize(width: 44, height: 26) }
        override var acceptsFirstResponder: Bool { isEnabled }
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            translatesAutoresizingMaskIntoConstraints = false
            setContentHuggingPriority(.required, for: .horizontal)
            setContentCompressionResistancePriority(.required, for: .horizontal)
            setAccessibilityRole(.checkBox)
            setAccessibilityValue(0)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
        override func draw(_ dirtyRect: NSRect) {
            let on = state == .on
            let track = NSRect(x: 0.5, y: 0.5, width: 43, height: 25)
            let path = NSBezierPath(roundedRect: track, xRadius: 12.5, yRadius: 12.5)
            (isPressed ? pressedBackground
                        : (on ? protoGreen : card2Background))
                .withAlphaComponent(isEnabled ? 1 : 0.45).setFill()
            path.fill()
            if !on {
                protoBorder.withAlphaComponent(isEnabled ? 1 : 0.45).setStroke()
                path.lineWidth = hairlineWidth
                path.stroke()
            }
            // 原型钮：20 圆，关 left 2、开 left 20（相对内框），
            // 换算到视图坐标 3 / 21，上下各 3
            let knob = NSRect(x: on ? 21 : 3, y: 3, width: 20, height: 20)
            NSColor.black.withAlphaComponent(0.18).setFill()
            NSBezierPath(ovalIn: knob.offsetBy(dx: 0, dy: -1)).fill()
            NSColor.white.withAlphaComponent(isEnabled ? 1 : 0.6).setFill()
            NSBezierPath(ovalIn: knob).fill()
            if window?.firstResponder === self {
                accent.setStroke()
                let ring = NSBezierPath(
                    roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: 13, yRadius: 13)
                ring.lineWidth = 2
                ring.stroke()
            }
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
        private func toggle() {
            guard isEnabled else { return }
            state = state == .on ? .off : .on
            if let action { NSApp.sendAction(action, to: target, from: self) }
        }
        private var isPressed = false { didSet { needsDisplay = true } }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            isPressed = true; displayIfNeeded(); toggle()
        }
        override func mouseUp(with event: NSEvent) { isPressed = false }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 49 || event.keyCode == 36 { toggle() }
            else { super.keyDown(with: event) }
        }
        override func becomeFirstResponder() -> Bool {
            needsDisplay = true
            return super.becomeFirstResponder()
        }
        override func resignFirstResponder() -> Bool {
            needsDisplay = true
            return super.resignFirstResponder()
        }
    }

    /// 原型 .set-row：左标题（13.5 半粗）+ 说明（12.5 muted，margin-top 2），
    /// 右控件固定右列、与标题行顶对齐（padding 13、gap 14、底分隔线）。
    /// 控件位置只由行宽决定，绝不跟说明文字长短跑（p2q 机主反馈根因：
    /// 旧横向 stack 里文字区不伸缩，开关紧贴文字右侧）。
    static func setRow(_ title: String, _ desc: String,
                       _ control: NSView) -> NSView {
        let t = truncatingLabel(
            title, font: .systemFont(ofSize: 13.5, weight: .semibold),
            color: protoText)
        var texts: [NSView] = [t]
        if !desc.isEmpty { texts.append(mutedTextLabel(desc)) }
        let textStack = vStack(texts, spacing: 2)
        control.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.identifier = NSUserInterfaceItemIdentifier("setRow")
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(textStack)
        container.addSubview(control)
        let divider = DynamicColorView()
        divider.identifier = NSUserInterfaceItemIdentifier("setRowDivider")
        divider.dynamicBackground = protoBorder
        divider.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(divider)
        NSLayoutConstraint.activate([
            textStack.topAnchor.constraint(
                equalTo: container.topAnchor, constant: 13),
            textStack.leadingAnchor.constraint(
                equalTo: container.leadingAnchor),
            // 文字区占满控件左侧全部宽度：说明只在左列内换行
            textStack.trailingAnchor.constraint(
                equalTo: control.leadingAnchor, constant: -14),
            control.topAnchor.constraint(
                equalTo: container.topAnchor, constant: 13),
            control.trailingAnchor.constraint(
                equalTo: container.trailingAnchor),
            textStack.bottomAnchor.constraint(
                equalTo: container.bottomAnchor, constant: -13),
            control.bottomAnchor.constraint(
                lessThanOrEqualTo: container.bottomAnchor, constant: -13),
            divider.leadingAnchor.constraint(
                equalTo: container.leadingAnchor),
            divider.trailingAnchor.constraint(
                equalTo: container.trailingAnchor),
            divider.bottomAnchor.constraint(
                equalTo: container.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
        return container
    }

    /// 卡片内容堆叠：set-row 自带 13 上下 padding 与分隔线，
    /// 行间不再叠加 stack spacing；普通视图（说明/字段行）上下各补 6；
    /// 最后一行 set-row 去分隔线（原型 .set-row:last-child）。
    static func cardStack(head: NSView, views: [NSView]) -> NSStackView {
        let wrapped: [NSView] = views.map { view in
            if view.identifier?.rawValue == "setRow" { return view }
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            view.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 6),
                view.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
                (view is NSButton || view is ProtoSwitch
                    ? view.trailingAnchor.constraint(
                        lessThanOrEqualTo: wrap.trailingAnchor)
                    : view.trailingAnchor.constraint(
                        equalTo: wrap.trailingAnchor)),
                view.bottomAnchor.constraint(
                    equalTo: wrap.bottomAnchor, constant: -6),
            ])
            return wrap
        }
        if let last = wrapped.last(where: {
            $0.identifier?.rawValue == "setRow" && !$0.isHidden
        }) {
            for sub in last.subviews
            where sub.identifier?.rawValue == "setRowDivider" {
                sub.isHidden = true
            }
        }
        let stack = vStack([head] + wrapped, spacing: 0)
        for view in stack.arrangedSubviews {
            view.setContentHuggingPriority(.required, for: .vertical)
        }
        // 原型 .card h3 margin-bottom 12；无标题卡（关于 detail）不加
        if head.identifier?.rawValue != "noHead" {
            stack.setCustomSpacing(12, after: head)
        }
        return stack
    }
    /// 原型 .btn：自绘（NSButton rounded 是系统灰胶囊，与 demo card2 底+
    /// 边框+9 圆角不一致）；宽=文字+32（small +22），高 34/28，文字居中。
    // 非 final：SettingsView.HotkeyRecordButton 继承它做快捷键录制钮（p2z）
    class ProtoButton: NSButton {
        var primary = false; var smallBtn = false; var danger = false
        // p2u 按下动效：高亮+内缩，松开恢复，点击可感知
        private(set) var isPressed = false {
            didSet { needsDisplay = true }
        }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { super.mouseDown(with: event); return }
            isPressed = true
            displayIfNeeded()
            super.mouseDown(with: event) // 内部 tracking，松开后返回并触发 action
            isPressed = false
        }
        override var title: String {
            didSet { invalidateIntrinsicContentSize(); needsDisplay = true }
        }
        override var intrinsicContentSize: NSSize {
            let w = (title as NSString).size(
                withAttributes: [.font: font ?? .systemFont(ofSize: 13)]).width
            return NSSize(width: ceil(w) + (smallBtn ? 22 : 32)
                            + (image == nil ? 0 : 21),
                          height: smallBtn ? 28 : 34)
        }
        override func draw(_ dirtyRect: NSRect) {
            let pressed = isPressed || isHighlighted
            let r = bounds.insetBy(dx: pressed ? 1.5 : 0.5,
                                   dy: pressed ? 1.5 : 0.5)
            let path = NSBezierPath(roundedRect: r,
                                    xRadius: smallBtn ? smallRadius : controlRadius,
                                    yRadius: smallBtn ? smallRadius : controlRadius)
            let alpha: CGFloat = isEnabled ? 1 : 0.45
            // p3i 机主：按钮未按不常亮（主按钮也不蓝底），仅按下 accent 亮住
            let base = pressed ? accent : card2Background
            base.withAlphaComponent(alpha).setFill()
            path.fill()
            if true {
                protoBorder.withAlphaComponent(alpha).setStroke()
                path.lineWidth = hairlineWidth; path.stroke()
            }
            let color = (pressed ? NSColor.white
                         : danger ? protoRed : protoText).withAlphaComponent(alpha)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? .systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: color]
            let size = (title as NSString).size(withAttributes: attrs)
            var textX = (bounds.width - size.width) / 2
            if let image {
                let iw: CGFloat = 15
                textX = (bounds.width - size.width - iw - 6) / 2 + iw + 6
                image.draw(in: NSRect(
                    x: textX - iw - 6, y: (bounds.height - iw) / 2,
                    width: iw, height: iw))
            }
            (title as NSString).draw(
                at: NSPoint(x: textX,
                            y: (bounds.height - size.height) / 2),
                withAttributes: attrs)
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance(); needsDisplay = true
        }
    }
    static func protoButton(_ title: String, primary: Bool = false, small: Bool = false,
                            danger: Bool = false,
                            target: AnyObject?, action: Selector) -> NSButton {
        let b = ProtoButton(title: title, target: target, action: action)
        b.primary = primary; b.smallBtn = small; b.danger = danger
        b.isBordered = false
        b.font = .systemFont(ofSize: small ? 12.5 : 13, weight: .semibold)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }

    /// p2z 按下动效覆盖：无边框图标/文字按钮（历史工具栏、删除、
    /// 弹窗关闭、划词「译」）按下 accent 浅底亮住、松开恢复，
    /// 与 ProtoButton 同口径，不再只有系统高亮或无反馈。
    class PressablePlainButton: NSButton {
        private(set) var isPressed = false {
            didSet { needsDisplay = true }
        }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { super.mouseDown(with: event); return }
            isPressed = true
            displayIfNeeded()
            super.mouseDown(with: event)
            isPressed = false
        }
        override func draw(_ dirtyRect: NSRect) {
            if isPressed || isHighlighted {
                pressedBackground.setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                             xRadius: smallRadius,
                             yRadius: smallRadius).fill()
            }
            super.draw(dirtyRect)
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance(); needsDisplay = true
        }
    }

    /// p2z 原型分段控件：替代 NSSegmentedControl 系统灰胶囊。
    /// card2 轨 + 选中 accent 填充 + 按下亮住；接口与旧用法对齐
    /// （labels/selectedSegment/target/action/identifier）。
    final class ProtoSegmentedControl: NSControl {
        let labels: [String]
        enum SegmentDistribution { case fillEqually, fit }
        var segmentDistribution: SegmentDistribution = .fillEqually
        var selectedSegment: Int = 0 {
            didSet {
                needsDisplay = true
                setAccessibilityValue(selectedSegment)
            }
        }
        private var pressedSegment: Int? {
            didSet { needsDisplay = true }
        }
        init(labels: [String]) {
            self.labels = labels
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            setAccessibilityRole(.radioGroup)
            setAccessibilityValue(0)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
        override var intrinsicContentSize: NSSize {
            let w = labels.reduce(CGFloat(0)) {
                $0 + ($1 as NSString).size(withAttributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold)
                ]).width + 30
            }
            return NSSize(width: max(160, w), height: 30)
        }
        override var acceptsFirstResponder: Bool { isEnabled }
        override func draw(_ dirtyRect: NSRect) {
            let alpha: CGFloat = isEnabled ? 1 : 0.45
            let track = bounds.insetBy(dx: 0.5, dy: 0.5)
            let trackPath = NSBezierPath(
                roundedRect: track, xRadius: controlRadius,
                yRadius: controlRadius)
            card2Background.withAlphaComponent(alpha).setFill()
            trackPath.fill()
            protoBorder.withAlphaComponent(alpha).setStroke()
            trackPath.lineWidth = hairlineWidth; trackPath.stroke()
            guard !labels.isEmpty else { return }
            let segW = bounds.width / CGFloat(labels.count)
            for (i, label) in labels.enumerated() {
                let rect = NSRect(x: CGFloat(i) * segW + 2, y: 2,
                                  width: segW - 4, height: bounds.height - 4)
                if i == selectedSegment || i == pressedSegment {
                    (i == pressedSegment && i != selectedSegment
                        ? pressedBackground : accent)
                        .withAlphaComponent(alpha).setFill()
                    NSBezierPath(roundedRect: rect,
                                 xRadius: smallRadius,
                                 yRadius: smallRadius).fill()
                }
                let color = (i == selectedSegment
                    ? NSColor.white : protoText).withAlphaComponent(alpha)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: color]
                let size = (label as NSString).size(withAttributes: attrs)
                (label as NSString).draw(
                    at: NSPoint(x: rect.midX - size.width / 2,
                                y: rect.midY - size.height / 2),
                    withAttributes: attrs)
            }
            if window?.firstResponder === self {
                accent.setStroke()
                let ring = NSBezierPath(
                    roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: controlRadius, yRadius: controlRadius)
                ring.lineWidth = 2; ring.stroke()
            }
        }
        private func segment(at point: NSPoint) -> Int? {
            guard !labels.isEmpty, bounds.contains(point) else { return nil }
            return min(labels.count - 1,
                       max(0, Int(point.x / (bounds.width
                                             / CGFloat(labels.count)))))
        }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled,
                  let i = segment(at: convert(event.locationInWindow,
                                              from: nil)) else { return }
            pressedSegment = i
            displayIfNeeded()
            if i != selectedSegment {
                selectedSegment = i
                if let action { NSApp.sendAction(action, to: target, from: self) }
            }
        }
        override func mouseUp(with event: NSEvent) { pressedSegment = nil }
        override func keyDown(with event: NSEvent) {
            // ←/→ 切换分段，键盘可达
            if event.keyCode == 123 || event.keyCode == 124 {
                let next = min(labels.count - 1, max(0, selectedSegment
                    + (event.keyCode == 124 ? 1 : -1)))
                if next != selectedSegment {
                    selectedSegment = next
                    if let action {
                        NSApp.sendAction(action, to: target, from: self)
                    }
                }
            } else { super.keyDown(with: event) }
        }
        override func becomeFirstResponder() -> Bool {
            needsDisplay = true; return super.becomeFirstResponder()
        }
        override func resignFirstResponder() -> Bool {
            needsDisplay = true; return super.resignFirstResponder()
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance(); needsDisplay = true
        }
    }

    /// p2z 原型下拉：替代 NSPopUpButton 系统灰 bezel（直角感/系统色）。
    /// 自绘 card2 底 + 细描边 + controlRadius + ⌄，按下亮住；
    /// 菜单仍走 NSPopUpButton 原生弹出，不改选择语义。
    final class ProtoPopUpButton: NSPopUpButton {
        private(set) var isPressed = false {
            didSet { needsDisplay = true }
        }
        override var intrinsicContentSize: NSSize {
            let w = (title as NSString).size(withAttributes: [
                .font: font ?? .systemFont(ofSize: 13)]).width
            return NSSize(width: max(96, ceil(w) + 42), height: 30)
        }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { super.mouseDown(with: event); return }
            isPressed = true
            displayIfNeeded()
            super.mouseDown(with: event) // 原生菜单 tracking，选完返回
            isPressed = false
            needsDisplay = true
        }
        override func selectItem(at index: Int) {
            super.selectItem(at: index); needsDisplay = true
            invalidateIntrinsicContentSize()
        }
        override func addItems(withTitles itemTitles: [String]) {
            super.addItems(withTitles: itemTitles); needsDisplay = true
            invalidateIntrinsicContentSize()
        }
        override func removeAllItems() {
            super.removeAllItems(); needsDisplay = true
            invalidateIntrinsicContentSize()
        }
        /// p3k 禁用项支持：原生 NSPopUpButton 菜单默认 autoenablesItems
        /// 会按 target/action 校验把禁用项重新启用；关掉自动启用后
        /// NSMenuItem.isEnabled=false 才真正不可选（灰显）。
        func setItemEnabled(_ enabled: Bool, at index: Int) {
            menu?.autoenablesItems = false
            item(at: index)?.isEnabled = enabled
        }
        /// 一次性填入标题+可用性（音色选择：未开放/无 Key 项禁用）。
        func setItems(_ items: [(title: String, enabled: Bool)]) {
            removeAllItems()
            addItems(withTitles: items.map(\.title))
            menu?.autoenablesItems = false
            for (i, item) in items.enumerated() {
                self.item(at: i)?.isEnabled = item.enabled
            }
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
        override func draw(_ dirtyRect: NSRect) {
            let alpha: CGFloat = isEnabled ? 1 : 0.45
            let r = bounds.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: r,
                                    xRadius: controlRadius,
                                    yRadius: controlRadius)
            ((isPressed || isHighlighted)
                ? pressedBackground : card2Background)
                .withAlphaComponent(alpha).setFill()
            path.fill()
            protoBorder.withAlphaComponent(alpha).setStroke()
            path.lineWidth = hairlineWidth; path.stroke()
            let f = font ?? .systemFont(ofSize: 13)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: f,
                .foregroundColor: protoText.withAlphaComponent(alpha)]
            let chevron = "⌄"
            let cSize = (chevron as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: mutedText.withAlphaComponent(alpha)])
            let maxTextW = max(0, bounds.width - 26 - cSize.width)
            var text = title
            while !text.isEmpty,
                  (text as NSString).size(withAttributes: attrs).width
                    > maxTextW {
                text = String(text.dropLast())
            }
            if text.count < title.count, text.count > 1 {
                text = String(text.dropLast()) + "…"
            }
            let tSize = (text as NSString).size(withAttributes: attrs)
            (text as NSString).draw(
                at: NSPoint(x: 10, y: (bounds.height - tSize.height) / 2),
                withAttributes: attrs)
            (chevron as NSString).draw(
                at: NSPoint(x: bounds.width - 10 - cSize.width,
                            y: (bounds.height - cSize.height) / 2 + 2),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: mutedText.withAlphaComponent(alpha)])
            if window?.firstResponder === self {
                accent.setStroke()
                let ring = NSBezierPath(roundedRect: r,
                                        xRadius: controlRadius,
                                        yRadius: controlRadius)
                ring.lineWidth = 2; ring.stroke()
            }
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance(); needsDisplay = true
        }
    }

    /// p2z 原型输入框容器：替代 NSTextField 系统 bezel 直角框。
    /// DynamicColorView 圆角内框（input 底 + protoBorder 细描边，
    /// 深浅色动态）+ 无边框透明字段内嵌；字段本身引用不变，
    /// delegate/placeholder/取值照旧。placeholder 色在包装时按
    /// 当前 placeholderString 定版，之后改 placeholder 须同步
    /// attributedPlaceholder（见 stylePlaceholder）。
    static func stylePlaceholder(_ field: NSTextField) {
        guard let ph = field.placeholderString, !ph.isEmpty else { return }
        field.placeholderAttributedString = NSAttributedString(
            string: ph,
            attributes: [.font: field.font ?? .systemFont(ofSize: 13),
                         .foregroundColor: faintText])
    }
    static func fieldContainer(_ field: NSTextField,
                               height: CGFloat = 30) -> NSView {
        let box = DynamicColorView(); box.wantsLayer = true
        box.dynamicBackground = inputBackground
        box.dynamicBorder = protoBorder
        box.layer?.borderWidth = hairlineWidth
        box.layer?.cornerRadius = innerRadius
        box.layer?.masksToBounds = true
        box.translatesAutoresizingMaskIntoConstraints = false
        field.isBordered = false
        field.drawsBackground = false
        field.backgroundColor = .clear
        field.textColor = protoText
        field.focusRingType = .none
        if field.font == nil { field.font = .systemFont(ofSize: 13) }
        stylePlaceholder(field)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(
            .defaultLow, for: .horizontal)
        box.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(
                equalTo: box.leadingAnchor, constant: 10),
            field.trailingAnchor.constraint(
                equalTo: box.trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            box.heightAnchor.constraint(equalToConstant: height),
        ])
        box.setContentCompressionResistancePriority(
            .defaultLow, for: .horizontal)
        return box
    }

    /// 无目标原型按钮（属性声明用，target/action 之后再接）
    static func protoButton(_ title: String, primary: Bool = false,
                            small: Bool = true) -> NSButton {
        let b = ProtoButton(title: title, target: nil, action: nil)
        b.primary = primary; b.smallBtn = small
        b.isBordered = false
        b.font = .systemFont(ofSize: small ? 12.5 : 13, weight: .semibold)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }
    static func chip(_ text: String, accentChip: Bool = false) -> NSView {
        // 同 badge：容器动态色+标签居中，修文字靠上与深浅色冻结
        let box = DynamicColorView(); box.wantsLayer = true
        box.layer?.cornerRadius = 12; box.layer?.masksToBounds = true
        box.layer?.borderWidth = hairlineWidth
        box.dynamicBackground = accentChip ? accent.withAlphaComponent(0.12) : card2Background
        box.dynamicBorder = accentChip ? accent : protoBorder
        let c = NSTextField(labelWithString: text)
        c.font = .systemFont(ofSize: 12.5)
        c.textColor = accentChip ? accent : protoText
        c.lineBreakMode = .byTruncatingTail; c.maximumNumberOfLines = 1
        c.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(c); box.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            c.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            c.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            c.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            box.heightAnchor.constraint(equalToConstant: 25),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return box
    }
    /// 原型关于/身份 .set-row：左 13.5 半粗、右 12.5 muted 值，
    /// padding 13、底分隔线（卡内最后一行由 cardStack 去线）
    static func detailRow(_ name: String, _ value: String) -> NSView {
        let l = truncatingLabel(name, font: .systemFont(ofSize: 13.5, weight: .semibold), color: protoText)
        let r = wrappingLabel(value, font: .systemFont(ofSize: 12.5), color: mutedText)
        r.alignment = .right
        let container = NSView()
        container.identifier = NSUserInterfaceItemIdentifier("setRow")
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(l)
        container.addSubview(r)
        let divider = DynamicColorView()
        divider.identifier = NSUserInterfaceItemIdentifier("setRowDivider")
        divider.dynamicBackground = protoBorder
        divider.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(divider)
        NSLayoutConstraint.activate([
            l.topAnchor.constraint(equalTo: container.topAnchor, constant: 13),
            l.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            l.trailingAnchor.constraint(
                lessThanOrEqualTo: r.leadingAnchor, constant: -14),
            r.topAnchor.constraint(equalTo: container.topAnchor, constant: 13),
            r.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            l.bottomAnchor.constraint(
                lessThanOrEqualTo: container.bottomAnchor, constant: -13),
            r.bottomAnchor.constraint(
                lessThanOrEqualTo: container.bottomAnchor, constant: -13),
            // 行高钉死=内容+26（demo set-row padding 13）：只给 >= 时
            // stack 会把多余高度塞进行容器，关于 detail 三行被拉开大空白
            container.heightAnchor.constraint(
                equalTo: r.heightAnchor, constant: 26),
            container.heightAnchor.constraint(
                greaterThanOrEqualTo: l.heightAnchor, constant: 26),
            divider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
        return container
    }
    /// 原型 .bar-row：名 110、轨 8 高 card2、填充 accent→teal、值 52 右对齐
    static func barRow(_ name: String, fraction: CGFloat, value: String) -> NSView {
        let l = truncatingLabel(name, font: .systemFont(ofSize: 13), color: protoText)
        l.widthAnchor.constraint(equalToConstant: 110).isActive = true
        let track = DynamicColorView(); track.wantsLayer = true
        track.dynamicBackground = card2Background
        track.layer?.cornerRadius = 4; track.layer?.masksToBounds = true
        track.translatesAutoresizingMaskIntoConstraints = false
        track.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let fill = DynamicColorView(); fill.wantsLayer = true
        fill.dynamicBackground = accent; fill.layer?.cornerRadius = 4
        fill.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(fill)
        NSLayoutConstraint.activate([
            fill.topAnchor.constraint(equalTo: track.topAnchor),
            fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
            fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            fill.widthAnchor.constraint(equalTo: track.widthAnchor,
                                        multiplier: max(0.02, min(1, fraction))),
        ])
        let v = truncatingLabel(value, font: .systemFont(ofSize: 13), color: mutedText)
        v.alignment = .right
        v.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let row = NSStackView(views: [l, track, v]); row.orientation = .horizontal
        row.alignment = .centerY; row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        track.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return row
    }
    /// 原型 .grid2：两列等宽、间距 16
    static func grid2(_ a: NSView, _ b: NSView) -> NSStackView {
        let row = NSStackView(views: [a, b]); row.orientation = .horizontal
        row.alignment = .top; row.distribution = .fillEqually; row.spacing = 16
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }
    static func vStack(_ views: [NSView], spacing: CGFloat = 12) -> NSStackView {
        let st = NSStackView(views: views); st.orientation = .vertical
        st.alignment = .leading; st.spacing = spacing
        st.translatesAutoresizingMaskIntoConstraints = false
        for v in views {
            // 按钮/开关/分段/下拉按固有宽靠左，绝不被 vStack 拉满宽
            // （p2q「管理名单」满宽根因）；卡片/标签/滚动区才满宽
            if v is NSButton || v is ProtoSwitch || v is ProtoSegmentedControl
                || v is NSPopUpButton { continue }
            v.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        }
        return st
    }

    /// 侧边栏分区标题，如「历史记录」：13pt 半粗
    static var sidebarTitleFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    /// 输入区上方的字段标签，如「原文」「译文」「其他引擎」：11pt 半粗，次要色
    static var fieldLabelFont: NSFont { .systemFont(ofSize: 11, weight: .semibold) }
    /// 原文输入：15pt 常规
    static var inputFont: NSFont { .systemFont(ofSize: 15) }
    /// 译文（主角）：16pt 常规，比原文大一号
    static var outputFont: NSFont { .systemFont(ofSize: 16) }
    /// 历史记录标题：13pt 常规（不用半粗，列表靠选中态而不是字重来突出）
    static var historyTitleFont: NSFont { .systemFont(ofSize: 13) }
    /// 历史记录副标题：11pt 常规，次要色
    static var historySubtitleFont: NSFont { .systemFont(ofSize: 11) }
    /// 状态栏 / 计数 / 提示：11pt 常规
    static var statusFont: NSFont { .systemFont(ofSize: 11) }
    static var hintFont: NSFont { .systemFont(ofSize: 11) }
    /// 空状态标题：13pt 半粗
    static var emptyTitleFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    /// 空状态副标题：11pt 常规，次要色
    static var emptySubtitleFont: NSFont { .systemFont(ofSize: 11) }
    /// 主按钮文字：13pt 半粗
    static var primaryButtonFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    /// 次要按钮文字：13pt 常规
    static var secondaryButtonFont: NSFont { .systemFont(ofSize: 13) }
    /// 侧边栏工具栏按钮文字：11pt 常规（图标在上、文字在下，认得出才好点）
    static var toolbarButtonFont: NSFont { .systemFont(ofSize: 11) }

    // MARK: 颜色（全部语义色，深浅色自动适配）
    static var text: NSColor { protoText }
    static var secondaryText: NSColor { mutedText }
    static var tertiaryText: NSColor { faintText }
    static var accent: NSColor { NSColor(red: 0.04, green: 0.52, blue: 1, alpha: 1) } // 原型 --accent #0a84ff
    static var accentText: NSColor { .white }
    static var separator: NSColor { protoBorder }
    /// 错误语义色：只用于翻译失败等错误状态
    static var error: NSColor { protoRed }
    /// 侧边栏背景：比主区深/浅一档，形成分区，不用卡片
    static var sidebarBackground: NSColor { dynamic(light: (0.925,0.925,0.941), dark: (0.137,0.145,0.176)) } // 原型 --sidebar
    static var windowBackground: NSColor { dynamic(light: (0.965,0.965,0.973), dark: (0.118,0.125,0.149)) } // 原型 --window
    static var cardBackground: NSColor { dynamic(light: (1,1,1), dark: (0.157,0.165,0.2)) } // 原型 --card
    static var card2Background: NSColor { dynamic(light: (0.941,0.941,0.957), dark: (0.184,0.192,0.235)) } // --card2
    static var inputBackground: NSColor { dynamic(light: (1,1,1), dark: (0.102,0.11,0.133)) } // --input
    static var mutedText: NSColor { dynamic(light: (0.431,0.431,0.451), dark: (0.631,0.631,0.667)) } // --muted
    static var faintText: NSColor { dynamic(light: (0.682,0.682,0.698), dark: (0.431,0.431,0.471)) } // --faint
    static var protoText: NSColor { dynamic(light: (0.114,0.114,0.122), dark: (0.961,0.961,0.969)) } // --text
    static var protoBorder: NSColor { // p2x 描边变细：白 .09→.055 / 黑 .09→.07
        NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.055)
                : NSColor.black.withAlphaComponent(0.07)
        }
    }
    /// 按下高亮底（p2x 卡片/行按下亮住、松开恢复）：accent 浅底，
    /// 比 hover/选中更亮一档，深浅色同色相不跳色。
    static var pressedBackground: NSColor {
        accent.withAlphaComponent(0.28)
    }
    static var hoverBackground: NSColor { // --hover
        NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.black.withAlphaComponent(0.05)
        }
    }
    static func dynamic(light: (CGFloat,CGFloat,CGFloat), dark: (CGFloat,CGFloat,CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        }
    }
    /// 输入区底色：系统文本底色（浅色白、深色深灰），与窗口底色拉开一档，
    /// 让可编辑区域一眼能认出来；不写死十六进制，深浅色自动适配
    static var fieldBackground: NSColor { inputBackground }
    /// 输入区 placeholder 颜色
    static var placeholderText: NSColor { faintText }

    // MARK: 组件工厂

    /// 字段标签：输入区 / 译文区 / 其他引擎上方的 11pt 半粗小标签
    static func sectionLabel(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = fieldLabelFont
        label.textColor = secondaryText
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    static func pageTitle(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 24, weight: .bold)
        label.textColor = protoText
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }
    static func pageDescription(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13.5)
        label.textColor = mutedText
        label.lineBreakMode = .byWordWrapping
        label.usesSingleLineMode = false
        label.cell?.wraps = true
        label.maximumNumberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }
    /// 原型页头：24pt 标题 + 状态徽标（已实现绿 / 规划中橙），不伪装。
    static func pageHeader(_ title: String, badge: String) -> NSView {
        let t = pageTitle(title)
        // p2x：徽标走统一 badge 组件（动态色），不再系统绿/橙 + cgColor 快照
        let b = self.badge(badge, planned: badge.contains("规划"))
        let row = NSStackView(views: [t, b]); row.orientation = .horizontal
        row.alignment = .centerY; row.spacing = 9
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }
    /// 原型 .card：14pt 圆角、1pt 边框、18/20 内边距。
    static func card(_ content: NSView) -> NSView {
        let box = DynamicColorView(); box.wantsLayer = true
        box.dynamicBackground = cardBackground
        box.dynamicBorder = protoBorder
        box.layer?.borderWidth = hairlineWidth
        box.layer?.cornerRadius = cardRadius
        // p2x：卡片裁切内框，卡内直角内容不探出圆角外
        box.layer?.masksToBounds = true
        box.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 18),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -20),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -18),
        ])
        return box
    }

    /// 侧边栏分区标题，如「历史记录」
    static func sidebarTitle(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = sidebarTitleFont
        label.textColor = text
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    /// 状态栏文字：11pt，三级色（错误时调用方再改成 error 色）
    static func statusLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = statusFont
        label.textColor = secondaryText
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    /// 主按钮：全窗口唯一的主操作。accent 底 + 白字，圆角按钮，不是胶囊。
    static func primaryButton(title: String, target: AnyObject?, action: Selector) -> NSButton {
        // p2z：不再系统 rounded 胶囊，统一 ProtoButton primary
        let button = protoButton(title, primary: true,
                                 target: target, action: action)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }

    /// 次要按钮：无边框，图标 + 文字，次要色。安静，不抢主按钮的风头。
    /// 注意：NSButton.BezelStyle 没有 .borderless，无边框靠 isBordered = false。
    static func secondaryButton(title: String, symbol: String, target: AnyObject?, action: Selector) -> NSButton {
        let button = PressablePlainButton(title: title, target: target, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.isBordered = false
        button.font = secondaryButtonFont
        button.contentTintColor = mutedText
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    /// 图标按钮：28pt，SF Symbol 单色，用于工具栏（历史记录底部、语言互换等）。
    /// 用 .inline 样式：平时只显示图标，悬停时出现浅色底，符合 Mac 原生工具栏习惯。
    static func iconButton(symbol: String, tooltip: String, target: AnyObject?, action: Selector) -> NSButton {
        let button = PressablePlainButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) ?? NSImage(),
                              target: target, action: action)
        button.isBordered = false
        button.toolTip = tooltip
        button.contentTintColor = mutedText
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: iconButtonSize),
            button.heightAnchor.constraint(equalToConstant: iconButtonSize),
        ])
        return button
    }

    /// 滚动文档容器：翻转坐标使短内容从顶部开始排，不沉到左下/底部。
    final class FlippedDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    /// 动态层颜色视图：layer 的 cgColor 是创建时外观的快照，
    /// 系统切浅/深色后不会自动更新（实测导航/历史栏/卡片冻结深色 #1E1E1E）。
    /// 保存语义 NSColor，外观变化时按当前外观重新解析。
    final class DynamicColorView: NSView {
        var dynamicBackground: NSColor? { didSet { needsDisplay = true } }
        var dynamicBorder: NSColor? { didSet { needsDisplay = true } }
        var onAppearanceChange: (() -> Void)?
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.backgroundColor = dynamicBackground?.cgColor
            layer?.borderColor = dynamicBorder?.cgColor
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
            onAppearanceChange?()
        }
    }
    /// 动态边框/底色滚动区（输入/译文框、卡内详情/表格内框），
    /// 同理随外观刷新；p2x 起底色/描边走主题动态色，不用系统
    /// textBackground/separator（黄框色差来源），内框统一圆角裁切。
    /// p3i 内嵌滚动不截获整页：内容未超高或已到边缘时把滚轮转交外层页面滚动
    class PassthroughScrollView: NSScrollView {
        override func scrollWheel(with event: NSEvent) {
            let docH = documentView?.frame.height ?? 0
            let viewH = contentView.bounds.height
            let y = contentView.bounds.origin.y
            let atTop = y <= 0.5, atBottom = y + viewH >= docH - 0.5
            let dy = event.scrollingDeltaY
            if docH <= viewH + 0.5 || (atTop && dy > 0) || (atBottom && dy < 0) {
                nextResponder?.scrollWheel(with: event); return
            }
            super.scrollWheel(with: event)
        }
    }
    final class DynamicScrollView: PassthroughScrollView {
        var dynamicBackground: NSColor = DesignSystem.inputBackground {
            didSet { needsDisplay = true }
        }
        var dynamicBorder: NSColor = DesignSystem.protoBorder {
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
    }

    /// 卡内内框统一造型：innerRadius 圆角 + 细描边 + 裁切，
    /// 底色 card2（比卡片深/浅一档），深浅色动态跟随主题。
    static func styleInnerScrollView(_ scroll: DynamicScrollView,
                                     background: NSColor? = nil) {
        scroll.wantsLayer = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.dynamicBackground = background ?? card2Background
        scroll.dynamicBorder = protoBorder
        scroll.layer?.borderWidth = hairlineWidth
        scroll.layer?.cornerRadius = innerRadius
        scroll.layer?.masksToBounds = true
    }

    /// 输入区容器：1pt 分隔线边框 + 8pt 圆角 + 文本底色。
    /// 文字直接落底色上看不出边界，加上这层克制的边界才一眼认得出这是可输入区；
    /// 不加投影、不加渐变、不做成大卡片；masksToBounds 让内容裁剪进圆角。
    static func styleFieldScrollView(_ scrollView: NSScrollView) {
        scrollView.wantsLayer = true
        // 底色/边框由 DynamicScrollView.updateLayer 按当前外观解析，
        // 这里不写 cgColor 快照，避免切浅色后冻结深色。
        scrollView.layer?.borderWidth = hairlineWidth
        scrollView.layer?.cornerRadius = innerRadius
        scrollView.layer?.masksToBounds = true
    }

    /// 图文按钮：图标在上、文字在下（Finder / Mail 工具栏的做法），一眼认得出是干什么的。
    /// 无边框、无胶囊、无彩色底；禁用时系统自动把图标和文字一起灰化。
    static func labeledIconButton(symbol: String, title: String, tooltip: String, target: AnyObject?, action: Selector) -> NSButton {
        let button = PressablePlainButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) ?? NSImage(),
                              target: target, action: action)
        button.title = title
        button.imagePosition = .imageAbove
        button.isBordered = false
        button.font = toolbarButtonFont
        button.contentTintColor = mutedText
        button.toolTip = tooltip
        button.imageHugsTitle = false // 图标与文字留间隙，不贴在一起
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        return button
    }

    // MARK: 长文本防撑窗（全 App 统一）

    /// 换行标签：宽度由父容器决定，文本再长也只增高、不撑宽。
    static func wrappingLabel(_ text: String, font: NSFont,
                              color: NSColor = DesignSystem.protoText) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byWordWrapping
        label.usesSingleLineMode = false
        label.cell?.wraps = true
        label.maximumNumberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    /// 单行截断标签：表格/列表用，完整文本靠详情区或 tooltip。
    static func truncatingLabel(_ text: String, font: NSFont,
                                color: NSColor = DesignSystem.protoText) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    /// 递归把文本/按钮/输入控件设为可压缩：固有宽度不得撑大窗口。
    /// 固定尺寸图标按钮（已有等宽约束）不受影响，只降压缩阻力。
    static func preventIntrinsicStretch(_ view: NSView) {
        if view is ProtoButton { /* 自绘按钮固有宽不可降 */ }
        else if view is NSTextField || view is NSButton
            || view is NSPopUpButton || view is ProtoSegmentedControl {
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if let field = view as? NSTextField, !field.isEditable {
                if field.maximumNumberOfLines == 1 {
                    field.lineBreakMode = .byTruncatingTail
                } else {
                    field.lineBreakMode = .byWordWrapping
                    field.usesSingleLineMode = false
                    field.cell?.wraps = true
                }
            }
            if let button = view as? NSButton, !(button is ProtoButton) {
                button.cell?.wraps = true
                button.cell?.lineBreakMode = .byWordWrapping
            }
        }
        for sub in view.subviews { preventIntrinsicStretch(sub) }
        if let stack = view as? NSStackView {
            for sub in stack.arrangedSubviews { preventIntrinsicStretch(sub) }
        }
    }

    /// 首选宽 + 可收缩：窄窗时控件变窄，不把窗口顶宽。
    static func flexibleWidth(_ view: NSView, preferred: CGFloat,
                              minimum: CGFloat = 120) {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(lessThanOrEqualToConstant: preferred),
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum),
        ])
    }

    /// 表格列随表宽伸缩：长词条截断显示，不产生横向溢出。
    static func configureTable(_ table: NSTableView) {
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for column in table.tableColumns {
            column.resizingMask = [.autoresizingMask, .userResizingMask]
        }
    }

    /// 统一滚动区：文档宽度始终等于可见 clip 宽度。
    /// NSTextView/NSTableView 若只靠 autoresizingMask，窗口变窄后会保留旧的
    /// 排版宽度（实测 997 > 可见 612、234 > 202），右侧文字被硬裁且无横滚。
    /// 因此用 Auto Layout 把 documentView 宽度钉到 contentView，窗口缩放即重排。
    static func configureScrollView(_ scroll: NSScrollView, bottomInset: CGFloat = 24) {
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        // 右侧不留 contentInset：overlay 滚动条浮在内容上，
        // inset 会让文档排版宽与可见宽不一致，正是裁切来源之一。
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        guard let doc = scroll.documentView else { return }
        doc.translatesAutoresizingMaskIntoConstraints = false
        let alreadyPinned = scroll.contentView.constraints.contains {
            $0.identifier == "wuglow.documentWidth"
        } || doc.constraints.contains { $0.identifier == "wuglow.documentWidth" }
        if !alreadyPinned {
            let width = doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
            width.identifier = "wuglow.documentWidth"
            width.isActive = true
        }
        if let text = doc as? NSTextView {
            configureWrappingTextView(text)
            let heightPinned = doc.constraints.contains {
                $0.identifier == "wuglow.documentMinHeight"
            }
            if !heightPinned {
                let height = doc.heightAnchor.constraint(
                    greaterThanOrEqualTo: scroll.contentView.heightAnchor)
                height.identifier = "wuglow.documentMinHeight"
                height.isActive = true
            }
        }
        if let table = doc as? NSTableView {
            configureTable(table)
        }
    }

    /// 文本视图随可见容器宽度换行：容器宽跟随 text view，
    /// text view 宽由 configureScrollView 钉到 clip 宽，禁止固定排版宽。
    static func configureWrappingTextView(_ text: NSTextView) {
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.lineFragmentPadding = 0
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                              height: CGFloat.greatestFiniteMagnitude)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    /// 只读长文本滚动区：详情/画像/长段落统一用它，内部滚动不撑窗。
    static func scrollingText(height: CGFloat) -> (NSScrollView, NSTextView) {
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.font = secondaryButtonFont
        text.textColor = protoText
        text.drawsBackground = false
        configureWrappingTextView(text)
        text.textContainerInset = NSSize(width: 8, height: 8)
        // p2x：详情/复习/画像内框改圆角裁切 + 主题动态底/描边，
        // 不再系统 lineBorder 直角框（记忆页黄框）。
        let scroll = DynamicScrollView()
        scroll.documentView = text
        configureScrollView(scroll, bottomInset: 12)
        styleInnerScrollView(scroll)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return (scroll, text)
    }

    // MARK: p2x 按下动效（卡片可点区 / 表格行）

    /// 整卡可点覆盖层：按下整卡亮住（accent 浅底圆角），松开恢复，
    /// 与 ProtoButton 同口径。覆盖在卡片最上层，本身透明不挡文字。
    final class PressableCardButton: NSButton {
        private(set) var isPressed = false {
            didSet { needsDisplay = true }
        }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { super.mouseDown(with: event); return }
            isPressed = true
            displayIfNeeded()
            super.mouseDown(with: event) // tracking 至松开并触发 action
            isPressed = false
        }
        override func draw(_ dirtyRect: NSRect) {
            guard isPressed || isHighlighted else { return }
            pressedBackground.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                         xRadius: cardRadius, yRadius: cardRadius).fill()
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance(); needsDisplay = true
        }
    }

    /// 可按下高亮的表格行基类：pressed 时 accent 亮底圆角，
    /// 子类 drawBackground 先判 isPressed 再画选中/交替底。
    class PressableRowView: NSTableRowView {
        var isPressed = false { didSet { needsDisplay = true } }
        func drawPressedBackground() {
            pressedBackground.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1),
                         xRadius: rowRadius, yRadius: rowRadius).fill()
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance(); needsDisplay = true
        }
    }

    /// 表格按下追踪：mouseDown 时点亮所在行、松开恢复；
    /// 选择逻辑仍走 NSTableView 原生（super），不改变选中语义。
    final class PressableTableView: NSTableView {
        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let row = self.row(at: point)
            let rowView = row >= 0
                ? self.rowView(atRow: row, makeIfNecessary: false)
                    as? PressableRowView : nil
            rowView?.isPressed = true
            rowView?.displayIfNeeded()
            super.mouseDown(with: event)
            rowView?.isPressed = false
        }
    }
}
