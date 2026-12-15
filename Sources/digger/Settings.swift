import AppKit
import Carbon
import SwiftUI

enum DiggerTheme {
    static let ink = adaptive(0x302720, 0xeee5dc)
    static let muted = adaptive(0x796c60, 0xb6a698)
    static let line = adaptive(0xe4dacf, 0x44372e)
    static let paper = adaptive(0xfffcf7, 0x261f1a)
    static let canvas = adaptive(0xf4efe8, 0x191410)
    static let sidebar = adaptive(0xfaf6f0, 0x201914)
    static let accent = adaptive(0x805538, 0xd1a37a)
    static let soft = adaptive(0xeee2d5, 0x3a2a1f)
    static let brand = Color(red: 128 / 255, green: 85 / 255, blue: 56 / 255)
    static let brandInk = Color(red: 1, green: 248 / 255, blue: 237 / 255)

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { app in
            let hex = app.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, alpha: 1)
        })
    }
}

struct BrandMark: View {
    var size: CGFloat = 34
    var body: some View {
        Text("d").font(.system(size: size * 0.76, weight: .medium, design: .serif)).foregroundStyle(DiggerTheme.brandInk)
            .frame(width: size, height: size).background(DiggerTheme.brand, in: RoundedRectangle(cornerRadius: size * 0.27)).accessibilityHidden(true)
    }
}

struct Surface<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            .background(DiggerTheme.paper, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(DiggerTheme.line, lineWidth: 1))
    }
}

final class ShortcutRecorderField: NSTextField {
    var onShortcutChange: ((KeyboardShortcut) -> Void)?
    var currentShortcut: KeyboardShortcut? { didSet { stringValue = currentShortcut?.displayString() ?? "" } }
    private var localMonitor: Any?, resignObserver: NSObjectProtocol?
    private var isRecording = false { didSet { updateStyle() } }

    override init(frame: NSRect) { super.init(frame: frame); setup() }
    required init?(coder: NSCoder) { super.init(coder: coder); setup() }
    override var acceptsFirstResponder: Bool { true }

    private func setup() {
        wantsLayer = true; layer?.cornerRadius = 6; drawsBackground = true
        isEditable = true; isSelectable = false; isBordered = false; focusRingType = .none
        font = .systemFont(ofSize: 13); controlSize = .small; updateStyle()
    }

    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { startMonitoring(); isRecording = true }; return ok }
    override func resignFirstResponder() -> Bool { stopMonitoring(); isRecording = false; return super.resignFirstResponder() }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func keyDown(with event: NSEvent) { if !handle(event) { NSSound.beep() } }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { handle(event) }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window, window.firstResponder === self || (currentEditor() != nil && window.firstResponder === currentEditor()) else { return false }
        if event.keyCode == CGKeyCode(kVK_Escape) { window.makeFirstResponder(nil); return true }
        guard let s = KeyboardShortcut.from(keyCode: CGKeyCode(event.keyCode), modifiers: event.modifierFlags) else { return false }
        currentShortcut = s; onShortcutChange?(s); window.makeFirstResponder(nil); return true
    }

    private func startMonitoring() {
        guard localMonitor == nil else { return }
        NotificationCenter.default.post(name: KeyboardShortcut.recordingBegan, object: nil)
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.window?.makeFirstResponder(nil); self?.stopMonitoring(); self?.isRecording = false }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            guard let self, e.window == self.window, self.handle(e) else { return e }; return nil
        }
    }

    private func stopMonitoring() {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver); self.resignObserver = nil }
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil; NotificationCenter.default.post(name: KeyboardShortcut.recordingEnded, object: nil) }
    }

    private func updateStyle() {
        layer?.borderWidth = isRecording ? 1.5 : 0
        layer?.borderColor = (isRecording ? NSColor.controlAccentColor : NSColor.clear).cgColor
        backgroundColor = isRecording ? NSColor.controlAccentColor.withAlphaComponent(0.08) : .clear
    }
}

