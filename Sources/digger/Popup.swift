import AppKit
import MarkdownUI
import SwiftUI

@MainActor let selectionPopup = SelectionPopup()

enum PopupSizing {
    enum GrowthEdge { case top, bottom }
    static let minimum = CGSize(width: 360, height: 120)

    static func preferredWidth(source: String, fontSize: CGFloat, maximum: CGFloat) -> CGFloat {
        let sample = String(source.prefix(4_000))
        let extent = (sample.replacingOccurrences(of: "\n", with: " ") as NSString)
            .size(withAttributes: [.font: NSFont.systemFont(ofSize: fontSize)]).width
        let w = ceil(sqrt(extent * (fontSize * 1.4) * 2.8) + 24)
        return min(maximum, max(minimum.width, sample.contains("```") || sample.contains("| ---") || sample.contains("| :---") ? maximum : w))
    }

    static func growthEdge(near point: CGPoint, screen: CGRect) -> GrowthEdge {
        point.y - screen.minY >= screen.maxY - point.y ? .top : .bottom
    }

    static func fittedFrame(current: CGRect, contentHeight: CGFloat, maximumHeight: CGFloat,
                            screen: CGRect, edge: GrowthEdge, growOnly: Bool) -> CGRect {
        let avail = edge == .top ? current.maxY - screen.minY : screen.maxY - current.minY
        let limit = max(1, min(maximumHeight, screen.height * 0.85, avail))
        let wanted = min(limit, max(minimum.height, ceil(contentHeight)))
        let h = growOnly ? min(limit, max(current.height, wanted)) : wanted
        let w = min(current.width, screen.width)
        return CGRect(x: min(max(current.minX, screen.minX), screen.maxX - w),
                      y: edge == .top ? max(screen.minY, current.maxY - h) : max(screen.minY, current.minY), width: w, height: h)
    }
}

@MainActor
final class ResultModel: ObservableObject {
    enum Phase: Equatable { case waiting, streaming, complete, failed, stopped }
    struct Section: Identifiable {
        let id: UUID, title: String
        var text = "", blocks: [PopupMarkdown.Block] = [], phase: Phase = .waiting, cached = false, collapsed = false
        var markdown: MarkdownUI.MarkdownContent { MarkdownUI.MarkdownContent { for b in blocks { b.content } } }
    }
    struct Notice { let title: String, message: String, needsAccessibility: Bool }

    @Published var notice: Notice?
    @Published var requestID: UUID?
    @Published var original = ""
    private(set) var originalMarkdown = MarkdownUI.MarkdownContent("")
    @Published var sections: [Section] = []
    @Published var originalCollapsed = AppPreferences.popupOriginalCollapsed()
    @Published var pinned = false
    @Published var fontSize = PopupFontPreferences.load()
    @Published var opacity = AppPreferences.popupOpacity()
    @Published var language = AppPreferences.language()
    @Published var copied = false

    private struct Pending { var reveal = StreamingText(); var phase: Phase = .streaming; var cached = false }
    private var pending: [UUID: Pending] = [:], revealTask: Task<Void, Never>?
    var running: Bool { sections.contains { $0.phase == .waiting || $0.phase == .streaming } }

    func begin(original: String, requestID: UUID, functions: [PopupFunction]) {
        revealTask?.cancel(); revealTask = nil; pending.removeAll(); notice = nil; copied = false
        self.requestID = requestID; originalMarkdown = PopupMarkdown.parse(original); self.original = original
        let collapsed = AppPreferences.popupCollapsedFunctionIDs()
        sections = functions.map { Section(id: $0.id, title: $0.title, collapsed: collapsed.contains($0.id)) }
    }

    func update(_ text: String, requestID: UUID, functionID: UUID, phase: Phase, cached: Bool = false) {
        guard self.requestID == requestID, let i = sections.firstIndex(where: { $0.id == functionID }), sections[i].phase != .stopped else { return }
        pending.removeValue(forKey: functionID)
        sections[i].blocks = PopupMarkdown.blocks(phase == .streaming ? StreamingMarkdown.displaySource(text) : text, reusing: sections[i].blocks)
        sections[i].text = text; sections[i].phase = phase; sections[i].cached = cached
    }

