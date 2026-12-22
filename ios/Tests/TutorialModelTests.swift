import XCTest
@testable import Agenda

/// Learn Agenda's chapters are data: these keep them well formed.
@MainActor
final class TutorialModelTests: XCTestCase {
    private var content: TutorialContent!

    override func setUp() {
        super.setUp()
        guard let url = Bundle.main.url(forResource: TutorialContent.resourceName, withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            XCTFail("tutorial-chapters.json is not in the app bundle")
            return
        }
        XCTAssertNoThrow(content = try TutorialContent.decode(data))
    }

    /// Meetings is an ordinary chapter (no Labs switch), offered on a real
    /// board and left out of Try a sample board, which has no Meetings.
    func testMeetingsChapterIsOfferedExceptOnTheSampleBoard() throws {
        let meetings = try XCTUnwrap(content.chapters.first { $0.id == "meetings" })
        XCTAssertNil(meetings.labs)
        XCTAssertTrue(meetings.isAvailable(onSampleBoard: false))
        XCTAssertFalse(meetings.isAvailable(onSampleBoard: true))
        let board = try XCTUnwrap(content.chapters.first { $0.id == "board" })
        XCTAssertTrue(board.isAvailable(onSampleBoard: true))
        XCTAssertFalse(content.chapters.contains { $0.id == "shared-meetings" || $0.id == "sensitive-meetings" })
    }

    func testChaptersDecode() {
        XCTAssertFalse(content.chapters.isEmpty)
        for chapter in content.chapters {
            XCTAssertFalse(chapter.steps.isEmpty, chapter.id)
            XCTAssertFalse(chapter.title.isEmpty, chapter.id)
            XCTAssertFalse(chapter.summary.isEmpty, chapter.id)
            XCTAssertFalse(chapter.wrapUp.isEmpty, chapter.id)
            for step in chapter.steps {
                XCTAssertFalse(step.title.isEmpty, "\(chapter.id).\(step.id)")
                XCTAssertFalse(step.body.isEmpty, "\(chapter.id).\(step.id)")
            }
        }
    }

    func testIdsAreUnique() {
        let chapterIDs = content.chapters.map(\.id)
        XCTAssertEqual(Set(chapterIDs).count, chapterIDs.count, "chapter ids repeat")
        for chapter in content.chapters {
            let stepIDs = chapter.steps.map(\.id)
            XCTAssertEqual(Set(stepIDs).count, stepIDs.count, "step ids repeat in \(chapter.id)")
        }
    }

    /// Every anchor a step names is one the app attaches somewhere
    /// (`TutorialAnchorID`, which the views use).
    func testAnchorsExist() {
        for chapter in content.chapters {
            for step in chapter.steps {
                for anchor in [step.anchor, step.skipIfVisible, step.onlyIfPresent].compactMap({ $0 }) {
                    XCTAssertTrue(TutorialAnchorID.isKnown(anchor), "\(chapter.id).\(step.id): unknown anchor \(anchor)")
                }
            }
        }
    }

    func testEventsAreKnown() {
        for chapter in content.chapters {
            for step in chapter.steps {
                if let event = step.completeOn {
                    XCTAssertTrue(TutorialEvent.all.contains(event), "\(chapter.id).\(step.id): unknown event \(event)")
                }
            }
        }
    }

    /// `{made:key}` only names todos an earlier step of the same chapter
    /// remembered: a chapter can be replayed on its own.
    func testMadeTodosAreRememberedFirst() {
        for chapter in content.chapters {
            var remembered = Set<String>()
            for step in chapter.steps {
                let texts = [step.anchor, step.param, step.waitsForMac, step.title, step.body, step.doThis]
                for text in texts.compactMap({ $0 }) {
                    for key in Self.madeKeys(in: text) {
                        XCTAssertTrue(remembered.contains(key), "\(chapter.id).\(step.id) uses {made:\(key)} before it's added")
                    }
                }
                if let key = step.remember {
                    XCTAssertEqual(step.completeOn, "todoCreated", "\(chapter.id).\(step.id) remembers a todo it doesn't add")
                    remembered.insert(key)
                }
            }
        }
    }