private struct ShortcutRecorderView: NSViewRepresentable {
    @Binding var shortcut: KeyboardShortcut
    let placeholder: String, onChange: (KeyboardShortcut) -> Void
    func makeNSView(context: Context) -> ShortcutRecorderField {
        let f = ShortcutRecorderField(); f.placeholderString = placeholder; f.currentShortcut = shortcut
        f.onShortcutChange = { s in DispatchQueue.main.async { shortcut = s; onChange(s) } }; return f
    }
    func updateNSView(_ v: ShortcutRecorderField, context: Context) {
        v.placeholderString = placeholder; if v.currentShortcut != shortcut { v.currentShortcut = shortcut }
    }
}

@MainActor
final class PreferencesViewModel: ObservableObject {
    enum ApiTestState: Equatable { case idle, testing, success(String), failure(String) }
    @Published var language = AppPreferences.language()
    @Published var streamingEnabled = AppPreferences.translationStreamingEnabled()
    @Published var startOnLogin = AppPreferences.startOnLoginEnabled()
    @Published var popupFontSize = Double(PopupFontPreferences.load())
    @Published var popupOpacity = Double(AppPreferences.popupOpacity())
    @Published var popupMaxWidthText = String(format: "%.0f", AppPreferences.popupMaxWidth())
    @Published var popupMaxHeightText = String(format: "%.0f", AppPreferences.popupMaxHeight())
    @Published var popupAutomaticSize = AppPreferences.popupAutomaticSize()
    @Published var popupShortcut = AppPreferences.popupShortcut()
    @Published var apiKey = AppPreferences.apiKey()
    @Published var endpoint = AppPreferences.endpoint()
    @Published var model = AppPreferences.model()
    @Published var thinkEffort = AppPreferences.thinkEffort()
    @Published var cacheMaxGiBText = String(format: "%.2f", AppPreferences.translationCacheMaxSizeGiB())
    @Published var cacheTTLHoursText = String(format: "%.2f", AppPreferences.translationCacheTTLHours())
    @Published var customFunctions = AppPreferences.customFunctions()
    @Published var systemPrompt = AppPreferences.systemPrompt()
    @Published var apiTestState: ApiTestState = .idle

    func refresh() {
        language = AppPreferences.language(); streamingEnabled = AppPreferences.translationStreamingEnabled()
        startOnLogin = AppPreferences.startOnLoginEnabled(); popupFontSize = Double(PopupFontPreferences.load())
        popupOpacity = Double(AppPreferences.popupOpacity()); popupAutomaticSize = AppPreferences.popupAutomaticSize()
        popupMaxWidthText = String(format: "%.0f", AppPreferences.popupMaxWidth())
        popupMaxHeightText = String(format: "%.0f", AppPreferences.popupMaxHeight())
        popupShortcut = AppPreferences.popupShortcut(); apiKey = AppPreferences.apiKey()
        endpoint = AppPreferences.endpoint(); model = AppPreferences.model(); thinkEffort = AppPreferences.thinkEffort()
        cacheMaxGiBText = String(format: "%.2f", AppPreferences.translationCacheMaxSizeGiB())
        cacheTTLHoursText = String(format: "%.2f", AppPreferences.translationCacheTTLHours())
        customFunctions = AppPreferences.customFunctions(); systemPrompt = AppPreferences.systemPrompt()
    }

    func testAPI() async {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines), m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { apiTestState = .failure(L("Please enter an API key first", "请先输入 API Key", "API Key を入力してください")); return }
        guard !m.isEmpty else { apiTestState = .failure(L("Please enter a model first", "请先输入模型", "モデルを入力してください")); return }
        apiTestState = .testing; let snap = (apiKey, endpoint, model, thinkEffort)
        do {
            let out = try await OpenAITranslator.testConnection(apiKey: key, endpoint: AppPreferences.resolvedEndpoint(endpoint), model: m, thinkEffort: thinkEffort)
            guard (apiKey, endpoint, model, thinkEffort) == snap else { apiTestState = .idle; return }
            apiTestState = out.isEmpty ? .failure(L("Result is empty", "结果为空", "結果が空です")) : .success(L("Connected", "连接正常", "接続OK"))
        } catch {
            guard (apiKey, endpoint, model, thinkEffort) == snap else { apiTestState = .idle; return }
            apiTestState = .failure(error.localizedDescription)
        }
    }
}

