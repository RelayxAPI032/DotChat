import Foundation
import SwiftUI
import UIKit

private extension View {
    @ViewBuilder func selectableWhenSettled(_ enabled: Bool) -> some View {
        if enabled { self.textSelection(.enabled) } else { self }
    }
}

/// Keep the same inline budget while receiving, reopening and finishing a turn.
/// A short list of many lines can be as tall as a long paragraph.
struct LongMessagePreview: View {
    let text: String

    fileprivate static func isLong(_ text: String) -> Bool {
        let bytes = text.utf8.count
        guard bytes >= 48 else { return false }
        guard bytes <= 6144 else { return true }
        var characters = 0, breaks = 0
        for character in text {
            characters += 1
            if character.isNewline { breaks += 1 }
            if characters > 2048 || breaks >= 48 { return true }
        }
        return false
    }

    var body: some View {
        if Self.isLong(text) {
            MessageExcerpt(text: text, markdown: false, streaming: false)
        } else {
            Text(verbatim: text)
        }
    }
}

private struct MessageExcerpt: View {
    let text: String
    let markdown: Bool
    let streaming: Bool
    var selectable = false
    @State private var opened: Snapshot?

    // Hold the reader still while the live message keeps growing underneath.
    private struct Snapshot: Identifiable {
        let id = UUID()
        let text: String
        let streaming: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: String(text.prefix(480))).lineLimit(16)
                .selectableWhenSettled(selectable && !streaming)
            // Cut dense logs from the beginning of the tail, even when the
            // text system truncates a multiline paragraph at its last line.
            let tail = text.suffix(192).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .suffix(8).joined(separator: "\n")
            Text(verbatim: "…" + tail)
                .lineLimit(10).truncationMode(.head)
                .selectableWhenSettled(selectable && !streaming)
            Button {
                opened = Snapshot(text: text, streaming: streaming)
            } label: {
                Label("查看全文", systemImage: "doc.text")
                    .font(.callout.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .sheet(item: $opened) { snapshot in
            MessageReader(text: snapshot.text, markdown: markdown, streaming: snapshot.streaming)
        }
    }
}

private struct MessageReader: View {
    let text: String
    let markdown: Bool
    let streaming: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var source = false
    @State private var blocks: [ReplyBlock]?
    private var canFormat: Bool { markdown && text.utf8.count <= 65536 }

    var body: some View {
        NavigationStack {
            Group {
                if !canFormat || source || blocks?.isEmpty == true {
                    SelectableReply(text: text)
                } else if let blocks {
                    ScrollView {
                        ReplyBlocks(values: blocks, lazyLayout: true)
                            .padding(.vertical)
                            .textSelection(.enabled)
                            .lineSpacing(3)
                    }
                } else {
                    ProgressView("正在排版")
                }
            }
            .padding(.horizontal, 14)
            .navigationTitle(streaming ? "打开时的回复" : "完整消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if canFormat && blocks?.isEmpty != true {
                        Button(source ? "排版" : "原文") { source.toggle() }
                    }
                    TranscriptCopy(text: text, label: "复制全文")
                }
            }
            .task {
                guard canFormat, blocks == nil else { return }
                let result = await ReplyMarkdown.document(text)
                if !Task.isCancelled { blocks = result }
            }
        }
    }
}

