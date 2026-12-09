#if DEBUG
import AgendaSyncCore
import Foundation

/// Sample AI usage for the preview board: both limit windows part-used, and
/// 60 days of spend across a few projects. `-AgendaPreviewNoUsage YES`
/// leaves it out.
enum AgendaUsagePreviewData {
    @MainActor
    static func seed(_ store: MobileAgendaStore, now: Date = Date()) {
        guard !UserDefaults.standard.bool(forKey: "AgendaPreviewNoUsage") else { return }
        let t = now.timeIntervalSince1970
        let stamp = ISO8601DateFormatter().string(from: now)
        var session: [String: Any] = [
            "provider": "claude", "provider_label": "Claude", "window": "five_hour",
            "label": "5-hour", "short": "Session", "window_seconds": 18000, "status": "fresh",
        ]
        // `-AgendaPreviewSessionPct 100` checks the widest number in the dial.
        let sessionPct = UserDefaults.standard.double(forKey: "AgendaPreviewSessionPct")
        session["used_pct"] = sessionPct > 0 ? sessionPct : 62.0
        session["window_start"] = t - 2 * 3600
        session["resets_at"] = t + 3 * 3600
        session["seen_at"] = t - 120
        let projection: [String: Any] = ["projected_pct_at_reset": 138.0, "exhausts_at": t + 2 * 3600]
        session["projection"] = projection
        var week: [String: Any] = [
            "provider": "claude", "provider_label": "Claude", "window": "seven_day",
            "label": "Weekly", "short": "Week", "window_seconds": 604800, "status": "fresh",
        ]
        week["used_pct"] = 38.0
        week["window_start"] = t - 4 * 86400
        week["resets_at"] = t + 3 * 86400
        week["seen_at"] = t - 120
        let config: [String: Any] = ["target_pct": 100.0, "tolerance_pp": 5.0]
        let providers: [String: Any] = ["claude": [session, week]]
        var limits: [String: Any] = ["schema_version": 1, "generated_at": stamp]
        limits["content_hash"] = "preview-\(t)"
        limits["config"] = config
        limits["providers"] = providers
        let projects: [(Int?, String?, String?, Double)] = [
            (1, "Agenda", "#3b82f6", 9), (2, "Survey Methods Paper", "#16a34a", 5),
            (3, "Teaching", "#d97706", 2.5), (4, "Grant Proposal", "#a855f7", 1.5),
            (nil, nil, nil, 1),
        ]
        let calendar = Calendar(identifier: .gregorian)
        let today = AgendaUsageDay.key(now)
        var history: [[String: Any]] = []
        var perProject: [Int: [String: Int64]] = [:]
        for (index, project) in projects.enumerated() {
            var byDay: [String: Int64] = [:]
            for back in 0..<60 {
                guard let day = calendar.date(byAdding: .day, value: -back, to: now) else { continue }
                let wave = 0.55 + 0.45 * sin(Double(back + index * 7) / 4)
                let weekend = calendar.isDateInWeekend(day) ? 0.25 : 1
                let micros = Int64(project.3 * wave * weekend * 1_000_000)
                if micros > 0 { byDay[AgendaUsageDay.key(day)] = micros }
            }
            perProject[index] = byDay
            history.append(["project_id": project.0 as Any, "name": project.1 as Any, "by_day": byDay])
        }
        var windows: [String: Any] = [:]
        for span in [30, 90, 360] {
            let keys = Set(AgendaUsageDay.keys(endingOn: today, count: span))
            let sums = projects.indices.map { i in
                (perProject[i] ?? [:]).reduce(Int64(0)) { keys.contains($1.key) ? $0 + $1.value : $0 }
            }
            let total = max(1, sums.reduce(0, +))
            let rows = projects.indices.map { i -> [String: Any] in
                let share = Int(10_000 * sums[i] / total)
                return ["project_id": projects[i].0 as Any, "name": projects[i].1 as Any,
                        "share_bp": share, "estimate_micros": sums[i], "allocated_micros": 0,
                        "output_tokens": sums[i] / 40, "unpriced_events": 0,
                        "by_source": ["claude_code": ["share_bp": share]]]
            }.sorted { ($0["estimate_micros"] as! Int64) > ($1["estimate_micros"] as! Int64) }
            windows[String(span)] = [
                "since": AgendaUsageDay.keys(endingOn: today, count: span).first ?? today, "until": today,
                "totals": ["estimate_micros": total, "events": Int(total / 9000), "unpriced_events": 0,
                           "output_tokens": total / 40],
                "by_source": ["claude_code": ["share_bp": 10_000]],
                "billing": ["configured": false, "billed_micros": 0, "by_source": [:]],
                "by_method": ["todo": ["estimate_micros": total * 6 / 10], "cwd": ["estimate_micros": total * 3 / 10],
                              "manual": ["estimate_micros": 0], "unattributed": ["estimate_micros": total / 10]],
                "projects": rows,
            ] as [String: Any]
        }
        let summary: [String: Any] = [
            "schema_version": 1, "generated_at": stamp, "content_hash": "preview-\(t)",
            "enabled": true, "last_scan_at": stamp, "today": today,
            "history": history, "windows": windows,
            "colors": Dictionary(uniqueKeysWithValues: projects.compactMap { p in p.0.map { (String($0), p.2!) } }),
        ]
        for (json, id) in [(limits, AgendaCloudRecord.usageLimitsID), (summary, AgendaCloudRecord.usageSummaryID)] {
            if let data = try? JSONSerialization.data(withJSONObject: json) {
                store.applyUsage(json: data, recordName: id.recordName)
            }
        }
    }
}
#endif