struct PreferencesView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case general, popup, functions, api, cache
        var id: String { rawValue }
        var icon: String { switch self { case .general: "gearshape"; case .popup: "rectangle.on.rectangle"; case .functions: "function"; case .api: "key"; case .cache: "internaldrive" } }
        var title: String {
            switch self { case .general: L("General", "通用", "一般"); case .popup: L("Popup", "弹窗", "ポップアップ"); case .functions: L("Prompts", "提示语", "プロンプト"); case .api: "API"; case .cache: L("Cache", "缓存", "キャッシュ") }
        }
    }
    private enum Field: Hashable { case maxW, maxH, cacheGiB, cacheTTL }
    private enum EditorTarget: Identifiable, Equatable {
        case system, custom(UUID)
        var id: String { switch self { case .system: "system"; case .custom(let id): id.uuidString } }
    }

    @ObservedObject var vm: PreferencesViewModel
    let onFontSize: (CGFloat) -> Void, onOpacity: (CGFloat) -> Void, onLayout: () -> Void, onLanguage: () -> Void

    @State private var tab: Tab = {
        #if DEBUG
        let a = ProcessInfo.processInfo.arguments
        if a.contains("--preview"), let i = a.firstIndex(of: "--settings-tab"), a.indices.contains(i + 1), let t = Tab(rawValue: a[i + 1]) { return t }
        #endif
        return .general
    }()
    @FocusState private var focused: Field?
    @State private var lastFocused: Field?
    @State private var editorTarget: EditorTarget?

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 10) {
                    BrandMark()
                    Text("Digger").font(.system(size: 27, weight: .medium, design: .serif))
                }.padding(.top, 16)
                VStack(spacing: 5) {
                    ForEach(Tab.allCases) { t in
                        Button { if let focused { commit(focused) }; focused = nil; tab = t } label: {
                            HStack(spacing: 11) { Image(systemName: t.icon).frame(width: 18); Text(t.title); Spacer() }
                                .font(.system(size: 13, weight: tab == t ? .semibold : .regular))
                                .padding(.horizontal, 12).padding(.vertical, 11)
                                .foregroundStyle(tab == t ? DiggerTheme.accent : DiggerTheme.muted)
                                .background(tab == t ? DiggerTheme.soft : .clear, in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                Spacer()
            }.padding(.horizontal, 18).frame(width: 206).background(DiggerTheme.sidebar)
            Rectangle().fill(DiggerTheme.line).frame(width: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(tab.title).font(.system(size: 30, weight: .medium, design: .serif)).padding(.top, 16)
                    if tab == .popup {
                        Surface {
                            Text(L("Sample text · Aa 123", "示例文字 · Aa 123", "サンプルテキスト · Aa 123"))
                                .font(.system(size: vm.popupFontSize.rounded())).textSelection(.enabled)
                        }.opacity(vm.popupOpacity / 100)
                    }
                    Surface {
                        switch tab {
                        case .general: generalPane
                        case .popup: popupPane
                        case .functions: promptsPane
                        case .api: apiPane
                        case .cache: cachePane
                        }
                    }
                }.padding(32).frame(maxWidth: 840, alignment: .leading).frame(maxWidth: .infinity)
            }.background(DiggerTheme.canvas)
        }
        .foregroundStyle(DiggerTheme.ink).tint(DiggerTheme.accent)
        .frame(minWidth: 880, minHeight: 580)
        .onSubmit { if let focused { commit(focused) } }
        .onDisappear { if let focused { commit(focused) } }
        .onChange(of: focused) { next in if let lastFocused, lastFocused != next { commit(lastFocused) }; lastFocused = next }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in if let focused { commit(focused) } }
        .onChange(of: vm.streamingEnabled) { AppPreferences.setTranslationStreamingEnabled($0) }
        .onChange(of: vm.popupAutomaticSize) { AppPreferences.setPopupAutomaticSize($0); onLayout() }
        .onChange(of: vm.startOnLogin) { v in
            AppPreferences.setStartOnLoginEnabled(v); StartOnLoginManager.apply(enabled: v)
            let actual = StartOnLoginManager.isEnabled()
            if actual != v { AppPreferences.setStartOnLoginEnabled(actual); vm.startOnLogin = actual }
        }
        .onChange(of: vm.popupFontSize) { v in let c = PopupFontPreferences.clamp(CGFloat(v)); PopupFontPreferences.save(c); onFontSize(c) }
        .onChange(of: vm.popupOpacity) { v in let c = min(max(v.rounded(), 0), 100); AppPreferences.setPopupOpacity(CGFloat(c)); onOpacity(CGFloat(c)) }
        .onChange(of: vm.apiKey) { resetTest(); AppPreferences.setApiKey($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        .onChange(of: vm.endpoint) { resetTest(); AppPreferences.setEndpoint($0) }
        .onChange(of: vm.model) { resetTest(); AppPreferences.setModel($0) }
        .onChange(of: vm.thinkEffort) { resetTest(); AppPreferences.setThinkEffort($0) }
        .onChange(of: vm.systemPrompt) { AppPreferences.setSystemPrompt($0) }
        .onChange(of: vm.customFunctions) { AppPreferences.setCustomFunctions($0) }
        .sheet(item: $editorTarget) { target in PromptEditorSheet(title: editorTitle(target), text: editorBinding(target)) }
    }

    private func row<C: View>(_ label: String, @ViewBuilder content: () -> C) -> some View {
        LabeledContent { content() } label: { Text(label).lineLimit(1).frame(width: 175, alignment: .leading) }
    }

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            row(L("Language", "语言", "言語")) {
                Picker("", selection: Binding(
                    get: { vm.language },
                    set: { guard vm.language != $0 else { return }; AppPreferences.setLanguage($0); vm.language = $0; onLanguage() }
                )) { ForEach(AppLanguage.allCases, id: \.self) { Text($0.displayName).tag($0) } }.labelsHidden().frame(maxWidth: 220)
            }
            Toggle(L("Stream Output", "流式输出", "ストリーミング出力"), isOn: $vm.streamingEnabled)
            Toggle(L("Start on Login", "登录时启动", "ログイン時に起動"), isOn: $vm.startOnLogin)
        }
    }

    private var popupPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            row(L("Popup Font Size", "弹窗字号", "ポップアップの文字サイズ")) {
                HStack(spacing: 12) {
                    Slider(value: $vm.popupFontSize, in: Double(PopupFontPreferences.minSize)...Double(PopupFontPreferences.maxSize))
                    Text(PopupFontPreferences.format(CGFloat(vm.popupFontSize))).monospacedDigit().foregroundStyle(DiggerTheme.muted).frame(width: 54, alignment: .trailing)
                }
            }
            row(L("Popup Opacity", "弹窗透明度", "ポップアップの透明度")) {
                HStack(spacing: 12) {
                    Slider(value: $vm.popupOpacity, in: 0...100)
                    Text("\(Int(vm.popupOpacity.rounded()))%").monospacedDigit().foregroundStyle(DiggerTheme.muted).frame(width: 54, alignment: .trailing)
                }
            }
            row(L("Trigger Shortcut", "触发快捷键", "トリガーショートカット")) {
                ShortcutRecorderView(shortcut: $vm.popupShortcut, placeholder: L("Press shortcut", "按下快捷键", "ショートカットを入力")) {
                    AppPreferences.setPopupShortcut($0)
                }.inputBox().frame(width: 180)
            }
            Toggle(L("Automatically fit content", "自动适应内容", "内容に合わせてサイズを調整"), isOn: $vm.popupAutomaticSize)
            row(vm.popupAutomaticSize ? L("Maximum width (pt)", "最大宽度（点）", "最大幅（pt）") : L("Window width (pt)", "窗口宽度（点）", "ウィンドウの幅（pt）")) {
                TextField("", text: $vm.popupMaxWidthText).inputField().frame(width: 160).focused($focused, equals: .maxW)
            }
            row(vm.popupAutomaticSize ? L("Maximum height (pt)", "最大高度（点）", "最大の高さ（pt）") : L("Window height (pt)", "窗口高度（点）", "ウィンドウの高さ（pt）")) {
                TextField("", text: $vm.popupMaxHeightText).inputField().frame(width: 160).focused($focused, equals: .maxH)
            }
        }
    }

    private var promptsPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("System Prompt", "系统提示语", "システムプロンプト")).font(.system(size: 13, weight: .semibold))
                Button { editorTarget = .system } label: {
                    Text(firstLine(vm.systemPrompt, L("Enter system prompt", "输入系统提示语", "システムプロンプトを入力")))
                        .foregroundStyle(vm.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DiggerTheme.muted : DiggerTheme.ink)
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).inputBox()
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(L("Custom Prompts", "自定义提示语", "カスタムプロンプト")).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button { vm.customFunctions.append(CustomFunction(title: L("New Prompt", "新提示语", "新規プロンプト"), prompt: "")) } label: { Image(systemName: "plus") }.frame(width: 24)
                }
                HStack(spacing: 12) {
                    Text(L("Enabled", "启用", "有効")).frame(width: 48)
                    Text(L("Title", "标题", "タイトル")).frame(width: 160, alignment: .leading)
                    Text(L("Prompt", "提示语", "プロンプト"))
                    Spacer().frame(width: 24)
                }.font(.system(size: 11, weight: .semibold)).foregroundStyle(DiggerTheme.muted)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach($vm.customFunctions) { $fn in
                        HStack(spacing: 12) {
                            Toggle("", isOn: $fn.isEnabled).toggleStyle(.switch).controlSize(.small).labelsHidden().frame(width: 48)
                            TextField(L("Prompt title", "提示语标题", "タイトル"), text: $fn.title).inputField().frame(width: 160)
                            Button { editorTarget = .custom(fn.id) } label: {
                                Text(firstLine(fn.prompt, L("Enter prompt", "输入提示语", "プロンプトを入力")))
                                    .foregroundStyle(fn.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DiggerTheme.muted : DiggerTheme.ink)
                                    .lineLimit(3).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).inputBox()
                            Button {
                                let id = fn.id; vm.customFunctions.removeAll { $0.id == id }
                                if editorTarget == .custom(id) { editorTarget = nil }
                            } label: { Image(systemName: "trash") }.buttonStyle(.bordered).controlSize(.small).frame(width: 24)
                        }
                    }
                }.frame(minHeight: 80, alignment: .top)
                Button(L("Restore Prompts", "还原提示语", "プロンプトを復元")) { vm.customFunctions = AppPreferences.defaultCustomFunctions; editorTarget = nil }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
    }

    private var apiPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            row(L("API endpoint", "API 地址", "API エンドポイント")) {
                TextField("", text: $vm.endpoint, prompt: Text(AppPreferences.defaultEndpoint).foregroundColor(.secondary)).inputField()
            }
            row(L("API key", "API 密钥", "API キー")) { SecureField("", text: $vm.apiKey).inputField() }
            row(L("Model", "模型", "モデル")) { TextField("", text: $vm.model).inputField() }
            row(L("Reasoning effort", "推理强度", "推論の強度")) {
                Picker("", selection: $vm.thinkEffort) {
                    Text(L("Default", "默认", "デフォルト")).tag("")
                    ForEach(Array(Set(["none", "minimal", "low", "medium", "high", "xhigh", vm.thinkEffort].filter { !$0.isEmpty })).sorted(), id: \.self) { Text($0).tag($0) }
                }.labelsHidden().frame(maxWidth: .infinity)
            }
            HStack(spacing: 12) {
                Button(L("Test API", "测试 API", "API テスト")) { Task { await vm.testAPI() } }.disabled(vm.apiTestState == .testing)
                switch vm.apiTestState {
                case .idle: EmptyView()
                case .testing: ProgressView().controlSize(.small)
                case .success(let msg): Text(msg).font(.system(size: 12)).foregroundStyle(DiggerTheme.accent)
                case .failure(let msg): Text(msg).font(.system(size: 12)).foregroundStyle(.red).lineLimit(2)
                }
            }
        }
    }

    private var cachePane: some View {
        VStack(alignment: .leading, spacing: 20) {
            row(L("Cache Max Size (GiB)", "缓存上限 (GiB)", "キャッシュ上限 (GiB)")) {
                TextField("", text: $vm.cacheMaxGiBText).inputField().frame(width: 160).focused($focused, equals: .cacheGiB)
            }
            row(L("Cache TTL (Hours)", "缓存过期时间 (小时)", "キャッシュ有効期限 (時間)")) {
                TextField("", text: $vm.cacheTTLHoursText).inputField().frame(width: 160).focused($focused, equals: .cacheTTL)
            }
            Button(L("Open Cache Directory", "打开缓存目录", "キャッシュフォルダを開く")) {
                Task { NSWorkspace.shared.open(await TranslationDiskCache.shared.cacheDirectoryLocation()) }
            }.buttonStyle(.bordered).controlSize(.small)
        }
    }

    private func resetTest() { if vm.apiTestState != .testing { vm.apiTestState = .idle } }

    private func commit(_ f: Field) {
        switch f {
        case .maxW:
            if let v = Double(vm.popupMaxWidthText), v.isFinite { AppPreferences.setPopupMaxWidth(CGFloat(v)); onLayout() }
            vm.popupMaxWidthText = String(format: "%.0f", AppPreferences.popupMaxWidth())
        case .maxH:
            if let v = Double(vm.popupMaxHeightText), v.isFinite { AppPreferences.setPopupMaxHeight(CGFloat(v)); onLayout() }
            vm.popupMaxHeightText = String(format: "%.0f", AppPreferences.popupMaxHeight())
        case .cacheGiB:
            if let v = Double(vm.cacheMaxGiBText), v.isFinite { AppPreferences.setTranslationCacheMaxSizeGiB(v); Task { await TranslationDiskCache.shared.pruneIfNeeded() } }
            vm.cacheMaxGiBText = String(format: "%.2f", AppPreferences.translationCacheMaxSizeGiB())
        case .cacheTTL:
            if let v = Double(vm.cacheTTLHoursText), v.isFinite { AppPreferences.setTranslationCacheTTLHours(v); Task { await TranslationDiskCache.shared.pruneIfNeeded() } }
            vm.cacheTTLHoursText = String(format: "%.2f", AppPreferences.translationCacheTTLHours())
        }
    }

    private func firstLine(_ s: String, _ fallback: String) -> String {
        s.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? fallback
    }

    private func editorTitle(_ t: EditorTarget) -> String {
        switch t {
        case .system: return L("System Prompt", "系统提示语", "システムプロンプト")
        case .custom(let id):
            let s = vm.customFunctions.first { $0.id == id }?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return s.isEmpty ? L("New Prompt", "新提示语", "新規プロンプト") : s
        }
    }

    private func editorBinding(_ t: EditorTarget) -> Binding<String> {
        switch t {
        case .system: $vm.systemPrompt
        case .custom(let id): Binding(
            get: { vm.customFunctions.first { $0.id == id }?.prompt ?? "" },
            set: { val in if let i = vm.customFunctions.firstIndex(where: { $0.id == id }) { vm.customFunctions[i].prompt = val } })
        }
    }
}

