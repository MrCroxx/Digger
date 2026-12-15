import AppKit
import ApplicationServices
import Carbon

struct PermissionStatus: Equatable { let accessibility: Bool, screenRecording: Bool }

enum PermissionChecker {
    static func currentStatus() -> PermissionStatus { .init(accessibility: AXIsProcessTrusted(), screenRecording: CGPreflightScreenCaptureAccess()) }
    static func needsAttention() -> Bool { !AXIsProcessTrusted() }
}

enum SystemPreferencesLinks {
    static func openAccessibility() { open("Privacy_Accessibility") }
    static func openScreenRecording() { if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }; open("Privacy_ScreenCapture") }
    private static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }
}

struct KeyboardShortcut: Equatable {
    static let didChange = Notification.Name("DiggerShortcutDidChange")
    static let recordingBegan = Notification.Name("DiggerShortcutRecordingBegan")
    static let recordingEnded = Notification.Name("DiggerShortcutRecordingEnded")
    static let relevantModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
    let keyCode: CGKeyCode, modifiers: CGEventFlags
    init(keyCode: CGKeyCode, modifiers: CGEventFlags) { self.keyCode = keyCode; self.modifiers = modifiers.intersection(Self.relevantModifiers) }

    var carbonModifiers: UInt32 {
        (modifiers.contains(.maskCommand) ? UInt32(cmdKey) : 0) | (modifiers.contains(.maskControl) ? UInt32(controlKey) : 0) |
        (modifiers.contains(.maskAlternate) ? UInt32(optionKey) : 0) | (modifiers.contains(.maskShift) ? UInt32(shiftKey) : 0)
    }

    func matches(event: CGEvent) -> Bool {
        CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)) == keyCode && event.flags.intersection(Self.relevantModifiers) == modifiers
    }

    func displayString() -> String {
        let mods = [(CGEventFlags.maskCommand, "Cmd"), (.maskControl, "Ctrl"), (.maskAlternate, "Opt"), (.maskShift, "Shift")]
            .compactMap { modifiers.contains($0.0) ? $0.1 : nil }
        return (mods + [Self.special[keyCode] ?? Self.keyString(for: keyCode)?.uppercased() ?? "Key\(keyCode)"]).joined(separator: "+")
    }

    static func from(keyCode: CGKeyCode, modifiers: NSEvent.ModifierFlags) -> KeyboardShortcut? {
        let f = modifiers.intersection([.command, .control, .option, .shift])
        return f.isEmpty ? nil : KeyboardShortcut(keyCode: keyCode, modifiers: CGEventFlags(rawValue: UInt64(f.rawValue)))
    }

    private static let special: [CGKeyCode: String] = [
        CGKeyCode(kVK_Return): "Return", CGKeyCode(kVK_Escape): "Esc", CGKeyCode(kVK_Delete): "Delete",
        CGKeyCode(kVK_ForwardDelete): "ForwardDelete", CGKeyCode(kVK_Tab): "Tab", CGKeyCode(kVK_Space): "Space",
        CGKeyCode(kVK_LeftArrow): "Left", CGKeyCode(kVK_RightArrow): "Right", CGKeyCode(kVK_UpArrow): "Up", CGKeyCode(kVK_DownArrow): "Down",
    ]

    private static func keyString(for keyCode: CGKeyCode) -> String? {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = unsafeBitCast(ptr, to: CFData.self) as Data
        var dead: UInt32 = 0, len = 0, chars = [UniChar](repeating: 0, count: 4)
        let st = data.withUnsafeBytes { buf -> OSStatus in
            guard let layout = buf.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return -1 }
            return UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), 0, &dead, chars.count, &len, &chars)
        }
        return st == noErr && len > 0 ? String(utf16CodeUnits: chars, count: len) : nil
    }
}

struct ShortcutPressState {
    private var held = false
    mutating func press() -> Bool { guard !held else { return false }; held = true; return true }
    mutating func release() { held = false }
}

@MainActor
final class GlobalShortcutMonitor {
    private static let signature: OSType = 0x44494752
    private var hotKey: EventHotKeyRef?, eventHandler: EventHandlerRef?, registrationError: OSStatus?
    private(set) var registeredShortcut: KeyboardShortcut?
    private var recording = false, pressState = ShortcutPressState()
    private var observers: [NSObjectProtocol] = [], mouseMonitors: [Any] = []
    private let selectionHandler: SelectionHandler, shortcutProvider: () -> KeyboardShortcut

