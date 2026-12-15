import AppKit
import CoreText
import Foundation

@main
struct Digger {
    static func main() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--smoke-test") {
            guard let bundleURL = Bundle.main.url(forResource: "digger_digger", withExtension: "bundle"),
                  let res = Bundle(url: bundleURL), let iconURL = res.url(forResource: "AppIcon", withExtension: "icns"),
                  let icon = NSImage(contentsOf: iconURL), icon.isValid else {
                fatalError("Packaged app resources are missing or resolved outside the app")
            }
            print("Digger packaged startup and resources passed."); return
        }
        #if DEBUG
        if args.contains("--preview") { PreviewMode.run(); return }
        #endif

        StartOnLoginManager.refreshPreference()
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        let mainMenu = MainMenuController(); app.mainMenu = mainMenu.build()
        let eventTap = GlobalShortcutMonitor(selectionHandler: SelectionHandler())
        #if DEBUG
        if args.contains("--diagnose") { eventTap.start(); print("[Digger] \(eventTap.statusDescription)"); eventTap.stop(); return }
        #endif

        weak var menuBarRef: MenuBarController?
        let prefs = PreferencesWindowController(
            onFontSize: { selectionPopup.applyPopupTextSize($0) }, onOpacity: { selectionPopup.applyPopupOpacity($0) },
            onLayout: { selectionPopup.refreshLayout() },
            onLanguage: { selectionPopup.applyStrings(); selectionPopup.refreshLayout(); menuBarRef?.refreshStrings(); mainMenu.applyStrings() }
        )
        let welcome = WelcomeWindowController(), delegate = AppDelegate(welcome: welcome)
        app.delegate = delegate
        selectionPopup.onOpenPreferences = { prefs.show() }
        welcome.onOpenPreferences = { prefs.show() }; welcome.onReady = { eventTap.start() }

        let menuBar = MenuBarController(prefs: prefs, welcome: welcome); menuBarRef = menuBar
        menuBar.shortcutStatus = { eventTap.statusDescription }
        eventTap.start()

        let firstLaunch = !AppPreferences.hasLaunchedBefore(); AppPreferences.setHasLaunchedBefore(true)
        if firstLaunch || PermissionChecker.needsAttention() || !AppPreferences.skipWelcomeWhenReady() { welcome.show() }
        withExtendedLifetime((menuBar, eventTap, welcome, delegate, prefs, mainMenu)) { app.run() }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let welcome: WelcomeWindowController
    init(welcome: WelcomeWindowController) { self.welcome = welcome }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { welcome.show(); return false }
}

@MainActor
final class MainMenuController {
    private var items: [(NSMenuItem, () -> String)] = [], menus: [(NSMenu, () -> String)] = []

