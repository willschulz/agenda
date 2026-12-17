import os
import SwiftUI
import UIKit

/// Marks each pinch as an animation interval, so Instruments and the
/// pinch performance UI test can count dropped frames during it.
@MainActor
enum AgendaBoardSignposts {
    private static let signposter = OSSignposter(subsystem: "com.willschulz.Agenda.iOS", category: "Board")
    private static var interval: OSSignpostIntervalState?

    static func pinchBegan() {
        if let interval { signposter.endInterval("pinch", interval) }
        interval = signposter.beginAnimationInterval("pinch")
    }

    static func pinchEnded() {
        guard let interval else { return }
        signposter.endInterval("pinch", interval)
        Self.interval = nil
    }
}

/// Finds the UIScrollViews behind the board's SwiftUI scroll views, so a
/// zoom can keep the spot under the fingers where it was.
@MainActor
final class AgendaScrollRegistry {
    weak var vertical: UIScrollView?

    /// The view holding the board's content inside the vertical scroll
    /// view. A finger pinch transforms its layer directly, so SwiftUI does
    /// no work per frame.
    var content: UIView? {
        guard let vertical else { return nil }
        let candidates = vertical.subviews.filter {
            !$0.isHidden && $0.frame.minX == 0 && $0.frame.minY == 0 && $0.bounds.height > 0
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
    private let rows = NSMapTable<NSString, UIScrollView>.strongToWeakObjects()

    func registerRow(_ key: String, _ scrollView: UIScrollView) {
        rows.setObject(scrollView, forKey: key as NSString)
    }

    func row(_ key: String) -> UIScrollView? {
        rows.object(forKey: key as NSString)
    }

    var allRows: [UIScrollView] {
        rows.objectEnumerator()?.allObjects.compactMap { $0 as? UIScrollView } ?? []
    }
}

private struct AgendaScrollProbe: UIViewRepresentable {
    let register: (UIScrollView) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.register = register
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.register = register
        uiView.findScrollView()
    }

    final class ProbeView: UIView {
        var register: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            findScrollView()
        }

        func findScrollView() {
            var view = superview
            while let current = view {
                if let scrollView = current as? UIScrollView {
                    register?(scrollView)
                    return
                }
                view = current.superview
            }
        }
    }
}

struct AgendaBoardView: View {
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let presentation: AgendaBoardPresentation
    /// Pull to refresh: a sync check (the board doesn't observe sync itself).
    var refresh: () async -> Void = {}

    @AppStorage("agenda.mobile.boardZoom") private var storedZoom = 1.0
    /// The pinch in progress. Only the small views that draw it read it, so
    /// a pinch frame redraws a transform, not the whole board.
    @State private var live = AgendaLivePinch()
    @State private var isPinching = false
    @State private var showZoomPill = false
    @State private var pillTask: Task<Void, Never>?
    @State private var registry = AgendaScrollRegistry()
    @State private var lastSnapped = false
    @State private var pinch = AgendaPinchHandler()

    private var zoom: CGFloat { clamp(CGFloat(storedZoom)) }

    /// The closest zoom: one card fills the screen's width, with the same
    /// margin on both sides.
    private var maximumZoom: CGFloat {
        guard viewportWidth.isFinite, viewportWidth > 0 else {
            return AgendaBoardScale.maximumZoom
        }
        let unit = boardScale(1)
        let fit = viewportWidth / (unit.cardWidth + 2 * unit.s(AgendaBoardRow.margin))
        return min(AgendaBoardScale.maximumZoom, max(1, fit))
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(maximumZoom, max(AgendaBoardScale.minimumZoom, value))
    }

    private var typeFactor: CGFloat {
        switch dynamicTypeSize {
        case .xSmall: 0.88
        case .small: 0.92
        case .medium: 0.96
        case .large: 1
        case .xLarge: 1.08
        case .xxLarge: 1.16
        case .xxxLarge: 1.24
        default: 1.36
        }
    }

    @State private var viewportWidth: CGFloat = .infinity

    private func boardScale(_ zoom: CGFloat) -> AgendaBoardScale {
        AgendaBoardScale(
            zoom: zoom,
            typeFactor: typeFactor,
            maxCardWidth: max(240, viewportWidth - 36)
        )
    }

    /// The screen's side safe areas (landscape: the camera and the home
    /// indicator's side). The board runs under them, so it fills the screen,
    /// and its rows start and end clear of them.
    @State private var side = AgendaBoardSideInsets()