    func receive(_ text: String, requestID: UUID, functionID: UUID, phase: Phase, cached: Bool = false) {
        guard self.requestID == requestID, let i = sections.firstIndex(where: { $0.id == functionID }), sections[i].phase != .stopped else { return }
        if cached || phase == .failed || (phase == .complete && pending[functionID] == nil) {
            update(text, requestID: requestID, functionID: functionID, phase: phase, cached: cached); return
        }
        var p = pending[functionID] ?? Pending(); p.reveal.receive(text); p.phase = phase; p.cached = cached; pending[functionID] = p
        sections[i].text = text; sections[i].phase = .streaming
        guard revealTask == nil else { return }
        revealTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self else { return }
                self.advanceStream()
                if self.pending.values.allSatisfy({ $0.reveal.isCaughtUp }) { self.revealTask = nil; return }
            }
        }
    }

    func advanceStream() {
        var next = sections, changed = false
        for i in next.indices {
            let id = next[i].id; guard var p = pending[id] else { continue }
            let prev = p.reveal.visible, vis = p.reveal.advance(), done = p.phase == .complete && p.reveal.isCaughtUp
            guard vis != prev || done else { continue }
            let blocks = PopupMarkdown.blocks(done ? vis : StreamingMarkdown.displaySource(vis), reusing: next[i].blocks)
            if blocks != next[i].blocks || done {
                next[i].blocks = blocks; next[i].phase = done ? .complete : .streaming; next[i].cached = p.cached; changed = true
            }
            if done { pending.removeValue(forKey: id) } else { pending[id] = p }
        }
        if changed { sections = next }
    }

    func stop() {
        revealTask?.cancel(); revealTask = nil; pending.removeAll()
        for i in sections.indices where sections[i].phase == .waiting || sections[i].phase == .streaming {
            sections[i].blocks = PopupMarkdown.blocks(sections[i].text, reusing: sections[i].blocks); sections[i].phase = .stopped
        }
    }

    func combinedText(includeOriginal: Bool) -> String {
        ((includeOriginal ? [original] : []) + sections.filter { !$0.text.isEmpty }.map { "\($0.title)\n\($0.text)" }).joined(separator: "\n\n")
    }
}

@MainActor
final class SelectionPopup: NSObject, NSWindowDelegate {
    let model = ResultModel()
    var onOpenPreferences: (() -> Void)?, onRetry: ((String, CGPoint) -> Void)?, onStop: (() -> Void)?
    private var panel: ResultPanel?, copyTask: Task<Void, Never>?, sizingTask: Task<Void, Never>?
    private var measuredHeight: CGFloat = 0, manuallySized = false, allowShrink = false, growthEdge = PopupSizing.GrowthEdge.top

