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

    private var zoom: CGFloat { AgendaBoardScale.clamp(CGFloat(storedZoom)) }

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
                LazyVStack(alignment: .leading, spacing: scale.s(26)) {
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
            .environment(\.agendaBoardScale, scale)
            .scaleEffect(
                livePinch,
                anchor: UnitPoint(
                    x: geometry.size.width > 0 ? pinchAnchor.x / geometry.size.width : 0.5,
                    y: geometry.size.height > 0 ? pinchAnchor.y / geometry.size.height : 0.5
                )
            )
            .coordinateSpace(.named("agenda-board-viewport"))
            .contentShape(Rectangle())
            .onAppear {
                configurePinch()
                viewportWidth = geometry.size.width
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
                    to: AgendaBoardScale.clamp(target),
                    anchor: CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
                )
            }
        }
        .clipped()
        .ignoresSafeArea(.container, edges: .bottom)
        .accessibilityIdentifier("agenda-board")
    }

    // MARK: Pinch

    private func configurePinch() {
        pinch.began = { location in
            isPinching = true
            pinchAnchor = location
            board.editingTodoID = nil
            lastSnapped = abs(zoom - 1) < 0.001
            for row in registry.allRows { row.panGestureRecognizer.isEnabled = false }
        }
        pinch.changed = { magnification in
            var factor = magnification
            let lower = AgendaBoardScale.minimumZoom / zoom
            let upper = AgendaBoardScale.maximumZoom / zoom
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
            var target = AgendaBoardScale.clamp(zoom * livePinch)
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
                let y = (oldY + anchor.y) * ratio - anchor.y
                vertical.setContentOffset(
                    CGPoint(x: vertical.contentOffset.x,
                            y: min(maxY, max(-vertical.adjustedContentInset.top, y))),
                    animated: false
                )
            }
            // Keep the spot under the fingers, then settle each row on the
            // nearest card edge so no row is left showing half a card.
            let newScale = boardScale(target)
            let step = newScale.cardWidth + newScale.s(14)
            for (row, oldX) in rowOffsets {
                row.layoutIfNeeded()
                let maxX = max(0, row.contentSize.width - row.bounds.width)
                var x = (oldX + anchor.x) * ratio - anchor.x
                if step > 0, x < maxX - 1 { x = (x / step).rounded() * step }
                row.setContentOffset(
                    CGPoint(x: min(maxX, max(0, x)), y: row.contentOffset.y),
                    animated: false
                )
            }
            if let alignRow, let row = registry.row(alignRow.key) {
                let scale = boardScale(target)
                let x = CGFloat(alignRow.index) * (scale.cardWidth + scale.s(14))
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
            x: boardScale(target).s(18),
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
        let shown = AgendaBoardScale.clamp(zoom * livePinch)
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

/// A board row: the serif row title and its count, then the row's cards in
/// a horizontal track.
struct AgendaBoardRow: View {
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
            .padding(.horizontal, scale.s(18))
            .accessibilityAddTraits(.isHeader)

            ScrollView(.horizontal) {
                // Eager, so every card is measured and the row is as tall as
                // its tallest card.
                HStack(alignment: .top, spacing: scale.s(14)) {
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
                .padding(.horizontal, scale.s(18))
                .padding(.vertical, scale.s(4))
                .background(
                    AgendaScrollProbe { registry.registerRow(section.key, $0) }
                        .frame(width: 0, height: 0)
                )
            }
            .scrollIndicators(.hidden)
        }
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
