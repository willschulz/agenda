import AgendaMeetingCore
import UIKit
import XCTest
@testable import Agenda

/// The recording screen's clock and waveform must keep moving while a
/// finger is on the screen.
@MainActor
final class MeetingRecorderTickTests: XCTestCase {
    /// Touch tracking (scrolling, dragging a sheet) runs the main run loop
    /// in `UITrackingRunLoopMode`. A timer in the default mode doesn't fire
    /// then; the recorder's must.
    func testTicksKeepFiringDuringTouchTracking() {
        var ticks = 0
        let timer = MeetingRecorder.scheduleTicks(every: 0.02) { ticks += 1 }
        defer { timer.invalidate() }
        let end = Date().addingTimeInterval(0.5)
        while Date() < end {
            RunLoop.main.run(mode: .tracking, before: end)
        }
        XCTAssertGreaterThan(ticks, 5)
    }

    /// Control: the old `Timer.scheduledTimer` stays silent while tracking,
    /// which is how the clock froze.
    func testDefaultModeTimerStallsDuringTouchTracking() {
        var ticks = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in ticks += 1 }
        defer { timer.invalidate() }
        let end = Date().addingTimeInterval(0.3)
        while Date() < end {
            RunLoop.main.run(mode: .tracking, before: end)
        }
        XCTAssertEqual(ticks, 0)
    }

    /// The clock shows the recorder's own time, so a late tick catches up
    /// instead of drifting; levels go into the waveform history.
    func testMeterReadsRecorderTime() {
        let meter = MeetingRecorderMeter()
        meter.update(elapsed: 12.5, power: -10)
        XCTAssertEqual(meter.elapsed, 12.5)
        XCTAssertGreaterThan(meter.history.levels.last ?? 0, 0)
        meter.update(elapsed: 95.25, power: -60)
        XCTAssertEqual(meter.elapsed, 95.25)
        meter.reset()
        XCTAssertEqual(meter.elapsed, 0)
        XCTAssertEqual(meter.history, MeetingLevelHistory())
    }
}