private extension View {
    func inputField() -> some View { textFieldStyle(.plain).inputBox() }
    func inputBox() -> some View {
        padding(.vertical, 9).padding(.horizontal, 10)
            .background(DiggerTheme.paper, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(DiggerTheme.line))
    }
}

private struct PromptEditorSheet: View {
    let title: String; @Binding var text: String; @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title).font(.system(size: 14, weight: .semibold))
            TextEditor(text: $text).font(.system(size: 13)).scrollContentBackground(.hidden).inputBox().frame(minHeight: 220, maxHeight: 360)
            HStack { Spacer(); Button(L("Done", "完成", "完了")) { dismiss() }.buttonStyle(.bordered).controlSize(.small).keyboardShortcut(.defaultAction) }
        }.padding(24).background(DiggerTheme.canvas).tint(DiggerTheme.accent).frame(minWidth: 640, minHeight: 380)
    }
}

@MainActor
final class PreferencesWindowController: NSObject {
    private let window: NSWindow, vm = PreferencesViewModel()
    init(onFontSize: @escaping (CGFloat) -> Void, onOpacity: @escaping (CGFloat) -> Void, onLayout: @escaping () -> Void, onLanguage: @escaping () -> Void) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = L("Preferences", "偏好设置", "環境設定"); window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 880, height: 620); window.center()
        window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true; window.isMovableByWindowBackground = true
        super.init()
        window.contentViewController = NSHostingController(rootView: PreferencesView(
            vm: vm, onFontSize: onFontSize, onOpacity: onOpacity, onLayout: onLayout,
            onLanguage: { [weak self] in self?.window.title = L("Preferences", "偏好设置", "環境設定"); onLanguage() }))
    }
    func show() { StartOnLoginManager.refreshPreference(); vm.refresh(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
}

@MainActor
final class WelcomeWindowController: NSObject, NSWindowDelegate {
    @MainActor final class Model: ObservableObject {
        @Published var status = PermissionChecker.currentStatus()
        @Published var skipWhenReady = AppPreferences.skipWelcomeWhenReady() { didSet { AppPreferences.setSkipWelcomeWhenReady(skipWhenReady) } }
        @Published var startOnLogin = AppPreferences.startOnLoginEnabled() {
            didSet {
                guard !syncing else { return }; syncing = true
                AppPreferences.setStartOnLoginEnabled(startOnLogin); StartOnLoginManager.apply(enabled: startOnLogin)
                let actual = StartOnLoginManager.isEnabled()
                if actual != startOnLogin { AppPreferences.setStartOnLoginEnabled(actual); startOnLogin = actual }
                syncing = false
            }
        }
        var onReady: (() -> Void)?
        private var timer: Timer?, syncing = false
        func refresh() { let n = PermissionChecker.currentStatus(); if n != status { status = n; if n.accessibility { onReady?() } } }
        func startPolling() { timer?.invalidate(); timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } } }
        func stop() { timer?.invalidate(); timer = nil }
    }

    private let window: NSWindow, model = Model()
    var onReady: (() -> Void)? { didSet { model.onReady = onReady } }
    var onOpenPreferences: (() -> Void)?

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Digger"; window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true; window.isReleasedWhenClosed = false; window.delegate = self
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true; window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentViewController = NSHostingController(rootView: WelcomeView(
            model: model, onConfigure: { [weak self] in self?.onOpenPreferences?() },
            onDone: { [weak self] in guard let self, self.model.status.accessibility else { return }; self.onReady?(); self.model.stop(); self.window.orderOut(nil) }))
    }

    func show() { model.startPolling(); model.refresh(); window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func windowWillClose(_ notification: Notification) { model.stop() }
}

