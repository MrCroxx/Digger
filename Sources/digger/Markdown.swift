import cmark_gfm
import cmark_gfm_extensions
import Foundation
import MarkdownUI
import SwiftUI

struct StreamingText {
    private(set) var target = "", visible = ""
    private var chars: [Character] = [], offset = 0
    var isCaughtUp: Bool { offset == chars.count }

    mutating func receive(_ text: String) {
        guard text != target else { return }
        if text.hasPrefix(target) { chars.append(contentsOf: text.dropFirst(target.count)) }
        else {
            let next = Array(text); offset = min(offset, zip(chars, next).prefix(while: { $0 == $1 }).count)
            chars = next; visible = String(next.prefix(offset))
        }
        target = text
    }

    mutating func advance(seconds: Double = 1.0 / 30.0) -> String {
        let rem = chars.count - offset; guard rem > 0 else { return visible }
        let n = min(rem, max(1, Int(ceil(max(80, Double(rem) / 0.12) * min(seconds, 0.1)))))
        visible.append(contentsOf: chars[offset..<(offset + n)]); offset += n; return visible
    }
}

enum StreamingMarkdown {
    static func displaySource(_ source: String) -> String {
        var lines = source.components(separatedBy: "\n"), fence: (Character, Int)?, start = 0
        for (i, line) in lines.enumerated() {
            let s = line.replacingOccurrences(of: #"^\s*(?:>\s*)*(?:[-+*]\s+|\d+[.)]\s+)?"#, with: "", options: .regularExpression)
            let m = s.first, run = m.map { c in s.prefix(while: { $0 == c }).count } ?? 0
            if let open = fence {
                if m == open.0, run >= open.1, s.dropFirst(run).trimmingCharacters(in: .whitespaces).isEmpty { fence = nil }
                start = i + 1
            } else if (m == "`" || m == "~"), run >= 3 { fence = (m!, run); start = i + 1 }
            else if (line.trimmingCharacters(in: .whitespaces).isEmpty && i < lines.count - 1) || line.hasPrefix("    ") || line.hasPrefix("\t") { start = i + 1 }
        }
        guard fence == nil, start < lines.count else { return source }
        let cand = lines[start].trimmingCharacters(in: .whitespaces)
        if cand.hasPrefix("|"), start + 2 >= lines.count {
            let delim = lines.last!.trimmingCharacters(in: .whitespaces)
            let cells = delim.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            let ok = cells.count >= cand.split(separator: "|").count && !cells.isEmpty && cells.allSatisfy { $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil }
            if start == lines.count - 1 || (!ok && delim.allSatisfy { "|-: \t".contains($0) }) { return lines[..<start].joined(separator: "\n") }
        }
        lines.replaceSubrange(start..., with: [completeInline(lines[start...].joined(separator: "\n"))])
        return lines.joined(separator: "\n")
    }

    private static func completeInline(_ source: String) -> String {
        var chars = Array(source), markers: [String] = [], codeRun = 0, i = 0, bracket: Int?
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\", codeRun == 0 { i += 2; continue }
            if ch == "`" {
                var end = i; while end < chars.count, chars[end] == "`" { end += 1 }
                let n = end - i; if codeRun == n { codeRun = 0 } else if codeRun == 0 { codeRun = n }; i = end; continue
            }
            if codeRun > 0 { i += 1; continue }
            if ch == "[" { bracket = i }
            if ch == "]", let open = bracket {
                if i + 1 < chars.count, chars[i + 1] == "(" {
                    var end = i + 2, depth = 1
                    while end < chars.count, depth > 0 {
                        if chars[end] == "\\" { end += 2; continue }
                        if chars[end] == "(" { depth += 1 } else if chars[end] == ")" { depth -= 1 }; end += 1
                    }
                    if depth > 0 { return completeInline(String(chars[..<open]) + String(chars[(open + 1)..<i])) }
                    i = end; bracket = nil; continue
                }
                bracket = nil
            }
            if ch == "*" || ch == "_" || ch == "~" {
                var end = i; while end < chars.count, chars[end] == ch { end += 1 }
                let run = end - i, before = i > 0 ? chars[i - 1] : nil, after = end < chars.count ? chars[end] : nil
                if !(ch == "_" && before?.isLetter == true && after?.isLetter == true), ch != "~" || run == 2, run <= 3 {
                    let m = String(repeating: String(ch), count: run)
                    if markers.last == m, before?.isWhitespace == false { markers.removeLast() }
                    else if let after, !after.isWhitespace { markers.append(m) }
                    else if after == nil { chars.removeSubrange(i..<end); break }
                }
                i = end; continue
            }
            i += 1
        }
        if let b = bracket { chars.remove(at: b); if b > 0, chars[b - 1] == "!" { chars.remove(at: b - 1) } }
        if codeRun > 0 {
            let d = String(repeating: "`", count: codeRun)
            if String(chars).hasSuffix(d) { chars.removeLast(codeRun) } else { chars.append(contentsOf: d) }
        }
        let ws = chars.reversed().prefix(while: \.isWhitespace).count
        let suffix = String(chars.suffix(ws)); chars.removeLast(ws)
        return String(chars) + markers.reversed().joined() + suffix
    }
}

