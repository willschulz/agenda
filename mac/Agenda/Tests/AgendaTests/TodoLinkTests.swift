import XCTest
@testable import Agenda

final class TodoLinkTests: XCTestCase {
    private func number(_ link: String) -> Int? {
        TodoLink.todoNumber(in: URL(string: link)!, scheme: "agenda")
    }

    func testReadsTheTodoNumber() {
        XCTAssertEqual(number("agenda://todo/12"), 12)
        XCTAssertEqual(number("AGENDA://Todo/2815"), 2815)
    }

    func testRefusesAnythingElse() {
        for link in [
            "agenda://todo", "agenda://todo/", "agenda://todo/0", "agenda://todo/-3", "agenda://todo/1.5",
            "agenda://todo/12/complete", "agenda://todo/12?done=1", "agenda://todo/12#x", "agenda://project/12",
            "agenda:todo/12", "agenda:///12", "agenda://me@todo/12", "agenda://todo:80/12",
            "agenda://todo/12);alert(1", "agenda://todo/%31%32x", "agenda://todo/%D9%A1",
            "agenda://todo/9999999999999999999999", "https://todo/12", "agenda-sandbox://todo/12",
        ] {
            XCTAssertNil(number(link), link)
        }
    }

    func testOnlyANumberReachesThePage() {
        XCTAssertTrue(TodoLink.script(number: 12).contains("window.agendaOpenTodo(12)"))
        XCTAssertTrue(TodoLink.script(number: nil).contains("window.agendaOpenTodo(0)"))
    }

    func testTheAppRegistersTheScheme() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/Agenda/Info.plist")
        let info = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: plist), format: nil) as? [String: Any]
        let types = info?["CFBundleURLTypes"] as? [[String: Any]]
        XCTAssertEqual(types?.compactMap { $0["CFBundleURLSchemes"] as? [String] }, [["agenda"]])
    }
}
