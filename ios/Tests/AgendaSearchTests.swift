import AgendaSyncCore
import XCTest
@testable import Agenda

final class AgendaSearchTests: XCTestCase {
    private let projects = [
        ProjectViewValue(id: "b", name: "Beta", category: "in_development", displayOrder: 0, northstars: []),
        ProjectViewValue(id: "a", name: "Alpha", category: "top_of_mind", displayOrder: 0, northstars: []),
    ]

    func testTokensSplitOnWhitespaceAndLowercase() {
        XCTAssertEqual(AgendaSearch.tokens("  Draft\tREPORT \n figures "), ["draft", "report", "figures"])
        XCTAssertEqual(AgendaSearch.tokens("   "), [])
    }

    func testEmptyQueryFindsNothing() {
        let todos = [todo("1", "a", "Anything")]
        XCTAssertTrue(search(" ", todos).isEmpty)
    }

    func testAnyTokenMatches() {
        let todos = [
            todo("1", "a", "Write the report"),
            todo("2", "a", "Make figures"),
            todo("3", "a", "Unrelated"),
        ]
        XCTAssertEqual(search("report figures", todos).map(\.id), ["1", "2"])
    }

    func testCaseInsensitiveSubstring() {
        let todos = [todo("1", "a", "Rerun MODELS with weights")]
        XCTAssertEqual(search("models", todos).map(\.id), ["1"])
        XCTAssertEqual(search("Model", todos).map(\.id), ["1"])
    }

    func testNotesMatchAndAreReported() {
        let todos = [
            todo("1", "a", "Plain title", notes: ["The Conflicts resolve on the Mac"]),
            todo("2", "a", "Conflicts in the title", notes: ["conflicts again"]),
        ]
        let results = search("conflicts", todos)
        XCTAssertEqual(results.map(\.id), ["1", "2"])
        XCTAssertEqual(results[0].matchingNote, "The Conflicts resolve on the Mac")
        XCTAssertNil(results[1].matchingNote, "a text match needs no note")
    }

    func testCompletedLeftOutUnlessIncluded() {
        let todos = [
            todo("done", "a", "Ship it", completed: true),
            todo("open", "a", "Ship docs"),
        ]
        XCTAssertEqual(search("ship", todos).map(\.id), ["open"])
        XCTAssertEqual(search("ship", todos, includeCompleted: true).map(\.id), ["open", "done"])
    }

    func testActiveBeforeCompletedThenBoardOrder() {
        let todos = [
            todo("b-done", "b", "task", completed: true),
            todo("b-1", "b", "task", order: 0),
            todo("a-later", "a", "task", forLater: true, order: 0),
            todo("a-child", "a", "task", parent: "a-2", order: 0),
            todo("a-2", "a", "task", order: 20),
            todo("a-1", "a", "task", order: 10),
            todo("a-done", "a", "task", completed: true),
        ]
        // Alpha's row (Top of Mind) comes before Beta's; inside a project the
        // Mac's order: active, then top-level, then display order.
        XCTAssertEqual(
            search("task", todos, includeCompleted: true).map(\.id),
            ["a-1", "a-2", "a-child", "a-later", "b-1", "a-done", "b-done"]
        )
    }

    func testSyncedBoardOrderDecidesProjectOrder() {
        let projects = [
            ProjectViewValue(id: "x", name: "X", category: "top_of_mind", displayOrder: 0, northstars: []),
            ProjectViewValue(id: "y", name: "Y", category: "top_of_mind", displayOrder: 1, northstars: []),
        ]
        let todos = [todo("x1", "x", "task"), todo("y1", "y", "task")]
        let results = AgendaSearch.results(
            query: "task", includeCompleted: false, projects: projects, todos: todos,
            boardOrderRows: ["top_of_mind": ["y", "x"]]
        )
        XCTAssertEqual(results.map(\.id), ["y1", "x1"])
    }

    func testAncestorsRootFirstAndProjectAttached() {
        let todos = [
            todo("root", "a", "Root"),
            todo("mid", "a", "Middle", parent: "root"),
            todo("leaf", "a", "Leaf needle", parent: "mid"),
        ]
        let result = search("needle", todos)[0]
        XCTAssertEqual(result.ancestors.map(\.text), ["Root", "Middle"])
        XCTAssertEqual(result.project.name, "Alpha")
    }

    func testTodosOfUnknownProjectsAreSkipped() {
        let todos = [todo("1", "archived", "needle")]
        XCTAssertTrue(search("needle", todos).isEmpty)
    }

    func testHighlightRangesAndSnippet() {
        let text = "Make Figure 3 and figure 4"
        let ranges = AgendaSearch.highlightRanges(in: text, tokens: ["figure"])
        XCTAssertEqual(ranges.map { String(text[$0]) }, ["Figure", "figure"])

        let note = String(repeating: "a ", count: 60) + "needle" + String(repeating: " b", count: 60)
        let snippet = AgendaSearch.snippet(of: note, tokens: ["needle"])
        XCTAssertTrue(snippet.hasPrefix("…"))
        XCTAssertTrue(snippet.hasSuffix("…"))
        XCTAssertTrue(snippet.contains("needle"))
    }

    // MARK: Helpers

    private func search(
        _ query: String,
        _ todos: [TodoViewValue],
        includeCompleted: Bool = false
    ) -> [AgendaSearchResult] {
        AgendaSearch.results(
            query: query, includeCompleted: includeCompleted, projects: projects, todos: todos
        )
    }

    private func todo(
        _ id: String,
        _ project: String,
        _ text: String,
        parent: String? = nil,
        forLater: Bool = false,
        order: Int = 0,
        completed: Bool = false,
        notes: [String] = []
    ) -> TodoViewValue {
        TodoViewValue(
            id: id, projectID: project, parentID: parent, text: text,
            isBlocker: false, forLater: forLater, inProgress: false, flagged: false,
            awaitingReview: false, displayOrder: order, completed: completed,
            effort: nil, deadline: nil,
            notes: notes.map { AgendaNote(ts: nil, author: nil, text: $0) }
        )
    }
}
