import AppKit
import CoreVideo
import ScreenCaptureKit
import Vision

/// p3n 截图偏好：模式（动态/定点预设）、预设种类与记忆尺寸、保存的定点区域。
/// 全部 UserDefaults 本地存储，不同步、不上传。
enum ScreenshotSettings {
    private static var defaults: UserDefaults { .standard }
    static var mode: ScreenshotMode {
        get {
            ScreenshotMode(rawValue:
                defaults.string(forKey: "screenshotMode") ?? "") ?? .dynamic
        }
        set { defaults.set(newValue.rawValue, forKey: "screenshotMode") }
    }
    static var presetKind: ScreenshotPresetKind {
        get {
            ScreenshotPresetKind(rawValue:
                defaults.string(forKey: "screenshotPresetKind") ?? "")
                ?? .standard
        }
        set { defaults.set(newValue.rawValue, forKey: "screenshotPresetKind") }
    }
    /// 预设调整后记忆的尺寸（下次同预设按此尺寸出现）；无记录用默认尺寸。
    static func presetSize(_ kind: ScreenshotPresetKind) -> CGSize {
        let w = defaults.double(forKey: "screenshotPresetW_\(kind.rawValue)")
        let h = defaults.double(forKey: "screenshotPresetH_\(kind.rawValue)")
        guard w >= 24, h >= 16 else { return kind.defaultSize }
        return CGSize(width: w, height: h)
    }
    static func rememberPresetSize(_ size: CGSize,
                                   kind: ScreenshotPresetKind) {
        defaults.set(Double(size.width),
                     forKey: "screenshotPresetW_\(kind.rawValue)")
        defaults.set(Double(size.height),
                     forKey: "screenshotPresetH_\(kind.rawValue)")
    }
    static func resetPresetSizes() {
        for kind in ScreenshotPresetKind.allCases {
            defaults.removeObject(
                forKey: "screenshotPresetW_\(kind.rawValue)")
            defaults.removeObject(
                forKey: "screenshotPresetH_\(kind.rawValue)")
        }
    }
    /// 保存的定点区域（所在屏局部坐标 + 显示器 ID + 当时屏尺寸校验）。
    struct FixedRegion {
        var rect: CGRect
        var displayID: UInt32
        var screenSize: CGSize
    }
    static var fixedRegion: FixedRegion? {
        guard defaults.bool(forKey: "screenshotFixedSaved") else { return nil }
        let rect = CGRect(
            x: defaults.double(forKey: "screenshotFixedX"),
            y: defaults.double(forKey: "screenshotFixedY"),
            width: defaults.double(forKey: "screenshotFixedW"),
            height: defaults.double(forKey: "screenshotFixedH"))
        guard ScreenshotSelectionLogic.isUsable(rect) else { return nil }
        return FixedRegion(
            rect: rect,
            displayID: UInt32(defaults.integer(
                forKey: "screenshotFixedDisplay")),
            screenSize: CGSize(
                width: defaults.double(forKey: "screenshotFixedScreenW"),
                height: defaults.double(forKey: "screenshotFixedScreenH")))
    }
    static func saveFixedRegion(_ region: FixedRegion) {
        defaults.set(true, forKey: "screenshotFixedSaved")
        defaults.set(Double(region.rect.minX), forKey: "screenshotFixedX")
        defaults.set(Double(region.rect.minY), forKey: "screenshotFixedY")
        defaults.set(Double(region.rect.width), forKey: "screenshotFixedW")
        defaults.set(Double(region.rect.height), forKey: "screenshotFixedH")
        defaults.set(Int(region.displayID), forKey: "screenshotFixedDisplay")
        defaults.set(Double(region.screenSize.width),
                     forKey: "screenshotFixedScreenW")
        defaults.set(Double(region.screenSize.height),
                     forKey: "screenshotFixedScreenH")
    }
    static func clearFixedRegion() {
        defaults.set(false, forKey: "screenshotFixedSaved")
    }
    static var fixedRegionDescription: String {
        guard let f = fixedRegion else { return "尚未保存定点区域" }
        return "定点区域 \(Int(f.rect.width))×\(Int(f.rect.height)) pt"
            + "（位置 \(Int(f.rect.minX)),\(Int(f.rect.minY))）"
    }
}