    func showLoading(original: String, near loc: CGPoint, requestID: UUID, functions: [PopupFunction]) {
        sizingTask?.cancel(); sizingTask = nil; measuredHeight = 0; manuallySized = false; allowShrink = false
        model.begin(original: original, requestID: requestID, functions: functions)
        let win = ensurePanel()
        let vis = ((win.isVisible ? win.screen : nil) ?? NSScreen.screens.first { $0.frame.contains(loc) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let auto = AppPreferences.popupAutomaticSize()
        let w = auto ? PopupSizing.preferredWidth(source: original, fontSize: model.fontSize, maximum: AppPreferences.popupMaxWidth()) : AppPreferences.popupMaxWidth()
        let size = CGSize(width: min(max(w, 360), vis.width), height: min(auto ? PopupSizing.minimum.height : AppPreferences.popupMaxHeight(), vis.height))
        win.minSize = CGSize(width: min(360, vis.width), height: min(PopupSizing.minimum.height, vis.height))
        if !win.isVisible {
            growthEdge = auto ? PopupSizing.growthEdge(near: loc, screen: vis) : .top
            var f = Self.frame(size: size, near: loc, visibleFrame: vis)
            if growthEdge == .bottom { f.origin.y = min(max(loc.y + 14, vis.minY), vis.maxY - size.height) }
            win.setFrame(f, display: true)
        } else {
            var f = win.frame; let top = f.maxY; f.size = size
            if growthEdge == .top { f.origin.y = top - size.height }
            f.origin.x = min(max(f.minX, vis.minX), vis.maxX - f.width); f.origin.y = min(max(f.minY, vis.minY), vis.maxY - f.height)
            win.setFrame(f, display: true)
        }
        win.makeKeyAndOrderFront(nil); win.makeFirstResponder(win.contentView); NSApp.activate(ignoringOtherApps: true)
    }

    func showNotice(title: String, message: String, needsAccessibility: Bool = false) {
        stop(); showLoading(original: "", near: NSEvent.mouseLocation, requestID: UUID(), functions: [])
        model.notice = .init(title: title, message: message, needsAccessibility: needsAccessibility)
    }

    func updateResult(_ text: String, for requestID: UUID, functionID: UUID, near: CGPoint, isFinal: Bool, isCacheHit: Bool, isError: Bool = false) {
        model.receive(text, requestID: requestID, functionID: functionID, phase: isError ? .failed : (isFinal ? .complete : .streaming), cached: isCacheHit)
    }

    func applyPopupTextSize(_ size: CGFloat) { model.fontSize = size; contentVisibilityChanged() }
    func applyPopupOpacity(_ opacity: CGFloat) { model.opacity = opacity }
    func applyStrings() { model.language = AppPreferences.language() }

    func refreshLayout() {
        guard let panel, panel.isVisible else { return }
        manuallySized = false
        let vis = panel.screen?.visibleFrame ?? panel.frame, auto = AppPreferences.popupAutomaticSize()
        let w = auto ? PopupSizing.preferredWidth(source: model.original, fontSize: model.fontSize, maximum: AppPreferences.popupMaxWidth()) : AppPreferences.popupMaxWidth()
        let size = CGSize(width: min(max(w, 360), vis.width), height: min(auto ? panel.frame.height : AppPreferences.popupMaxHeight(), vis.height))
        panel.setFrame(Self.frame(size: size, near: CGPoint(x: panel.frame.minX - 14, y: panel.frame.maxY + 14), visibleFrame: vis), display: true)
        contentVisibilityChanged()
    }

    func windowWillStartLiveResize(_ notification: Notification) { manuallySized = true; sizingTask?.cancel(); sizingTask = nil }

    func measureContent(_ m: PopupMetrics, requestID: UUID?) {
        guard requestID == model.requestID, m.body > 0, m.toolbar > 0 else { return }
        measuredHeight = m.body + m.toolbar + 1; scheduleFit()
    }
    func contentVisibilityChanged() { allowShrink = true; scheduleFit() }

    var canGrowToFitContent: Bool {
        guard AppPreferences.popupAutomaticSize(), !manuallySized, let panel, !panel.inLiveResize else { return false }
        let vis = panel.screen?.visibleFrame ?? panel.frame
        let maxF = PopupSizing.fittedFrame(current: panel.frame, contentHeight: .greatestFiniteMagnitude,
                                           maximumHeight: AppPreferences.popupMaxHeight(), screen: vis, edge: growthEdge, growOnly: true)
        return maxF.height - panel.frame.height >= 2
    }

    private func scheduleFit() {
        guard AppPreferences.popupAutomaticSize(), !manuallySized, sizingTask == nil else { return }
        sizingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            self.sizingTask = nil
            guard let panel = self.panel, panel.isVisible, !panel.inLiveResize,
                  self.measuredHeight > 0, !self.manuallySized, AppPreferences.popupAutomaticSize() else { return }
            let target = PopupSizing.fittedFrame(current: panel.frame, contentHeight: self.measuredHeight,
                                                 maximumHeight: AppPreferences.popupMaxHeight(), screen: panel.screen?.visibleFrame ?? panel.frame,
                                                 edge: self.growthEdge, growOnly: self.model.running && !self.allowShrink)
            self.allowShrink = false
            if abs(target.height - panel.frame.height) >= 2 || target.origin != panel.frame.origin { panel.setFrame(target, display: true) }
        }
    }

    static func frame(size: CGSize, near point: CGPoint, visibleFrame: CGRect) -> CGRect {
        let s = CGSize(width: min(size.width, visibleFrame.width), height: min(size.height, visibleFrame.height))
        return CGRect(x: min(max(point.x + 14, visibleFrame.minX), visibleFrame.maxX - s.width),
                      y: min(max(point.y - s.height - 14, visibleFrame.minY), visibleFrame.maxY - s.height), width: s.width, height: s.height)
    }

    func dismissIfClickOutside(_ loc: CGPoint) { if let p = panel, p.isVisible, !model.pinned, !p.frame.contains(loc) { dismiss() } }
    func openPreferences() { dismiss(); onOpenPreferences?() }
    func stop() { onStop?(); model.stop() }
    func dismiss() { stop(); sizingTask?.cancel(); sizingTask = nil; model.requestID = nil; panel?.orderOut(nil) }
    func retry() { if let p = panel, !model.original.isEmpty { onRetry?(model.original, CGPoint(x: p.frame.minX, y: p.frame.maxY)) } }

    func copy(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        copyTask?.cancel(); model.copied = true
        copyTask = Task { [weak self] in try? await Task.sleep(for: .seconds(1.5)); if !Task.isCancelled { self?.model.copied = false } }
    }

    private func ensurePanel() -> ResultPanel {
        if let panel { return panel }
        let win = ResultPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 620),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        win.title = "Digger"; win.titleVisibility = .hidden; win.titlebarAppearsTransparent = true
        for b: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] { win.standardWindowButton(b)?.isHidden = true }
        win.isMovableByWindowBackground = true; win.isReleasedWhenClosed = false; win.hidesOnDeactivate = false
        win.level = .floating; win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.minSize = PopupSizing.minimum; win.delegate = self; win.isOpaque = false; win.backgroundColor = .clear
        let host = NSHostingView(rootView: ResultView(model: model, controller: self)); host.sizingOptions = []
        win.contentView = host
        win.onDismiss = { [weak self] in self?.dismiss() }
        win.onCopy = { [weak self] orig in self.map { $0.copy($0.model.combinedText(includeOriginal: orig)) } }
        panel = win; return win
    }
}