private struct WelcomeView: View {
    @ObservedObject var model: WelcomeWindowController.Model
    let onConfigure: () -> Void, onDone: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 10) {
                    BrandMark(size: 40)
                    Text("Digger").font(.system(size: 30, design: .serif))
                }
                Spacer()
                Text(AppPreferences.popupShortcut().displayString())
                    .font(.system(size: 16, weight: .medium, design: .monospaced))
                    .padding(10).background(DiggerTheme.paper, in: RoundedRectangle(cornerRadius: 8))
            }.frame(maxWidth: .infinity, alignment: .leading).padding(32).frame(width: 300).background(DiggerTheme.soft)

            VStack(alignment: .leading, spacing: 16) {
                Text(L("Setup", "设置", "設定")).font(.system(size: 24, weight: .medium, design: .serif))
                card(L("Accessibility", "辅助功能", "アクセシビリティ"),
                     icon: model.status.accessibility ? "checkmark.circle.fill" : "hand.raised",
                     accent: true, button: L("Open Settings", "打开设置", "設定を開く"), action: SystemPreferencesLinks.openAccessibility)
                card(L("Screen Recording", "屏幕录制", "画面収録"),
                     icon: model.status.screenRecording ? "checkmark.circle.fill" : "rectangle.dashed",
                     accent: true, button: L("Open Settings", "打开设置", "設定を開く"), action: SystemPreferencesLinks.openScreenRecording)
                card(L("Model API", "模型 API", "モデル API"),
                     icon: "key", accent: false, button: L("Configure", "配置", "設定"), action: onConfigure)
                Toggle(L("Start on Login", "登录时启动", "ログイン時に起動"), isOn: $model.startOnLogin)
                Toggle(L("Skip when permissions are ready", "权限就绪后不再显示", "権限が揃ったらスキップ"), isOn: $model.skipWhenReady)
                Spacer(minLength: 0)
                HStack {
                    Spacer()
                    Button(L("Done", "完成", "完了"), action: onDone)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!model.status.accessibility)
                }
            }.font(.system(size: 12)).toggleStyle(.checkbox).padding(32).frame(maxWidth: .infinity)
        }.foregroundStyle(DiggerTheme.ink).tint(DiggerTheme.accent).background(DiggerTheme.canvas)
            .frame(minWidth: 820, minHeight: 560)
    }

    private func card(_ title: String, icon: String, accent: Bool, button: String, action: @escaping () -> Void) -> some View {
        Surface {
            HStack {
                Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent ? DiggerTheme.accent : DiggerTheme.ink)
                Spacer()
                Button(button, action: action)
            }
        }
    }
}
