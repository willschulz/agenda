import SwiftUI
import UIKit

/// Fire-and-forget hook for Learn Agenda: call where the person does a thing
/// a step can wait for (`Tutorial.emit("todoStarted", todo.id)`). It does
/// nothing unless the tour is running.
enum Tutorial {
    static func emit(_ event: String, _ param: String? = nil, value: String? = nil) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { TutorialCenter.shared.emit(event, param, value: value) }
        } else {
            DispatchQueue.main.async { TutorialCenter.shared.emit(event, param, value: value) }
        }
    }
}

/// The events chapters can wait for (`completeOn`). A unit test checks the
/// chapters use only these.
enum TutorialEvent {
    static let all: Set<String> = [
        "todoCreated", "macConfirmed", "todoStarted", "todoCompleted",
        "movedToLater", "laterOpened", "detailsOpened", "deadlineOn",
        "detailsSaved", "detailsClosed", "zoomedOut", "zoomedIn",
        "dayOpened", "dayClosed", "headerExpanded", "searchOpened",
        "searchResults", "searchClosed", "projectOpened", "projectClosed",
        "settingsOpened", "settingsClosed", "boardRefreshed", "meetingsOpened",
        "meetingsClosed", "meetingMarkedSensitive", "calendarOpened", "calendarClosed", "dayPlanned",
    ]
}

/// The one thing the board needs to know about the tour: whether it runs
/// (anchors only track their frames then). Kept apart from
/// `TutorialCenter`, whose frequent changes must not redraw the board.
@MainActor
final class TutorialPresence: ObservableObject {
    static let shared = TutorialPresence()
    @Published fileprivate(set) var active = false
    /// The first-run offer is showing on the board.
    @Published fileprivate(set) var offerVisible = false
}

/// Runs Learn Agenda: which chapter and step is showing, where its anchor is
/// on screen, and the overlay window that dims the app, rings the control
/// and shows the card.
@MainActor
final class TutorialCenter: ObservableObject {
    static let shared = TutorialCenter()

    enum Phase: Equatable {
        /// Closing sheets and bringing the board home before step one.
        case arriving
        case step
        case chapterDone
    }

    let content: TutorialContent

    @Published private(set) var isRunning = false
    @Published private(set) var phase: Phase = .step
    @Published private(set) var chapter: TutorialChapter?
    @Published private(set) var steps: [TutorialStep] = []
    @Published private(set) var stepIndex = 0
    /// The ringed control's frame in screen points (with padding), or nil.
    @Published private(set) var spotlight: CGRect?
    /// Frames the card must keep off besides the spotlight: popovers, short
    /// sheets the step opened.
    @Published private(set) var keepClear: [CGRect] = []
    @Published private(set) var anchorMissing = false
    /// The current step's todo hasn't been confirmed by the Mac yet.
    @Published private(set) var waitingForMac = false
    /// A todo's touch-and-hold menu is open: the overlay steps aside.
    @Published private(set) var menuShowing = false
    @Published private(set) var completed: Set<String>
    @Published private(set) var keyboardTop: CGFloat?
    @Published var offerDismissed: Bool {
        didSet {
            defaults.set(offerDismissed, forKey: Keys.offerDismissed)
            updatePresence()
        }
    }
    /// Bumped when a touch lands where the step holds it back.
    @Published private(set) var nudgeCount = 0

    /// Card frame in screen points, measured by the overlay (hit testing).
    var cardFrame: CGRect = .zero
    /// The board's first project (id, name): where chapters add todos.
    var firstProject: (id: String, name: String)?
    /// Whether a todo must wait for the Mac before its next change.
    var isPending: (String) -> Bool = { _ in false }
    /// Asks iCloud for news now (used while a step waits for the Mac).
    var syncNow: () -> Void = {}
    /// Ids of todos added during the current chapter, by step `remember`.
    private(set) var made: [String: String] = [:]
    private(set) var recentEvents: [String] = []

    private let defaults = UserDefaults.standard
    private var actions: [String: () -> Void] = [:]
    private var probes: [String: [WeakView]] = [:]
    private var window: TutorialOverlayWindow?
    private var displayLink: CADisplayLink?
    private var anchorDeadline: Date?
    private var scrolledForStep: String?
    private var advancing = false
    private var lastSyncRequest = Date.distantPast
    private var keyboardObservers: [NSObjectProtocol] = []

    private enum Keys {
        static let completed = "agenda.tutorial.completed"
        static let offerDismissed = "agenda.tutorial.offerDismissed"
    }