    var body: some View {
        GeometryReader { outer in
            boardBody
                .ignoresSafeArea(.container, edges: [.bottom, .horizontal])
                .onAppear { side = AgendaBoardSideInsets(outer.safeAreaInsets) }
                .onChange(of: outer.safeAreaInsets) { _, insets in
                    side = AgendaBoardSideInsets(insets)
                }
        }
    }

    private var boardBody: some View {
        GeometryReader { geometry in
            let scale = boardScale(zoom)
            ScrollView(.vertical) {
                // Eager, so the rest of the board is already there when a
                // pinch shrinks it into view.
                VStack(alignment: .leading, spacing: scale.s(26)) {
                    ForEach(presentation.sections) { section in
                        AgendaBoardRow(
                            section: section,
                            registry: registry,
                            zoomIntoCard: { index, frame in
                                zoomIntoCard(
                                    rowKey: section.key,
                                    index: index,
                                    frame: frame,
                                    viewport: geometry.size
                                )
                            }
                        )
                    }
                }
                .padding(.top, scale.s(14))
                .padding(.bottom, scale.s(40) + 60)
                .modifier(AgendaLivePinchEffect(live: live))
                .background(
                    AgendaScrollProbe { scrollView in
                        registry.vertical = scrollView
                        pinch.install(on: scrollView)
                    }
                        .frame(width: 0, height: 0)
                )
            }
            .scrollIndicators(.hidden)
            .refreshable { await refresh() }
            .scrollDisabled(isPinching)
            .scrollClipDisabled()
            .environment(\.agendaBoardScale, scale)
            .environment(\.agendaBoardSideInsets, side)
            .coordinateSpace(.named("agenda-board-viewport"))
            .contentShape(Rectangle())
            .onAppear {
                configurePinch()
                viewportWidth = geometry.size.width - side.total
                registerTutorialHome(viewport: geometry.size)
                #if DEBUG
                // Screenshots of a pinch in progress: hold the live preview
                // at this scale, around the middle of the screen.
                let held = UserDefaults.standard.double(forKey: "AgendaHoldPinch")
                if held > 0 {
                    live.anchor = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    isPinching = true
                    live.scale = held
                    if UserDefaults.standard.bool(forKey: "AgendaHoldPinchOnLayer") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            live.start = AgendaPinchStart(registry: registry)
                            live.layerView = registry.content
                            live.applyToLayer()
                        }
                    }
                }
                #endif
            }
            .onChange(of: geometry.size.width) { _, width in viewportWidth = width - side.total }
            .onChange(of: side) { _, side in viewportWidth = geometry.size.width - side.total }
            .overlay(alignment: .bottom) {
                if showZoomPill || isPinching {
                    AgendaZoomPill(live: live, zoom: zoom, clamp: clamp) {
                        animateZoom(
                            to: 1,
                            anchor: CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
                        )
                    }
                        .padding(.bottom, 18)
                        .transition(.opacity)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .agendaBoardZoomCommand)) { note in
                guard let command = note.object as? AgendaBoardZoomCommand else { return }
                let target: CGFloat
                switch command {
                case .actualSize: target = 1
                case .zoomIn: target = zoom * 1.25
                case .zoomOut: target = zoom / 1.25
                }
                animateZoom(
                    to: clamp(target),
                    anchor: CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
                )
            }
        }
        .clipped()
        .accessibilityIdentifier("agenda-board")
    }

    /// Learn Agenda starts each chapter here: 100%, scrolled to the top,
    /// every row at its start.
    private func registerTutorialHome(viewport: CGSize) {
        TutorialCenter.shared.register(action: "boardHome") {
            let scrollHome = {
                if let vertical = registry.vertical {
                    vertical.setContentOffset(
                        CGPoint(x: 0, y: -vertical.adjustedContentInset.top), animated: true
                    )
                }
                for row in registry.allRows where row.contentOffset.x != 0 {
                    row.setContentOffset(.zero, animated: true)
                }
            }
            if abs(zoom - 1) > 0.001 {
                animateZoom(to: 1, anchor: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: scrollHome)
            } else {
                scrollHome()
            }
        }
    }

    // MARK: Pinch

    private func configurePinch() {
        pinch.began = { location in
            AgendaBoardSignposts.pinchBegan()
            isPinching = true
            live.anchor = location
            live.drift = .zero
            live.start = AgendaPinchStart(registry: registry)
            live.layerView = registry.content
            if board.editingTodoID != nil { board.editingTodoID = nil }
            lastSnapped = abs(zoom - 1) < 0.001
            for row in registry.allRows { row.panGestureRecognizer.isEnabled = false }
        }
        pinch.changed = { magnification, location in
            // The board follows the fingers as they move, as well as apart.
            live.drift = CGPoint(x: location.x - live.anchor.x, y: location.y - live.anchor.y)
            var factor = magnification
            let lower = AgendaBoardScale.minimumZoom / zoom
            let upper = maximumZoom / zoom
            // Resist past the limits instead of stopping dead.
            if factor < lower { factor = lower * pow(factor / lower, 0.25) }
            if factor > upper { factor = upper * pow(factor / upper, 0.25) }
            let snapped = abs(zoom * factor - 1) < 0.04
            if snapped, !lastSnapped { AgendaHaptics.tick() }
            lastSnapped = snapped
            live.scale = factor
            live.applyToLayer()
        }
        pinch.ended = {
            AgendaBoardSignposts.pinchEnded()
            for row in registry.allRows { row.panGestureRecognizer.isEnabled = true }
            var target = clamp(zoom * live.scale)
            if abs(target - 1) < 0.04 { target = 1 }
            if abs(target - zoom * live.scale) > 0.001 {
                // Settle back inside the limits (or onto 100%) first.
                live.scale = target / zoom
                live.applyToLayer(animated: true) {
                    commitZoom(to: target)
                }
            } else {
                commitZoom(to: target)
            }
        }
    }

    /// Apply the new zoom to the layout, then move every scroll view so the
    /// point under `anchor` stays put. Everything on the board scales with
    /// the zoom, so this matches what the pinch preview showed.
    private func commitZoom(
        to target: CGFloat,
        alignRow: (key: String, index: Int)? = nil
    ) {
        let oldZoom = zoom
        let ratio = target / oldZoom
        let vertical = registry.vertical
        let oldY = vertical?.contentOffset.y ?? 0
        let rowOffsets = registry.allRows.map { ($0, $0.contentOffset.x) }
        // Land exactly where the preview showed the board.
        let shift = live.start.translation(scale: ratio, anchor: live.anchor, drift: live.drift)

        // The relayout at the new size and the scroll corrections that keep
        // the spot under the fingers can land on different frames. Cover the
        // board with a picture of the preview until both are done, so the
        // in-between frame never shows.
        let cover = vertical?.superview.flatMap { host -> UIView? in
            guard let vertical, let picture = vertical.snapshotView(afterScreenUpdates: false)
            else { return nil }
            picture.frame = vertical.frame
            picture.isUserInteractionEnabled = false
            host.addSubview(picture)
            return picture
        }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        let interactive = AgendaBoardScale.interactiveZoom - 0.001
        if oldZoom >= interactive, target < interactive {
            Tutorial.emit("zoomedOut")
        } else if oldZoom < interactive, target >= interactive {
            Tutorial.emit("zoomedIn")
        }
        withTransaction(transaction) {
            storedZoom = Double(target)
            live.reset()
            isPinching = false
        }
        live.releaseLayer()
        flashZoomPill()

        DispatchQueue.main.async {
            defer {
                // One more frame for the corrected layout to reach the
                // screen, then let go of the cover.
                DispatchQueue.main.async { cover?.removeFromSuperview() }
            }
            if let vertical {
                vertical.layoutIfNeeded()
                let maxY = max(0, vertical.contentSize.height - vertical.bounds.height
                    + vertical.adjustedContentInset.bottom)
                let y = oldY - shift.y
                vertical.setContentOffset(
                    CGPoint(x: vertical.contentOffset.x,
                            y: min(maxY, max(-vertical.adjustedContentInset.top, y))),
                    animated: false
                )
            }
            // Keep the spot under the fingers, then settle each row on the
            // nearest card edge so no row is left showing half a card.
            let step = boardScale(target).cardStep
            for (row, oldX) in rowOffsets {
                row.layoutIfNeeded()
                let maxX = max(0, row.contentSize.width - row.bounds.width)
                let x = AgendaCardSnap.nearest(
                    // The side inset doesn't scale with the zoom, as the
                    // preview's did.
                    to: oldX * ratio - shift.x - (ratio - 1) * side.leading,
                    step: step,
                    maxX: maxX
                )
                row.setContentOffset(CGPoint(x: x, y: row.contentOffset.y), animated: false)
            }
            if let alignRow, let row = registry.row(alignRow.key) {
                let x = CGFloat(alignRow.index) * step
                let maxX = max(0, row.contentSize.width - row.bounds.width)
                row.setContentOffset(
                    CGPoint(x: min(maxX, max(0, x)), y: 0),
                    animated: false
                )
            }
        }
    }

    private func animateZoom(
        to target: CGFloat,
        anchor: CGPoint,
        alignRow: (key: String, index: Int)? = nil
    ) {
        guard abs(target - zoom) > 0.001 else {
            flashZoomPill()
            return
        }
        live.anchor = anchor
        live.drift = .zero
        live.start = AgendaPinchStart(registry: registry)
        if board.editingTodoID != nil { board.editingTodoID = nil }
        withAnimation(.smooth(duration: 0.3)) {
            live.scale = target / zoom
        } completion: {
            commitZoom(to: target, alignRow: alignRow)
        }
    }

    /// In the overview, tapping a card zooms in to it.
    /// The anchor is chosen so the card ends up at the row's leading edge,
    /// with its top in view.
    private func zoomIntoCard(rowKey: String, index: Int, frame: CGRect, viewport: CGSize) {
        AgendaHaptics.tap()
        let target: CGFloat = 1
        let ratio = target / zoom
        guard ratio > 1.001 else { return }
        let finalOrigin = CGPoint(
            x: side.leading + boardScale(target).s(AgendaBoardRow.margin),
            y: min(max(frame.minY, 12), 140)
        )
        let anchor = CGPoint(
            x: (finalOrigin.x - frame.minX * ratio) / (1 - ratio),
            y: (finalOrigin.y - frame.minY * ratio) / (1 - ratio)
        )
        animateZoom(to: target, anchor: anchor, alignRow: (rowKey, index))
    }

    private func flashZoomPill() {
        withAnimation(.easeOut(duration: 0.15)) { showZoomPill = true }
        pillTask?.cancel()
        pillTask = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.3)) { showZoomPill = false }
        }
    }
}