struct RichText: View {
    let text: String
    var streaming = false
    var fillWidth = true
    var dotCards = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var reply: ParsedReply?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if LongMessagePreview.isLong(text) {
                bubble { MessageExcerpt(text: text, markdown: true, streaming: streaming, selectable: !dotCards) }
            } else if streaming {
                // A presentation tick must never parse Markdown, highlight code
                // or lay out a table. Keep the newest lines visible as it grows.
                bubble { Text(verbatim: text).lineLimit(36).truncationMode(.head) }
            } else {
                formatted.selectableWhenSettled(!dotCards)
            }
        }
        .font(.body)
        .lineSpacing(3)
        .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
    }

    @ViewBuilder private var formatted: some View {
        // A warm row should have its final height on the very first layout.
        let ready = reply?.source == text ? reply : ReplyCache.shared.lookup(text)
        if let ready {
            if ready.blocks.isEmpty {
                bubble { Text(verbatim: text) }
            } else if dotCards {
                let groups = ready.cards
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(groups.indices, id: \.self) { index in
                        let group = groups[index]
                        card(table: group.isTable) { ReplyBlocks(values: group.blocks) }
                    }
                }
            } else { ReplyBlocks(values: ready.blocks) }
        } else {
            bubble { Text(verbatim: text) }
                .task(id: text) {
                    if let result = await ReplyCache.shared.parse(text), !Task.isCancelled {
                        reply = result
                    }
                }
        }
    }

    @ViewBuilder private func bubble<Content: View>(@ViewBuilder body: () -> Content) -> some View {
        if dotCards { card(table: false, body: body) }
        else { body() }
    }

    private func card<Content: View>(table: Bool, @ViewBuilder body: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return body().fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: table ? .infinity : nil, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(Color(uiColor: table ? .systemBackground : .secondarySystemBackground), in: shape)
            .overlay { if table { shape.strokeBorder(Color.primary.opacity(0.10)) } }
            .padding(.trailing, table || typeSize.isAccessibilitySize ? 0 : 44)
    }
}

private struct ReplyBlocks: View {
    let values: [ReplyBlock]
    var lazyLayout = false
    @ScaledMetric(relativeTo: .body) private var indent: CGFloat = 14

    var body: some View {
        if lazyLayout { LazyVStack(alignment: .leading, spacing: 0) { rows } }
        else { VStack(alignment: .leading, spacing: 0) { rows } }
    }

    private var rows: some View {
        ForEach(values.indices, id: \.self) { index in
            content(values[index])
                .padding(.top, index == 0 ? 0 : values[index].spacing(after: values[index - 1]))
        }
    }

    @ViewBuilder private func content(_ block: ReplyBlock) -> some View {
        switch block {
        case .paragraph(let value):
            Text(value)
        case .heading(let depth, let title):
            Text(title)
                .font(depth == 1 ? .title2.bold() : depth == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case .item(let depth, let marker, let value):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: marker).monospacedDigit()
                Text(value)
            }
            .padding(.leading, CGFloat(depth) * indent)
            .accessibilityElement(children: .combine)
        case .quote(let value):
            Text(value)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Capsule().fill(.secondary).frame(width: 3)
                }
        case .rule:
            Divider()
        case .code(let snippet):
            ReplyCodeView(snippet: snippet)
        case .table(let table):
            ReplyTableView(table: table)
        case .equation(let value):
            ScrollView(.horizontal) {
                Text(verbatim: value)
                    .font(.system(.title3, design: .serif))
                    .fixedSize()
                    .padding(.vertical, 4)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }
}