/// 截图选区遮罩（p3n）：动态选区框选后进入调整态——拖内部移动、
/// 拖四角/四边缩放、拖选区外重新框选；定点预设以预设框直接进入调整态。
/// 调整停稳后实时 OCR+翻译预览显示在选区旁面板；确认（按钮/回车/
/// 双击选区）才走正式翻译弹窗，Esc/右键/闲置超时随时取消（P0）。
private final class ScreenshotSelectionView: NSView {
    var onConfirm: ((NSRect) -> Void)?
    var onCancel: (() -> Void)?
    var onSaveFixed: ((NSRect) -> Void)?
    var onSelectionSettled: ((NSRect) -> Void)?
    var onActivity: (() -> Void)?
    /// 静默模式：框选松开即确认，不进调整态（旧行为不变）
    var silent = false
    var hintText = ""

    private(set) var selection: NSRect?
    private var dragStart: NSPoint?
    private var dragOriginRect: NSRect?
    private enum DragMode { case none, framing, move
        case resize(ScreenshotSelectionLogic.Handle) }
    private var dragMode: DragMode = .none

    private let panel = NSView()
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let confirmButton = NSButton(title: "翻译", target: nil,
                                         action: nil)
    private let saveButton = NSButton(title: "保存为定点", target: nil,
                                      action: nil)
    private let cancelButton = NSButton(title: "取消 Esc", target: nil,
                                        action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        panel.wantsLayer = true
        panel.layer?.backgroundColor =
            NSColor.windowBackgroundColor.withAlphaComponent(0.96).cgColor
        panel.layer?.cornerRadius = 10
        panel.layer?.borderWidth = 1
        panel.layer?.borderColor = NSColor.separatorColor.cgColor
        previewLabel.font = .systemFont(ofSize: 13)
        previewLabel.textColor = .labelColor
        previewLabel.maximumNumberOfLines = 4
        previewLabel.lineBreakMode = .byTruncatingTail
        for b in [confirmButton, saveButton, cancelButton] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.target = self
        }
        confirmButton.action = #selector(confirmClicked)
        confirmButton.keyEquivalent = "\r"
        saveButton.action = #selector(saveClicked)
        cancelButton.action = #selector(cancelClicked)
        panel.addSubview(previewLabel)
        panel.addSubview(confirmButton)
        panel.addSubview(saveButton)
        panel.addSubview(cancelButton)
        panel.isHidden = true
        addSubview(panel)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    func setInitialSelection(_ rect: NSRect, preview: String) {
        selection = ScreenshotSelectionLogic.clamped(rect, in: bounds)
        previewLabel.stringValue = preview
        layoutPanel()
        needsDisplay = true
    }
    func setPreview(_ text: String) {
        previewLabel.stringValue = text
        layoutPanel()
    }
    var currentSelection: NSRect? { selection }

    @objc private func confirmClicked() {
        if let selection { onConfirm?(selection) }
    }
    @objc private func saveClicked() {
        if let selection { onSaveFixed?(selection) }
    }
    @objc private func cancelClicked() { onCancel?() }

    private func layoutPanel() {
        guard let selection, !silent else { panel.isHidden = true; return }
        panel.isHidden = false
        let size = NSSize(width: min(440, bounds.width - 16), height: 118)
        panel.frame = ScreenshotSelectionLogic.panelRect(
            selection: selection, panelSize: size, in: bounds)
        previewLabel.frame = NSRect(x: 12, y: 40,
                                    width: size.width - 24, height: 68)
        let bw: CGFloat = 92
        confirmButton.frame = NSRect(x: 12, y: 8, width: bw, height: 24)
        saveButton.frame = NSRect(x: 12 + bw + 8, y: 8, width: bw + 18,
                                  height: 24)
        cancelButton.frame = NSRect(x: size.width - bw - 12, y: 8,
                                    width: bw, height: 24)
    }