/// The pinch in progress: how far it has scaled, where the fingers started
/// and have moved, and the scroll positions when it began. The preview
/// scales the content (not the screen) around the fingers, so rows and cards
/// outside the old view come into sight as the board shrinks.
@Observable
final class AgendaLivePinch {
    var scale: CGFloat = 1
    var anchor: CGPoint = .zero
    var drift: CGPoint = .zero
    var start = AgendaPinchStart()
    /// During a finger pinch, the content view whose layer is transformed
    /// directly; nil when SwiftUI draws the zoom (animated zooms, and the
    /// fallback if the content view can't be found).
    @ObservationIgnored weak var layerView: UIView?
    @ObservationIgnored private(set) var drivesLayer = false

    func reset() {
        scale = 1
        drift = .zero
    }

    /// Puts the current pinch on the content layer, bypassing SwiftUI.
    func applyToLayer(animated: Bool = false, completion: (() -> Void)? = nil) {
        guard let view = layerView else {
            completion?()
            return
        }
        if !drivesLayer {
            drivesLayer = true
        }
        // UIKit transforms about the view's centre; the board's transform is
        // about its top-left corner.
        let t = contentTransform
        let c = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let layer = CGAffineTransform(
            a: t.a, b: t.b, c: t.c, d: t.d,
            tx: t.tx + (t.a - 1) * c.x, ty: t.ty + (t.d - 1) * c.y
        )
        if animated {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                view.transform = layer
            } completion: { _ in completion?() }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.transform = layer
            CATransaction.commit()
            completion?()
        }
    }

    /// Hands the zoom back to SwiftUI (called once the layout is at the new
    /// zoom and a cover hides the switch).
    func releaseLayer() {
        defer { layerView = nil }
        guard drivesLayer else { return }
        drivesLayer = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layerView?.transform = .identity
        CATransaction.commit()
        layerView = nil
    }

    /// What SwiftUI draws: identity while a finger pinch drives the layer.
    var transform: CGAffineTransform {
        // Read the pinch first, so SwiftUI keeps observing it.
        let transform = contentTransform
        return layerView == nil ? transform : .identity
    }

    /// Scale the content around the point under the fingers (in content
    /// coordinates), which matches scaling the screen around that point.
    var contentTransform: CGAffineTransform {
        guard abs(scale - 1) > 0.0001 || drift != .zero else { return .identity }
        let shift = start.translation(scale: scale, anchor: anchor, drift: drift)
        return CGAffineTransform(translationX: shift.x, y: shift.y)
            .scaledBy(x: scale, y: scale)
    }
}

