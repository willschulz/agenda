import Foundation
import SwiftUI

// A todo's brief: short markdown the Mac pins atop the todo dialog, saying
// what to open and what to decide. The phone shows it read-only. Agents and
// pasted text write it, so the same safety rules as the Mac apply: raw HTML
// never renders (its text stays, script/style bodies go), links work only
// for http(s) and mailto (file: paths can't open on iOS, so they show as
// plain text), and images become links so nothing loads from the network.

struct AgendaBriefLink: Hashable {
    let label: String
    let url: URL
}

struct AgendaBriefListItem: Hashable {
    /// "•", "1.", or a task box ("☐"/"☑").
    let marker: String
    /// Nesting depth, 0 for top-level items.
    let depth: Int
    let text: AttributedString
}

enum AgendaBriefBlock: Hashable {
    case paragraph(AttributedString)
    case heading(AttributedString)
    case quote(AttributedString)
    case code(String)
    case rule
    case list([AgendaBriefListItem])
    /// List items that are a single link, shown as a row of buttons.
    case buttons([AgendaBriefLink])
}

enum AgendaBriefMarkdown {
    /// The URL a brief link may open, or nil when it must show as text.
    static func safeURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            return url.host?.isEmpty == false ? url : nil
        case "mailto":
            return url
        default:
            return nil
        }
    }

    static func blocks(_ text: String) -> [AgendaBriefBlock] {
        var blocks: [AgendaBriefBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var listItems: [RawItem] = []
        var code: [String]? = nil
        var fence = ""

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(inline(paragraph.joined(separator: " "))))
            paragraph = []
        }
        func flushQuote() {
            guard !quote.isEmpty else { return }
            blocks.append(.quote(inline(quote.joined(separator: " "))))
            quote = []
        }
        func flushList() {
            guard !listItems.isEmpty else { return }
            blocks.append(contentsOf: listBlocks(listItems))
            listItems = []
        }
        func flushAll() {
            flushParagraph()
            flushQuote()
            flushList()
        }

        let lines = stripScriptAndStyle(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var pendingBlank = false
        for rawLine in lines {
            let line = rawLine.replacingOccurrences(of: "\t", with: "    ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if var open = code {
                if trimmed.hasPrefix(fence) {
                    blocks.append(.code(open.joined(separator: "\n")))
                    code = nil
                } else {
                    open.append(line)
                    code = open
                }
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                pendingBlank = true
                continue
            }
            let blankBefore = pendingBlank
            pendingBlank = false
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushAll()
                fence = String(trimmed.prefix(3))
                code = []
                continue
            }
            if let level = headingLevel(trimmed) {
                flushAll()
                let body = trimmed.dropFirst(level).trimmingCharacters(in: .whitespaces)
                blocks.append(.heading(inline(stripClosingHashes(body))))
                continue
            }
            if isRule(trimmed) {
                flushAll()
                blocks.append(.rule)
                continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                flushList()
                var body = trimmed.dropFirst()
                if body.first == " " { body = body.dropFirst() }
                quote.append(String(body))
                continue
            }
            if let item = listItem(line) {
                flushParagraph()
                flushQuote()
                listItems.append(item)
                continue
            }
            // An indented line right after a list item continues that item;
            // markdown merges lists split only by a blank line, so a blank
            // line ends the item's text but not the list.
            if !listItems.isEmpty, !blankBefore || leadingSpaces(line) >= 2 {
                listItems[listItems.count - 1].text += " " + trimmed
                continue
            }
            flushList()
            flushQuote()
            paragraph.append(trimmed)
        }
        if let open = code { blocks.append(.code(open.joined(separator: "\n"))) }
        flushAll()
        return blocks
    }

    /// Inline markdown (bold, italic, code, strikethrough, links) with the
    /// safety rules applied.
    static func inline(_ source: String) -> AttributedString {
        // An image with no alt text still needs a label for its link.
        let text = source.replacingOccurrences(
            of: #"!\[\s*\]\("#, with: "![image](", options: .regularExpression
        )
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var parsed = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(stripTags(text))
        }
        // Raw HTML tags: drop the tags, keep the text between them.
        var tagRanges: [Range<AttributedString.Index>] = []
        for run in parsed.runs {
            if run.inlinePresentationIntent?.contains(.inlineHTML) == true {
                tagRanges.append(run.range)
            }
        }
        for range in tagRanges.reversed() { parsed.removeSubrange(range) }
        // Images become links (or plain text); links must be safe.
        for run in parsed.runs {
            let image = run.imageURL
            let link = run.link
            guard image != nil || link != nil else { continue }
            parsed[run.range].imageURL = nil
            parsed[run.range].link = safeURL(link ?? image)
        }
        return parsed
    }

    /// The link an item consists of, when the whole item is one safe link.
    static func singleLink(_ text: AttributedString) -> AgendaBriefLink? {
        var found: URL? = nil
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let link = run.link {
                if let found, found != link { return nil }
                found = link
            } else if !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
        }
        guard let url = found else { return nil }
        let label = String(text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? nil : AgendaBriefLink(label: label, url: url)
    }

    // MARK: Lists

    private struct RawItem {
        var marker: String
        var indent: Int
        var text: String
    }

    /// Splits a list into runs: link-only items become button rows, the rest
    /// stay a list, in their original order.
    private static func listBlocks(_ raw: [RawItem]) -> [AgendaBriefBlock] {
        var indents: [Int] = []
        var out: [AgendaBriefBlock] = []
        var items: [AgendaBriefListItem] = []
        var links: [AgendaBriefLink] = []
        for item in raw {
            while let last = indents.last, last > item.indent { indents.removeLast() }
            if indents.last != item.indent { indents.append(item.indent) }
            let depth = indents.count - 1
            let text = inline(item.text)
            if depth == 0, let link = singleLink(text) {
                if !items.isEmpty { out.append(.list(items)); items = [] }
                links.append(link)
            } else {
                if !links.isEmpty { out.append(.buttons(links)); links = [] }
                items.append(AgendaBriefListItem(marker: item.marker, depth: depth, text: text))
            }
        }
        if !items.isEmpty { out.append(.list(items)) }
        if !links.isEmpty { out.append(.buttons(links)) }
        return out
    }

    private static func listItem(_ line: String) -> RawItem? {
        let indent = leadingSpaces(line)
        let body = line.drop(while: { $0 == " " })
        var marker: String
        var rest: Substring
        if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
            marker = "•"
            rest = body.dropFirst(2)
        } else {
            let digits = body.prefix(while: \.isNumber)
            guard !digits.isEmpty, digits.count <= 9 else { return nil }
            let after = body.dropFirst(digits.count)
            guard let punct = after.first, punct == "." || punct == ")",
                  after.dropFirst().first == " " else { return nil }
            marker = "\(Int(digits) ?? 1)."
            rest = after.dropFirst(2)
        }
        rest = rest.drop(while: { $0 == " " })
        if rest.hasPrefix("[ ] ") {
            marker = "☐"
            rest = rest.dropFirst(4)
        } else if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
            marker = "☑"
            rest = rest.dropFirst(4)
        }
        return RawItem(marker: marker, indent: indent, text: String(rest))
    }

    // MARK: Helpers

    private static func leadingSpaces(_ line: String) -> Int {
        line.prefix(while: { $0 == " " }).count
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let after = line.dropFirst(hashes)
        return after.isEmpty || after.first == " " ? hashes : nil
    }

    private static func stripClosingHashes(_ text: String) -> String {
        guard let range = text.range(of: #"\s+#+\s*$"#, options: .regularExpression) else {
            return text
        }
        return String(text[..<range.lowerBound])
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func stripScriptAndStyle(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"<(script|style)\b[\s\S]*?(</\1\s*>|$)"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func stripTags(_ text: String) -> String {
        text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
    }
}

// MARK: - View

struct AgendaTodoBriefView: View {
    let blocks: [AgendaBriefBlock]

    init(markdown: String) {
        blocks = AgendaBriefMarkdown.blocks(markdown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("BRIEF")
                .font(.caption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(AgendaPalette.accent)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .font(.subheadline)
        .foregroundStyle(AgendaPalette.text)
        .tint(AgendaPalette.accent)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("todo-brief")
    }

    @ViewBuilder
    private func blockView(_ block: AgendaBriefBlock) -> some View {
        switch block {
        case .paragraph(let text):
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        case .heading(let text):
            Text(text)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        case .quote(let text):
            Text(text)
                .foregroundStyle(AgendaPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    Rectangle().fill(AgendaPalette.border).frame(width: 2)
                }
        case .code(let text):
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AgendaPalette.hover, in: RoundedRectangle(cornerRadius: 4))
        case .rule:
            Rectangle().fill(AgendaPalette.border).frame(height: 1)
        case .list(let items):
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.marker)
                            .foregroundStyle(AgendaPalette.muted)
                            .monospacedDigit()
                        Text(item.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
        case .buttons(let links):
            AgendaBriefFlow(spacing: 6) {
                ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                    Link(destination: link.url) {
                        Text(link.label)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(AgendaBriefButtonStyle())
                    .accessibilityIdentifier("todo-brief-link")
                }
            }
        }
    }
}

private struct AgendaBriefButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(configuration.isPressed ? AgendaPalette.elevated : AgendaPalette.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                configuration.isPressed ? AgendaPalette.accent : AgendaPalette.elevated,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(AgendaPalette.accent, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Lays children out left to right, wrapping onto new rows.
private struct AgendaBriefFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for (index, size) in row.items {
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var items: [(Int, CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            if size.width > width {
                size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            }
            let needed = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if !current.items.isEmpty, needed > width {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.items.append((index, size))
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}
