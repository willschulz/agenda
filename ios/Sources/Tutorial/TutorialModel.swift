import Foundation

/// Learn Agenda's content: chapters of hands-on steps, loaded from
/// `tutorial-chapters.json` in the app bundle. A new feature adds its steps
/// there, an anchor where its control is drawn (`.tutorialAnchor`), and a
/// `Tutorial.emit` call where the person does the thing. The engine stays.
///
/// The tour runs on the board on screen and acts only on todos the person
/// adds during a chapter, as the Mac's does. Before their Mac's board
/// arrives, they can play it on Try a sample board (`SampleBoard.swift`).
///
/// Templates in anchors, params and copy:
/// - `{project}` the id of the board's first project (`{projectName}` its name);
/// - `{made:key}` the id of a todo added earlier in the chapter (a step's
///   `remember` names it).
struct TutorialChapter: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    /// One line for the chapter map in Settings.
    let summary: String
    /// Shown on the chapter-complete card.
    let wrapUp: String
    /// An iPhone Labs switch (its UserDefaults key): the chapter teaches
    /// that feature and appears only while the switch is on.
    var labs: String? = nil
    /// The chapter needs Agenda for Mac (Meetings does), so Try a sample
    /// board, which stays on this phone, doesn't offer it.
    var needsMac: Bool? = nil
    let steps: [TutorialStep]

    var isAvailable: Bool { labs.map { UserDefaults.standard.bool(forKey: $0) } ?? true }

    func isAvailable(onSampleBoard: Bool) -> Bool {
        isAvailable && !(onSampleBoard && needsMac == true)
    }
}

struct TutorialStep: Codable, Identifiable, Equatable {
    let id: String
    /// The anchor to ring (a `TutorialAnchorID`, possibly with a template
    /// suffix). Nil: no ring, and the card sits at `placement`.
    let anchor: String?
    let title: String
    let body: String
    /// What to do, under the body ("Pinch the board smaller"). Steps that
    /// wait for an action show it with a hand.
    let doThis: String?
    /// The event that finishes the step (`Tutorial.emit`). Nil: a look-only
    /// step with a Next button.
    let completeOn: String?
    /// When set, the event's parameter must equal this (after templates).
    let param: String?
    /// Saves the event's value (a new todo's id) as `{made:<remember>}`.
    let remember: String?
    /// A todo (template) the Mac must answer for before the step can be
    /// done: until then the card says it's waiting, and the ring holds
    /// still. It waits while the Mac hasn't added the todo yet, or while the
    /// todo can't take another change (MobileAgendaStore.statusLockedTodoIDs:
    /// a pending delete, or any change on an older Mac).
    let waitsForMac: String?
    /// Touches anywhere reach the app (gestures, "tap outside to close").
    let allowOutsideTouches: Bool?
    /// "pulse" or "steady". Default: pulse when the step waits for an
    /// action on the ringed control, steady when it only points at it.
    let ring: String?
    /// "top" or "bottom": the card's edge when there's no anchor. With an
    /// anchor, "above" or "below" picks that side of it when the card fits.
    let placement: String?
    /// Engine actions run as the step starts, space-separated
    /// ("dismissKeyboard closeLater").
    let onStart: String?
    /// The step is skipped when this anchor is already on screen (opening
    /// the header's buttons when they're already out).
    let skipIfVisible: String?
    /// The step is skipped unless this anchor is drawn (on screen or
    /// scrolled out of view): a step about something only some boards have
    /// (the sample board's banner, a todo's number once the Mac has sent it).
    let onlyIfPresent: String?
    /// Extra points around the ring (default 4).
    let padding: Double?

    var isAction: Bool { completeOn != nil }

    var pulses: Bool {
        switch ring {
        case "pulse": return true
        case "steady": return false
        default: return isAction && allowOutsideTouches != true
        }
    }
}

struct TutorialContent: Codable, Equatable {
    let version: Int
    let mapTitle: String
    let mapIntro: String
    let offerTitle: String
    let offerBody: String
    let finale: String
    let chapters: [TutorialChapter]

    static let resourceName = "tutorial-chapters"

    static func decode(_ data: Data) throws -> TutorialContent {
        try JSONDecoder().decode(TutorialContent.self, from: data)
    }

    static func loadBundled(_ bundle: Bundle = .main) -> TutorialContent {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            assertionFailure("\(resourceName).json missing from the bundle")
            return .empty
        }
        do {
            return try decode(data)
        } catch {
            assertionFailure("\(resourceName).json: \(error)")
            return .empty
        }
    }

    static let empty = TutorialContent(
        version: 0, mapTitle: "", mapIntro: "", offerTitle: "", offerBody: "",
        finale: "", chapters: []
    )
}

/// Every anchor the tour can ring. Views attach these with
/// `.tutorialAnchor(...)`; the chapters may name only these (a unit test
/// checks), so a renamed control can't leave a step pointing at nothing.
/// Ids ending in "." take a suffix: a project or todo id, or a template.
enum TutorialAnchorID {
    static let card = "board.card."
    static let cardHeader = "board.cardHeader."
    static let addTodo = "board.addTodo."
    static let projectContext = "board.projectContext."
    static let later = "board.later."
    static let row = "board.row."
    static let check = "board.check."
    static let todayDot = "header.todayDot"
    static let dayDetail = "header.dayDetail"
    static let more = "header.more"
    static let searchButton = "header.search"
    static let settingsButton = "header.settings"
    static let projectSheet = "project.sheet"
    static let projectDone = "project.done"
    static let projectCompleted = "project.completed"
    static let detailsDeadline = "details.deadline"
    static let detailsSave = "details.save"
    static let detailsCancel = "details.cancel"
    static let detailsNumber = "details.number"
    static let detailsAddNote = "details.addNote"
    static let sampleBanner = "sample.banner"
    static let searchField = "search.field"
    static let searchFirstResult = "search.firstResult"
    static let searchDone = "search.done"
    static let settingsBoard = "settings.board"
    /// Anchors put on several views that ring all of them together
    /// (a group of rows), not just the topmost.
    static let spanning: Set<String> = [settingsBoard]
    static let settingsLearn = "settings.learn"
    static let settingsDone = "settings.done"
    static let meetingsButton = "header.meetings"
    static let meetingsRecord = "meetings.record"
    static let meetingsJoin = "meetings.join"
    static let meetingsDone = "meetings.done"
    static let meetingsSensitive = "meetings.sensitive"
    /// The calendar (Labs).
    static let calendarWeek = "header.calendar"
    static let calendarToday = "header.calendarToday"
    static let calendarMonth = "calendar.month"
    static let calendarDay = "calendar.day"
    static let calendarDone = "calendar.done"
    static let dateButton = "board.date."

    static let all: [String] = [
        card, cardHeader, addTodo, projectContext, later, row, check,
        todayDot, dayDetail, more, searchButton, settingsButton,
        projectSheet, projectDone, projectCompleted, detailsDeadline, detailsSave, detailsCancel,
        detailsNumber, detailsAddNote, sampleBanner,
        searchField, searchFirstResult, searchDone,
        settingsBoard, settingsLearn, settingsDone,
        meetingsButton, meetingsRecord, meetingsJoin, meetingsDone, meetingsSensitive,
        calendarWeek, calendarToday, calendarMonth, calendarDay, calendarDone, dateButton,
    ]

    /// Whether a chapter's anchor (after any suffix) names a known anchor.
    static func isKnown(_ anchor: String) -> Bool {
        all.contains { known in
            known.hasSuffix(".") ? anchor.hasPrefix(known) && anchor.count > known.count : anchor == known
        }
    }
}