/// Applies the live pinch. Its own view, so a pinch frame only re-evaluates
/// this, never the board's rows and cards.
private struct AgendaLivePinchEffect: ViewModifier {
    let live: AgendaLivePinch

    func body(content: Content) -> some View {
        content.transformEffect(live.transform)
    }
}

/// The zoom percentage shown while zooming; tap for 100%.
private struct AgendaZoomPill: View {
    let live: AgendaLivePinch
    let zoom: CGFloat
    let clamp: (CGFloat) -> CGFloat
    let reset: () -> Void

    var body: some View {
        let shown = clamp(zoom * live.scale)
        Button(action: reset) {
            Text("\(Int((shown * 100).rounded()))%")
                .font(.footnote.monospacedDigit().weight(.semibold))
                .foregroundStyle(AgendaPalette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(AgendaPalette.border, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Zoom \(Int((shown * 100).rounded())) percent. Reset to 100 percent")
        .accessibilityIdentifier("zoom-pill")
    }
}

enum AgendaBoardZoomCommand {
    case actualSize, zoomIn, zoomOut
}

extension Notification.Name {
    static let agendaBoardZoomCommand = Notification.Name("AgendaBoardZoomCommand")
}

/// Where the board's scroll views stood when a zoom began, and how the
/// zoomed content should be shifted to keep the fingers' spot in place
/// without opening a gap above the board's top or left of its rows.
struct AgendaPinchStart {
    var offset: CGPoint = .zero
    var insetTop: CGFloat = 0
    var visibleHeight: CGFloat = 0
    var contentHeight: CGFloat = 0
    /// The smallest horizontal offset of any row (usually 0).
    var leastRowOffset: CGFloat = 0

    init() {}

    @MainActor
    init(registry: AgendaScrollRegistry) {
        if let vertical = registry.vertical {
            offset = vertical.contentOffset
            insetTop = vertical.adjustedContentInset.top
            visibleHeight = vertical.bounds.height
                - vertical.adjustedContentInset.top
                - vertical.adjustedContentInset.bottom
            contentHeight = vertical.contentSize.height
        }
        leastRowOffset = registry.allRows.map(\.contentOffset.x).min() ?? 0
    }

    /// Content point c is drawn at `translation + c * scale` (in the
    /// content's own coordinates).
    func translation(scale: CGFloat, anchor: CGPoint, drift: CGPoint = .zero) -> CGPoint {
        var x = (anchor.x + offset.x) * (1 - scale) + drift.x
        var y = (anchor.y + offset.y) * (1 - scale) + drift.y
        // Top: the board's first row may not move below where it rests.
        let top = offset.y + insetTop
        if contentHeight * scale <= visibleHeight {
            y = top
        } else {
            let bottom = top + visibleHeight - contentHeight * scale
            y = min(top, max(bottom, y))
        }
        // Left: a row scrolled to its start may not move right.
        x = min(x, leastRowOffset * scale)
        return CGPoint(x: x, y: y)
    }
}

/// A board row: the serif row title and its count, then the row's cards in
/// a horizontal track.
struct AgendaBoardRow: View {
    /// Space before the first card and after the last, at 100%.
    static let margin: CGFloat = 18

    @Environment(\.agendaBoardScale) private var scale
    @Environment(\.agendaBoardSideInsets) private var side
    let section: AgendaBoardSection
    let registry: AgendaScrollRegistry
    /// Card index and its frame in the board's viewport.
    let zoomIntoCard: (Int, CGRect) -> Void

    /// An empty row's place for cards, like the Mac's dashed card (new
    /// projects are made on the Mac).
    private var emptyCard: some View {
        Text("No projects yet")
            .font(scale.font(13))
            .foregroundStyle(AgendaPalette.faint)
            .frame(width: scale.cardWidth, height: scale.s(88))
            .overlay {
                RoundedRectangle(cornerRadius: scale.s(12), style: .continuous)
                    .strokeBorder(AgendaPalette.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            .accessibilityIdentifier("row-empty-\(section.key)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scale.s(10)) {
            // Top of Mind is the board's unnamed first row, as on the Mac.
            if section.key != AgendaCategory.topOfMind.rawValue {
                HStack(alignment: .firstTextBaseline, spacing: scale.s(10)) {
                    Text(section.title)
                        .font(scale.font(17, weight: .semibold, design: .serif))
                        .foregroundStyle(AgendaPalette.text)
                    Text(section.projects.count == 1 ? "1 project" : "\(section.projects.count) projects")
                        .font(scale.font(12).monospacedDigit())
                        .foregroundStyle(AgendaPalette.faint)
                }
                .padding(.leading, side.leading + scale.s(Self.margin))
                .padding(.trailing, side.trailing + scale.s(Self.margin))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("row-header-\(section.key)")
            }

            ScrollView(.horizontal) {
                // Eager, so every card is measured and the row is as tall as
                // its tallest card.
                HStack(alignment: .top, spacing: scale.s(AgendaBoardScale.cardGap)) {
                    if section.projects.isEmpty { emptyCard }
                    ForEach(Array(section.projects.enumerated()), id: \.element.id) { index, card in
                        AgendaProjectCardView(card: card)
                            .tutorialAnchor(TutorialAnchorID.card + card.project.id)
                            .allowsHitTesting(scale.isInteractive)
                            .overlay {
                                if !scale.isInteractive {
                                    GeometryReader { proxy in
                                        Color.clear
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                zoomIntoCard(
                                                    index,
                                                    proxy.frame(in: .named("agenda-board-viewport"))
                                                )
                                            }
                                    }
                                        .accessibilityLabel("Zoom in to \(card.project.name)")
                                        .accessibilityAddTraits(.isButton)
                                }
                            }
                    }
                }
                .padding(.leading, side.leading + scale.s(Self.margin))
                .padding(.trailing, side.trailing + scale.s(Self.margin))
                .padding(.vertical, scale.s(4))
                .background(
                    AgendaScrollProbe { registry.registerRow(section.key, $0) }
                        .frame(width: 0, height: 0)
                )
            }
            .scrollIndicators(.hidden)
            // Cards past the screen's edge stay drawn, so a pinch out shows
            // the rest of the row; the board itself clips to the screen.
            .scrollClipDisabled()
            .scrollTargetBehavior(AgendaCardSnap(step: scale.cardStep))
        }
    }
}

/// Swiping a row comes to rest with a card at the row's margin (or at the
/// row's end), so the closest zoom always frames exactly one card.
struct AgendaCardSnap: ScrollTargetBehavior {
    let step: CGFloat

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let maxX = max(0, context.contentSize.width - context.containerSize.width)
        target.rect.origin.x = Self.nearest(to: target.rect.minX, step: step, maxX: maxX)
    }

    /// The card edge (a multiple of `step`) or row end nearest `x`.
    static func nearest(to x: CGFloat, step: CGFloat, maxX: CGFloat) -> CGFloat {
        guard step > 0, maxX > 0 else { return 0 }
        let clamped = min(maxX, max(0, x))
        let edge = min(maxX, (clamped / step).rounded() * step)
        return abs(maxX - clamped) < abs(edge - clamped) ? maxX : edge
    }
}

/// A UIKit pinch on the board's own scroll view. It works alongside
/// scrolling (SwiftUI's magnify gesture lost pinches that started as a pan),
/// and stops the board from panning while the fingers zoom.
@MainActor
final class AgendaPinchHandler: NSObject, UIGestureRecognizerDelegate {
    var began: (CGPoint) -> Void = { _ in }
    /// Scale so far, and where the fingers are now (relative to the screen).
    var changed: (CGFloat, CGPoint) -> Void = { _, _ in }
    var ended: () -> Void = {}
    private weak var installedOn: UIScrollView?

    func install(on scrollView: UIScrollView) {
        guard installedOn !== scrollView else { return }
        installedOn = scrollView
        let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(handle(_:)))
        recognizer.delegate = self
        scrollView.addGestureRecognizer(recognizer)
    }

    @objc private func handle(_ recognizer: UIPinchGestureRecognizer) {
        guard let scrollView = recognizer.view as? UIScrollView else { return }
        switch recognizer.state {
        case .began:
            let point = recognizer.location(in: scrollView)
            scrollView.panGestureRecognizer.isEnabled = false
            let start = CGPoint(
                x: point.x - scrollView.contentOffset.x,
                y: point.y - scrollView.contentOffset.y
            )
            began(start)
            changed(recognizer.scale, start)
        case .changed:
            // A lifted finger moves the midpoint to the other finger: hold
            // still rather than jump.
            guard recognizer.numberOfTouches >= 2 else { return }
            let point = recognizer.location(in: scrollView)
            changed(recognizer.scale, CGPoint(
                x: point.x - scrollView.contentOffset.x,
                y: point.y - scrollView.contentOffset.y
            ))
        case .ended, .cancelled, .failed:
            scrollView.panGestureRecognizer.isEnabled = true
            ended()
        default:
            break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }
}
