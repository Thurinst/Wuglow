import Foundation
import CoreGraphics

/// P0-2026-001 交互安全纯逻辑（无 AppKit 依赖，可单元测试）。
/// 原则：系统操作权优先于翻译功能。所有高频入口先过闸门再执行，
/// 长按系统重复按键、快速连击不得堆积窗口/任务/监听器。

/// 快捷键闸门：同一动作在最小间隔内只接受一次。
/// Carbon 热键长按会以系统重复率连续触发 kEventHotKeyPressed，
/// 没有这道闸门时 toggle/截图会被连环触发、反复抢焦点。
struct HotkeyGate {
    /// 同一动作最小接受间隔（秒）。0.35s 足以吞掉长按重复与误连击，
    /// 又不影响人正常节奏的再次触发。
    let minimumInterval: TimeInterval
    private var lastAcceptedAt: [String: TimeInterval] = [:]
    private(set) var droppedCount = 0

    init(minimumInterval: TimeInterval = 0.35) {
        self.minimumInterval = minimumInterval
    }

    /// 返回 true 表示接受本次触发；false 表示间隔太短，丢弃（不排队、不补发）。
    mutating func shouldAccept(action: String, now: TimeInterval) -> Bool {
        if let last = lastAcceptedAt[action], now - last < minimumInterval {
            droppedCount += 1
            return false
        }
        lastAcceptedAt[action] = now
        return true
    }

    mutating func reset() {
        lastAcceptedAt.removeAll()
        droppedCount = 0
    }
}

/// 单任务互斥闸门：同一时间只允许一个持有者（如截图会话）。
/// 用递增 token 区分代次，旧任务迟到的 release 不得释放新任务的锁。
struct SingleFlightGate {
    private var activeToken: Int?
    private var nextToken = 0

    var isBusy: Bool { activeToken != nil }

    /// 成功返回 token（释放时必须带回）；已有任务在跑返回 nil，调用方直接放弃本次触发。
    mutating func acquire() -> Int? {
        guard activeToken == nil else { return nil }
        nextToken += 1
        activeToken = nextToken
        return nextToken
    }

    /// 只有当前持有者的 token 能释放；过期 token 的释放是空操作。
    mutating func release(token: Int) {
        if activeToken == token { activeToken = nil }
    }

    /// 紧急取消：无条件释放（Esc/超时/退出时用），旧 token 随之失效。
    mutating func forceRelease() {
        activeToken = nil
    }

    func isCurrent(token: Int) -> Bool { activeToken == token }
}

/// 主窗口 toggle 状态机：防抖 + 以窗口实际可见性为准同步。
/// 连按时 0.4s 内的后续触发全部忽略，避免 show/hide/activate 循环抢焦点；
/// 窗口被用户点关闭按钮等外部途径改变时，下一次 toggle 按实际状态走，不卡死。
struct ToggleStateMachine {
    enum Decision: Equatable {
        case show
        case hide
        case ignore // 防抖窗口内，什么都不做
    }

    let debounceInterval: TimeInterval
    private var lastTransitionAt: TimeInterval?

    init(debounceInterval: TimeInterval = 0.4) {
        self.debounceInterval = debounceInterval
    }

    mutating func decide(isVisible: Bool, now: TimeInterval) -> Decision {
        if let last = lastTransitionAt, now - last < debounceInterval {
            return .ignore
        }
        lastTransitionAt = now
        return isVisible ? .hide : .show
    }
}

/// 会话超时判定：截图遮罩等交互会话必须有上限，超时自动清理，
/// 绝不允许全屏遮罩无限期残留挡住用户操作。
struct SessionDeadline {
    let startedAt: TimeInterval
    let timeout: TimeInterval

    func isExpired(now: TimeInterval) -> Bool {
        now - startedAt >= timeout
    }
}

/// 翻译方向判定（纯逻辑，可单元测试）：自动识别时绝不出现中译中/英译英。
/// 规则：识别语言与目标相同则翻转目标；唯一例外是用户在主窗口明确
/// 把源与目标都选成识别语言——那是主动润色模式，保留同语言。
enum LanguageDirection {
    static let supported = ["zh","en","ja","ko","fr","de","es","ru"]
    static func norm(_ v: String) -> String {
        if v == "zh" || v == "zh-CN" { return "zh" }
        return supported.contains(v) ? v : "auto"
    }
    static func resolve(detected: String, preferredSource: String,
                        preferredTarget: String) -> (source: String, target: String, isPolish: Bool) {
        let detected = norm(detected) == "auto" ? "en" : norm(detected)
        let source = norm(preferredSource)
        var target = norm(preferredTarget)
        if source == detected, target == detected {
            return (detected, detected, true)
        }
        // p3i 多语言：自动目标=中文（原文中文则英文），固定目标与原文同语言时翻转
        if target == "auto" || target == detected {
            target = detected == "zh" ? "en" : "zh"
        }
        return (detected, target, false)
    }
}

/// p3n 截图选区纯几何（Foundation-only，可单测）：动态选区拖动/缩放、
/// 定点预设锚点放置、贴边钳制。坐标为遮罩视图坐标（左下原点）。
enum ScreenshotSelectionLogic {
    enum Handle: CaseIterable {
        case topLeft, top, topRight, right
        case bottomRight, bottom, bottomLeft, left
    }
    enum Hit: Equatable {
        case handle(Handle)
        case inside
        case outside
    }
    static let minWidth: CGFloat = 24
    static let minHeight: CGFloat = 16
    static let handleHitRadius: CGFloat = 14

