import Foundation
import SwiftUI

// The Mac's AI usage, as it publishes it for the phone (read-only): the
// usage-limit readings behind the dials, and the usage panel's summary.
// Field names follow the Mac's JSON (`/api/sync/usage-limits` and
// `/api/sync/usage-summary`). Coding keys are spelled out rather than
// converted, so dictionary keys such as "claude_code" stay as they are.

struct AgendaUsageLimits: Codable, Equatable {
    var generatedAt: String
    var config: Config
    var providers: [String: [Window]]

    enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at", config, providers
    }

    struct Config: Codable, Equatable {
        var targetPct: Double
        var tolerancePp: Double

        enum CodingKeys: String, CodingKey {
            case targetPct = "target_pct", tolerancePp = "tolerance_pp"
        }
    }

    struct Projection: Codable, Equatable {
        var projectedPctAtReset: Double?
        var exhaustsAt: Double?

        enum CodingKeys: String, CodingKey {
            case projectedPctAtReset = "projected_pct_at_reset", exhaustsAt = "exhausts_at"
        }
    }

    struct Window: Codable, Equatable, Identifiable {
        var provider: String
        var providerLabel: String
        var window: String
        var label: String
        var short: String
        var windowSeconds: Double
        var status: String
        var usedPct: Double?
        var windowStart: Double?
        var resetsAt: Double?
        var seenAt: Double?
        var lastResetAt: Double?
        var projection: Projection?

        var id: String { "\(provider)-\(window)" }

        enum CodingKeys: String, CodingKey {
            case provider, window, label, short, status, projection
            case providerLabel = "provider_label"
            case windowSeconds = "window_seconds"
            case usedPct = "used_pct"
            case windowStart = "window_start"
            case resetsAt = "resets_at"
            case seenAt = "seen_at"
            case lastResetAt = "last_reset_at"
        }

        /// How long a reading counts as current (as on the Mac).
        var staleAfter: Double { window == "seven_day" ? 2 * 3600 : 15 * 60 }

        /// Outer-ring segments: hours of a 5-hour window, days of a week.
        var segments: Int {
            switch window {
            case "five_hour": 5
            case "seven_day": 7
            default: max(1, Int((windowSeconds / 86400).rounded()))
            }
        }
    }

    /// One provider's windows, for providers that have reported anything.
    struct Group: Identifiable {
        var id: String
        var label: String
        var windows: [Window]
    }

    var groups: [Group] {
        providers.keys.sorted().compactMap { key in
            let windows = providers[key] ?? []
            guard windows.contains(where: { $0.status != "unavailable" }) else { return nil }
            return Group(id: key, label: windows.first?.providerLabel ?? key, windows: windows)
        }
    }
}

enum AgendaPace: String {
    case under, on, over

    var label: String {
        switch self {
        case .under: "Under pace"
        case .on: "On pace"
        case .over: "Over pace"
        }
    }
}

/// A window's reading at a given moment: the time-dependent fields the
/// Mac leaves out, recomputed here as the board's page does.
struct AgendaLiveWindow {
    enum Status { case unavailable, inactive, fresh, stale }

    var window: AgendaUsageLimits.Window
    var status: Status
    var elapsedPct: Double = 0
    var targetNow: Double = 0
    var delta: Double = 0
    var pace: AgendaPace = .on
    var ageSeconds: Double = 0

    var isActive: Bool { status == .fresh || status == .stale }
    var usedPct: Double { window.usedPct ?? 0 }

    init(_ window: AgendaUsageLimits.Window, config: AgendaUsageLimits.Config, now: Date) {
        self.window = window
        let nowSec = now.timeIntervalSince1970
        switch window.status {
        case "unavailable":
            status = .unavailable
            return
        case "inactive":
            status = .inactive
            return
        default:
            break
        }
        guard let resets = window.resetsAt, let start = window.windowStart, resets > nowSec else {
            // The window ended since the Mac's reading: never show it as current.
            status = .inactive
            self.window.lastResetAt = window.resetsAt
            return
        }
        let length = max(1, resets - start)
        elapsedPct = max(0, min(100, 100 * (nowSec - start) / length))
        targetNow = elapsedPct * config.targetPct / 100
        delta = (window.usedPct ?? 0) - targetNow
        pace = delta > config.tolerancePp ? .over : (delta < -config.tolerancePp ? .under : .on)
        let age = max(0, nowSec - (window.seenAt ?? nowSec))
        ageSeconds = age
        status = age > window.staleAfter ? .stale : .fresh
    }
}

struct AgendaUsageSummary: Codable, Equatable {
    var generatedAt: String
    var enabled: Bool
    var lastScanAt: String?
    var today: String
    var history: [HistoryProject]?
    var windows: [String: Window]?
    var colors: [String: String]?

    enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at", enabled, today, history, windows, colors
        case lastScanAt = "last_scan_at"
    }

    struct HistoryProject: Codable, Equatable {
        var projectID: Int?
        var name: String?
        var byDay: [String: Int64]

        enum CodingKeys: String, CodingKey {
            case projectID = "project_id", name
            case byDay = "by_day"
        }
    }

    struct Share: Codable, Equatable {
        var shareBp: Int

        enum CodingKeys: String, CodingKey { case shareBp = "share_bp" }
    }

    struct Totals: Codable, Equatable {
        var estimateMicros: Int64
        var events: Int
        var unpricedEvents: Int
        var outputTokens: Int64

        enum CodingKeys: String, CodingKey {
            case events
            case estimateMicros = "estimate_micros"
            case unpricedEvents = "unpriced_events"
            case outputTokens = "output_tokens"
        }
    }

    struct Billing: Codable, Equatable {
        struct Source: Codable, Equatable {
            var billedMicros: Int64
            var unallocatedMicros: Int64

            enum CodingKeys: String, CodingKey {
                case billedMicros = "billed_micros", unallocatedMicros = "unallocated_micros"
            }
        }

        var configured: Bool
        var billedMicros: Int64
        var bySource: [String: Source]

        enum CodingKeys: String, CodingKey {
            case configured
            case billedMicros = "billed_micros"
            case bySource = "by_source"
        }
    }

    struct Method: Codable, Equatable {
        var estimateMicros: Int64

        enum CodingKeys: String, CodingKey { case estimateMicros = "estimate_micros" }
    }

    struct Row: Codable, Equatable, Identifiable {
        var projectID: Int?
        var name: String?
        var shareBp: Int
        var estimateMicros: Int64
        var allocatedMicros: Int64
        var outputTokens: Int64
        var unpricedEvents: Int
        var bySource: [String: Share]

        var id: String { projectID.map(String.init) ?? "none" }

        enum CodingKeys: String, CodingKey {
            case name
            case projectID = "project_id"
            case shareBp = "share_bp"
            case estimateMicros = "estimate_micros"
            case allocatedMicros = "allocated_micros"
            case outputTokens = "output_tokens"
            case unpricedEvents = "unpriced_events"
            case bySource = "by_source"
        }
    }

    struct Window: Codable, Equatable {
        var since: String
        var until: String
        var totals: Totals
        var bySource: [String: Share]
        var billing: Billing
        var byMethod: [String: Method]
        var projects: [Row]

        enum CodingKeys: String, CodingKey {
            case since, until, totals, billing, projects
            case bySource = "by_source"
            case byMethod = "by_method"
        }
    }
}

enum AgendaUsageFormat {
    static let sourceLabels = ["claude_code": "Claude Code", "cursor": "Cursor"]
    static let knownSources = ["claude_code"]

    static func source(_ key: String) -> String { sourceLabels[key] ?? key }

    static func usd(_ micros: Int64) -> String {
        (Double(micros) / 1e6).formatted(.currency(code: "USD").precision(.fractionLength(2)))
    }

    static func share(_ bp: Int) -> String {
        if bp == 0 { return "0%" }
        if bp < 50 { return "<1%" }
        return "\(Int((Double(bp) / 100).rounded()))%"
    }

    static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let d = s / 86400, h = s % 86400 / 3600, m = s % 3600 / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    static func age(_ seconds: Double) -> String {
        seconds < 90 ? "just now" : "\(duration(seconds)) ago"
    }

    static func clock(_ epoch: Double, withDay: Bool) -> String {
        let date = Date(timeIntervalSince1970: epoch)
        return withDay
            ? date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            : date.formatted(.dateTime.hour().minute())
    }
}

/// The dials' colors, as on the Mac: green on pace, through teal to blue
/// under it, through amber to red over it, blended in OKLCh.
enum AgendaPaceColor {
    static let span = 30.0

    static func color(delta: Double, dark: Bool) -> Color {
        let green = hex(0x0CA30C)
        let blue = dark ? hex(0x3987E5) : hex(0x2A78D6)
        let red = dark ? hex(0xE66767) : hex(0xE34948)
        let t = max(-1, min(1, delta / span))
        let from = lch(oklab(green)), to = lch(oklab(t < 0 ? blue : red))
        let k = abs(t)
        var dh = to.2 - from.2
        if dh > .pi { dh -= 2 * .pi }
        if dh < -.pi { dh += 2 * .pi }
        let L = from.0 + (to.0 - from.0) * k, C = from.1 + (to.1 - from.1) * k, h = from.2 + dh * k
        let rgb = srgb((L, C * cos(h), C * sin(h)))
        return Color(.sRGB, red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    private static func hex(_ n: Int) -> (Double, Double, Double) {
        (Double(n >> 16 & 255) / 255, Double(n >> 8 & 255) / 255, Double(n & 255) / 255)
    }

    private static func oklab(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
        func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let r = lin(c.0), g = lin(c.1), b = lin(c.2)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    private static func lch(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
        (c.0, hypot(c.1, c.2), atan2(c.2, c.1))
    }

    private static func srgb(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
        let l = pow(c.0 + 0.3963377774 * c.1 + 0.2158037573 * c.2, 3)
        let m = pow(c.0 - 0.1055613458 * c.1 - 0.0638541728 * c.2, 3)
        let s = pow(c.0 - 0.0894841775 * c.1 - 1.2914855480 * c.2, 3)
        func enc(_ v: Double) -> Double {
            let x = max(0, min(1, v))
            return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        return (enc(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
                enc(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
                enc(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
    }
}
