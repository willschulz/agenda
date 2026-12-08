import XCTest
@testable import AgendaLocalAI

final class MeetingKeyframesTests: XCTestCase {
    func testClockNames() {
        XCTAssertEqual(MeetingKeyframes.clockName(0), "0-00-00")
        XCTAssertEqual(MeetingKeyframes.clockName(754.9), "0-12-34")
        XCTAssertEqual(MeetingKeyframes.clockName(3_725), "1-02-05")
    }

    func testTextSimilarityTreatsTheSameSlideAsSame() {
        let a = "Quarterly survey results\nResponse rate rose to 57 percent"
        let b = "Quarterly survey results Response rate rose to 57 percent!"
        XCTAssertGreaterThan(MeetingKeyframes.textSimilarity(a, b), 0.8)
        XCTAssertLessThan(MeetingKeyframes.textSimilarity(a, "Budget for the spring season"), 0.2)
    }

    func testMeanAbsDiff() {
        XCTAssertEqual(MeetingKeyframes.meanAbsDiff([0, 10], [0, 10]), 0)
        XCTAssertEqual(MeetingKeyframes.meanAbsDiff([0, 10], [10, 0]), 10)
    }

    func testMissingVideoIsAnError() async {
        let request = KeyframeRequest(
            operation: "keyframes", path: "/nonexistent/video.mp4", out_dir: NSTemporaryDirectory(),
            interval_seconds: nil, max_frames: nil, min_words: nil
        )
        let response = await MeetingKeyframes.extract(request)
        XCTAssertEqual(response.status, "error")
        XCTAssertEqual(response.reason, "video-not-readable")
    }
}
