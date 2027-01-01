import Foundation
import SwiftUI
import UIKit

private extension View {
    @ViewBuilder func selectableOutsideDot(_ dot: Bool) -> some View {
        if dot { self } else { self.textSelection(.enabled) }
    }
}

/// Keep the most recent parsed prefix visible while the next one is prepared.
struct RichText: View {
    let text: String
    var streaming = false
    var fillWidth = true
    var dotCards = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var reply: ParsedReply?
    @State private var showingFullText = false
    @ScaledMetric(relativeTo: .body) private var indent: CGFloat = 14

    @ViewBuilder var body: some View {
        if text.utf8.count > 65536 {
            // A very long log can generate thousands of views. Bound the
            // inline layout and keep the full selectable text available.
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: String(text.prefix(1800))).lineLimit(24).selectableOutsideDot(dotCards)
                Button("查看全文", systemImage: "doc.text") { showingFullText = true }
                    .buttonStyle(.glass)
            }
            .sheet(isPresented: $showingFullText) {
                NavigationStack {
                    SelectableReply(text: text)
                        .padding(.horizontal, 14)
                        .navigationTitle("完整回复")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("完成") { showingFullText = false } }
                }
            }
        } else if streaming && text.utf8.count > 8192 {
            Text(verbatim: text).selectableOutsideDot(dotCards).lineSpacing(3)
        } else {
            formatted
        }
    }

    private var formatted: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let reply, text.hasPrefix(reply.source) {
                if dotCards {
                    let groups = reply.cards
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(groups.indices, id: \.self) { index in
                            let group = groups[index]
                            card(table: group.isTable) { blocks(group.blocks) }
                        }
                    }
                } else { blocks(reply.blocks) }
            } else if dotCards {
                card(table: false) { Text(verbatim: text) }
            } else { Text(verbatim: text) }
        }
        .font(.body)
        .lineSpacing(3)
        .selectableOutsideDot(dotCards)
        .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
        .task(id: text) {
            guard reply?.source != text else { return }
            if let result = await ReplyCache.shared.parse(text,cacheResult: !streaming), !Task.isCancelled {
                reply = result
            }
        }
    }

    private func blocks(_ values: [ReplyBlock]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(values.indices, id: \.self) { index in
                content(values[index])
                    .padding(.top, index == 0 ? 0 : values[index].spacing(after: values[index - 1]))
            }
        }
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
    struct Card: Sendable {
        let isTable: Bool
        var blocks: [ReplyBlock]
    }
    var cards: [Card] {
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
        return groups
    }

    init(source: String, blocks: [ReplyBlock]) {
        self.source = source
        self.blocks = blocks
    }
}

private actor ReplyCache {
    static let shared = ReplyCache()
    private let cache = NSCache<NSString, ParsedReply>()

    private init() {
        cache.countLimit = 96
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    func parse(_ source: String,cacheResult:Bool) -> ParsedReply? {
        guard !Task.isCancelled else { return nil }
        let key = source as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let blocks = ReplyMarkdown.parse(source)
        guard !Task.isCancelled else { return nil }
        let reply = ParsedReply(source: source, blocks: blocks)
        if cacheResult { cache.setObject(reply, forKey: key, cost: source.utf8.count * 5 + blocks.count * 256) }
        return reply
    }
}

// MARK: - Block parsing

private struct ReplySnippet: Sendable {
    let source: String
    let language: String
    let highlighted: AttributedString

    init(source: String, language: String) {
        self.source = source
        self.language = language
        let pattern = #"(//[^\n]*|#[^\n]*|/\*[\s\S]*?\*/)|("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*')|(\b(?:import|class|struct|func|let|var|return|if|else|for|in|while|async|await|try|throw|case|switch|enum|private|public|guard|def|from|as|const|function|export|new|type|interface|do|catch|break|continue|self|this|true|false|null|nil)\b)|(\b\d+(?:\.\d+)?\b)"#
        guard source.utf8.count <= 65536, let regex = try? NSRegularExpression(pattern: pattern) else {
            highlighted = AttributedString(source)
            return
        }
        let colors: [Color] = [.secondary, .indigo, .purple, .blue]
        var result = AttributedString()
        var cursor = source.startIndex
        for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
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
    static func inline(_ value: String) -> String {
        guard value.contains("$") || value.contains("\\("),
              let regex = try? NSRegularExpression(pattern: #"`[^`\n]*`|\\\(([^\n]+?)\\\)|(?<!\\)\$([^\s$\n][^$\n]*?)\$"#) else { return value }
        var output = ""
        var cursor = value.startIndex
        for match in regex.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
            guard let range = Range(match.range, in: value),
                  let inner = Range(match.range(at: 1), in: value) ?? Range(match.range(at: 2), in: value) else { continue }
            output += String(value[cursor..<range.lowerBound]) + render(String(value[inner]))
            cursor = range.upperBound
        }
        return output + String(value[cursor...])
    }

    static func render(_ value: String) -> String {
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

    static func parse(_ source: String) -> [ReplyBlock] {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard lines.count <= 600 else { return [.paragraph(AttributedString(source))] }
        var blocks: [ReplyBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(inline(paragraph.joined(separator: "\n"))))
            paragraph.removeAll(keepingCapacity: true)
        }

        while index < lines.count {
            guard !Task.isCancelled else { return [] }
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
                blocks.append(.quote(inline(quote.joined(separator: "\n"))))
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
                blocks.append(.item(min(3, padding / 2), marker, inline(item.joined(separator: "\n"))))
            } else if line.contains("|"), index < lines.count,
                      let columns = tableColumns(lines[index]) {
                let header = cells(line)
                guard header.count == columns.count else {
                    paragraph.append(original)
                    continue
                }
                flush()
                index += 1
                var rows = [header.map(inline)]
                while index < lines.count, lines[index].contains("|"), !Task.isCancelled {
                    guard rows.count * columns.count < 512 else { return [.paragraph(AttributedString(source))] }
                    var row = cells(lines[index])
                    guard !row.isEmpty, row.count <= columns.count else { break }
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
        return blocks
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
        guard !source.isEmpty else { return AttributedString() }
        let formatted = ReplyMath.inline(source)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var value = try? AttributedString(markdown: formatted, options: options) else {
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