    private init() {
        content = TutorialContent.loadBundled()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestTutorialReset") {
            UserDefaults.standard.removeObject(forKey: Keys.completed)
            UserDefaults.standard.removeObject(forKey: Keys.offerDismissed)
        }
        #endif
        completed = Set(UserDefaults.standard.stringArray(forKey: Keys.completed) ?? [])
        offerDismissed = UserDefaults.standard.bool(forKey: Keys.offerDismissed)
        let center = NotificationCenter.default
        keyboardObservers = [
            center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
                guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                MainActor.assumeIsolated {
                    let screen = UIScreen.main.bounds
                    self?.keyboardTop = frame.minY < screen.maxY - 1 ? frame.minY : nil
                }
            },
            center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keyboardTop = nil }
            },
        ]
    }

    // MARK: - Progress

    /// The board on screen is Try a sample board (no Mac, so no Meetings).
    @Published var onSampleBoard = false

    /// The chapters offered now: a Labs feature's only while it's on, and
    /// one that needs the Mac only on a real board.
    var chapters: [TutorialChapter] {
        content.chapters.filter { $0.isAvailable(onSampleBoard: onSampleBoard) }
    }

    var allDone: Bool { chapters.allSatisfy { completed.contains($0.id) } }

    /// The first chapter not finished yet, for Resume.
    var nextChapter: TutorialChapter? {
        chapters.first { !completed.contains($0.id) }
    }

    /// The first-run offer: until dismissed or the tour started, on a board
    /// (the tour needs a project to work on).
    var showsOffer: Bool {
        !offerDismissed && !isRunning && completed.isEmpty
    }

    func updatePresence() {
        let presence = TutorialPresence.shared
        if presence.active != isRunning { presence.active = isRunning }
        if presence.offerVisible != showsOffer { presence.offerVisible = showsOffer }
    }

    // MARK: - What screens offer

    /// A screen offers an action the engine can run ("closeSheets",
    /// "boardHome", "collapseHeader"). The latest registration wins.
    func register(action name: String, _ run: @escaping () -> Void) {
        actions[name] = run
    }

    func registerProbe(_ id: String, view: UIView) {
        var list = (probes[id] ?? []).filter { $0.view != nil && $0.view !== view }
        list.append(WeakView(view: view))
        probes[id] = list
    }

    func unregisterProbe(_ id: String, view: UIView) {
        probes[id] = probes[id]?.filter { $0.view != nil && $0.view !== view }
    }

    // MARK: - Running

    var currentStep: TutorialStep? {
        guard phase == .step, steps.indices.contains(stepIndex) else { return nil }
        return steps[stepIndex]
    }

    func start(chapterId: String? = nil) {
        guard firstProject != nil else { return }
        guard let target = chapterId.flatMap({ id in chapters.first { $0.id == id } })
            ?? nextChapter ?? chapters.first else { return }
        offerDismissed = true
        isRunning = true
        updatePresence()
        showWindow()
        begin(target)
    }

    func exit() {
        guard isRunning else { return }
        isRunning = false
        chapter = nil
        steps = []
        spotlight = nil
        keepClear = []
        anchorMissing = false
        waitingForMac = false
        menuShowing = false
        made = [:]
        hideWindow()
        updatePresence()
    }

    func next() {
        guard isRunning else { return }
        switch phase {
        case .arriving:
            return
        case .chapterDone:
            if let following = followingChapter() {
                begin(following)
            } else {
                exit()
            }
        case .step:
            advance()
        }
    }

    func back() {
        guard isRunning, phase == .step else { return }
        // Skip back over steps that would be skipped again.
        var index = stepIndex - 1
        while index >= 0, shouldSkip(steps[index]) { index -= 1 }
        guard index >= 0 else { return }
        enterStep(index)
    }

    func skipChapter() {
        guard isRunning else { return }
        if let following = followingChapter() {
            begin(following)
        } else {
            exit()
        }
    }

    /// Chapter `id`'s position in the map, for the card's header.
    var chapterNumber: Int {
        guard let chapter else { return 0 }
        return (chapters.firstIndex { $0.id == chapter.id } ?? 0) + 1
    }

    var followingChapterTitle: String? {
        followingChapter()?.title
    }

    func emit(_ event: String, _ param: String?, value: String? = nil) {
        guard isRunning else { return }
        recentEvents.append([event, param].compactMap { $0 }.joined(separator: ":"))
        if recentEvents.count > 50 { recentEvents.removeFirst(recentEvents.count - 50) }
        guard let step = currentStep, !advancing, step.completeOn == event else { return }
        if let expected = step.param, resolve(expected) != param { return }
        if let key = step.remember, let value { made[key] = value }
        complete(step)
    }

    func nudge() { nudgeCount += 1 }

    // MARK: - Templates

    /// Fills `{project}`, `{projectName}` and `{made:key}`.
    func resolve(_ text: String) -> String {
        guard text.contains("{") else { return text }
        var out = text
        out = out.replacingOccurrences(of: "{project}", with: firstProject?.id ?? "")
        out = out.replacingOccurrences(of: "{projectName}", with: firstProject?.name ?? "your first project")
        while let open = out.range(of: "{made:"), let close = out.range(of: "}", range: open.upperBound..<out.endIndex) {
            let key = String(out[open.upperBound..<close.lowerBound])
            out.replaceSubrange(open.lowerBound..<close.upperBound, with: made[key] ?? "unknown")
        }
        return out
    }

    // MARK: - Internals

    private func complete(_ step: TutorialStep) {
        advancing = true
        AgendaHaptics.success()
        // A beat so the person sees what their action did before the card moves.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            self.advancing = false
            guard self.currentStep?.id == step.id else { return }
            self.advance()
        }
    }

    private func followingChapter() -> TutorialChapter? {
        guard let chapter, let i = chapters.firstIndex(where: { $0.id == chapter.id }) else { return nil }
        return chapters.dropFirst(i + 1).first { !completed.contains($0.id) }
            ?? chapters.dropFirst(i + 1).first
    }

    private func begin(_ target: TutorialChapter) {
        chapter = target
        steps = target.steps
        stepIndex = 0
        spotlight = nil
        keepClear = []
        anchorMissing = false
        waitingForMac = false
        made = [:]
        phase = .arriving
        // Every chapter starts on the board at 100%, scrolled home.
        for name in ["closeSheets", "collapseHeader", "boardHome"] { actions[name]?() }
        dismissKeyboard()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, self.isRunning, self.chapter?.id == target.id, self.phase == .arriving else { return }
            // The first step may be one this board skips (the sample's banner).
            self.stepIndex = -1
            self.advance()
        }
    }

    private func advance() {
        var index = stepIndex + 1
        while index < steps.count, shouldSkip(steps[index]) { index += 1 }
        if index < steps.count {
            enterStep(index)
        } else {
            finishChapter()
        }
    }

    private func shouldSkip(_ step: TutorialStep) -> Bool {
        if let id = step.skipIfVisible, visibleFrame(of: resolve(id)) != nil { return true }
        if let id = step.onlyIfPresent, !isPresent(resolve(id)) { return true }
        return false
    }

    /// Whether a view with this anchor is drawn, even scrolled out of view
    /// or still sliding in with its sheet.
    private func isPresent(_ id: String) -> Bool {
        probes[id]?.contains { box in
            guard let view = box.view, let host = view.window else { return false }
            return !host.isHidden && !(host is TutorialOverlayWindow) && !view.isHiddenInHierarchy
        } ?? false
    }

    private func enterStep(_ index: Int) {
        phase = .step
        stepIndex = index
        spotlight = nil
        keepClear = []
        anchorMissing = false
        scrolledForStep = nil
        guard let step = currentStep else { return }
        anchorDeadline = step.anchor == nil ? nil : Date().addingTimeInterval(5)
        for name in (step.onStart ?? "").split(separator: " ").map(String.init) {
            if name == "dismissKeyboard" { dismissKeyboard() } else { actions[name]?() }
        }
        refresh()
    }

    private func finishChapter() {
        guard let chapter else { return }
        completed.insert(chapter.id)
        defaults.set(Array(completed).sorted(), forKey: Keys.completed)
        phase = .chapterDone
        spotlight = nil
        keepClear = []
        waitingForMac = false
        updatePresence()
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: - Overlay window and tracking

    private func showWindow() {
        if window == nil {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.session.role == .windowApplication && $0.activationState != .background })
            else { return }
            let overlay = TutorialOverlayWindow(windowScene: scene)
            overlay.tutorial = self
            let host = UIHostingController(rootView: TutorialOverlayView(center: self))
            host.view.backgroundColor = .clear
            overlay.rootViewController = host
            overlay.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 5)
            overlay.backgroundColor = .clear
            window = overlay
        }
        window?.isHidden = false
        if displayLink == nil {
            let link = CADisplayLink(target: DisplayLinkTarget { [weak self] in self?.refresh() },
                                     selector: #selector(DisplayLinkTarget.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    private func hideWindow() {
        displayLink?.invalidate()
        displayLink = nil
        window?.isHidden = true
        window = nil
    }

    private func refresh() {
        let menu = contextMenuVisible()
        if menu != menuShowing {
            menuShowing = menu
            #if DEBUG
            print("Tutorial: menu \(menu ? "shown" : "gone")")
            #endif
        }
        guard let step = currentStep else {
            if spotlight != nil { spotlight = nil }
            return
        }
        // The Mac's confirmation: wait, asking iCloud now and then.
        let watched = step.completeOn == "macConfirmed" ? step.param : step.waitsForMac
        if let watched {
            let pending = isPending(resolve(watched))
            if pending != waitingForMac { waitingForMac = pending }
            if pending, Date().timeIntervalSince(lastSyncRequest) > 5 {
                lastSyncRequest = Date()
                syncNow()
            }
            if !pending, step.completeOn == "macConfirmed", !advancing {
                complete(step)
            }
        } else if waitingForMac {
            waitingForMac = false
        }
        let clear = presentedFrames()
        if clear != keepClear { keepClear = clear }
        guard let raw = step.anchor else {
            if spotlight != nil { spotlight = nil }
            return
        }
        let id = resolve(raw)
        let padding = CGFloat(step.padding ?? 4)
        if let rect = visibleFrame(of: id) {
            let padded = rect.insetBy(dx: -padding, dy: -padding)
            if spotlight.map({ !$0.isClose(to: padded) }) ?? true {
                spotlight = padded
            }
            if anchorMissing { anchorMissing = false }
        } else {
            if spotlight != nil { spotlight = nil }
            if scrolledForStep != step.id, scrollIntoView(id) {
                scrolledForStep = step.id
            }
            if let deadline = anchorDeadline, Date() > deadline, !anchorMissing {
                anchorMissing = true
            }
        }
    }

    /// The anchor's on-screen frame, when enough of it shows: it must lie
    /// inside every scroll view around it (the board scrolls under the
    /// header) and inside the screen.
    func visibleFrame(of id: String) -> CGRect? {
        guard let list = probes[id] else { return nil }
        let screen = UIScreen.main.bounds
        let spans = TutorialAnchorID.spanning.contains(id)
        var best: CGRect?
        for box in list {
            guard let view = box.view, let host = view.window, !host.isHidden,
                  !(host is TutorialOverlayWindow), !view.isHiddenInHierarchy
            else { continue }
            let rect = view.convert(view.bounds, to: nil)
            guard rect.width > 2, rect.height > 2 else { continue }
            var visible = rect.intersection(screen)
            var ancestor = view.superview
            while let current = ancestor {
                if current is UIScrollView {
                    visible = visible.intersection(current.convert(current.bounds, to: nil))
                }
                ancestor = current.superview
            }
            guard !visible.isNull, visible.height >= min(rect.height, 24) * 0.8,
                  visible.width >= min(rect.width, 24) * 0.8 else { continue }
            if spans {
                best = best.map { $0.union(visible) } ?? visible
            } else if best.map({ visible.minY < $0.minY - 1 }) ?? true {
                best = visible
            }
        }
        return best
    }

    /// Scrolls the scroll views around an off-screen anchor so it shows.
    private func scrollIntoView(_ id: String) -> Bool {
        guard let view = probes[id]?.compactMap(\.view).first(where: { $0.window != nil }) else { return false }
        var ancestor = view.superview
        var moved = false
        while let current = ancestor {
            if let scroll = current as? UIScrollView {
                let rect = view.convert(view.bounds, to: scroll).insetBy(dx: 0, dy: -60)
                scroll.scrollRectToVisible(rect, animated: true)
                moved = true
            }
            ancestor = current.superview
        }
        return moved
    }

    /// Popovers and short sheets on screen: the card never covers them.
    private func presentedFrames() -> [CGRect] {
        let screen = UIScreen.main.bounds
        var frames: [CGRect] = []
        for window in appWindows() {
            var controller = window.rootViewController?.presentedViewController
            while let current = controller {
                if !current.isBeingDismissed, let view = current.presentationController?.presentedView ?? current.view,
                   view.window != nil {
                    let frame = view.convert(view.bounds, to: nil)
                    let isPopover = current.presentationController is UIPopoverPresentationController
                        || current.modalPresentationStyle == .popover
                    if isPopover || frame.height < screen.height * 0.62 {
                        frames.append(frame.intersection(screen))
                    }
                }
                controller = current.presentedViewController
            }
        }
        return frames
    }

    private func appWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { !($0 is TutorialOverlayWindow) && !$0.isHidden }
    }

    /// A touch-and-hold menu is up (UIKit draws it in a container of its own).
    private func contextMenuVisible() -> Bool {
        func isMenu(_ view: UIView) -> Bool {
            !view.isHidden && view.alpha > 0.01 && view.bounds.width > 0
                && NSStringFromClass(type(of: view)).contains("ContextMenu")
        }
        for window in appWindows() {
            if isMenu(window) { return true }
            for child in window.subviews {
                if isMenu(child) { return true }
                if child.subviews.contains(where: isMenu) { return true }
            }
        }
        return false
    }
}