    /// Look-only steps never pulse; steps waiting for a tap on their ring do.
    func testRingsPulseOnlyForActions() {
        for chapter in content.chapters {
            for step in chapter.steps {
                if !step.isAction {
                    XCTAssertFalse(step.pulses, "\(chapter.id).\(step.id) only points but pulses")
                    XCTAssertNil(step.doThis, "\(chapter.id).\(step.id) only points but says what to do")
                }
                if step.completeOn == "macConfirmed" {
                    XCTAssertFalse(step.pulses, "\(chapter.id).\(step.id) waits for the Mac, not the person")
                }
                if step.allowOutsideTouches == true {
                    XCTAssertFalse(step.pulses, "\(chapter.id).\(step.id): the action isn't on the ring")
                }
            }
        }
    }

    func testTemplatesResolve() {
        let center = TutorialCenter.shared
        center.firstProject = ("p1", "Garden")
        XCTAssertEqual(center.resolve("board.addTodo.{project}"), "board.addTodo.p1")
        XCTAssertEqual(center.resolve("Add to {projectName}"), "Add to Garden")
        XCTAssertEqual(center.resolve("board.row.{made:todo9}"), "board.row.unknown")
    }

    // MARK: Card placement

    private let screen = CGSize(width: 375, height: 667)

    func testCardGoesBelowTheRingWhenThereIsRoom() {
        let target = CGRect(x: 20, y: 100, width: 300, height: 40)
        let p = TutorialCardPlacement.position(
            card: CGSize(width: 350, height: 160), screen: screen, safeTop: 20, safeBottom: 0,
            keyboardTop: nil, target: target, avoid: [], placement: nil
        )
        let card = CGRect(x: p.x - 175, y: p.y - 80, width: 350, height: 160)
        XCTAssertFalse(card.intersects(target))
        XCTAssertGreaterThan(card.minY, target.maxY)
    }

    func testBottomPlacementLeavesTheRowsUnderTheRingClear() {
        let target = CGRect(x: 20, y: 150, width: 335, height: 50)
        let p = TutorialCardPlacement.position(
            card: CGSize(width: 350, height: 160), screen: screen, safeTop: 20, safeBottom: 0,
            keyboardTop: nil, target: target, avoid: [], placement: "bottom"
        )
        let card = CGRect(x: p.x - 175, y: p.y - 80, width: 350, height: 160)
        XCTAssertFalse(card.intersects(target))
        XCTAssertGreaterThan(card.minY, 400, "the card sits low, not right under the ring")
    }

    func testCardStaysOffTheKeyboardAndTheRing() {
        let target = CGRect(x: 20, y: 180, width: 300, height: 40)
        let keyboard: CGFloat = 400
        let p = TutorialCardPlacement.position(
            card: CGSize(width: 350, height: 150), screen: screen, safeTop: 20, safeBottom: 0,
            keyboardTop: keyboard, target: target, avoid: [], placement: nil
        )
        let card = CGRect(x: p.x - 175, y: p.y - 75, width: 350, height: 150)
        XCTAssertFalse(card.intersects(target))
        XCTAssertLessThanOrEqual(card.maxY, keyboard)
    }

    func testCardAvoidsAPopover() {
        let target = CGRect(x: 20, y: 60, width: 300, height: 300)
        let popover = CGRect(x: 30, y: 50, width: 320, height: 330)
        let p = TutorialCardPlacement.position(
            card: CGSize(width: 350, height: 160), screen: screen, safeTop: 20, safeBottom: 0,
            keyboardTop: nil, target: target, avoid: [popover], placement: nil
        )
        let card = CGRect(x: p.x - 175, y: p.y - 80, width: 350, height: 160)
        XCTAssertFalse(card.intersects(popover))
    }

    func testNoRingUsesTheStepsEdge() {
        let top = TutorialCardPlacement.position(
            card: CGSize(width: 350, height: 100), screen: screen, safeTop: 20, safeBottom: 0,
            keyboardTop: nil, target: nil, avoid: [], placement: "top"
        )
        let bottom = TutorialCardPlacement.position(
            card: CGSize(width: 350, height: 100), screen: screen, safeTop: 20, safeBottom: 0,
            keyboardTop: nil, target: nil, avoid: [], placement: "bottom"
        )
        XCTAssertLessThan(top.y, 120)
        XCTAssertGreaterThan(bottom.y, 550)
    }

    private static func madeKeys(in text: String) -> [String] {
        var keys: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{made:") {
            guard let close = rest.range(of: "}", range: open.upperBound..<rest.endIndex) else { break }
            keys.append(String(rest[open.upperBound..<close.lowerBound]))
            rest = rest[close.upperBound...]
        }
        return keys
    }
}
