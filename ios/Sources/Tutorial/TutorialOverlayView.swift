import SwiftUI

/// What the tour's window draws: the app dimmed except for a hole over the
/// control the step is about, a ring around the hole (pulsing when the step
/// waits for the person to use it, steady when it only points), and the card.
struct TutorialOverlayView: View {
    @ObservedObject var center: TutorialCenter
    @State private var cardSize = CGSize(width: 340, height: 170)
    @State private var showMenu = false

    var body: some View {
        // The outer reader keeps the safe area for placing the card; the
        // inner one covers the whole screen.
        GeometryReader { safeGeo in
            let safe = safeGeo.safeAreaInsets
            GeometryReader { geo in
                let bounds = CGRect(origin: .zero, size: geo.size)
                ZStack(alignment: .topLeading) {
                    dimLayer(bounds: bounds)
                    if let spot = center.spotlight, center.phase == .step {
                        TutorialRing(rect: spot, pulsing: ringPulses, animate: !Self.noAnimation)
                    }
                    testFrames
                    card
                        .frame(width: cardWidth(geo.size))
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            center.cardFrame = frame
                            if abs(frame.height - cardSize.height) > 0.5 || abs(frame.width - cardSize.width) > 0.5 {
                                cardSize = frame.size
                            }
                        }
                        .position(TutorialCardPlacement.position(
                            card: cardSize,
                            screen: geo.size,
                            safeTop: safe.top,
                            safeBottom: safe.bottom,
                            keyboardTop: center.keyboardTop,
                            target: center.phase == .step ? center.spotlight : nil,
                            avoid: center.phase == .step ? center.keepClear : [],
                            placement: center.phase == .step ? center.currentStep?.placement : "bottom"
                        ))
                        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: center.spotlight)
                        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: center.stepIndex)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()
        }
        // A touch-and-hold menu is the step's own: get out of its way.
        .opacity(center.menuShowing ? 0 : 1)
        .animation(.easeOut(duration: 0.15), value: center.menuShowing)
        .onChange(of: center.stepIndex) { _, _ in showMenu = false }
        .onChange(of: center.nudgeCount) { _, _ in AgendaHaptics.tap() }
    }

    /// UI tests and screenshots: no endless animations (they wait for idle).
    static let noAnimation = UserDefaults.standard.bool(forKey: "AgendaNoPulse")

    private var ringPulses: Bool {
        guard let step = center.currentStep else { return false }
        return step.pulses && !center.waitingForMac
    }

    // MARK: Dim

    private func dimLayer(bounds: CGRect) -> some View {
        let opacity: Double = {
            switch center.phase {
            case .arriving: return 0
            case .chapterDone: return 0.4
            case .step:
                if center.currentStep?.allowOutsideTouches == true { return 0.12 }
                return 0.45
            }
        }()
        return Path { path in
            path.addRect(bounds)
            if let spot = center.spotlight, center.phase == .step {
                path.addRoundedRect(in: spot, cornerSize: CGSize(width: radius(spot), height: radius(spot)), style: .continuous)
            }
        }
        .fill(Color.black.opacity(opacity), style: FillStyle(eoFill: true))
        .animation(.easeInOut(duration: 0.25), value: center.spotlight)
        .allowsHitTesting(false)
    }

    private func radius(_ rect: CGRect) -> CGFloat { min(12, min(rect.width, rect.height) / 2) }

    /// Invisible elements at the ring and at each frame the card keeps
    /// off, so the walkthrough test can check the card never covers them.
    @ViewBuilder private var testFrames: some View {
        if let spot = center.spotlight, center.phase == .step {
            Color.clear
                .frame(width: spot.width, height: spot.height)
                .position(x: spot.midX, y: spot.midY)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityLabel("Tutorial target")
                .accessibilityValue(ringPulses ? "pulse" : "steady")
                .accessibilityIdentifier("tutorial.target")
        }
        ForEach(Array(center.keepClear.enumerated()), id: \.offset) { index, rect in
            Color.clear
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("tutorial.keepClear.\(index)")
        }
    }

    // MARK: Card

    private func cardWidth(_ size: CGSize) -> CGFloat { min(size.width - 24, 400) }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch center.phase {
            case .arriving:
                header(showPips: false)
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Getting the board ready…")
                        .font(.subheadline)
                        .foregroundStyle(AgendaPalette.muted)
                }
                .accessibilityIdentifier("tutorial.arriving")
            case .chapterDone:
                chapterDone
            case .step:
                if let step = center.currentStep {
                    stepContent(step)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(AgendaPalette.elevated)
                .shadow(color: .black.opacity(0.3), radius: 16, y: 5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AgendaPalette.accent.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tutorial.card")
    }

    @ViewBuilder private func header(showPips: Bool) -> some View {
        HStack(spacing: 8) {
            Text(center.chapter?.title.uppercased() ?? "LEARN AGENDA")
                .font(.caption2.weight(.heavy))
                .kerning(0.8)
                .foregroundStyle(AgendaPalette.accent)
                .lineLimit(1)
            if showPips {
                TutorialPips(count: center.steps.count, current: center.stepIndex)
                    .accessibilityElement()
                    .accessibilityLabel("Step \(center.stepIndex + 1) of \(center.steps.count)")
                    .accessibilityIdentifier("tutorial.pips")
            }
            Spacer(minLength: 4)
            // Inline, not a Menu: a menu's popup would open outside the
            // card, where this window holds touches back.
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showMenu.toggle() }
            } label: {
                Image(systemName: showMenu ? "chevron.up" : "ellipsis")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(AgendaPalette.muted)
                    .frame(width: 30, height: 26)
                    .background(Capsule().fill(AgendaPalette.hover))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showMenu ? "Hide tour options" : "Tour options")
            .accessibilityIdentifier("tutorial.menu")
        }
        if showMenu {
            HStack(spacing: 8) {
                Button("Skip chapter") {
                    showMenu = false
                    center.skipChapter()
                }
                .accessibilityIdentifier("tutorial.skipChapter")
                Button("Exit tour", role: .destructive) {
                    showMenu = false
                    center.exit()
                }
                .accessibilityIdentifier("tutorial.exit")
                Spacer()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(.footnote)
            .tint(AgendaPalette.accent)
        }
    }

    @ViewBuilder private func stepContent(_ step: TutorialStep) -> some View {
        header(showPips: true)
        Text(center.resolve(step.title))
            .font(.headline)
            .foregroundStyle(AgendaPalette.text)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("tutorial.step.\(center.chapter?.id ?? "").\(step.id)")
        Text(center.resolve(step.body))
            .font(.subheadline)
            .foregroundStyle(AgendaPalette.text.opacity(0.88))
            .fixedSize(horizontal: false, vertical: true)
        if center.waitingForMac {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("Waiting for your Mac to confirm. It needs to be on and online.")
                    .font(.footnote)
                    .foregroundStyle(AgendaPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("tutorial.waitingForMac")
        } else if let doThis = step.doThis, step.isAction {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "hand.point.up.left.fill")
                    .foregroundStyle(AgendaPalette.accent)
                Text(center.resolve(doThis))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AgendaPalette.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("tutorial.doThis")
        }
        if center.anchorMissing {
            Text("Can't find this on screen. Skip the step to go on.")
                .font(.caption)
                .foregroundStyle(AgendaPalette.muted)
                .accessibilityIdentifier("tutorial.anchorMissing")
        }
        HStack(spacing: 10) {
            if center.stepIndex > 0 {
                Button("Back") { center.back() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(AgendaPalette.muted)
                    .accessibilityIdentifier("tutorial.back")
            }
            Spacer()
            if step.isAction {
                Button("Skip step") { center.next() }
                    .font(.footnote)
                    .buttonStyle(.plain)
                    .foregroundStyle(AgendaPalette.muted)
                    .accessibilityIdentifier("tutorial.skipStep")
            } else {
                Button("Next") { center.next() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(AgendaPalette.accent)
                    .accessibilityIdentifier("tutorial.next")
            }
        }
    }

    @ViewBuilder private var chapterDone: some View {
        let following = center.followingChapterTitle
        header(showPips: false)
        HStack(alignment: .top, spacing: 12) {
            TutorialSeal()
            VStack(alignment: .leading, spacing: 4) {
                Text("Chapter complete")
                    .font(.headline)
                    .foregroundStyle(AgendaPalette.text)
                Text(center.chapter?.wrapUp ?? "")
                    .font(.subheadline)
                    .foregroundStyle(AgendaPalette.text.opacity(0.88))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tutorial.chapterDone")
        if following == nil, center.allDone {
            Text(center.content.finale)
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            if following != nil {
                Button("Stop here") { center.exit() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(AgendaPalette.muted)
                    .accessibilityIdentifier("tutorial.stop")
            }
            Spacer()
            Button(following.map { "Next: \($0)" } ?? "Done") { center.next() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(AgendaPalette.accent)
                .accessibilityIdentifier("tutorial.continue")
        }
    }
}

/// The ring around the control. Pulsing (a solid line and a halo that
/// breathes) when the step waits for the person to use the control; a thin
/// dashed line that holds still when the step only points at it.
private struct TutorialRing: View {
    let rect: CGRect
    let pulsing: Bool
    let animate: Bool
    @State private var phase = false

    var body: some View {
        let radius = min(12, min(rect.width, rect.height) / 2)
        ZStack {
            if pulsing {
                RoundedRectangle(cornerRadius: radius + 4, style: .continuous)
                    .stroke(AgendaPalette.accent.opacity(phase ? 0.15 : 0.45), lineWidth: 6)
                    .frame(width: rect.width + 8, height: rect.height + 8)
                    .scaleEffect(phase ? 1.05 : 1)
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(AgendaPalette.accent, lineWidth: 3)
                    .frame(width: rect.width, height: rect.height)
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(AgendaPalette.accent.opacity(0.8), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .frame(width: rect.width, height: rect.height)
            }
        }
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard pulsing, animate else { return }
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) { phase = true }
        }
        .id(pulsing)
    }
}

/// One dot per step: done ones filled, the current one long.
private struct TutorialPips: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(index <= current ? AgendaPalette.accent : AgendaPalette.border)
                    .frame(width: index == current ? 14 : 6, height: 6)
            }
        }
    }
}