/// The overlay's window, above the app's sheets. Touches inside the ring
/// (and everywhere, on free steps) reach the app; the card takes its own;
/// anything else is held back.
final class TutorialOverlayWindow: UIWindow {
    weak var tutorial: TutorialCenter?

    /// Never key: the app's window keeps the keyboard.
    override var canBecomeKey: Bool { false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let center = tutorial, center.isRunning else { return nil }
        if center.menuShowing { return nil }
        let hit = super.hitTest(point, with: event)
        let screenPoint = convert(point, to: nil)
        if center.cardFrame.contains(screenPoint) { return hit }
        if center.phase == .arriving { return nil }
        if center.phase == .step {
            if center.currentStep?.allowOutsideTouches == true { return nil }
            if let spot = center.spotlight, spot.contains(screenPoint) { return nil }
            // A sheet the step is about (or a missing anchor): don't trap the person.
            if center.keepClear.contains(where: { $0.contains(screenPoint) }) { return nil }
            if center.anchorMissing { return nil }
        }
        if event?.type == .touches { center.nudge() }
        return rootViewController?.view
    }
}

private final class WeakView {
    weak var view: UIView?
    init(view: UIView) { self.view = view }
}

private final class DisplayLinkTarget {
    let onTick: () -> Void
    init(_ onTick: @escaping () -> Void) { self.onTick = onTick }
    @objc func tick() { onTick() }
}

