import AgendaSyncCore
import XCTest
@testable import Agenda

final class UsageTests: XCTestCase {
    private let limitsJSON = """
    {"schema_version":1,"generated_at":"2026-12-09T03:27:52+00:00",
     "config":{"target_pct":100.0,"tolerance_pp":5.0},
     "providers":{"claude":[
       {"provider":"claude","provider_label":"Claude","window":"five_hour","label":"5-hour",
        "short":"Session","window_seconds":18000,"status":"fresh","used_pct":30.0,
        "window_start":1000,"resets_at":19000,"seen_at":9500,
        "projection":{"projected_pct_at_reset":70.0,"exhausts_at":null}},
       {"provider":"claude","provider_label":"Claude","window":"seven_day","label":"Weekly",
        "short":"Week","window_seconds":604800,"status":"unavailable"}]},
     "content_hash":"abc"}
    """

    private func limits() throws -> AgendaUsageLimits {
        try JSONDecoder().decode(AgendaUsageLimits.self, from: Data(limitsJSON.utf8))
    }

    func testDecodesTheMacsLimits() throws {
        let value = try limits()
        XCTAssertEqual(value.groups.map(\.label), ["Claude"])
        let five = value.providers["claude"]![0]
        XCTAssertEqual(five.usedPct, 30)
        XCTAssertEqual(five.segments, 5)
        XCTAssertEqual(value.providers["claude"]![1].segments, 7)
        XCTAssertEqual(five.projection?.projectedPctAtReset, 70)
    }

    func testPaceIsRecomputedFromTheClock() throws {
        let value = try limits()
        let five = value.providers["claude"]![0]
        // Half the window gone with 30% used: 20 points under, so under pace.
        let half = AgendaLiveWindow(five, config: value.config, now: Date(timeIntervalSince1970: 10000))
        XCTAssertEqual(half.status, .fresh)
        XCTAssertEqual(half.elapsedPct, 50, accuracy: 0.001)
        XCTAssertEqual(half.delta, -20, accuracy: 0.001)
        XCTAssertEqual(half.pace, .under)
        // Near the start: 30% used at 10% elapsed is over pace, and a
        // reading 20 minutes old is stale for a 5-hour window.
        let early = AgendaLiveWindow(five, config: value.config, now: Date(timeIntervalSince1970: 2800))
        XCTAssertEqual(early.pace, .over)
        let stale = AgendaLiveWindow(five, config: value.config, now: Date(timeIntervalSince1970: 9500 + 20 * 60))
        XCTAssertEqual(stale.status, .stale)
        // Past the reset: never shown as current.
        let ended = AgendaLiveWindow(five, config: value.config, now: Date(timeIntervalSince1970: 19001))
        XCTAssertEqual(ended.status, .inactive)
        XCTAssertFalse(ended.isActive)
    }

    func testDecodesTheSummaryKeepingSourceKeys() throws {
        let json = """
        {"schema_version":1,"generated_at":"t","enabled":true,"last_scan_at":null,"today":"2026-12-08",
         "history":[{"project_id":4,"name":"Paper","by_day":{"2026-12-08":1500000}},
                    {"project_id":null,"name":null,"by_day":{"2026-12-07":20}}],
         "windows":{"30":{"since":"2026-11-09","until":"2026-12-08",
           "totals":{"estimate_micros":1500020,"events":3,"unpriced_events":0,"output_tokens":50},
           "by_source":{"claude_code":{"share_bp":10000}},
           "billing":{"configured":false,"billed_micros":0,"by_source":{}},
           "by_method":{"todo":{"estimate_micros":1500000}},
           "projects":[{"project_id":4,"name":"Paper","share_bp":9999,"estimate_micros":1500000,
             "allocated_micros":0,"output_tokens":50,"unpriced_events":0,
             "by_source":{"claude_code":{"share_bp":9999}}}]}},
         "colors":{"4":"#ff0000"},"content_hash":"x"}
        """
        let summary = try JSONDecoder().decode(AgendaUsageSummary.self, from: Data(json.utf8))
        let window = try XCTUnwrap(summary.windows?["30"])
        XCTAssertEqual(window.bySource["claude_code"]?.shareBp, 10000)
        XCTAssertEqual(window.projects.first?.bySource["claude_code"]?.shareBp, 9999)
        let colors = AgendaUsageColors(summary: summary, days: 30, dark: false)
        XCTAssertEqual(colors.ranked, [4])
        XCTAssertEqual(AgendaUsageColors.hue("#ff0000"), 0)
        XCTAssertEqual(AgendaUsageFormat.share(40), "<1%")
        XCTAssertEqual(AgendaUsageFormat.share(9999), "100%")
    }

    @MainActor
    func testStoreKeepsTheNewerUsage() throws {
        let store = MobileAgendaStore(inMemory: true)
        let name = AgendaCloudRecord.usageLimitsID.recordName
        store.applyUsage(json: Data(limitsJSON.utf8), recordName: name)
        XCTAssertEqual(store.usageLimits?.providers["claude"]?.first?.usedPct, 30)
        let older = limitsJSON
            .replacingOccurrences(of: "2026-12-09T03:27:52", with: "2026-12-01T00:00:00")
            .replacingOccurrences(of: "\"used_pct\":30.0", with: "\"used_pct\":90.0")
            .replacingOccurrences(of: "\"abc\"", with: "\"old\"")
        store.applyUsage(json: Data(older.utf8), recordName: name)
        XCTAssertEqual(store.usageLimits?.providers["claude"]?.first?.usedPct, 30)
    }
}