/// The chapter-complete seal.
struct TutorialSeal: View {
    var size: CGFloat = 34

    var body: some View {
        ZStack {
            Image(systemName: "seal.fill")
                .font(.system(size: size))
                .foregroundStyle(AgendaPalette.green)
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.42, weight: .heavy))
                .foregroundStyle(.white)
        }
        .accessibilityHidden(true)
    }
}

/// Where the card goes: next to the ring, never over it, over anything in
/// `avoid` (popovers, short sheets), or under the keyboard. Only vertical
/// placement: the card spans the screen's width.
enum TutorialCardPlacement {
    static let gap: CGFloat = 12
    static let margin: CGFloat = 8

    static func position(
        card: CGSize,
        screen: CGSize,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        keyboardTop: CGFloat?,
        target: CGRect?,
        avoid: [CGRect],
        placement: String?
    ) -> CGPoint {
        let x = screen.width / 2
        let top = safeTop + margin
        var bottom = screen.height - max(safeBottom, margin) - margin
        if let keyboardTop { bottom = min(bottom, keyboardTop - margin) }
        let h = card.height
        let blocked = ([target].compactMap { $0 } + avoid)
            .map { CGRect(x: $0.minX, y: $0.minY - gap, width: $0.width, height: $0.height + 2 * gap) }
        let free = freeIntervals(from: top, to: bottom, blocked: blocked)
        let fits = free.filter { $0.upperBound - $0.lowerBound >= h }

        guard let target else {
            // No ring: the step's edge (default the bottom).
            if placement == "top", let first = fits.first {
                return CGPoint(x: x, y: first.lowerBound + h / 2)
            }
            if let last = fits.last {
                return CGPoint(x: x, y: last.upperBound - h / 2)
            }
            return CGPoint(x: x, y: bottom - h / 2)
        }
        // "bottom" with a ring: as low as the screen allows below it, so the
        // rows just under the ring (which the step talks about) stay clear.
        if placement == "bottom",
           let last = fits.last(where: { $0.lowerBound >= target.maxY }) {
            return CGPoint(x: x, y: last.upperBound - h / 2)
        }
        // "above"/"below": that side of the ring when the card fits there
        // (so it stays off what the step opens next to the ring).
        let preferred: [ClosedRange<CGFloat>] = {
            switch placement {
            case "above": return fits.filter { $0.upperBound <= target.minY }
            case "below": return fits.filter { $0.lowerBound >= target.maxY }
            default: return []
            }
        }()
        // The fitting space nearest the ring, then the end of it nearest
        // the ring (below the ring is preferred when both are as near).
        let best = (preferred.isEmpty ? fits : preferred).min { a, b in
            distance(a, to: target) < distance(b, to: target)
                || (distance(a, to: target) == distance(b, to: target) && a.lowerBound > b.lowerBound)
        }
        if let best {
            if best.lowerBound >= target.midY {
                return CGPoint(x: x, y: best.lowerBound + h / 2)
            }
            return CGPoint(x: x, y: best.upperBound - h / 2)
        }
        // Nothing fits: the biggest space, at the end away from the ring.
        let biggest = free.max { ($0.upperBound - $0.lowerBound) < ($1.upperBound - $1.lowerBound) }
        if let biggest, biggest.lowerBound >= target.midY {
            return CGPoint(x: x, y: max(top, biggest.lowerBound) + h / 2)
        }
        return CGPoint(x: x, y: min(bottom, biggest?.upperBound ?? bottom) - h / 2)
    }

    /// The stretches of [top, bottom] that no blocked frame covers.
    static func freeIntervals(from top: CGFloat, to bottom: CGFloat, blocked: [CGRect]) -> [ClosedRange<CGFloat>] {
        guard bottom > top else { return [] }
        var free: [ClosedRange<CGFloat>] = [top...bottom]
        for rect in blocked {
            free = free.flatMap { span -> [ClosedRange<CGFloat>] in
                guard rect.maxY > span.lowerBound, rect.minY < span.upperBound else { return [span] }
                var parts: [ClosedRange<CGFloat>] = []
                if rect.minY > span.lowerBound { parts.append(span.lowerBound...rect.minY) }
                if rect.maxY < span.upperBound { parts.append(rect.maxY...span.upperBound) }
                return parts
            }
        }
        return free
    }

    private static func distance(_ span: ClosedRange<CGFloat>, to target: CGRect) -> CGFloat {
        if span.lowerBound >= target.maxY { return span.lowerBound - target.maxY }
        if span.upperBound <= target.minY { return target.minY - span.upperBound }
        return 0
    }
}