    override func mouseDown(with event: NSEvent) {
        onActivity?()
        let point = convert(event.locationInWindow, from: nil)
        if panel.frame.contains(point), !panel.isHidden { return }
        if event.clickCount == 2, let selection,
           ScreenshotSelectionLogic.hitTest(
               point: point, selection: selection) == .inside {
            onConfirm?(selection)
            return
        }
        dragStart = point
        dragOriginRect = selection
        if let selection, !silent {
            switch ScreenshotSelectionLogic.hitTest(
                point: point, selection: selection) {
            case .handle(let h): dragMode = .resize(h)
            case .inside: dragMode = .move
            case .outside: dragMode = .framing; self.selection = nil
            }
        } else {
            dragMode = .framing
            selection = nil
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        onActivity?()
        guard let start = dragStart else { return }
        let point = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .framing:
            selection = ScreenshotSelectionLogic.normalized(
                from: start, to: point)
        case .move:
            if let origin = dragOriginRect {
                selection = ScreenshotSelectionLogic.moved(
                    origin,
                    by: CGPoint(x: point.x - start.x,
                                y: point.y - start.y),
                    in: bounds)
            }
        case .resize(let handle):
            if let origin = dragOriginRect {
                selection = ScreenshotSelectionLogic.resized(
                    origin, handle: handle, to: point, in: bounds,
                    lockAspect: event.modifierFlags.contains(.shift))
            }
        case .none: break
        }
        layoutPanel()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        onActivity?()
        let wasFraming: Bool
        if case .framing = dragMode { wasFraming = true } else {
            wasFraming = false
        }
        let originRect = dragOriginRect
        dragMode = .none
        dragStart = nil
        dragOriginRect = nil
        guard let selection,
              ScreenshotSelectionLogic.isUsable(selection) else {
            // 框太小：已有选区时恢复原选区继续调整；首次框选误点
            // 直接取消，绝不让全屏遮罩残留（P0）
            if silent || originRect == nil {
                onCancel?()
            } else {
                self.selection = originRect
                layoutPanel()
                needsDisplay = true
            }
            return
        }
        self.selection = ScreenshotSelectionLogic.clamped(
            selection, in: bounds)
        layoutPanel()
        needsDisplay = true
        if silent {
            onConfirm?(self.selection!)
        } else {
            onSelectionSettled?(self.selection!)
        }
    }

    override func rightMouseDown(with event: NSEvent) { onCancel?() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        dirtyRect.fill()
        if !hintText.isEmpty, selection == nil {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.white,
            ]
            let size = (hintText as NSString).size(withAttributes: attrs)
            (hintText as NSString).draw(
                at: NSPoint(x: (bounds.width - size.width) / 2,
                            y: bounds.height - 64),
                withAttributes: attrs)
        }
        guard let rect = selection else { return }
        NSColor.clear.setFill()
        rect.fill(using: .clear)
        DesignSystem.accent.setStroke()
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 1.5
        path.stroke()
        if !silent {
            // 八个手柄：四角+四边中点
            for handle in ScreenshotSelectionLogic.Handle.allCases {
                let p = ScreenshotSelectionLogic.handlePoint(handle, in: rect)
                let box = NSRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
                NSColor.white.setFill()
                box.fill()
                DesignSystem.accent.setStroke()
                NSBezierPath(rect: box).stroke()
            }
        }
    }
}

/// 全屏遮罩窗：无边框、可成为 key 窗口以接收鼠标事件
private final class ScreenshotOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 截图 OCR：⌥S 按模式启动（动态选区/定点预设），调整停稳实时
/// OCR+翻译预览，确认后翻译出悬浮窗；⌥⇧S 静默识别进剪贴板；
/// 定点一键截取已保存区域。Vision 离线识别，后台线程跑。
final class ScreenshotOCR {
    static let shared = ScreenshotOCR()

    var onTextRecognized: ((String, NSRect) -> Void)?
    var onSilentText: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private var overlay: ScreenshotOverlayWindow?
    private var selectionView: ScreenshotSelectionView?
    private var escMonitor: Any?
    private var escGlobalMonitor: Any?
    /// P0-2026-001：同一时间只允许一个截图会话，重复触发直接放弃
    private var sessionGate = SingleFlightGate()
    private var sessionToken: Int?
    private var timeoutWorkItem: DispatchWorkItem?
    private var captureTask: Task<Void, Never>?
    private var previewWorkItem: DispatchWorkItem?
    private var previewGeneration = 0
    private var lastPreviewText = ""
    /// 遮罩闲置上限：无操作 30 秒自动取消，绝不无限期挡住用户操作；
    /// 调整选区等用户活动重置闲置计时（仍有界）。
    private static let overlayTimeout: TimeInterval = 30