enum PopupMarkdown {
    private typealias Node = UnsafeMutablePointer<cmark_node>
    private static let exts = ["autolink", "strikethrough", "tagfilter", "tasklist", "table"]

    struct Block: Identifiable, Equatable { let id: Int, source: String, content: MarkdownUI.MarkdownContent; let revision = UUID() }

    static func blocks(_ source: String, reusing prev: [Block] = []) -> [Block] {
        withDoc(source) { parser, doc in
            children(doc).enumerated().map { idx, node in
                let r = cmark_render_html(node, CMARK_OPT_DEFAULT, cmark_parser_get_syntax_extensions(parser))
                let key = r.map { String(cString: $0) } ?? ""; if let r { free(r) }
                return prev.indices.contains(idx) && prev[idx].source == key ? prev[idx] : Block(id: idx, source: key, content: block(node))
            }
        } ?? []
    }

    static func parse(_ source: String) -> MarkdownUI.MarkdownContent {
        guard ["[ ]", "[x]", "[X]"].contains(where: source.contains) else { return .init(source) }
        return withDoc(source) { _, doc in content(doc) } ?? .init(source)
    }

    private static func withDoc<T>(_ source: String, _ body: (UnsafeMutablePointer<cmark_parser>, Node) -> T) -> T? {
        cmark_gfm_core_extensions_ensure_registered()
        guard let p = cmark_parser_new(CMARK_OPT_DEFAULT) else { return nil }; defer { cmark_parser_free(p) }
        for name in exts { if let e = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(p, e) } }
        cmark_parser_feed(p, source, source.utf8.count)
        guard let doc = cmark_parser_finish(p) else { return nil }; defer { cmark_node_free(doc) }
        if source.contains("[") { restoreTasks(doc, lines: source.components(separatedBy: "\n")); splitMixedLists(doc) }
        return body(p, doc)
    }

    private static func content(_ node: Node) -> MarkdownUI.MarkdownContent { MarkdownUI.MarkdownContent { for c in children(node) { block(c) } } }

    private static func block(_ node: Node) -> MarkdownUI.MarkdownContent {
        let t = cmark_node_get_type(node)
        if t == CMARK_NODE_BLOCK_QUOTE { return MarkdownUI.Blockquote { content(node) }._markdownContent }
        if t == CMARK_NODE_LIST {
            let items = children(node), tight = cmark_node_get_list_tight(node) != 0
            if let first = items.first, isTask(first) {
                return MarkdownUI.TaskList(of: items, tight: tight) { item in
                    MarkdownUI.TaskListItem(isCompleted: cmark_gfm_extensions_get_tasklist_item_checked(item)) { content(item) }
                }._markdownContent
            }
            if cmark_node_get_list_type(node) == CMARK_ORDERED_LIST {
                return MarkdownUI.NumberedList(of: items, tight: tight, start: Int(cmark_node_get_list_start(node))) { item in MarkdownUI.ListItem { content(item) } }._markdownContent
            }
            return MarkdownUI.BulletedList(of: items, tight: tight) { item in MarkdownUI.ListItem { content(item) } }._markdownContent
        }
        guard let r = cmark_render_commonmark(node, CMARK_OPT_DEFAULT, 0) else { return .init("") }
        defer { free(r) }; return .init(String(cString: r))
    }

    private static func children(_ n: Node) -> [Node] {
        var out: [Node] = [], cur = cmark_node_first_child(n); while let c = cur { out.append(c); cur = cmark_node_next(c) }; return out
    }
    private static func isTask(_ n: Node) -> Bool { String(cString: cmark_node_get_type_string(n)) == "tasklist" }

    private static func restoreTasks(_ parent: Node, lines: [String]) {
        for item in children(parent) {
            restoreTasks(item, lines: lines)
            guard cmark_node_get_type(item) == CMARK_NODE_ITEM, !isTask(item),
                  let p = cmark_node_first_child(item), cmark_node_get_type(p) == CMARK_NODE_PARAGRAPH,
                  let t = cmark_node_first_child(p), cmark_node_get_type(t) == CMARK_NODE_TEXT,
                  let raw = cmark_node_get_literal(t) else { continue }
            let lit = String(cString: raw)
            guard ["[ ] ", "[x] ", "[X] "].contains(where: lit.hasPrefix) else { continue }
            let line = Int(cmark_node_get_start_line(t)) - 1, col = Int(cmark_node_get_start_column(t)) - 1
            guard lines.indices.contains(line), col >= 0,
                  String(decoding: lines[line].utf8.dropFirst(col).prefix(4), as: UTF8.self) == String(lit.prefix(4)),
                  let ext = cmark_find_syntax_extension("tasklist"), let task = cmark_node_new_with_ext(CMARK_NODE_ITEM, ext) else { continue }
            cmark_gfm_extensions_set_tasklist_item_checked(task, !lit.hasPrefix("[ ]"))
            cmark_node_set_literal(t, String(lit.dropFirst(4)))
            cmark_node_insert_before(item, task)
            for c in children(item) { cmark_node_unlink(c); cmark_node_append_child(task, c) }
            cmark_node_unlink(item); cmark_node_free(item)
        }
    }

    private static func splitMixedLists(_ parent: Node) {
        for node in children(parent) {
            splitMixedLists(node)
            guard cmark_node_get_type(node) == CMARK_NODE_LIST else { continue }
            let items = children(node); guard let first = items.first, items.contains(where: { isTask($0) != isTask(first) }) else { continue }
            let kind = cmark_node_get_list_type(node), start = cmark_node_get_list_start(node)
            let tight = cmark_node_get_list_tight(node), delim = cmark_node_get_list_delim(node)
            var prev = node, group: Node?, taskKind = isTask(first)
            for (idx, item) in items.enumerated() {
                if group == nil || isTask(item) != taskKind {
                    guard let list = cmark_node_new(CMARK_NODE_LIST) else { continue }
                    cmark_node_set_list_type(list, kind); cmark_node_set_list_start(list, start + Int32(idx))
                    cmark_node_set_list_tight(list, tight); cmark_node_set_list_delim(list, delim)
                    cmark_node_insert_after(prev, list); prev = list; group = list; taskKind = isTask(item)
                }
                if let group { cmark_node_unlink(item); cmark_node_append_child(group, item) }
            }
            cmark_node_unlink(node); cmark_node_free(node)
        }
    }
}