    func build() -> NSMenu {
        let main = NSMenu()
        func add(_ title: @escaping () -> String, _ entries: [(() -> String, Selector?, String)]) {
            let root = NSMenuItem(title: title(), action: nil, keyEquivalent: ""), sub = NSMenu(title: title())
            items.append((root, title)); menus.append((sub, title))
            for (t, a, k) in entries {
                if a == nil && k.isEmpty { sub.addItem(.separator()); continue }
                let item = NSMenuItem(title: t(), action: a, keyEquivalent: k)
                items.append((item, t)); sub.addItem(item)
            }
            root.submenu = sub; main.addItem(root)
        }
        add({ "Digger" }, [({ L("Quit Digger", "退出 Digger", "Digger を終了") }, #selector(NSApplication.terminate(_:)), "q")])
        add({ L("Edit", "编辑", "編集") }, [
            ({ L("Undo", "撤销", "取り消す") }, #selector(UndoManager.undo), "z"),
            ({ L("Redo", "重做", "やり直す") }, #selector(UndoManager.redo), "Z"), ({ "" }, nil, ""),
            ({ L("Cut", "剪切", "切り取り") }, #selector(NSText.cut(_:)), "x"),
            ({ L("Copy", "复制", "コピー") }, #selector(NSText.copy(_:)), "c"),
            ({ L("Paste", "粘贴", "貼り付け") }, #selector(NSText.paste(_:)), "v"),
            ({ L("Select All", "全选", "すべて選択") }, #selector(NSText.selectAll(_:)), "a"),
        ])
        add({ L("Window", "窗口", "ウインドウ") }, [({ L("Close", "关闭", "閉じる") }, #selector(NSWindow.performClose(_:)), "w")])
        return main
    }

    func applyStrings() { items.forEach { $0.0.title = $0.1() }; menus.forEach { $0.0.title = $0.1() } }
}

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    var shortcutStatus: (() -> String)?
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let welcomeItem, prefsItem, quitItem: NSMenuItem
    private let prefs: PreferencesWindowController, welcome: WelcomeWindowController

    init(prefs: PreferencesWindowController, welcome: WelcomeWindowController) {
        self.prefs = prefs; self.welcome = welcome
        welcomeItem = NSMenuItem(title: "", action: #selector(openWelcome), keyEquivalent: "")
        prefsItem = NSMenuItem(title: "", action: #selector(openPrefs), keyEquivalent: ",")
        quitItem = NSMenuItem(title: "", action: #selector(quit), keyEquivalent: "q")
        super.init()
        statusItem.button?.image = makeMenuBarIcon(); statusItem.button?.toolTip = "Digger"
        let menu = NSMenu(); menu.delegate = self
        for i in [welcomeItem, prefsItem, quitItem] { i.target = self }
        for i in [statusLine, .separator(), welcomeItem, prefsItem, .separator(), quitItem] { menu.addItem(i) }
        statusItem.menu = menu; refreshStrings()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { statusLine.title = shortcutStatus?() ?? L("Preview", "预览", "プレビュー") }
    func refreshStrings() {
        welcomeItem.title = L("Setup…", "欢迎页…", "セットアップ…")
        prefsItem.title = L("Settings…", "设置…", "設定…")
        quitItem.title = L("Quit Digger", "退出 Digger", "Digger を終了")
    }
    @objc private func openPrefs() { prefs.show() }
    @objc private func openWelcome() { welcome.show() }
    @objc private func quit() { NSApp.terminate(nil) }
}

@MainActor
private func makeMenuBarIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.saveGState(); defer { ctx.restoreGState() }; ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let tile = rect.insetBy(dx: 1, dy: 1)
        NSColor.black.setFill(); NSBezierPath(roundedRect: tile, xRadius: 4, yRadius: 4).fill()
        let size = tile.height * 680 / 864
        let font = NSFont.systemFont(ofSize: size, weight: .medium).fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) }
            ?? NSFont.systemFont(ofSize: size, weight: .medium)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "d", attributes: [.font: font, .foregroundColor: NSColor.black]))
        let b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.textPosition = CGPoint(x: tile.midX - b.midX, y: tile.midY - b.midY)
        ctx.setBlendMode(.destinationOut); CTLineDraw(line, ctx); ctx.endTransparencyLayer()
        return true
    }
    img.isTemplate = true; img.accessibilityDescription = "Digger"; return img
}

#if DEBUG
@MainActor
private enum PreviewMode {
    static func run() {
        let app = NSApplication.shared; app.setActivationPolicy(.regular)
        AppPreferences.defaults.removePersistentDomain(forName: "com.mrcroxx.digger.preview.preferences")
        let args = ProcessInfo.processInfo.arguments, en = args.contains("--english")
        AppPreferences.setLanguage(en ? .english : (args.contains("--japanese") ? .japanese : .chineseSimplified))
        if args.contains("--light") { app.appearance = NSAppearance(named: .aqua) }
        if args.contains("--dark") { app.appearance = NSAppearance(named: .darkAqua) }
        AppPreferences.setPopupMaxWidth(640); AppPreferences.setPopupMaxHeight(680); AppPreferences.setPopupOriginalCollapsed(false)
        AppPreferences.setCustomFunctions([
            CustomFunction(title: en ? "Translation" : "翻译", prompt: en ? "Translate into natural English." : "翻译成自然流畅的中文。"),
            CustomFunction(title: en ? "Key points" : "要点", prompt: en ? "Summarize in two bullets." : "用两条要点概括核心内容。"),
            CustomFunction(title: en ? "Explain" : "解释", prompt: en ? "Explain with a short example." : "用一个简短示例解释。", isEnabled: false),
        ])
        let prefs = PreferencesWindowController(onFontSize: { selectionPopup.applyPopupTextSize($0) }, onOpacity: { selectionPopup.applyPopupOpacity($0) },
                                                onLayout: { selectionPopup.refreshLayout() }, onLanguage: { selectionPopup.applyStrings() })
        let welcome = WelcomeWindowController()
        welcome.onOpenPreferences = { prefs.show() }; selectionPopup.onOpenPreferences = { prefs.show() }
        if args.contains("--welcome") { welcome.show() }
        else if args.contains("--settings") { prefs.show() }
        else {
            let id = UUID(), code = args.contains("--showcase-code")
            let fns = (code ? [en ? "Explain" : "解释"] : [en ? "Translation" : "翻译", en ? "Key points" : "要点"])
                .map { PopupFunction(id: UUID(), title: $0, prompt: "", isTranslation: false) }
            let orig = code ? (en ? "When should I use a cache, and when should I fetch fresh data?" : "什么时候应该使用缓存，什么时候应该重新获取数据？")
                : (en ? "缓存让重复读取更快，但它不应该替你决定什么才是最新信息。优先展示已有结果，并在需要时重新获取。" : "A cache makes repeated reads faster, but it should not decide what counts as up to date.")
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
            let anchor = CGPoint(x: screen.midX - 240, y: screen.midY + 200)
            selectionPopup.showLoading(original: orig, near: anchor, requestID: id, functions: fns)
            let res = code ? ["### Fast to read. Easy to refresh.\n\nUse a cache when the same request is likely to return the same answer.\n\n| Cache | Live |\n| :--- | :--- |\n| Saved translations | Live status |\n| Existing notes | Manual refresh |\n\n```swift\nlet value = cache.get(key) ?? fetch(key)\n```\n\n> Keep answers instant and refreshable."]
                : [en ? "A cache makes repeated reads faster, but it shouldn't decide what counts as **up to date**. Show the saved result first, then fetch fresh data when needed." : "缓存让重复读取更快，但它不应该替你决定什么才是**最新信息**。",
                   en ? "- Reuse saved results for instant reading.\n- Refresh when freshness matters." : "- 复用已有结果，秒开阅读。\n- 需要最新信息时主动重试。"]
            for (fn, r) in zip(fns, res) { selectionPopup.updateResult(r, for: id, functionID: fn.id, near: anchor, isFinal: true, isCacheHit: false) }
        }
        if let i = args.firstIndex(of: "--render"), args.indices.contains(i + 1) {
            let path = args[i + 1], delay = args.firstIndex(of: "--render-delay").flatMap { args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil } ?? 0.6
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(min(max(delay, 0.1), 15)))
                if let win = app.windows.first(where: { $0.isVisible && $0.frame.width > 300 }), let v = win.contentView, let bmp = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: bmp)
                    if let png = bmp.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
                }
                app.terminate(nil)
            }
        }
        withExtendedLifetime((prefs, welcome)) { app.run() }
    }
}
#endif