    init(selectionHandler: SelectionHandler, shortcutProvider: @escaping () -> KeyboardShortcut = AppPreferences.popupShortcut) {
        self.selectionHandler = selectionHandler; self.shortcutProvider = shortcutProvider
    }

    var statusDescription: String {
        let s = shortcutProvider().displayString()
        if recording { return L("Recording…", "录制中…", "記録中…") }
        if let err = registrationError { return "\(s) · " + L("Failed", "失败", "失敗") + " (\(err))" }
        guard hotKey != nil else { return "\(s) · " + L("Not registered", "未注册", "未登録") }
        return "\(s) · " + (PermissionChecker.needsAttention() ? L("Accessibility needed", "需要辅助功能权限", "アクセシビリティ必要") : L("Ready", "已就绪", "準備完了"))
    }

    @discardableResult
    func start() -> Bool {
        if eventHandler == nil {
            var types = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
            ]
            let st = InstallEventHandler(GetEventDispatcherTarget(), { _, event, ctx in
                guard let event, let ctx else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                      id.signature == 0x44494752, id.id == 1 else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated {
                    Unmanaged<GlobalShortcutMonitor>.fromOpaque(ctx).takeUnretainedValue()
                        .handleKey(pressed: GetEventKind(event) == UInt32(kEventHotKeyPressed))
                }
                return noErr
            }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
            guard st == noErr else { registrationError = st; return false }
            observe()
        }
        return registerShortcut()
    }

    private func registerShortcut() -> Bool {
        guard !recording else { return false }
        let s = shortcutProvider()
        if hotKey != nil, registeredShortcut == s { return true }
        unregisterShortcut()
        let st = RegisterEventHotKey(UInt32(s.keyCode), s.carbonModifiers, EventHotKeyID(signature: Self.signature, id: 1),
                                     GetEventDispatcherTarget(), UInt32(kEventHotKeyExclusive), &hotKey)
        registrationError = st == noErr ? nil : st
        guard st == noErr else {
            selectionPopup.showNotice(title: L("Shortcut unavailable", "快捷键不可用", "ショートカット使用不可"),
                                      message: L("Choose another shortcut in Settings.", "请在设置中更换快捷键。", "設定で別のショートカットを選んでください。"))
            return false
        }
        registeredShortcut = s
        return true
    }

    private func handleKey(pressed: Bool) {
        guard pressed else { pressState.release(); return }
        guard !recording, pressState.press(), !(NSApp.isActive && NSApp.keyWindow != nil) else { return }
        guard !PermissionChecker.needsAttention() else {
            selectionPopup.showNotice(title: L("Accessibility", "辅助功能", "アクセシビリティ"),
                                      message: L("Allow Digger in System Settings → Privacy & Security → Accessibility.",
                                                 "请在系统设置 → 隐私与安全性 → 辅助功能中授权 Digger。",
                                                 "システム設定 → プライバシーとセキュリティ → アクセシビリティで Digger を許可してください。"),
                                      needsAccessibility: true)
            return
        }
        let h = selectionHandler; Task.detached { await h.handleShortcut() }
    }

    private func unregisterShortcut() {
        pressState = ShortcutPressState()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil; registeredShortcut = nil
    }

    private func observe() {
        for name in [KeyboardShortcut.didChange, KeyboardShortcut.recordingBegan, KeyboardShortcut.recordingEnded] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let n = note.name
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if n == KeyboardShortcut.recordingBegan { self.recording = true; self.unregisterShortcut() }
                    else if n == KeyboardShortcut.recordingEnded { self.recording = false; _ = self.registerShortcut() }
                    else if !self.recording { _ = self.registerShortcut() }
                }
            })
        }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { _ in Task { @MainActor in selectionPopup.dismissIfClickOutside(NSEvent.mouseLocation) } }) { mouseMonitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { e in MainActor.assumeIsolated { selectionPopup.dismissIfClickOutside(NSEvent.mouseLocation) }; return e }) { mouseMonitors.append(m) }
    }

    func stop() {
        unregisterShortcut()
        if let eventHandler { RemoveEventHandler(eventHandler) }; eventHandler = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
        mouseMonitors.forEach(NSEvent.removeMonitor); mouseMonitors.removeAll()
    }
}