private struct ReplyCodeView: View {
    let snippet: ReplySnippet
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var size
    @State private var copied: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: snippet.language.isEmpty ? "代码" : snippet.language)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button {
                    UIPasteboard.general.string = snippet.source
                    copied = UUID()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copied == nil ? "doc.on.doc" : "checkmark")
                        if !size.isAccessibilitySize {
                            Text(copied == nil ? "复制" : "已复制")
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressFeedback())
                .sensoryFeedback(.success,trigger:copied) { _, new in new != nil }
                .accessibilityLabel(copied == nil ? "复制代码" : "代码已复制")
                .layoutPriority(1)
                .task(id: copied) {
                    guard copied != nil else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { copied = nil }
                }
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 14)
            Divider()
            ScrollView(.horizontal) {
                Group {
                    if contrast == .increased {
                        Text(verbatim: snippet.source)
                    } else {
                        Text(snippet.highlighted)
                    }
                }
                .font(.system(.subheadline, design: .monospaced))
                .fixedSize()
                .padding(14)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

private struct ReplyTableView: View {
    let table: ReplyTable
    @ScaledMetric(relativeTo: .callout) private var cellLimit: CGFloat = 225

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
                ForEach(table.rows.indices, id: \.self) { row in
                    GridRow(alignment: .top) {
                        ForEach(table.columns.indices, id: \.self) { column in
                            let alignment = table.columns[column]
                            Text(table.rows[row][column])
                                .font(row == 0 ? .callout.weight(.semibold) : .callout)
                                .multilineTextAlignment(alignment.text)
                                .frame(maxWidth: cellLimit, alignment: alignment.frame)
                                .fixedSize(horizontal: false, vertical: true)
                                .gridColumnAlignment(alignment.horizontal)
                                .accessibilityAddTraits(row == 0 ? .isHeader : [])
                        }
                    }
                    if row + 1 < table.rows.count {
                        Divider().gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .padding(.vertical, 5)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
}

private struct ReplyTable: Sendable {
    enum Column: Sendable {
        case start, middle, end
        var text: TextAlignment { self == .end ? .trailing : self == .middle ? .center : .leading }
        var frame: Alignment { self == .end ? .trailing : self == .middle ? .center : .leading }
        var horizontal: HorizontalAlignment { self == .end ? .trailing : self == .middle ? .center : .leading }
    }

    let columns: [Column]
    let rows: [[AttributedString]]
}

private enum ReplyBlock: Sendable {
    case paragraph(AttributedString)
    case heading(Int, AttributedString)
    case item(Int, String, AttributedString)
    case quote(AttributedString)
    case rule
    case code(ReplySnippet)
    case table(ReplyTable)
    case equation(String)

    func spacing(after previous: ReplyBlock) -> CGFloat {
        if case .heading = self { return 20 }
        if case .heading = previous { return 8 }
        if case .item = self, case .item = previous { return 3 }
        return 13
    }
}

private final class ParsedReply: Sendable {
    let source: String
    let blocks: [ReplyBlock]
    let cards: [Card]
    struct Card: Sendable {
        let isTable: Bool
        var blocks: [ReplyBlock]
    }

    init(source: String, blocks: [ReplyBlock]) {
        self.source = source
        self.blocks = blocks
        var groups: [Card] = []
        for block in blocks {
            if case .table = block {
                groups.append(Card(isTable: true, blocks: [block]))
            } else if groups.last?.isTable == false {
                groups[groups.count - 1].blocks.append(block)
            } else {
                groups.append(Card(isTable: false, blocks: [block]))
            }
        }
        cards = groups
    }
}

@MainActor private final class ReplyCache {
    static let shared = ReplyCache()
    private let cache = NSCache<NSString, ParsedReply>()
    private let parser = Parser()

    private init() {
        cache.countLimit = 96
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    func lookup(_ source: String) -> ParsedReply? {
        cache.object(forKey: source as NSString)
    }

    func parse(_ source: String) async -> ParsedReply? {
        if let hit = lookup(source) { return hit }
        guard let reply = await parser.parse(source), !Task.isCancelled else { return nil }
        cache.setObject(reply, forKey: source as NSString, cost: source.utf8.count * 5 + reply.blocks.count * 256)
        return reply
    }

    private actor Parser {
        func parse(_ source: String) -> ParsedReply? {
            guard !Task.isCancelled else { return nil }
            let blocks = ReplyMarkdown.parse(source)
            guard !Task.isCancelled else { return nil }
            return ParsedReply(source: source, blocks: blocks)
        }
    }
}

// MARK: - Block parsing

private struct ReplySnippet: Sendable {
    let source: String
    let language: String
    let highlighted: AttributedString
    private static let syntax = try? NSRegularExpression(pattern: #"(//[^\n]*|#[^\n]*|/\*[\s\S]*?\*/)|("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*')|(\b(?:import|class|struct|func|let|var|return|if|else|for|in|while|async|await|try|throw|case|switch|enum|private|public|guard|def|from|as|const|function|export|new|type|interface|do|catch|break|continue|self|this|true|false|null|nil)\b)|(\b\d+(?:\.\d+)?\b)"#)

    init(source: String, language: String) {
        self.source = source
        self.language = language
        guard source.utf8.count <= 4096, let regex = Self.syntax else {
            highlighted = AttributedString(source)
            return
        }
        let matches = regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
        guard matches.count <= 192, !Task.isCancelled else {
            highlighted = AttributedString(source)
            return
        }
        let colors: [Color] = [.secondary, .indigo, .purple, .blue]
        var result = AttributedString()
        var cursor = source.startIndex
        for match in matches {
            guard let range = Range(match.range, in: source),
                  let group = (1...4).first(where: { match.range(at: $0).location != NSNotFound }) else { continue }
            result.append(AttributedString(String(source[cursor..<range.lowerBound])))
            var token = AttributedString(String(source[range]))
            token.foregroundColor = colors[group - 1]
            result.append(token)
            cursor = range.upperBound
        }
        result.append(AttributedString(String(source[cursor...])))
        highlighted = result
    }
}

private enum ReplyMath {
    private static let math = try? NSRegularExpression(pattern: #"`[^`\n]*`|\\\(([^\n]+?)\\\)|(?<!\\)\$([^\s$\n][^$\n]*?)\$"#)

    static func inline(_ value: String) -> String {
        guard value.contains("$") || value.contains("\\("), let regex = math else { return value }
        let matches = regex.matches(in: value, range: NSRange(value.startIndex..., in: value))
        guard matches.count <= 32 else { return value }
        var output = ""
        var cursor = value.startIndex
        for match in matches {
            guard !Task.isCancelled else { return value }
            guard let range = Range(match.range, in: value),
                  let inner = Range(match.range(at: 1), in: value) ?? Range(match.range(at: 2), in: value) else { continue }
            output += String(value[cursor..<range.lowerBound]) + render(String(value[inner]))
            cursor = range.upperBound
        }
        return output + String(value[cursor...])
    }

    static func render(_ value: String) -> String {
        guard value.contains("\\") || value.contains("^") else { return value }
        var output = value
        let symbols = ["\\pi": "π", "\\alpha": "α", "\\beta": "β", "\\theta": "θ", "\\Delta": "Δ",
                       "\\infty": "∞", "\\sum": "∑", "\\int": "∫", "\\sqrt": "√", "\\times": "×",
                       "\\cdot": "·", "\\pm": "±", "\\leq": "≤", "\\geq": "≥", "\\neq": "≠",
                       "\\approx": "≈", "\\to": "→", "\\rightarrow": "→"]
        for (key, symbol) in symbols {
            output = output.replacingOccurrences(of: NSRegularExpression.escapedPattern(for: key) + #"(?![a-zA-Z])"#,
                                                 with: symbol, options: .regularExpression)
        }
        for (number, symbol) in "⁰¹²³⁴⁵⁶⁷⁸⁹".enumerated() {
            output = output.replacingOccurrences(of: "\\^\\{?\(number)\\}?(?![0-9])", with: String(symbol), options: .regularExpression)
        }
        return output.replacingOccurrences(of: #"\\frac\{([^{}]+)\}\{([^{}]+)\}"#, with: "($1)⁄($2)", options: .regularExpression)
    }
}

private enum ReplyMarkdown {
    private static let tick: Character = "`"

    // Long documents never queue ahead of short chat rows in ReplyCache.
    @concurrent static func document(_ text: String) async -> [ReplyBlock] {
        parse(text)
    }

    // Empty means to display the original text. The reader is lazy across
    // blocks, but a single Text, code block or Grid still lays out eagerly.
    static func parse(_ source: String) -> [ReplyBlock] {
        guard !Task.isCancelled else { return [] }
        let parts = source.split(maxSplits: 600, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard parts.count <= 600, parts.allSatisfy({ $0.utf8.count <= 6144 }) else { return [] }
        let lines = parts.map(String.init)
        var blocks: [ReplyBlock] = []
        var paragraph: [String] = []
        var index = 0
        var cellsRemaining = 128
        var oversized = false

        func inlineLines(_ lines: [String]) -> AttributedString {
            let content = lines.joined(separator: "\n")
            guard lines.count <= 96, content.utf8.count <= 8192 else {
                oversized = true
                return AttributedString()
            }
            return inline(content)
        }

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(inlineLines(paragraph)))
            paragraph.removeAll(keepingCapacity: true)
        }

        while index < lines.count {
            guard !Task.isCancelled, !oversized else { return [] }
            let original = lines[index]
            let line = original.trimmingCharacters(in: .whitespaces)
            index += 1
            if line.isEmpty {
                flush()
            } else if let marker = line.first, marker == tick || marker == "~",
                      line.prefix(while: { $0 == marker }).count >= 3 {
                flush()
                let width = line.prefix(while: { $0 == marker }).count
                let info = line.dropFirst(width).split(whereSeparator: \.isWhitespace).first
                let start = index
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.prefix(while: { $0 == marker }).count >= width,
                       candidate.allSatisfy({ $0 == marker }) { break }
                    index += 1
                }
                let code = lines[start..<index].joined(separator: "\n")
                guard index - start <= 120, code.utf8.count <= 8192 else { return [] }
                blocks.append(.code(ReplySnippet(source: code, language: String(info ?? ""))))
                if index < lines.count { index += 1 }
            } else if let heading = heading(line) {
                flush()
                blocks.append(heading)
            } else if isRule(line) {
                flush()
                blocks.append(.rule)
            } else if line.hasPrefix(">") {
                flush()
                var quote = [String(line.dropFirst()).trimmingCharacters(in: .whitespaces)]
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix(">") else { break }
                    quote.append(String(next.dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(inlineLines(quote)))
            } else if let (marker, content) = listItem(line) {
                flush()
                let padding = original.prefix(while: \.isWhitespace).count
                var item = [content]
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard lines[index].prefix(while: \.isWhitespace).count > padding,
                          !next.isEmpty, listItem(next) == nil, !next.hasPrefix("```"),
                          !next.hasPrefix("~~~"), !next.hasPrefix(">"), !next.contains("|"),
                          !next.hasPrefix("$$"), !next.hasPrefix("\\[") else { break }
                    item.append(next)
                    index += 1
                }
                blocks.append(.item(min(3, padding / 2), marker, inlineLines(item)))
            } else if line.contains("|"), index < lines.count,
                      let columns = tableColumns(lines[index]) {
                let header = cells(line)
                guard header.count == columns.count else {
                    paragraph.append(original)
                    continue
                }
                flush()
                index += 1
                cellsRemaining -= columns.count
                guard cellsRemaining >= 0 else { return [] }
                var tableBytes = line.utf8.count
                var rows = [header.map(inline)]
                while index < lines.count, lines[index].contains("|"), !Task.isCancelled {
                    var row = cells(lines[index])
                    guard !row.isEmpty, row.count <= columns.count else { break }
                    cellsRemaining -= columns.count
                    tableBytes += lines[index].utf8.count
                    guard cellsRemaining >= 0, tableBytes <= 12288 else { return [] }
                    row.append(contentsOf: repeatElement("", count: columns.count - row.count))
                    rows.append(row.map(inline))
                    index += 1
                }
                blocks.append(.table(ReplyTable(columns: columns, rows: rows)))
            } else if line.hasPrefix("$$") || line.hasPrefix("\\[") {
                let end = line.hasPrefix("$$") ? "$$" : "\\]"
                var formula = String(line.dropFirst(2))
                if line.count == 2 {
                    while index < lines.count {
                        let next = lines[index].trimmingCharacters(in: .whitespaces)
                        if next.isEmpty { break }
                        formula += (formula.isEmpty ? "" : "\n") + next
                        guard formula.utf8.count <= 6144 else { return [] }
                        index += 1
                        if next.hasSuffix(end) { break }
                    }
                }
                flush()
                if formula.hasSuffix(end) {
                    blocks.append(.equation(ReplyMath.render(String(formula.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines))))
                } else {
                    blocks.append(.paragraph(AttributedString(String(line.prefix(2)) + formula)))
                }
            } else {
                paragraph.append(original)
            }
        }
        flush()
        return oversized || Task.isCancelled ? [] : blocks
    }

    private static func heading(_ value: String) -> ReplyBlock? {
        let marks = value.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(marks), value.dropFirst(marks).first?.isWhitespace == true else { return nil }
        return .heading(marks, inline(String(value.dropFirst(marks)).trimmingCharacters(in: .whitespaces)))
    }

    private static func isRule(_ value: String) -> Bool {
        guard let first = value.first, "-_*".contains(first) else { return false }
        let marks = value.filter { !$0.isWhitespace }
        return marks.count >= 3 && marks.allSatisfy { $0 == first }
    }

    private static func listItem(_ line: String) -> (String, String)? {
        guard let first = line.first else { return nil }
        let marker: String
        let rest: Substring
        if "-+*".contains(first) {
            marker = "•"
            rest = line.dropFirst()
        } else {
            let number = line.prefix(while: \.isNumber)
            guard (1...9).contains(number.count), let stop = line.dropFirst(number.count).first,
                  stop == "." || stop == ")" else { return nil }
            marker = String(number) + String(stop)
            rest = line.dropFirst(number.count + 1)
        }
        guard rest.first?.isWhitespace == true else { return nil }
        let value = String(rest.drop(while: \.isWhitespace))
        if value.hasPrefix("[ ] ") { return ("☐", String(value.dropFirst(4))) }
        if value.hasPrefix("[x] ") || value.hasPrefix("[X] ") { return ("☑", String(value.dropFirst(4))) }
        return (marker, value)
    }

    private static func tableColumns(_ line: String) -> [ReplyTable.Column]? {
        guard line.contains("|"), line.contains("-") else { return nil }
        let parts = cells(line)
        guard (1...32).contains(parts.count) else { return nil }
        var result: [ReplyTable.Column] = []
        for part in parts {
            let left = part.hasPrefix(":")
            let right = part.hasSuffix(":")
            let dashes = part.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(right ? (left ? .middle : .end) : .start)
        }
        return result
    }

    private static func cells(_ line: String) -> [String] {
        let value = line.trimmingCharacters(in: .whitespaces)
        var parts: [String] = []
        var cell = ""
        var escaped = false
        var inCode = false
        for character in value {
            if escaped {
                if character != "|" { cell.append("\\") }
                cell.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" && !inCode {
                parts.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                if character == tick { inCode.toggle() }
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        if !cell.isEmpty || !value.hasSuffix("|") { parts.append(cell.trimmingCharacters(in: .whitespaces)) }
        if value.hasPrefix("|"), !parts.isEmpty { parts.removeFirst() }
        return parts
    }

    private static func inline(_ source: String) -> AttributedString {
        guard !source.isEmpty, !Task.isCancelled else { return AttributedString() }
        let formatted = ReplyMath.inline(source)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var value = try? AttributedString(markdown: formatted, options: options),
              value.runs.count <= 256 else {
            return AttributedString(source)
        }
        for run in value.runs {
            if let url = run.link, !["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                value[run.range].link = nil
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                value[run.range].font = .system(.callout, design: .monospaced)
                value[run.range].backgroundColor = Color(uiColor: .secondarySystemBackground)
            }
        }
        return value
    }
}
