import AgendaSyncCore
import Foundation

/// A board setting's value as it travels to the Mac ({"value": …}).
enum AgendaSettingValue: Hashable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case text(String)

    var jsonValue: Any {
        switch self {
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .text(let value): return value
        }
    }

    /// The value in a setting mutation's payload, typed as `name` expects.
    static func from(payload: String?, name: String) -> AgendaSettingValue? {
        guard
            let data = payload?.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let raw = object["value"]
        else { return nil }
        switch name {
        case AgendaBoardSettingName.pointsEnabled:
            return (raw as? Bool).map(AgendaSettingValue.bool)
        case AgendaBoardSettingName.boardSort:
            return (raw as? String).map(AgendaSettingValue.text)
        case AgendaBoardSettingName.velGoal:
            return (raw as? NSNumber).map { .double($0.doubleValue) }
        default:
            return (raw as? NSNumber).map { .int($0.intValue) }
        }
    }
}

/// The settings a phone can change, by the names the Mac uses.
enum AgendaBoardSettingName {
    static let dailyGoal = "daily_goal"
    static let velGoal = "vel_goal"
    static let retireHours = "retire_hours"
    static let ipEffortLimit = "ip_effort_limit"
    static let pointsEnabled = "points_enabled"
    static let boardSort = "board_sort"
}

/// The board settings in effect on this phone: the Mac's, with changes made
/// here and not yet shown back by the Mac laid over them.
struct AgendaEffectiveSettings: Hashable {
    var pointsEnabled = true
    var dailyGoal = 10
    var velGoal = 1.0
    var retireHours = 24
    var ipEffortLimit = 13
    var boardSort = "activity"
    /// False until a Mac snapshot carrying the full settings arrives.
    var fromMac = false

    init() {}

    init(snapshot: AgendaBoardOrderSnapshot?, pending: [String: AgendaSettingValue]) {
        if let snapshot {
            pointsEnabled = snapshot.pointsEnabled ?? true
            dailyGoal = max(1, snapshot.dailyGoal ?? 10)
            if let settings = snapshot.settings {
                velGoal = settings.velGoal
                retireHours = settings.retireHours
                ipEffortLimit = settings.ipEffortLimit
                boardSort = settings.boardSort
                fromMac = true
            }
        }
        for (name, value) in pending { apply(name: name, value: value) }
    }

    private mutating func apply(name: String, value: AgendaSettingValue) {
        switch (name, value) {
        case (AgendaBoardSettingName.pointsEnabled, .bool(let v)): pointsEnabled = v
        case (AgendaBoardSettingName.dailyGoal, .int(let v)): dailyGoal = v
        case (AgendaBoardSettingName.velGoal, .double(let v)): velGoal = v
        case (AgendaBoardSettingName.retireHours, .int(let v)): retireHours = v
        case (AgendaBoardSettingName.ipEffortLimit, .int(let v)): ipEffortLimit = v
        case (AgendaBoardSettingName.boardSort, .text(let v)): boardSort = v
        default: break
        }
    }

    /// The value of `name` in these settings.
    static func value(of name: String, in settings: AgendaEffectiveSettings) -> AgendaSettingValue? {
        switch name {
        case AgendaBoardSettingName.pointsEnabled: return .bool(settings.pointsEnabled)
        case AgendaBoardSettingName.dailyGoal: return .int(settings.dailyGoal)
        case AgendaBoardSettingName.velGoal: return .double(settings.velGoal)
        case AgendaBoardSettingName.retireHours: return .int(settings.retireHours)
        case AgendaBoardSettingName.ipEffortLimit: return .int(settings.ipEffortLimit)
        case AgendaBoardSettingName.boardSort: return .text(settings.boardSort)
        default: return nil
        }
    }

    /// What a Mac snapshot says `name` is, to tell when a change has arrived.
    static func shown(_ name: String, in snapshot: AgendaBoardOrderSnapshot) -> AgendaSettingValue? {
        switch name {
        case AgendaBoardSettingName.pointsEnabled: return .bool(snapshot.pointsEnabled ?? true)
        case AgendaBoardSettingName.dailyGoal: return snapshot.dailyGoal.map(AgendaSettingValue.int)
        case AgendaBoardSettingName.velGoal: return snapshot.settings.map { .double($0.velGoal) }
        case AgendaBoardSettingName.retireHours: return snapshot.settings.map { .int($0.retireHours) }
        case AgendaBoardSettingName.ipEffortLimit: return snapshot.settings.map { .int($0.ipEffortLimit) }
        case AgendaBoardSettingName.boardSort: return snapshot.settings.map { .text($0.boardSort) }
        default: return nil
        }
    }
}