private extension UIView {
    var isHiddenInHierarchy: Bool {
        var view: UIView? = self
        while let current = view {
            if current.isHidden || current.alpha < 0.01 { return true }
            view = current.superview
        }
        return false
    }
}

private extension CGRect {
    func isClose(to other: CGRect) -> Bool {
        abs(minX - other.minX) < 0.5 && abs(minY - other.minY) < 0.5
            && abs(width - other.width) < 0.5 && abs(height - other.height) < 0.5
    }
}

// MARK: - Anchors

private struct TutorialAnchorsActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set while Learn Agenda runs; anchors only track frames then.
    var tutorialAnchorsActive: Bool {
        get { self[TutorialAnchorsActiveKey.self] }
        set { self[TutorialAnchorsActiveKey.self] = newValue }
    }
}

/// Marks a control the tour can ring: an invisible probe view behind it,
/// whose frame the engine reads while the tour runs. Accessibility
/// identifiers stay as they are (other UI tests find controls by them).
private struct TutorialAnchorModifier: ViewModifier {
    @Environment(\.tutorialAnchorsActive) private var active
    let id: String?

    func body(content: Content) -> some View {
        content.background {
            if active, let id {
                TutorialAnchorProbe(id: id)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension View {
    func tutorialAnchor(_ id: String?) -> some View {
        modifier(TutorialAnchorModifier(id: id))
    }
}

private struct TutorialAnchorProbe: UIViewRepresentable {
    let id: String

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.backgroundColor = .clear
        view.anchorId = id
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.anchorId = id
    }

    final class ProbeView: UIView {
        var anchorId: String = "" {
            didSet {
                guard oldValue != anchorId else { return }
                if !oldValue.isEmpty { TutorialCenter.shared.unregisterProbe(oldValue, view: self) }
                if window != nil { TutorialCenter.shared.registerProbe(anchorId, view: self) }
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard !anchorId.isEmpty else { return }
            if window != nil {
                TutorialCenter.shared.registerProbe(anchorId, view: self)
            } else {
                TutorialCenter.shared.unregisterProbe(anchorId, view: self)
            }
        }
    }
}
