import AppKit

@MainActor
enum RegionScreenshot {
    private enum CaptureError: LocalizedError {
        case permission, failed
        var errorDescription: String? {
            self == .permission
                ? L("Allow Digger in System Settings → Privacy & Security → Screen Recording.",
                    "请在系统设置 → 隐私与安全性 → 屏幕录制中授权 Digger。",
                    "システム設定 → プライバシーとセキュリティ → 画面収録で Digger を許可してください。")
                : L("Could not read the screenshot.", "无法读取截图。", "スクリーンショットを読み取れませんでした。")
        }
    }

    static func capture() async throws -> Data? {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw CaptureError.permission }
        guard let region = await RegionPicker().select() else { return nil }
        try await Task.sleep(for: .milliseconds(120))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("digger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("region.png")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-t", "png", "-R\(Int(region.minX)),\(Int(region.minY)),\(Int(region.width)),\(Int(region.height))", file.path]
        proc.standardOutput = FileHandle.nullDevice; proc.standardError = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { cont in
            proc.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try proc.run() } catch { cont.resume(throwing: error) }
        }
        guard status == 0, let data = try? Data(contentsOf: file), NSImage(data: data) != nil else { throw CaptureError.failed }
        return data
    }
}

@MainActor
private final class RegionPicker {
    private var windows: [NSWindow] = [], cont: CheckedContinuation<CGRect?, Never>?

    func select() async -> CGRect? {
        await withCheckedContinuation { c in
            cont = c
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            for screen in NSScreen.screens {
                let win = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                win.level = .screenSaver; win.isOpaque = false; win.backgroundColor = .clear
                win.hasShadow = false; win.isReleasedWhenClosed = false; win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                let view = RegionPickerView(frame: NSRect(origin: .zero, size: screen.frame.size))
                view.onFinish = { [self] r in
                    finish(r.map { CGRect(x: screen.frame.minX + $0.minX, y: top - screen.frame.minY - $0.maxY, width: $0.width, height: $0.height).integral })
                }
                win.contentView = view; windows.append(win); win.orderFrontRegardless()
                if screen.frame.contains(NSEvent.mouseLocation) { win.makeKey(); win.makeFirstResponder(view) }
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func finish(_ region: CGRect?) {
        for w in windows { (w.contentView as? RegionPickerView)?.onFinish = nil; w.orderOut(nil) }
        windows.removeAll(); cont?.resume(returning: region); cont = nil
    }
    private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
}

@MainActor
final class RegionPickerView: NSView {
    var onFinish: ((CGRect?) -> Void)?
    private var start: CGPoint?
    private(set) var selection: CGRect?
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        let mask = NSBezierPath(rect: bounds)
        if let selection { mask.append(NSBezierPath(rect: selection)) }
        mask.windingRule = .evenOdd; NSColor.black.withAlphaComponent(0.42).setFill(); mask.fill()
        if let selection { NSColor.white.setStroke(); let b = NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5)); b.lineWidth = 1; b.stroke() }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey(); window?.makeFirstResponder(self)
        start = convert(event.locationInWindow, from: nil); selection = nil; needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        selection = Self.selectionRect(from: start, to: convert(event.locationInWindow, from: nil), bounds: bounds); needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        if let selection, selection.width >= 2, selection.height >= 2 { onFinish?(selection) }
    }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { onFinish?(nil) } }

    static func selectionRect(from start: CGPoint, to end: CGPoint, bounds: CGRect) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)).intersection(bounds)
    }
}