    func start(silent: Bool) {
        guard let token = sessionGate.acquire() else { return }
        sessionToken = token
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) }
            ?? NSScreen.main
        guard let screen = screen else { endSession(token: token); return }

        let win = ScreenshotOverlayWindow(contentRect: screen.frame,
                                          styleMask: [.borderless],
                                          backing: .buffered, defer: false)
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false

        let view = ScreenshotSelectionView(
            frame: NSRect(origin: .zero, size: screen.frame.size))
        view.silent = silent
        let mode = ScreenshotSettings.mode
        view.hintText = silent
            ? "拖动框选要识别的区域，Esc 取消"
            : (mode == .dynamic
               ? "拖动框选，松开后可拖动调整选区并实时预览翻译，Esc 取消"
               : "定点预设框已就位：拖动调整，回车或点「翻译」确认，Esc 取消")
        view.onConfirm = { [weak self] rect in
            self?.finishSelection(rect, on: screen, silent: silent,
                                  token: token)
        }
        view.onCancel = { [weak self] in self?.cancel() }
        view.onActivity = { [weak self] in
            self?.resetIdleTimeout(token: token)
        }
        view.onSaveFixed = { [weak self] rect in
            guard let self else { return }
            ScreenshotSettings.saveFixedRegion(.init(
                rect: rect,
                displayID: Self.displayID(of: screen) ?? 0,
                screenSize: screen.frame.size))
            if mode == .preset {
                ScreenshotSettings.rememberPresetSize(
                    rect.size, kind: ScreenshotSettings.presetKind)
            }
            view.setPreview("已保存为定点区域（\(Int(rect.width))×"
                + "\(Int(rect.height))）。之后可用状态栏菜单或设置里"
                + "「一键截取定点」直接截取；也可继续调整后点「翻译」。")
            self.resetIdleTimeout(token: token)
        }
        view.onSelectionSettled = { [weak self] rect in
            self?.scheduleLivePreview(rect, on: screen, token: token)
        }
        win.contentView = view
        overlay = win
        selectionView = view
        lastPreviewText = ""
        previewGeneration += 1
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        resetIdleTimeout(token: token)
        escMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                self?.cancel()
                return nil
            }
            if !silent, event.keyCode == 36 || event.keyCode == 76,
               let rect = self?.selectionView?.currentSelection {
                self?.finishSelection(rect, on: screen, silent: false,
                                      token: token)
                return nil
            }
            return event
        }
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.cancel() }
        }
        // 定点预设：已保存定点在本屏则直接出现在定点位置，
        // 否则以鼠标为锚点显示预设框；出现后固定不跟随。
        if !silent, mode == .preset {
            let initial: NSRect
            if let fixed = ScreenshotSettings.fixedRegion,
               fixed.displayID == (Self.displayID(of: screen) ?? 0),
               abs(fixed.screenSize.width - screen.frame.width) < 2,
               abs(fixed.screenSize.height - screen.frame.height) < 2 {
                initial = fixed.rect
            } else {
                let anchor = NSPoint(
                    x: mouse.x - screen.frame.origin.x,
                    y: mouse.y - screen.frame.origin.y)
                initial = ScreenshotSelectionLogic.presetRect(
                    anchor: anchor,
                    size: ScreenshotSettings.presetSize(
                        ScreenshotSettings.presetKind),
                    in: view.bounds)
            }
            view.setInitialSelection(
                initial,
                preview: "正在识别预设区域…拖动可调整，回车确认翻译。")
            scheduleLivePreview(initial, on: screen, token: token)
        }
    }

    /// 一键截取已保存定点区域：无遮罩直接 OCR 翻译（仍单会话互斥）。
    func startFixedPreset() {
        guard let fixed = ScreenshotSettings.fixedRegion else {
            onError?("尚未保存定点区域：先按截图快捷键框选，"
                     + "点「保存为定点」后再用一键截取。")
            return
        }
        guard let token = sessionGate.acquire() else { return }
        sessionToken = token
        let screen = NSScreen.screens.first {
            Self.displayID(of: $0) == fixed.displayID
        } ?? NSScreen.main
        guard let screen else { endSession(token: token); return }
        let rect = ScreenshotSelectionLogic.clamped(
            fixed.rect,
            in: NSRect(origin: .zero, size: screen.frame.size))
        finishSelection(rect, on: screen, silent: false, token: token,
                        overlayAlreadyGone: true)
    }

    private static func displayID(of screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber)?.uint32Value
    }

    private func resetIdleTimeout(token: Int) {
        timeoutWorkItem?.cancel()
        let deadline = SessionDeadline(
            startedAt: ProcessInfo.processInfo.systemUptime,
            timeout: Self.overlayTimeout)
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGate.isCurrent(token: token),
                  deadline.isExpired(
                      now: ProcessInfo.processInfo.systemUptime)
            else { return }
            self.cancel()
        }
        timeoutWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.overlayTimeout, execute: item)
    }

    /// 选区调整停稳后实时预览：防抖 0.45s，捕获时排除本 App 窗口
    /// （遮罩不入图），OCR 后翻译；代次校验丢弃过期结果，失败只在
    /// 面板提示、不取消会话。
    private func scheduleLivePreview(_ rect: NSRect, on screen: NSScreen,
                                     token: Int) {
        previewWorkItem?.cancel()
        previewGeneration += 1
        let generation = previewGeneration
        selectionView?.setPreview("正在识别选区…")
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGate.isCurrent(token: token),
                  generation == self.previewGeneration else { return }
            self.captureTask?.cancel()
            self.captureTask = Task { [weak self] in
                guard let self,
                      let image = await self.captureSelection(
                          rect, on: screen)
                else {
                    await MainActor.run { [weak self] in
                        guard let self,
                              generation == self.previewGeneration,
                              self.sessionGate.isCurrent(token: token)
                        else { return }
                        self.selectionView?.setPreview(
                            "预览截图失败（可能未授权屏幕录制）；"
                            + "仍可点「翻译」重试，或 Esc 取消。")
                    }
                    return
                }
                if Task.isCancelled { return }
                self.recognize(image: image) { [weak self] text in
                    guard let self,
                          generation == self.previewGeneration,
                          self.sessionGate.isCurrent(token: token)
                    else { return }
                    guard let text, !text.isEmpty else {
                        self.lastPreviewText = ""
                        self.selectionView?.setPreview(
                            "未识别到文字，拖动调整选区后再试。")
                        return
                    }
                    self.selectionView?.setPreview(
                        "原文：\(text)\n翻译中…")
                    guard text != self.lastPreviewText else { return }
                    self.lastPreviewText = text
                    Task { [weak self] in
                        let translated = try? await TranslationService
                            .shared.translate(text)
                        await MainActor.run {
                            guard let self,
                                  generation == self.previewGeneration,
                                  self.sessionGate.isCurrent(token: token)
                            else { return }
                            if let translated, !translated.isEmpty {
                                self.selectionView?.setPreview(
                                    "原文：\(text)\n译文：\(translated)")
                            } else {
                                self.selectionView?.setPreview(
                                    "原文：\(text)\n（预览翻译失败，"
                                    + "点「翻译」可重试）")
                            }
                        }
                    }
                }
            }
        }
        previewWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45,
                                      execute: item)
    }

    private func removeEscMonitor() {
        if let m = escMonitor { NSEvent.removeMonitor(m) }
        escMonitor = nil
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m) }
        escGlobalMonitor = nil
    }

    /// 紧急/常规取消：释放遮罩、监听器、超时器、预览与会话锁。幂等。
    func cancel() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        previewWorkItem?.cancel()
        previewWorkItem = nil
        previewGeneration += 1
        captureTask?.cancel()
        captureTask = nil
        removeEscMonitor()
        overlay?.orderOut(nil)
        overlay = nil
        selectionView = nil
        if let token = sessionToken { sessionGate.release(token: token) }
        sessionGate.forceRelease()
        sessionToken = nil
    }

    private func endSession(token: Int) {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        previewWorkItem?.cancel()
        previewWorkItem = nil
        captureTask = nil
        sessionGate.release(token: token)
        if sessionToken == token { sessionToken = nil }
    }

    private func finishSelection(_ rect: NSRect, on screen: NSScreen,
                                 silent: Bool, token: Int,
                                 overlayAlreadyGone: Bool = false) {
        timeoutWorkItem?.cancel()
        previewWorkItem?.cancel()
        previewGeneration += 1
        captureTask?.cancel()
        removeEscMonitor()
        overlay?.orderOut(nil)
        overlay = nil
        selectionView = nil
        if !silent, ScreenshotSettings.mode == .preset {
            ScreenshotSettings.rememberPresetSize(
                rect.size, kind: ScreenshotSettings.presetKind)
        }
        let ocrTimeout = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGate.isCurrent(token: token)
            else { return }
            self.captureTask?.cancel()
            self.endSession(token: token)
            if !silent { self.onError?("识别超时，请重试") }
        }
        timeoutWorkItem = ocrTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20,
                                      execute: ocrTimeout)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (overlayAlreadyGone ? 0 : 0.15)) {
            [weak self] in
            guard let self = self else { return }
            self.captureTask = Task { [weak self] in
                guard let self = self else { return }
                guard let image = await self.captureSelection(
                    rect, on: screen) else {
                    await MainActor.run {
                        guard self.sessionGate.isCurrent(token: token)
                        else { return }
                        self.endSession(token: token)
                        if !silent {
                            self.onError?("截图失败，请重试"
                                + "（确认已授权屏幕录制）")
                        }
                    }
                    return
                }
                if Task.isCancelled { return }
                self.recognize(image: image) { [weak self] text in
                    guard let self = self else { return }
                    guard self.sessionGate.isCurrent(token: token)
                    else { return }
                    self.endSession(token: token)
                    guard let text = text, !text.isEmpty else {
                        if !silent {
                            self.onError?("没有识别到文字，请换个区域再试")
                        }
                        return
                    }
                    if silent {
                        self.onSilentText?(text)
                    } else {
                        let screenRect = NSRect(
                            x: screen.frame.origin.x + rect.origin.x,
                            y: screen.frame.origin.y + rect.origin.y,
                            width: rect.width, height: rect.height)
                        self.onTextRecognized?(text, screenRect)
                    }
                }
            }
        }
    }

    /// ScreenCaptureKit 截图：排除本 App 窗口（遮罩/面板不入图，
    /// 实时预览与正式截取共用）；sourceRect 显示器局部左上原点，
    /// rect 为遮罩视图坐标（左下原点），y 翻转。
    private func captureSelection(_ rect: NSRect,
                                  on screen: NSScreen) async -> CGImage? {
        guard let num = Self.displayID(of: screen) else { return nil }
        let displayID = CGDirectDisplayID(num)
        guard let content = try? await SCShareableContent
                .excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(
                  where: { $0.displayID == displayID }) else { return nil }
        let ownApps = content.applications.filter {
            $0.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        let filter = SCContentFilter(display: display,
                                     excludingApplications: ownApps,
                                     exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: rect.minX,
                                   y: screen.frame.height - rect.maxY,
                                   width: rect.width, height: rect.height)
        let scale = screen.backingScaleFactor
        config.width = max(1, Int(rect.width * scale))
        config.height = max(1, Int(rect.height * scale))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        return try? await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: config)
    }

    /// Vision 离线文字识别：后台线程跑请求，结果回主线程
    func recognize(image: CGImage, completion: @escaping (String?) -> Void) {
        let request = VNRecognizeTextRequest { req, error in
            if error != nil {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let observations = req.results as? [VNRecognizedTextObservation]
                ?? []
            let text = observations.compactMap {
                $0.topCandidates(1).first?.string
            }.joined(separator: "\n")
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                completion(trimmed.isEmpty ? nil : trimmed)
            }
        }
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }
}