private final class ResultPanel: NSPanel {
    var onDismiss: (() -> Void)?, onCopy: ((Bool) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onDismiss?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let f = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.charactersIgnoringModifiers == "c", f == [.command, .shift] || f == [.command, .option] { onCopy?(f.contains(.option)); return true }
        return super.performKeyEquivalent(with: event)
    }
}

private struct ResultView: View {
    @ObservedObject var model: ResultModel
    let controller: SelectionPopup

    var body: some View {
        VStack(spacing: 0) {
            toolbar.background(GeometryReader { g in Color.clear.preference(key: PopupMetricsKey.self, value: PopupMetrics(toolbar: g.size.height)) })
            line
            GeometryReader { vp in
                ScrollView(.vertical) {
                    readingContent.padding(12).frame(width: vp.size.width, alignment: .topLeading)
                        .background(GeometryReader { g in Color.clear.preference(key: PopupMetricsKey.self, value: PopupMetrics(body: g.size.height)) })
                        .background(PopupScrollStyle(followsStreaming: model.sections.contains { $0.phase == .streaming },
                                                     requestID: model.requestID, defersFollowing: { controller.canGrowToFitContent }))
                }
            }
        }
        .background(DiggerTheme.paper.opacity(model.opacity / 100))
        .foregroundStyle(DiggerTheme.ink).tint(DiggerTheme.accent)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .ignoresSafeArea(.container, edges: .top)
        .onPreferenceChange(PopupMetricsKey.self) { controller.measureContent($0, requestID: model.requestID) }
        .onChange(of: model.running) { _ in controller.contentVisibilityChanged() }
    }

    private var line: some View { Rectangle().fill(DiggerTheme.line).frame(height: 1).accessibilityHidden(true) }