    static func normalized(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(b.x - a.x), height: abs(b.y - a.y))
    }
    static func isUsable(_ r: CGRect) -> Bool {
        r.width >= 10 && r.height >= 10
    }
    /// 钳制到屏内：尺寸超屏先缩，位置贴边收回；最小尺寸保底。
    static func clamped(_ r: CGRect, in bounds: CGRect) -> CGRect {
        var rect = r
        rect.size.width = min(max(rect.width, minWidth), bounds.width)
        rect.size.height = min(max(rect.height, minHeight), bounds.height)
        rect.origin.x = min(max(rect.origin.x, bounds.minX),
                            bounds.maxX - rect.width)
        rect.origin.y = min(max(rect.origin.y, bounds.minY),
                            bounds.maxY - rect.height)
        return rect
    }
    static func handlePoint(_ h: Handle, in r: CGRect) -> CGPoint {
        switch h {
        case .topLeft: return CGPoint(x: r.minX, y: r.maxY)
        case .top: return CGPoint(x: r.midX, y: r.maxY)
        case .topRight: return CGPoint(x: r.maxX, y: r.maxY)
        case .right: return CGPoint(x: r.maxX, y: r.midY)
        case .bottomRight: return CGPoint(x: r.maxX, y: r.minY)
        case .bottom: return CGPoint(x: r.midX, y: r.minY)
        case .bottomLeft: return CGPoint(x: r.minX, y: r.minY)
        case .left: return CGPoint(x: r.minX, y: r.midY)
        }
    }
    static func hitTest(point: CGPoint, selection: CGRect) -> Hit {
        for h in Handle.allCases {
            let p = handlePoint(h, in: selection)
            if abs(point.x - p.x) <= handleHitRadius,
               abs(point.y - p.y) <= handleHitRadius {
                return .handle(h)
            }
        }
        return selection.contains(point) ? .inside : .outside
    }
    static func moved(_ r: CGRect, by delta: CGPoint,
                      in bounds: CGRect) -> CGRect {
        clamped(r.offsetBy(dx: delta.x, dy: delta.y), in: bounds)
    }
    /// 拖手柄缩放：对边固定，最小尺寸与屏内钳制；lockAspect 按宽比推高。
    static func resized(_ r: CGRect, handle: Handle, to point: CGPoint,
                        in bounds: CGRect,
                        lockAspect: Bool = false) -> CGRect {
        var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
        switch handle {
        case .left, .topLeft, .bottomLeft:
            minX = min(point.x, maxX - minWidth)
        case .right, .topRight, .bottomRight:
            maxX = max(point.x, minX + minWidth)
        case .top, .bottom: break
        }
        switch handle {
        case .bottom, .bottomLeft, .bottomRight:
            minY = min(point.y, maxY - minHeight)
        case .top, .topLeft, .topRight:
            maxY = max(point.y, minY + minHeight)
        case .left, .right: break
        }
        var rect = CGRect(x: minX, y: minY,
                          width: maxX - minX, height: maxY - minY)
        if lockAspect, r.width > 0, r.height > 0 {
            let ratio = r.height / r.width
            let h = max(minHeight, rect.width * ratio)
            switch handle {
            case .top, .topLeft, .topRight:
                rect.origin.y = rect.maxY - h
            default: break
            }
            rect.size.height = h
        }
        return clamped(rect, in: bounds)
    }
    /// 定点预设初始框：锚点（鼠标）右下方偏移，贴边自动翻转到左/上方。
    static func presetRect(anchor: CGPoint, size: CGSize,
                           in bounds: CGRect,
                           offset: CGFloat = 14) -> CGRect {
        var x = anchor.x + offset
        var y = anchor.y - offset - size.height
        if x + size.width > bounds.maxX { x = anchor.x - offset - size.width }
        if y < bounds.minY { y = anchor.y + offset }
        return clamped(CGRect(origin: CGPoint(x: x, y: y), size: size),
                       in: bounds)
    }
    /// 工具条/预览面板放置：优先选区下方，放不下翻到上方，横向钳制屏内。
    static func panelRect(selection: CGRect, panelSize: CGSize,
                          in bounds: CGRect,
                          gap: CGFloat = 10) -> CGRect {
        var y = selection.minY - gap - panelSize.height
        if y < bounds.minY { y = selection.maxY + gap }
        let x = min(max(selection.minX, bounds.minX),
                    max(bounds.minX, bounds.maxX - panelSize.width))
        y = min(max(y, bounds.minY),
                max(bounds.minY, bounds.maxY - panelSize.height))
        return CGRect(x: x, y: y,
                      width: min(panelSize.width, bounds.width),
                      height: min(panelSize.height, bounds.height))
    }
}

/// p3n 截图模式/预设偏好纯逻辑：键名与默认值单测锁定，存储走 UserDefaults。
enum ScreenshotMode: String, CaseIterable {
    case dynamic   // 动态选区：框选后可拖动调整，实时 OCR 翻译预览
    case preset    // 定点预设：预设框出现后固定，可拖动调整/保存定点
}
enum ScreenshotPresetKind: String, CaseIterable {
    case standard  // 标准矩形（词/短语/小段）
    case strip     // 横向长条（整行/字幕）
    var defaultSize: CGSize {
        switch self {
        case .standard: return CGSize(width: 320, height: 120)
        case .strip: return CGSize(width: 720, height: 90)
        }
    }
    var title: String {
        switch self {
        case .standard: return "标准矩形"
        case .strip: return "横向长条"
        }
    }
}