struct MarkdownContent: View, @MainActor Equatable {
    let content: MarkdownUI.MarkdownContent, fontSize: CGFloat
    var body: some View {
        Markdown(content).markdownTheme(Self.theme).markdownTextStyle { FontSize(fontSize); ForegroundColor(DiggerTheme.ink) }
            .markdownSoftBreakMode(.lineBreak).markdownImageProvider(NoFetchImg()).markdownInlineImageProvider(NoFetchInlineImg())
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let theme = makeTheme()
    private static func heading(_ cfg: BlockConfiguration, _ scale: CGFloat) -> some View {
        cfg.label.markdownTextStyle { FontWeight(.semibold); FontSize(.em(scale)) }.markdownMargin(top: 8, bottom: 6)
    }
    private static func makeTheme() -> Theme {
        Theme.basic
            .link { ForegroundColor(DiggerTheme.accent) }
            .code { FontFamilyVariant(.monospaced); FontSize(.em(0.94)); BackgroundColor(DiggerTheme.canvas) }
            .heading1 { heading($0, 1.3) }.heading2 { heading($0, 1.2) }.heading3 { heading($0, 1.1) }
            .heading4 { heading($0, 1) }.heading5 { heading($0, 1) }.heading6 { heading($0, 1) }
            .paragraph { $0.label.fixedSize(horizontal: false, vertical: true).relativeLineSpacing(.em(0.2)).markdownMargin(top: 0, bottom: 8) }
            .listItem { $0.label.markdownMargin(top: 2, bottom: 2) }
            .blockquote { cfg in
                HStack(spacing: 8) { RoundedRectangle(cornerRadius: 2).fill(DiggerTheme.accent).frame(width: 3); cfg.label.markdownTextStyle { ForegroundColor(DiggerTheme.muted) } }
                    .fixedSize(horizontal: false, vertical: true).markdownMargin(top: 0, bottom: 8)
            }
            .codeBlock { PopupCodeBlock(configuration: $0).markdownMargin(top: 0, bottom: 8) }
            .table { cfg in
                ScrollView(.horizontal) {
                    cfg.label.fixedSize(horizontal: false, vertical: true)
                        .markdownTableBorderStyle(.init(color: DiggerTheme.line))
                        .markdownTableBackgroundStyle(.alternatingRows(DiggerTheme.paper, DiggerTheme.canvas))
                        .background(PopupScrollStyle())
                }.markdownMargin(top: 0, bottom: 8)
            }
            .tableCell { cfg in cfg.label.markdownTextStyle { if cfg.row == 0 { FontWeight(.semibold) } }.fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8).padding(.vertical, 5) }
            .thematicBreak { Rectangle().fill(DiggerTheme.line).frame(height: 1).markdownMargin(top: 8, bottom: 8) }
    }
}

