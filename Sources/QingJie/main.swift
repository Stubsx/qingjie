import AppKit
import SwiftUI
import OSLog
import QingJieCore

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let state = AppState()
    let captureService = CaptureService()
    let hotKeys = HotKeys()
    let recordingService = RecordingService()
    private var waitingToQuit = false
    var statusItem: NSStatusItem!
    var homeWindow: NSWindow!
    var editors: [NSWindow] = []
    var pins: [NSWindow] = []
    var captureMenuItems: [(NSMenuItem, CaptureShortcutAction, String)] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--scroll-input-check") {
            Task {
                do { try await SmokeTest.checkScrollInputRouting(); print("SCROLL INPUT CHECK PASSED"); NSApp.terminate(nil) }
                catch { fputs("SCROLL INPUT CHECK FAILED: \(error)\n", stderr); exit(1) }
            }
            return
        }
        if CommandLine.arguments.contains("--smoke-test") { runSmokeTest(); return }
        if let identifier = Bundle.main.bundleIdentifier,
           let existing = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter({ $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated })
            .first(where: { $0.isFinishedLaunching || $0.processIdentifier < ProcessInfo.processInfo.processIdentifier }) {
            if let url = existing.bundleURL {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                configuration.createsNewApplicationInstance = false
                NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            } else {
                existing.activate(options: [.activateAllWindows])
                NSApp.terminate(nil)
            }
            return
        }
        NSApp.setActivationPolicy(DockIconSettings.shared.showsIcon ? .regular : .accessory)
        createMenus()
        state.capture = { [weak self] in self?.capture($0) }
        state.recordScreen = { [weak self] in self?.recordScreen() }
        state.importImage = { [weak self] in self?.importImage() }
        state.openHistory = { [weak self] url in
            if url.pathExtension.lowercased() == "pdf" {
                if !NSWorkspace.shared.open(url) { self?.state.notice = "无法打开 PDF，请在访达中查看。" }
            } else { self?.openImage(url) }
        }
        state.showDemo = { [weak self] in self?.demo() }
        state.showScrollDemo = { [weak self] in
            guard let self, !recordingService.busy else { return }; captureService.showScrollDemo()
        }
        state.requestPermission = { [weak self] in self?.captureService.showPermissionHelp() }
        captureService.onPermissionChange = { [weak self] in self?.state.hasPermission = CGPreflightScreenCaptureAccess() }
        captureService.onExport = { [weak self] in self?.state.remember($0) }
        captureService.onPin = { [weak self] image, frame in self?.pin(image, at: frame) }
        recordingService.selectTarget = { [weak self] completion in
            guard let self else { return }
            captureService.selectForRecording(service: recordingService, completion)
        }
        recordingService.cancelSelection = { [weak self] in self?.captureService.cancelRecordingSelection() }
        recordingService.finishSelection = { [weak self] in self?.captureService.finishRecordingSelection() }
        recordingService.shortcutLabel = { [weak self] in self?.hotKeys.configuration[.recording]?.display ?? "菜单栏「停止录屏」" }
        recordingService.onChange = { [weak self] in
            guard let self else { return }
            state.recordingTitle = recordingService.statusTitle
            state.recordingBusy = recordingService.busy
            statusItem.button?.image = NSImage(systemSymbolName: recordingService.isWriting ? "record.circle" : "viewfinder", accessibilityDescription: "轻截")
            refreshShortcutPresentation()
        }
        recordingService.onSettled = { [weak self] in
            guard let self, waitingToQuit else { return }
            waitingToQuit = false; NSApp.reply(toApplicationShouldTerminate: true)
        }
        hotKeys.onTrigger = { [weak self] action in
            switch action {
            case .region: self?.capture(.region)
            case .fullscreen: self?.capture(.fullscreen)
            case .recording: self?.recordScreen()
            }
        }
        hotKeys.onChange = { [weak self] in self?.refreshShortcutPresentation() }
        hotKeys.register()
        UpdateSettings.shared.startAutomaticChecks()
        homeWindow = makeWindow(title: "轻截 · 工作台", size: NSSize(width: 1040, height: 740), content: HomeView(state: state, hotKeys: hotKeys))
        homeWindow.delegate = self
        homeWindow.setFrameAutosaveName("QingJieHome")
        showHome()
        if CommandLine.arguments.contains("--demo") { captureService.showInlineDemo() }
    }
    func applicationDidBecomeActive(_ notification: Notification) { state.hasPermission = CGPreflightScreenCaptureAccess() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard recordingService.busy else { return .terminateNow }
        if recordingService.isWriting {
            waitingToQuit = true; recordingService.prepareToQuit(); return .terminateLater
        }
        recordingService.cancel(); return .terminateNow
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Logger(subsystem: "com.local.qingjie", category: "Capture").notice("Application reopen requested. hasVisibleWindows=\(flag)")
        guard !captureService.busy, !recordingService.busy else { return false }
        showHome(); return true
    }
    private func makeWindow<V: View>(title: String, size: NSSize, content: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title; window.titlebarAppearsTransparent = true; window.isReleasedWhenClosed = false
        window.backgroundColor = .white; window.contentView = NSHostingView(rootView: content)
        window.center(); return window
    }
    @objc func showHome() { homeWindow?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func showSettings() {
        state.page = .settings
        showHome()
    }
    private func refreshShortcutPresentation() {
        state.shortcutConfiguration = hotKeys.configuration; state.hotKeyFailed = hotKeys.failed
        for (item, action, title) in captureMenuItems {
            let currentTitle = action == .recording ? recordingService.statusTitle : title
            item.title = currentTitle + (hotKeys.configuration[action].map { "  " + $0.display } ?? "")
        }
    }
    private func capture(_ mode: CaptureMode) {
        guard !recordingService.busy else { NSSound.beep(); return }
        captureService.capture(mode)
    }
    @objc func region() { capture(.region) }
    @objc func fullscreen() { capture(.fullscreen) }
    @objc func recordScreen() {
        guard !captureService.busy || [.selecting, .configuring].contains(recordingService.phase) else { return }
        recordingService.toggle()
    }
    @objc func demo() { guard !recordingService.busy else { return }; captureService.showInlineDemo() }
    @objc func importImage() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false; panel.title = "打开图片进行标注"
        panel.begin { [weak self] response in if response == .OK, let url = panel.url { self?.openImage(url) } }
    }
    func openImage(_ url: URL) {
        guard let source = NSImage(contentsOf: url), let image = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            let alert = NSAlert(); alert.messageText = "无法打开这张图片"; alert.informativeText = "请选择有效的 PNG、JPEG、HEIC 或 TIFF 图片。"; alert.runModal(); return
        }
        openEditor(image)
    }
    func openEditor(_ image: CGImage) {
        let model = EditorModel(image: image)
        model.onExport = { [weak self] in self?.state.remember($0) }
        model.onFileExport = { [weak self] in self?.state.remember(.saved($0)) }
        model.onPin = { [weak self] in self?.pin($0) }
        let window = makeWindow(title: "轻截 · 截图标注", size: NSSize(width: 1120, height: 760), content: EditorView(model: model))
        window.delegate = self; window.minSize = NSSize(width: 980, height: 680)
        editors.append(window); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func pin(_ image: CGImage, at selection: CGRect? = nil) {
        let targetScreen = selection.flatMap { frame in
            NSScreen.screens.first(where: { $0.frame.intersects(frame) })
        } ?? NSScreen.main
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size: NSSize
        var origin: CGPoint?
        if let selection {
            let pixelsPerPoint = targetScreen?.backingScaleFactor ?? 1
            let natural = CGSize(width: CGFloat(image.width) / pixelsPerPoint, height: CGFloat(image.height) / pixelsPerPoint)
            let scale = min(1, max(1, visible.width - 20) / natural.width, max(1, visible.height - 20) / natural.height)
            size = NSSize(width: natural.width * scale, height: natural.height * scale)
            let preferred = CGPoint(x: selection.midX - size.width / 2, y: selection.midY - size.height / 2)
            origin = CGPoint(x: min(max(visible.minX, preferred.x), max(visible.minX, visible.maxX - size.width)),
                             y: min(max(visible.minY, preferred.y), max(visible.minY, visible.maxY - size.height)))
        } else {
            let scale = min(0.55, visible.width * 0.65 / CGFloat(image.width), visible.height * 0.7 / CGFloat(image.height))
            size = NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        }
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.level = .floating; panel.hidesOnDeactivate = false
        panel.isOpaque = false; panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; panel.isMovableByWindowBackground = true
        panel.hasShadow = true; panel.delegate = self; panel.aspectRatio = size; panel.minSize = NSSize(width: 80, height: max(40, size.height / size.width * 80))
        let view = PinnedImageView(frame: .zero); view.image = NSImage(cgImage: image, size: size); view.imageScaling = .scaleProportionallyUpOrDown
        view.toolTip = "拖动移动 · 边缘缩放 · 双击关闭 · 右键查看更多"
        panel.contentView = view
        if let origin { panel.setFrameOrigin(origin) } else { panel.center() }
        pins.append(panel); panel.orderFrontRegardless()
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        editors.removeAll { $0 === window }; pins.removeAll { $0 === window }
        if window === homeWindow { hotKeys.cancelRecording() }
    }
    private func createMenus() {
        let main = NSMenu()
        let appMenu = NSMenu(); appMenu.addItem(withTitle: "关于轻截", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator()); add("设置…", action: #selector(showSettings), key: ",", to: appMenu)
        appMenu.addItem(.separator()); appMenu.addItem(withTitle: "退出轻截", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem(); appItem.submenu = appMenu; main.addItem(appItem)
        let fileMenu = NSMenu(title: "文件")
        add("打开图片…", action: #selector(importImage), key: "o", to: fileMenu)
        addCapture("区域截图", selector: #selector(region), action: .region, to: fileMenu)
        addCapture("全屏截图", selector: #selector(fullscreen), action: .fullscreen, to: fileMenu)
        addCapture("开始录屏", selector: #selector(recordScreen), action: .recording, to: fileMenu)
        fileMenu.addItem(.separator()); add("显示工作台", action: #selector(showHome), to: fileMenu)
        let fileItem = NSMenuItem(title: "文件", action: nil, keyEquivalent: ""); fileItem.submenu = fileMenu; main.addItem(fileItem)
        let editMenu = NSMenu(title: "编辑")
        for (title, selector, key) in [("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(withTitle: title, action: selector, keyEquivalent: key)
        }
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: ""); editItem.submenu = editMenu; main.addItem(editItem)
        NSApp.mainMenu = main
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "轻截")
        let menu = NSMenu()
        addCapture("区域截图", selector: #selector(region), action: .region, to: menu)
        addCapture("全屏截图", selector: #selector(fullscreen), action: .fullscreen, to: menu)
        addCapture("开始录屏", selector: #selector(recordScreen), action: .recording, to: menu)
        menu.addItem(.separator()); add("打开图片…", action: #selector(importImage), to: menu)
        add("显示工作台", action: #selector(showHome), to: menu); add("体验标注", action: #selector(demo), to: menu)
        add("设置…", action: #selector(showSettings), to: menu)
        menu.addItem(.separator()); menu.addItem(withTitle: "退出轻截", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }
    private func addCapture(_ title: String, selector: Selector, action: CaptureShortcutAction, to menu: NSMenu) {
        let item = NSMenuItem(title: title + (hotKeys.configuration[action].map { "  " + $0.display } ?? ""), action: selector, keyEquivalent: "")
        item.target = self; menu.addItem(item); captureMenuItems.append((item, action, title))
    }
    private func add(_ title: String, action: Selector, key: String = "", to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; menu.addItem(item)
    }
    private func runSmokeTest() {
        Task {
            do { try SmokeTest.run(); try await SmokeTest.runWorkerChecks(); print("SMOKE TEST PASSED"); NSApp.terminate(nil) }
            catch { fputs("SMOKE TEST FAILED: \(error)\n", stderr); exit(1) }
        }
    }
}

final class PinnedImageView: NSImageView {
    private(set) var closeButton: NSButton!
    private var pointerTracking: NSTrackingArea?
    private var resizingHandle: RectResizeHandle?
    private var resizeStartFrame: CGRect?
    private var resizeStartPoint: CGPoint?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageFrameStyle = .none; wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor
        let icon = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭贴图")
        closeButton = NSButton(image: icon!, target: self, action: #selector(closePin))
        closeButton.isBordered = false; closeButton.imagePosition = .imageOnly; closeButton.contentTintColor = .white
        closeButton.wantsLayer = true; closeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        closeButton.layer?.cornerRadius = 12; closeButton.toolTip = "关闭贴图"; closeButton.isHidden = true
        closeButton.setAccessibilityLabel("关闭贴图"); addSubview(closeButton)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
    override func layout() {
        super.layout()
        closeButton.frame = CGRect(x: bounds.width - 36, y: 12, width: 24, height: 24)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area); pointerTracking = area
    }
    func resizeHandle(at point: CGPoint) -> RectResizeHandle? {
        guard bounds.contains(point) else { return nil }
        return InteractionGeometry.resizeHandle(at: point, rect: bounds, cornerRadius: 10, edgeRadius: 6)
    }
    private func cursor(for handle: RectResizeHandle) -> NSCursor {
        switch handle {
        case .corner(let corner): return corner.cursor
        case .edge(let edge):
            switch edge {
            case .top, .bottom: return .resizeUpDown
            case .left, .right: return .resizeLeftRight
            }
        }
    }
    func cursor(at point: CGPoint) -> NSCursor {
        if !closeButton.isHidden, closeButton.frame.contains(point) { return .pointingHand }
        return resizeHandle(at: point).map { cursor(for: $0) } ?? .arrow
    }
    private func updateHover(at point: CGPoint) {
        guard resizingHandle == nil else { return }
        closeButton.isHidden = !bounds.contains(point)
        cursor(at: point).set()
    }
    override func mouseEntered(with event: NSEvent) { updateHover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { updateHover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) {
        guard resizingHandle == nil else { return }
        closeButton.isHidden = true; NSCursor.arrow.set()
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.close(); return }
        let point = convert(event.locationInWindow, from: nil)
        if let handle = resizeHandle(at: point), let frame = window?.frame {
            resizingHandle = handle; resizeStartFrame = frame; resizeStartPoint = screenPoint(event)
            closeButton.isHidden = true; cursor(for: handle).set(); return
        }
        window?.performDrag(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let resizingHandle, let resizeStartFrame, let resizeStartPoint else { return }
        let point = screenPoint(event)
        let delta = CGSize(width: point.x - resizeStartPoint.x, height: point.y - resizeStartPoint.y)
        window?.setFrame(resizedFrame(resizeStartFrame, handle: resizingHandle, delta: delta), display: true)
        cursor(for: resizingHandle).set()
    }
    override func mouseUp(with event: NSEvent) {
        guard resizingHandle != nil else { return }
        mouseDragged(with: event)
        resizingHandle = nil; resizeStartFrame = nil; resizeStartPoint = nil
        updateHover(at: convert(event.locationInWindow, from: nil))
    }
    private func screenPoint(_ event: NSEvent) -> CGPoint {
        window?.convertToScreen(CGRect(origin: event.locationInWindow, size: .zero)).origin ?? NSEvent.mouseLocation
    }
    private func resizedFrame(_ start: CGRect, handle: RectResizeHandle, delta: CGSize) -> CGRect {
        let ratio = start.width / start.height, minimum = window?.minSize ?? CGSize(width: 80, height: 40)
        func clamp(_ size: CGSize) -> CGSize {
            let scale = max(1, minimum.width / size.width, minimum.height / size.height)
            return CGSize(width: size.width * scale, height: size.height * scale)
        }
        switch handle {
        case .corner(let corner):
            let horizontal = corner == .topLeft || corner == .bottomLeft ? start.width - delta.width : start.width + delta.width
            let vertical = corner == .topLeft || corner == .topRight ? start.height + delta.height : start.height - delta.height
            let width = max(1, horizontal), height = max(1, vertical)
            let useWidth = abs(delta.width) / start.width >= abs(delta.height) / start.height
            let size = clamp(useWidth ? CGSize(width: width, height: width / ratio) : CGSize(width: height * ratio, height: height))
            let origin: CGPoint
            switch corner {
            case .topLeft: origin = CGPoint(x: start.maxX - size.width, y: start.minY)
            case .topRight: origin = CGPoint(x: start.minX, y: start.minY)
            case .bottomLeft: origin = CGPoint(x: start.maxX - size.width, y: start.maxY - size.height)
            case .bottomRight: origin = CGPoint(x: start.minX, y: start.maxY - size.height)
            }
            return CGRect(origin: origin, size: size)
        case .edge(let edge):
            switch edge {
            case .left, .right:
                let width = max(1, edge == .left ? start.width - delta.width : start.width + delta.width)
                let size = clamp(CGSize(width: width, height: width / ratio))
                let x = edge == .left ? start.maxX - size.width : start.minX
                return CGRect(x: x, y: start.midY - size.height / 2, width: size.width, height: size.height)
            case .top, .bottom:
                let height = max(1, edge == .top ? start.height + delta.height : start.height - delta.height)
                let size = clamp(CGSize(width: height * ratio, height: height))
                let y = edge == .top ? start.maxY - size.height : start.minY
                return CGRect(x: start.midX - size.width / 2, y: y, width: size.width, height: size.height)
            }
        }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copy = NSMenuItem(title: "复制贴图", action: #selector(copyImage), keyEquivalent: ""); copy.target = self; menu.addItem(copy)
        let opacity = NSMenuItem(title: window?.alphaValue == 1 ? "半透明" : "不透明", action: #selector(toggleOpacity), keyEquivalent: ""); opacity.target = self; menu.addItem(opacity)
        menu.addItem(.separator())
        let close = NSMenuItem(title: "关闭贴图", action: #selector(closePin), keyEquivalent: ""); close.target = self; menu.addItem(close)
        return menu
    }
    @objc private func closePin() { window?.close() }
    @objc private func toggleOpacity() { window?.alphaValue = window?.alphaValue == 1 ? 0.55 : 1 }
    @objc private func copyImage() { guard let image else { return }; NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate: NSApplicationDelegate = CommandLine.arguments.contains("--scroll-input-fixture") ? ScrollInputFixture() : AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