    private var readingContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let n = model.notice {
                Label(n.title, systemImage: "info.circle").font(.system(size: 14, weight: .semibold))
                Text(n.message).font(.system(size: model.fontSize)).lineSpacing(3).textSelection(.enabled)
                if n.needsAccessibility {
                    Button(L("Open Accessibility Settings", "打开辅助功能设置", "アクセシビリティ設定を開く")) { SystemPreferencesLinks.openAccessibility() }.buttonStyle(.borderedProminent)
                } else {
                    Button(L("Preferences", "偏好设置", "環境設定")) { controller.openPreferences() }.buttonStyle(.bordered)
                }
            } else {
                if !model.originalCollapsed { MarkdownContent(content: model.originalMarkdown, fontSize: model.fontSize); line }
                if model.sections.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("No prompts enabled", "尚未启用 Prompt", "有効なプロンプトがありません")).font(.headline)
                        Text(L("Enable or add a prompt in Settings to get started.", "在设置中启用或添加 Prompt 后即可开始。", "設定でプロンプトを有効にするか追加してください。"))
                        Button(L("Preferences", "偏好设置", "環境設定")) { controller.openPreferences() }
                    }
                }
                ForEach(model.sections) { sec in
                    if sec.id != model.sections.first?.id { line }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Button {
                                guard let i = model.sections.firstIndex(where: { $0.id == sec.id }) else { return }
                                model.sections[i].collapsed.toggle()
                                AppPreferences.setPopupFunctionCollapsed(sec.id, isCollapsed: model.sections[i].collapsed)
                                controller.contentVisibilityChanged()
                            } label: {
                                HStack(spacing: 5) {
                                    Text(sec.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                    Image(systemName: sec.collapsed ? "chevron.right" : "chevron.down").font(.system(size: 8))
                                }.frame(minHeight: 26).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Spacer(minLength: 0)
                            if sec.phase == .waiting || sec.phase == .streaming { ProgressView().controlSize(.mini) }
                            else if sec.phase == .failed || sec.phase == .stopped {
                                Text(sec.phase == .failed ? L("Failed", "失败", "失敗") : L("Stopped", "已停止", "停止済み"))
                                    .font(.system(size: 10)).foregroundStyle(sec.phase == .failed ? Color.red : DiggerTheme.muted)
                            }
                            icon("doc.on.doc", L("Copy Result", "复制结果", "結果をコピー")) { controller.copy(sec.text) }.disabled(sec.text.isEmpty)
                        }
                        if !sec.collapsed {
                            if !sec.text.isEmpty { StreamingMarkdownContent(blocks: sec.blocks, fontSize: model.fontSize) }
                            if sec.phase == .failed { Button(L("Retry Query", "重试查询", "再試行")) { controller.retry() }.buttonStyle(.bordered).controlSize(.small) }
                        }
                    }
                }
            }
        }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            if model.notice == nil {
                Button {
                    model.originalCollapsed.toggle(); AppPreferences.setPopupOriginalCollapsed(model.originalCollapsed); controller.contentVisibilityChanged()
                } label: {
                    HStack(spacing: 5) {
                        Text(L("Original", "原文", "原文")).fixedSize()
                        Image(systemName: model.originalCollapsed ? "chevron.right" : "chevron.down").font(.system(size: 8, weight: .semibold))
                    }.font(.system(size: 11)).frame(height: 26).padding(.horizontal, 4).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if model.originalCollapsed {
                    Text(verbatim: model.original.replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 11)).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    icon("doc.on.doc", L("Copy source", "复制原文", "原文をコピー")) { controller.copy(model.original) }
                    Spacer(minLength: 0)
                }
            } else {
                Text("Digger").font(.system(size: 11, weight: .medium)).padding(.leading, 4); Spacer(minLength: 0)
            }
            if model.notice == nil && !model.sections.isEmpty {
                if model.running { icon("stop.fill", L("Stop", "停止", "停止")) { controller.stop() } }
                else { icon("arrow.clockwise", L("Retry Query", "重试查询", "再試行")) { controller.retry() } }
                icon(model.copied ? "checkmark" : "doc.on.doc", model.copied ? L("Copied", "已复制", "コピーしました") : L("Copy All Results", "复制所有结果", "すべての結果をコピー"), accent: model.copied) {
                    controller.copy(model.combinedText(includeOriginal: false))
                }.disabled(model.sections.allSatisfy { $0.text.isEmpty })
            }
            icon(model.pinned ? "pin.fill" : "pin", L("Keep open", "固定窗口", "固定"), accent: model.pinned) { model.pinned.toggle() }
            icon("gearshape", L("Preferences", "偏好设置", "環境設定")) { controller.openPreferences() }
            icon("xmark", L("Close", "关闭", "閉じる")) { controller.dismiss() }
        }.foregroundStyle(DiggerTheme.muted).padding(.horizontal, 8).padding(.vertical, 4)
    }

    private func icon(_ symbol: String, _ tip: String, accent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 11)).frame(width: 26, height: 26) }
            .buttonStyle(PopupButtonStyle()).foregroundStyle(accent ? DiggerTheme.accent : DiggerTheme.muted).help(tip).accessibilityLabel(tip)
    }
}

private struct PopupButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? DiggerTheme.soft : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle()).opacity(enabled ? 1 : 0.35)
    }
}

struct PopupMetrics: Equatable { var body: CGFloat = 0, toolbar: CGFloat = 0 }
private struct PopupMetricsKey: PreferenceKey {
    static let defaultValue = PopupMetrics()
    static func reduce(value: inout PopupMetrics, nextValue: () -> PopupMetrics) { let n = nextValue(); value.body += n.body; value.toolbar += n.toolbar }
}