private struct PopupCodeBlock: View {
    let configuration: CodeBlockConfiguration
    @State private var wrapsLines = true
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if let lang = configuration.language, !lang.isEmpty { Text(lang) }
                Spacer(minLength: 8)
                Button { wrapsLines.toggle() } label: {
                    Image(systemName: wrapsLines ? "arrow.left.and.right" : "arrow.turn.down.left")
                        .frame(width: 20, height: 16).contentShape(Rectangle())
                }.buttonStyle(.plain).help(wrapsLines ? L("Original line width", "原始行宽", "元の行幅") : L("Wrap lines", "自动换行", "折り返す"))
            }.font(.system(size: 10)).foregroundStyle(DiggerTheme.muted).padding(.horizontal, 8).padding(.top, 6)
            if wrapsLines {
                code.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(8)
            } else {
                ScrollView(.horizontal) { code.fixedSize(horizontal: true, vertical: true).padding(8).background(PopupScrollStyle()) }
            }
        }.background(DiggerTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
    }
    private var code: some View { configuration.label.markdownTextStyle { FontFamilyVariant(.monospaced); FontSize(.em(0.94)); BackgroundColor(nil) } }
}

struct StreamingMarkdownContent: View {
    let blocks: [PopupMarkdown.Block], fontSize: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { ForEach(blocks) { MarkdownContent(content: $0.content, fontSize: fontSize).equatable() } }
            .frame(maxWidth: .infinity, alignment: .leading).transaction { $0.animation = nil }
    }
}

private struct NoFetchImg: ImageProvider {
    func makeImage(url: URL?) -> some View { Label(L("Image", "图片", "画像"), systemImage: "photo").font(.system(size: 12)).foregroundStyle(DiggerTheme.muted).help(url?.absoluteString ?? "") }
}
private struct NoFetchInlineImg: InlineImageProvider {
    func image(with url: URL, label: String) async throws -> Image { Image(systemName: "photo") }
}
