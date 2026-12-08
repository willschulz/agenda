import SwiftUI
import UIKit

/// Finds the UIScrollViews behind the board's SwiftUI scroll views, so a
/// zoom can keep the spot under the fingers where it was.
@MainActor
final class AgendaScrollRegistry {
    weak var vertical: UIScrollView?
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

    @AppStorage("agenda.mobile.boardZoom") private var storedZoom = 1.0
    @State private var livePinch: CGFloat = 1
    @State private var pinchAnchor: CGPoint = .zero
    @State private var isPinching = false
    @State private var showZoomPill = false
    @State private var pillTask: Task<Void, Never>?
    @State private var registry = AgendaScrollRegistry()
    @State private var lastSnapped = false
    @State private var pinch = AgendaPinchHandler()
    /// Scroll positions when the pinch began. The live preview scales the
    /// content (not the screen) around the fingers, so rows and cards
    /// outside the old view come into sight as the board shrinks.
    @State private var pinchStart = AgendaPinchStart()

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

    var body: some View {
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
                .transformEffect(livePinchTransform)
                .background(
                    AgendaScrollProbe { scrollView in
                        registry.vertical = scrollView
                        pinch.install(on: scrollView)
                    }
                        .frame(width: 0, height: 0)
                )
            }
            .scrollIndicators(.hidden)
            .scrollDisabled(isPinching)
            .scrollClipDisabled()
            .environment(\.agendaBoardScale, scale)
            .coordinateSpace(.named("agenda-board-viewport"))
            .contentShape(Rectangle())
            .onAppear {
                configurePinch()
                viewportWidth = geometry.size.width
                #if DEBUG
                // Screenshots of a pinch in progress: hold the live preview
                // at this scale, around the middle of the screen.
                let held = UserDefaults.standard.double(forKey: "AgendaHoldPinch")
                if held > 0 {
                    pinchAnchor = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    isPinching = true
                    livePinch = held
                }
                #endif
            }
            .onChange(of: geometry.size.width) { _, width in viewportWidth = width }
            .overlay(alignment: .bottom) {
                if showZoomPill || isPinching {
                    zoomPill(viewport: geometry.size)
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
        .ignoresSafeArea(.container, edges: .bottom)
        .accessibilityIdentifier("agenda-board")
    }

    /// Scale the content around the point under the fingers (in content
    /// coordinates), which matches scaling the screen around that point.
    private var livePinchTransform: CGAffineTransform {
        guard abs(livePinch - 1) > 0.0001 else { return .identity }
        let shift = pinchStart.translation(scale: livePinch, anchor: pinchAnchor)
        return CGAffineTransform(translationX: shift.x, y: shift.y)
            .scaledBy(x: livePinch, y: livePinch)
    }

    // MARK: Pinch

    private func configurePinch() {
        pinch.began = { location in
            isPinching = true
            pinchAnchor = location
            pinchStart = AgendaPinchStart(registry: registry)
            board.editingTodoID = nil
            lastSnapped = abs(zoom - 1) < 0.001
            for row in registry.allRows { row.panGestureRecognizer.isEnabled = false }
        }
        pinch.changed = { magnification in
            var factor = magnification
            let lower = AgendaBoardScale.minimumZoom / zoom
            let upper = maximumZoom / zoom
            // Resist past the limits instead of stopping dead.
            if factor < lower { factor = lower * pow(factor / lower, 0.25) }
            if factor > upper { factor = upper * pow(factor / upper, 0.25) }
            let snapped = abs(zoom * factor - 1) < 0.04
            if snapped, !lastSnapped { AgendaHaptics.tick() }
            lastSnapped = snapped
            livePinch = factor
        }
        pinch.ended = {
            for row in registry.allRows { row.panGestureRecognizer.isEnabled = true }
            var target = clamp(zoom * livePinch)
            if abs(target - 1) < 0.04 { target = 1 }
            if abs(target - zoom * livePinch) > 0.001 {
                // Settle back inside the limits (or onto 100%) first.
                withAnimation(.smooth(duration: 0.2)) {
                    livePinch = target / zoom
                } completion: {
                    commitZoom(to: target, anchor: pinchAnchor)
                }
            } else {
                commitZoom(to: target, anchor: pinchAnchor)
            }
        }
    }

    /// Apply the new zoom to the layout, then move every scroll view so the
    /// point under `anchor` stays put. Everything on the board scales with
    /// the zoom, so this matches what the pinch preview showed.
    private func commitZoom(
        to target: CGFloat,
        anchor: CGPoint,
        alignRow: (key: String, index: Int)? = nil
    ) {
        let oldZoom = zoom
        let ratio = target / oldZoom
        let vertical = registry.vertical
        let oldY = vertical?.contentOffset.y ?? 0
        let rowOffsets = registry.allRows.map { ($0, $0.contentOffset.x) }
        // Land exactly where the preview showed the board.
        let shift = AgendaPinchStart(registry: registry)
            .translation(scale: ratio, anchor: anchor)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            storedZoom = Double(target)
            livePinch = 1
            isPinching = false
        }
        flashZoomPill()

        DispatchQueue.main.async {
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
                    to: oldX * ratio - shift.x,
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
        pinchAnchor = anchor
        pinchStart = AgendaPinchStart(registry: registry)
        board.editingTodoID = nil
        withAnimation(.smooth(duration: 0.3)) {
            livePinch = target / zoom
        } completion: {
            commitZoom(to: target, anchor: anchor, alignRow: alignRow)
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
            x: boardScale(target).s(AgendaBoardRow.margin),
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

    private func zoomPill(viewport: CGSize) -> some View {
        let shown = clamp(zoom * livePinch)
        return Button {
            animateZoom(
                to: 1,
                anchor: CGPoint(x: viewport.width / 2, y: viewport.height / 2)
            )
        } label: {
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
    func translation(scale: CGFloat, anchor: CGPoint) -> CGPoint {
        var x = (anchor.x + offset.x) * (1 - scale)
        var y = (anchor.y + offset.y) * (1 - scale)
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
    let section: AgendaBoardSection
    let registry: AgendaScrollRegistry
    /// Card index and its frame in the board's viewport.
    let zoomIntoCard: (Int, CGRect) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: scale.s(10)) {
            HStack(alignment: .firstTextBaseline, spacing: scale.s(10)) {
                Text(section.title)
                    .font(scale.font(17, weight: .semibold, design: .serif))
                    .foregroundStyle(AgendaPalette.text)
                Text(section.projects.count == 1 ? "1 project" : "\(section.projects.count) projects")
                    .font(scale.font(12).monospacedDigit())
                    .foregroundStyle(AgendaPalette.faint)
            }
            .padding(.horizontal, scale.s(Self.margin))
            .accessibilityAddTraits(.isHeader)

            ScrollView(.horizontal) {
                // Eager, so every card is measured and the row is as tall as
                // its tallest card.
                HStack(alignment: .top, spacing: scale.s(AgendaBoardScale.cardGap)) {
                    ForEach(Array(section.projects.enumerated()), id: \.element.id) { index, card in
                        AgendaProjectCardView(card: card)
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
                .padding(.horizontal, scale.s(Self.margin))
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
    var changed: (CGFloat) -> Void = { _ in }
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
            began(CGPoint(
                x: point.x - scrollView.contentOffset.x,
                y: point.y - scrollView.contentOffset.y
            ))
            changed(recognizer.scale)
        case .changed:
            changed(recognizer.scale)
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
