import XCTest
@testable import Agenda

final class TodoBriefTests: XCTestCase {
    private func plain(_ text: AttributedString) -> String { String(text.characters) }

    private func links(_ text: AttributedString) -> [URL] {
        text.runs.compactMap(\.link)
    }

    func testOnlyWebAndMailLinksAreKept() {
        XCTAssertNotNil(AgendaBriefMarkdown.safeURL(URL(string: "https://example.com/a")))
        XCTAssertNotNil(AgendaBriefMarkdown.safeURL(URL(string: "HTTP://example.com")))
        XCTAssertNotNil(AgendaBriefMarkdown.safeURL(URL(string: "mailto:someone@example.com")))
        XCTAssertNil(AgendaBriefMarkdown.safeURL(URL(string: "file:///tmp/report.pdf")))
        XCTAssertNil(AgendaBriefMarkdown.safeURL(URL(string: "javascript:alert(1)")))
        XCTAssertNil(AgendaBriefMarkdown.safeURL(URL(string: "/api/todos/1")))
        XCTAssertNil(AgendaBriefMarkdown.safeURL(URL(string: "agenda://todo/1")))
        XCTAssertNil(AgendaBriefMarkdown.safeURL(URL(string: "https:///nohost")))
        XCTAssertNil(AgendaBriefMarkdown.safeURL(nil))
    }

    func testUnsafeLinksKeepTheirLabelAsPlainText() {
        let text = AgendaBriefMarkdown.inline(
            "[a](javascript:alert(1)) [b](file:///tmp/x.pdf) [c](/api/x) [d](https://example.com)"
        )
        XCTAssertEqual(plain(text), "a b c d")
        XCTAssertEqual(links(text), [URL(string: "https://example.com")!])
    }

    func testRawHTMLShowsTextNotTags() {
        let text = AgendaBriefMarkdown.inline("a <b>bold</b> <span class=\"x\">c</span>")
        XCTAssertEqual(plain(text), "a bold c")
        let blocks = AgendaBriefMarkdown.blocks("one <script>alert(1)</script>two <style>p{}</style>three")
        XCTAssertEqual(blocks.count, 1)
        guard case .paragraph(let body) = blocks[0] else { return XCTFail("\(blocks)") }
        XCTAssertEqual(plain(body), "one two three")
    }

    func testImagesBecomeLinksOrText() {
        let safe = AgendaBriefMarkdown.inline("![chart](https://example.com/c.png)")
        XCTAssertEqual(plain(safe), "chart")
        XCTAssertEqual(links(safe), [URL(string: "https://example.com/c.png")!])
        XCTAssertTrue(safe.runs.allSatisfy { $0.imageURL == nil })
        let local = AgendaBriefMarkdown.inline("![](file:///tmp/c.png)")
        XCTAssertEqual(plain(local), "image")
        XCTAssertTrue(links(local).isEmpty)
    }

    func testLinkOnlyListItemsBecomeButtonsInRuns() {
        let blocks = AgendaBriefMarkdown.blocks("""
            Open these:

            - [Draft](https://example.com/draft)
            - [Data](https://example.com/data)
            - Then check the totals
            - [Local](file:///tmp/a.pdf)

            - [Mail](mailto:a@example.com)
            """)
        XCTAssertEqual(blocks.count, 4, "\(blocks)")
        guard case .paragraph(let intro) = blocks[0],
              case .buttons(let first) = blocks[1],
              case .list(let items) = blocks[2],
              case .buttons(let last) = blocks[3] else {
            return XCTFail("\(blocks)")
        }
        XCTAssertEqual(plain(intro), "Open these:")
        XCTAssertEqual(first.map(\.label), ["Draft", "Data"])
        XCTAssertEqual(first.map(\.url.absoluteString), ["https://example.com/draft", "https://example.com/data"])
        // A file: link can't open on iOS, so its item stays text in the list.
        XCTAssertEqual(items.map { plain($0.text) }, ["Then check the totals", "Local"])
        XCTAssertTrue(items.allSatisfy { links($0.text).isEmpty })
        XCTAssertEqual(last.map(\.label), ["Mail"])
    }

    func testItemWithTextAroundALinkStaysInTheList() {
        let blocks = AgendaBriefMarkdown.blocks("- See [the draft](https://example.com) first")
        guard case .list(let items) = blocks.first else { return XCTFail("\(blocks)") }
        XCTAssertEqual(plain(items[0].text), "See the draft first")
        XCTAssertEqual(links(items[0].text).count, 1)
    }

    func testBlocksHeadingsQuotesCodeRulesAndNesting() {
        let blocks = AgendaBriefMarkdown.blocks("""
            ## Decide
            > quoted
            ---
            ```
            <b>kept</b>
            ```
            1. first
               - nested
            2. [ ] open task
            - [x] done
            """)
        XCTAssertEqual(blocks.count, 5, "\(blocks)")
        guard case .heading(let heading) = blocks[0] else { return XCTFail() }
        XCTAssertEqual(plain(heading), "Decide")
        guard case .quote(let quote) = blocks[1] else { return XCTFail() }
        XCTAssertEqual(plain(quote), "quoted")
        XCTAssertEqual(blocks[2], .rule)
        // Code blocks are shown as plain text, never rendered.
        XCTAssertEqual(blocks[3], .code("<b>kept</b>"))
        guard case .list(let items) = blocks[4] else { return XCTFail() }
        XCTAssertEqual(items.map(\.marker), ["1.", "•", "☐", "☑"])
        XCTAssertEqual(items.map(\.depth), [0, 1, 0, 0])
        XCTAssertEqual(items.map { plain($0.text) }, ["first", "nested", "open task", "done"])
    }

    func testParagraphLinesJoinAndBlankLinesSplit() {
        let blocks = AgendaBriefMarkdown.blocks("one\ntwo\n\nthree")
        XCTAssertEqual(blocks.count, 2)
        guard case .paragraph(let first) = blocks[0] else { return XCTFail() }
        XCTAssertEqual(plain(first), "one two")
        XCTAssertTrue(AgendaBriefMarkdown.blocks("  \n").isEmpty)
    }

    func testBriefIsNeverASentField() {
        let todo = TodoViewValue(
            id: "t", projectID: "p", parentID: nil, text: "Task",
            isBlocker: false, forLater: false, inProgress: false, flagged: false,
            awaitingReview: false, displayOrder: 0, completed: false,
            effort: nil, deadline: nil, brief: "- [Open](https://example.com)"
        )
        var values = AgendaTodoEditValues(todo: todo)
        let original = values
        values.flagged = true
        XCTAssertEqual(Set(values.changes(from: original).keys), ["flagged"])
    }
}
