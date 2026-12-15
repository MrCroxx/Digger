import AppKit
import ApplicationServices
import Carbon
import Foundation
import os
import SwiftSoup

struct PasteboardSnapshot {
    private let items: [[NSPasteboard.PasteboardType: Data]]
    init(pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t, $0) } })
        }
    }
    func restore(to pasteboard: NSPasteboard, ifUnchangedSince changeCount: Int? = nil) {
        if let changeCount, pasteboard.changeCount != changeCount { return }
        pasteboard.clearContents()
        let restored = items.map { map -> NSPasteboardItem in
            let item = NSPasteboardItem(); map.forEach { item.setData($0.value, forType: $0.key) }; return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}

struct SelectionClipboardContent {
    let plainText: String?, html: String?
    init(pasteboard: NSPasteboard) {
        plainText = pasteboard.string(forType: .string)
        if let direct = pasteboard.string(forType: .html), !direct.isEmpty { html = direct; return }
        html = ["Apple Web Archive pasteboard type", "com.apple.webarchive"].lazy.compactMap { type -> String? in
            guard let data = pasteboard.data(forType: .init(type)),
                  let archive = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let res = archive["WebMainResource"] as? [String: Any],
                  let mime = res["WebResourceMIMEType"] as? String, mime.lowercased().contains("html"),
                  let bytes = res["WebResourceData"] as? Data else { return nil }
            var enc = String.Encoding.utf8
            if let cs = res["WebResourceTextEncodingName"] as? String {
                let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
                if cf != kCFStringEncodingInvalidId { enc = .init(rawValue: CFStringConvertEncodingToNSStringEncoding(cf)) }
            }
            return String(data: bytes, encoding: enc)
        }.first
    }
}

enum HTMLSelectionMarkdown {
    private static let ignored: Set<String> = ["script", "style", "head", "noscript", "template", "svg"]
    private static let blocks: Set<String> = ["p", "div", "section", "article", "header", "footer", "dl", "dt", "dd", "tr", "td", "th"]
    private static let special = Set("\\`*_{}[]<>()#+-.!|>~")

    static func convert(_ html: String) -> String? {
        guard let doc = try? SwiftSoup.parse(html), let body = doc.body() else { return nil }
        if html.range(of: "<!--StartFragment-->", options: .caseInsensitive) != nil,
           html.range(of: "<!--EndFragment-->", options: .caseInsensitive) != nil {
            var selected = false; _ = retainSelection(in: doc, selected: &selected)
        }
        let result = render(body).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private static func retainSelection(in node: Node, selected: inout Bool) -> Bool {
        if let c = node as? Comment {
            let m = c.getData().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if m == "startfragment" { selected = true } else if m == "endfragment" { selected = false }
            return false
        }
        if node is TextNode { return selected }
        let keep = selected
        if let list = node as? Element, list.tagNameNormal() == "ol" {
            var n = Int(attr(list, "start")) ?? 1
            for li in list.getChildNodes().compactMap({ $0 as? Element }) where li.tagNameNormal() == "li" {
                n = Int(attr(li, "value")) ?? n; _ = try? li.attr("value", String(n)); n += 1
            }
        }
        for child in node.getChildNodes() where !retainSelection(in: child, selected: &selected) { try? child.remove() }
        return !node.getChildNodes().isEmpty || keep
    }

    private static func kids(_ node: Node) -> String { node.getChildNodes().map(render).joined() }

    private static func render(_ node: Node) -> String {
        if let t = node as? TextNode {
            return escape(t.getWholeText().replacingOccurrences(of: "[\\s\\u00a0]+", with: " ", options: .regularExpression))
        }
        guard let el = node as? Element else { return "" }
        let tag = el.tagNameNormal()
        if ignored.contains(tag) || el.hasAttr("hidden") { return "" }
        switch tag {
        case "ul", "ol": return "\n" + renderList(el) + "\n"
        case "pre":
            let txt = verbatim(el), fence = String(repeating: "`", count: max(3, maxTicks(txt) + 1))
            let code = el.getChildNodes().compactMap { $0 as? Element }.first { $0.tagNameNormal() == "code" }
            let lang = attr(code, "class").split(separator: " ").first { $0.hasPrefix("language-") }
                .map { String($0.dropFirst(9)).filter { $0.isLetter || $0.isNumber || $0 == "-" } } ?? ""
            return "\n\n\(fence)\(lang)\n\(txt)\(txt.hasSuffix("\n") ? "" : "\n")\(fence)\n\n"
        case "code", "kbd", "samp":
            let txt = verbatim(el).replacingOccurrences(of: "\n", with: " "), fence = String(repeating: "`", count: max(1, maxTicks(txt) + 1))
            let pad = txt.hasPrefix("`") || txt.hasSuffix("`") || txt.hasPrefix(" ") || txt.hasSuffix(" ") ? " " : ""
            return "\(fence)\(pad)\(txt)\(pad)\(fence)"
        case "a":
            let label = kids(el)
            return safeDest(attr(el, "href")).flatMap { label.isEmpty ? nil : "[\(label)](<\($0)>)" } ?? label
        case "img":
            let alt = escape(attr(el, "alt"))
            return safeDest(attr(el, "src")).map { "![\(alt)](<\($0)>)" } ?? alt
        case "strong", "b": return wrap(kids(el), "**")
        case "em", "i": return wrap(kids(el), "*")
        case "del", "s", "strike": return wrap(kids(el), "~~")
        case "br": return "  \n"
        case "hr": return "\n\n---\n\n"
        case "blockquote":
            return "\n\n" + kids(el).trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n") + "\n\n"
        case "table": return renderTable(el)
        case "h1", "h2", "h3", "h4", "h5", "h6":
            return "\n\n" + String(repeating: "#", count: Int(tag.suffix(1)) ?? 1) + " " + kids(el).trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
        case let t where blocks.contains(t):
            let s = kids(el).trimmingCharacters(in: .whitespacesAndNewlines); return s.isEmpty ? "" : "\n\n\(s)\n\n"
        default: return kids(el)
        }
    }

    private static func renderList(_ el: Element) -> String {
        var n = Int(attr(el, "start")) ?? 1; let ord = el.tagNameNormal() == "ol"
        return el.getChildNodes().compactMap { $0 as? Element }.filter { $0.tagNameNormal() == "li" }.map { li in
            if let v = Int(attr(li, "value")) { n = v }
            let m = ord ? "\(n). " : "- "; n += 1
            let lines = kids(li).trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
            let ind = String(repeating: " ", count: m.count)
            return m + (lines.first ?? "") + lines.dropFirst().map { "\n" + ($0.isEmpty ? "" : ind + $0) }.joined()
        }.joined(separator: "\n")
    }

    private static func renderTable(_ el: Element) -> String {
        if ((try? el.select("table").array()) ?? []).contains(where: { $0 !== el }) { return "\n\n" + kids(el) + "\n\n" }
        func rows(_ e: Element) -> [Element] {
            e.getChildNodes().compactMap { $0 as? Element }.flatMap { c -> [Element] in
                switch c.tagNameNormal() { case "tr": [c]; case "thead", "tbody", "tfoot": rows(c); default: [] }
            }
        }
        let cells = rows(el).map { r in
            r.getChildNodes().compactMap { $0 as? Element }.filter { $0.tagNameNormal() == "td" || $0.tagNameNormal() == "th" }
                .map { kids($0).trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ") }
        }.filter { !$0.isEmpty }
        guard let first = cells.first else { return "" }
        let w = cells.map(\.count).max() ?? first.count
        func fmt(_ v: [String]) -> String { "| " + (v + Array(repeating: "", count: max(0, w - v.count))).joined(separator: " | ") + " |" }
        return "\n\n" + ([fmt(first), fmt(Array(repeating: "---", count: w))] + cells.dropFirst().map(fmt)).joined(separator: "\n") + "\n\n"
    }

    private static func attr(_ el: Element?, _ name: String) -> String { (try? el?.attr(name)) ?? "" }
    private static func verbatim(_ node: Node) -> String { (node as? TextNode)?.getWholeText() ?? node.getChildNodes().map(verbatim).joined() }
    private static func escape(_ s: String) -> String { s.map { special.contains($0) ? "\\\($0)" : String($0) }.joined() }
    private static func wrap(_ s: String, _ m: String) -> String {
        let c = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return c.isEmpty ? s : (s.first?.isWhitespace == true ? " " : "") + m + c + m + (s.last?.isWhitespace == true ? " " : "")
    }
    private static func maxTicks(_ s: String) -> Int {
        var best = 0, cur = 0; for ch in s { cur = ch == "`" ? cur + 1 : 0; best = max(best, cur) }; return best
    }
    private static func safeDest(_ s: String) -> String? {
        guard !s.isEmpty else { return nil }
        if let sc = URLComponents(string: s)?.scheme, !["http", "https", "mailto"].contains(sc.lowercased()) { return nil }
        return s.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
            .replacingOccurrences(of: "\n", with: "%0A").replacingOccurrences(of: "\r", with: "%0D")
    }
}

struct PopupFunction: Identifiable, Equatable, Sendable {
    let id: UUID, title: String, prompt: String, isTranslation: Bool
    static func availableFunctions(from fns: [CustomFunction] = AppPreferences.customFunctions()) -> [PopupFunction] {
        fns.filter(\.isEnabled).map {
            let t = $0.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return PopupFunction(id: $0.id, title: t.isEmpty ? L("Untitled", "未命名", "無題") : t, prompt: $0.prompt, isTranslation: false)
        }
    }
}

@MainActor
final class PopupFunctionRunner {
    private var task: Task<Void, Never>?

    func run(text: String, imagePNG: Data? = nil, forceAPI: Bool = false, anchorLocation: CGPoint? = nil) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        task?.cancel()
        let reqID = UUID(), fns = PopupFunction.availableFunctions(), anchor = anchorLocation ?? NSEvent.mouseLocation
        let streaming = AppPreferences.translationStreamingEnabled(), translator = OpenAITranslator()
        selectionPopup.onRetry = { [weak self] _, loc in self?.run(text: text, imagePNG: imagePNG, forceAPI: true, anchorLocation: loc) }
        selectionPopup.onStop = { [weak self] in self?.task?.cancel() }
        selectionPopup.showLoading(original: text, near: anchor, requestID: reqID, functions: fns)
        task = Task {
            await withTaskGroup(of: Void.self) { group in
                for fn in fns { group.addTask { await Self.execute(fn, text, imagePNG, translator, reqID, anchor, streaming, forceAPI) } }
            }
        }
    }

    private static func execute(_ fn: PopupFunction, _ input: String, _ img: Data?, _ tr: OpenAITranslator?,
                                _ reqID: UUID, _ anchor: CGPoint, _ stream: Bool, _ forceAPI: Bool) async {
        func pub(_ text: String, final: Bool, cached: Bool = false, error: Bool = false) {
            guard !Task.isCancelled else { return }
            Task { @MainActor in selectionPopup.updateResult(text, for: reqID, functionID: fn.id, near: anchor, isFinal: final, isCacheHit: cached, isError: error) }
        }
        guard !Task.isCancelled else { return }
        guard let tr else { pub(L("Check your API key and endpoint in Settings.", "请在设置中检查 API 密钥和地址。", "設定で API キーとエンドポイントを確認してください。"), final: true, error: true); return }
        guard !fn.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { pub(L("Prompt is empty", "提示语为空", "プロンプトが空です"), final: true, error: true); return }
        let emptyMsg = L("Result is empty", "结果为空", "結果が空です")
        do {
            if stream {
                let res = try await tr.runPromptStreamWithCacheInfo(fn.prompt, text: input, imagePNG: img, useCache: !forceAPI)
                var out = ""
                for try await d in res.stream { try Task.checkCancellation(); out += d; pub(out, final: false, cached: res.isCacheHit) }
                try Task.checkCancellation()
                pub(out.isEmpty ? emptyMsg : out, final: true, cached: res.isCacheHit)
            } else {
                let res = try await tr.runPromptWithCacheInfo(fn.prompt, text: input, imagePNG: img, useCache: !forceAPI)
                try Task.checkCancellation()
                pub(res.output.isEmpty ? emptyMsg : res.output, final: true, cached: res.isCacheHit)
            }
        } catch is CancellationError {} catch {
            pub(L("Request failed", "请求失败", "リクエスト失敗") + "\n\n" + error.localizedDescription, final: true, error: true)
        }
    }
}

final class SelectionHandler: @unchecked Sendable {
    private static let browsers = [
        "com.apple.Safari", "com.google.Chrome", "org.chromium.Chromium", "org.mozilla.firefox",
        "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser", "com.kagi.kagimacOS", "app.zen-browser.zen",
    ]
    private let sys = AXUIElementCreateSystemWide()
    private let triggerLock = OSAllocatedUnfairLock<TimeInterval>(uncheckedState: 0)
    private let busyLock = OSAllocatedUnfairLock<Bool>(uncheckedState: false)
    @MainActor private lazy var runner = PopupFunctionRunner()

    func handleShortcut() async {
        let now = ProcessInfo.processInfo.systemUptime
        guard triggerLock.withLockUnchecked({ last in guard now - last >= 0.25 else { return false }; last = now; return true }),
              busyLock.withLockUnchecked({ busy in guard !busy else { return false }; busy = true; return true }) else { return }
        defer { busyLock.withLockUnchecked { $0 = false } }

        let selected = fetchSelectedText(), isWeb = isWebSelection()
        let skipCopy = !isWeb && selected == nil && hasEmptySelectionRange()
        let text = Self.readSelection(isWeb: isWeb, accessibilityText: selected, copy: { skipCopy ? nil : self.copySelection() }, word: { self.fetchRangeText() })
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await MainActor.run { selectionPopup.dismiss() }
            do {
                if let img = try await RegionScreenshot.capture() { await runner.run(text: L("Screenshot", "截图", "スクリーンショット"), imagePNG: img) }
            } catch {
                await MainActor.run { selectionPopup.showNotice(title: L("Screenshot unavailable", "无法截屏", "スクリーンショットを取得できません"), message: error.localizedDescription) }
            }
            return
        }
        await runner.run(text: text)
    }

    static func readSelection(isWeb: Bool, accessibilityText: String?, copy: () -> String?, word: () -> String?) -> String? {
        isWeb ? (copy() ?? accessibilityText ?? word()) : (accessibilityText ?? word() ?? copy())
    }

    private func ax(_ el: AXUIElement, _ attr: String) -> AnyObject? {
        var v: AnyObject?; return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }
    private func findText(_ el: AXUIElement, depth: Int, budget: inout Int) -> String? {
        guard budget > 0 else { return nil }; budget -= 1
        if let s = ax(el, kAXSelectedTextAttribute) as? String, !s.isEmpty { return s }
        guard depth > 0, let kids = ax(el, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for c in kids { if let s = findText(c, depth: depth - 1, budget: &budget) { return s } }
        return nil
    }
    private func fetchSelectedText() -> String? {
        guard let f = ax(sys, kAXFocusedUIElementAttribute) else { return nil }
        var b = 200; if let s = findText(f as! AXUIElement, depth: 4, budget: &b) { return s }
        if let w = ax(sys, kAXFocusedWindowAttribute) { b = 200; if let s = findText(w as! AXUIElement, depth: 4, budget: &b) { return s } }
        return nil
    }
    private func hasEmptySelectionRange() -> Bool {
        guard let f = ax(sys, kAXFocusedUIElementAttribute), let v = ax(f as! AXUIElement, kAXSelectedTextRangeAttribute) else { return false }
        var r = CFRange(); return AXValueGetValue(v as! AXValue, .cfRange, &r) && r.length == 0
    }
    private func fetchRangeText() -> String? {
        guard let f = ax(sys, kAXFocusedUIElementAttribute) else { return nil }
        let el = f as! AXUIElement
        if let s = fetchSelectedText(), !s.isEmpty { return s }
        guard let v = ax(el, kAXSelectedTextRangeAttribute) else { return nil }
        var r = CFRange(); guard AXValueGetValue(v as! AXValue, .cfRange, &r), r.length > 0 else { return nil }
        var out: AnyObject?
        if let axR = AXValueCreate(.cfRange, &r), AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, axR, &out) == .success,
           let s = out as? String, !s.isEmpty { return s }
        if let full = ax(el, kAXValueAttribute) as? String, !full.isEmpty, r.location >= 0, r.location + r.length <= (full as NSString).length {
            return (full as NSString).substring(with: NSRange(location: r.location, length: r.length))
        }
        return nil
    }
    private func isWebSelection() -> Bool {
        let bid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if Self.browsers.contains(where: { bid == $0 || bid.hasPrefix($0 + ".") }) { return true }
        guard let f = ax(sys, kAXFocusedUIElementAttribute) else { return false }
        var node = f as! AXUIElement
        for _ in 0..<20 {
            if ax(node, kAXRoleAttribute) as? String == "AXWebArea" { return true }
            guard let p = ax(node, kAXParentAttribute) else { break }; node = p as! AXUIElement
        }
        return false
    }
    private func copySelection() -> String? {
        let pb = NSPasteboard.general, snap = PasteboardSnapshot(pasteboard: pb), before = pb.changeCount
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let src = CGEventSource(stateID: .combinedSessionState) {
            for down in [true, false] { let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: down); e?.flags = .maskCommand; e?.post(tap: .cgSessionEventTap) }
        }
        let end = ProcessInfo.processInfo.systemUptime + 0.35
        while ProcessInfo.processInfo.systemUptime < end {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
            let count = pb.changeCount
            if count != before {
                let c = SelectionClipboardContent(pasteboard: pb); guard pb.changeCount == count else { return nil }
                snap.restore(to: pb, ifUnchangedSince: count)
                if let html = c.html, let md = HTMLSelectionMarkdown.convert(html) { return md }
                return c.plainText.flatMap { $0.isEmpty ? nil : $0 }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }
}