struct PopupScrollStyle: NSViewRepresentable {
    var followsStreaming = false, requestID: UUID?, defersFollowing: () -> Bool = { false }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ v: Marker, context: Context) { v.update(followsStreaming: followsStreaming, requestID: requestID, defersFollowing: defersFollowing) }

    final class Marker: NSView {
        private weak var observedScroll: NSScrollView?
        private var styleObs: NSKeyValueObservation?, requestID: UUID?, defersFollowing: () -> Bool = { false }
        private var followsStreaming = false, followFinal = false, followsBottom = true, adjusting = false
        private var prevHeight: CGFloat = 0, prevOrigin: CGFloat = 0, prevSize: CGSize = .zero

        deinit { NotificationCenter.default.removeObserver(self) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); configure() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); configure() }

        func update(followsStreaming: Bool, requestID: UUID?, defersFollowing: @escaping () -> Bool) {
            self.defersFollowing = defersFollowing
            if self.followsStreaming && !followsStreaming { followFinal = true }
            self.followsStreaming = followsStreaming
            if self.requestID != requestID { self.requestID = requestID; followsBottom = true; followFinal = false }
            configure()
        }

        private func configure() {
            guard let scroll = enclosingScrollView else { return }
            if observedScroll !== scroll {
                NotificationCenter.default.removeObserver(self); observedScroll = scroll
                if let doc = scroll.documentView {
                    prevHeight = doc.frame.height; prevOrigin = scroll.contentView.bounds.minY; prevSize = scroll.contentView.bounds.size
                    doc.postsFrameChangedNotifications = true; scroll.contentView.postsBoundsChangedNotifications = true; scroll.contentView.postsFrameChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(docResized), name: NSView.frameDidChangeNotification, object: doc)
                    NotificationCenter.default.addObserver(self, selector: #selector(vpScrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
                    NotificationCenter.default.addObserver(self, selector: #selector(vpResized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
                }
                styleObs = scroll.observe(\.scrollerStyle) { [weak self] _, _ in MainActor.assumeIsolated { self?.configure() } }
            }
            if scroll.scrollerStyle != .overlay { scroll.scrollerStyle = .overlay }
            if !scroll.autohidesScrollers { scroll.autohidesScrollers = true }
            if let s = scroll.verticalScroller, !(s is ThinScroller) { scroll.verticalScroller = ThinScroller(replacing: s) }
            if let s = scroll.horizontalScroller, !(s is ThinScroller) { scroll.horizontalScroller = ThinScroller(replacing: s) }
        }

        @objc private func vpScrolled() {
            guard requestID != nil, !adjusting, let s = observedScroll, let doc = s.documentView,
                  abs(doc.frame.height - prevHeight) < 0.5, s.contentView.bounds.size == prevSize else { return }
            followsBottom = doc.frame.height - s.contentView.bounds.maxY <= 24; prevOrigin = s.contentView.bounds.minY
        }
        @objc private func docResized() {
            guard requestID != nil, !adjusting, let s = observedScroll, let doc = s.documentView, abs(doc.frame.height - prevHeight) >= 0.5 else { return }
            prevHeight = doc.frame.height; syncScroll(deferFollow: defersFollowing())
        }
        @objc private func vpResized() {
            guard let s = observedScroll, s.contentView.bounds.size != prevSize else { return }
            prevSize = s.contentView.bounds.size; syncScroll(deferFollow: false)
        }
        private func syncScroll(deferFollow: Bool) {
            guard requestID != nil, !adjusting, let s = observedScroll, let doc = s.documentView else { return }
            let bottom = max(0, doc.frame.height - s.contentView.bounds.height)
            let y = ((followsStreaming || followFinal) && followsBottom && !deferFollow) ? bottom : min(prevOrigin, bottom)
            if !deferFollow { followFinal = false }
            adjusting = true; s.contentView.scroll(to: NSPoint(x: 0, y: y)); s.reflectScrolledClipView(s.contentView); prevOrigin = y; adjusting = false
        }
    }
}

private final class ThinScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }
    convenience init(replacing s: NSScroller) {
        self.init(frame: s.frame); controlSize = .small; scrollerStyle = .overlay
        target = s.target; action = s.action; doubleValue = s.doubleValue; knobProportion = s.knobProportion
    }
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
    override func drawKnob() {
        var r = rect(for: .knob); guard !r.isEmpty else { return }
        if bounds.height > bounds.width { r.origin.x = r.midX - 2; r.size.width = 4 } else { r.origin.y = r.midY - 2; r.size.height = 4 }
        NSColor.secondaryLabelColor.withAlphaComponent(0.45).setFill(); NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
    }
}
