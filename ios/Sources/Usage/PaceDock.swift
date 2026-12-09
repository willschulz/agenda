import SwiftUI

/// A usage-limit dial, drawn as on the Mac: a semicircle from 0% at the left
/// to 100% at the right. The thin outer ring is the window's time, one
/// segment per hour (5-hour window) or day (week), filled as time passes;
/// the thick inner arc is the share of the limit used, colored by pace; a
/// tick marks the on-pace point.
struct AgendaPaceGauge: View {
    @Environment(\.colorScheme) private var colorScheme
    let live: AgendaLiveWindow
    var width: CGFloat = 76

    private var outerW: CGFloat { width < 100 ? 2.5 : 4 }
    private var innerW: CGFloat { width < 100 ? 7 : 12 }
    private var gap: CGFloat { width < 100 ? 3 : 5 }
    private var height: CGFloat { width / 2 + innerW / 2 + 1 }

    var body: some View {
        // The percentage sits in the arch's opening; the dials are sized so
        // even "100%" clears the inner arc.
        dial.overlay(alignment: .bottom) { number }
    }

    /// The percentage, its "%" smaller than the digits so even "100%" has
    /// room inside the arch.
    private var number: some View {
        let size: CGFloat = width < 100 ? 13 : 22
        let digits = Font.system(size: size, weight: .semibold).monospacedDigit()
        let sign = Font.system(size: size * 0.72, weight: .semibold)
        return Group {
            if live.isActive {
                Text("\(Int(live.usedPct.rounded()))").font(digits) + Text("%").font(sign)
            } else {
                Text("—").font(digits)
            }
        }
        .foregroundStyle(AgendaPalette.text)
    }

    private var dial: some View {
        Canvas { context, _ in
            let cx = width / 2, cy = width / 2
            let rOuter = width / 2 - outerW / 2
            let rInner = rOuter - outerW / 2 - gap - innerW / 2
            func point(_ r: CGFloat, _ pct: Double) -> CGPoint {
                let theta = CGFloat(Double.pi * (1 - pct / 100))
                return CGPoint(x: cx + r * Foundation.cos(theta), y: cy - r * Foundation.sin(theta))
            }
            func arc(_ r: CGFloat, from: Double, to: Double) -> Path {
                var path = Path()
                let steps = max(2, Int((to - from) / 1.5))
                for i in 0...steps {
                    let p = point(r, from + (to - from) * Double(i) / Double(steps))
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                return path
            }
            let track = AgendaPalette.border.opacity(colorScheme == .dark ? 1 : 0.8)
            let time = AgendaPalette.muted
            let round = { (w: CGFloat) in StrokeStyle(lineWidth: w, lineCap: .round) }

            // Outer ring: one rounded segment per hour/day with the same
            // visible gap on every dial; too many to fit as dashes: dots.
            let n = live.window.segments
            let arcLen = Double.pi * Double(rOuter)
            let slot = arcLen / Double(n)
            let sep = Double(outerW) * 0.8
            let dash = slot - sep - Double(outerW)
            let toPct = { (px: Double) in px * 100 / arcLen }
            let elapsedPx = arcLen * max(0, min(100, live.elapsedPct)) / 100
            func outer(_ color: Color, upTo: Double) {
                for i in 0..<n {
                    if dash > 0 {
                        let a = Double(i) * slot + (sep + Double(outerW)) / 2, b = a + dash
                        if upTo <= a { break }
                        context.stroke(arc(rOuter, from: toPct(a), to: toPct(min(b, upTo))),
                                       with: .color(color), style: round(outerW))
                    } else {
                        let c = (Double(i) + 0.5) * slot
                        if upTo < c { break }
                        let p = point(rOuter, toPct(c))
                        let r = CGFloat(max(0.6, min(Double(outerW), slot - sep) / 2))
                        context.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                                     with: .color(color))
                    }
                }
            }
            outer(track, upTo: arcLen)
            context.stroke(arc(rInner, from: 0, to: 100), with: .color(track), style: round(innerW))
            guard live.isActive else { return }
            outer(time, upTo: elapsedPx)
            if live.usedPct > 0 {
                context.stroke(
                    arc(rInner, from: 0, to: min(100, max(0.5, live.usedPct))),
                    with: .color(AgendaPaceColor.color(delta: live.delta, dark: colorScheme == .dark)),
                    style: round(innerW)
                )
            }
            // The on-pace point, across the usage track.
            let at = max(0, min(100, live.targetNow))
            var tick = Path()
            tick.move(to: point(rInner - innerW / 2 - 1.5, at))
            tick.addLine(to: point(rOuter + outerW / 2, at))
            context.stroke(tick, with: .color(AgendaPalette.text), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
        .frame(width: width, height: height)
    }
}

/// The usage-limit dials, floating at the board's lower right as on the
/// Mac. Tap for details. Swipe them off the right edge to put them away;
/// a small tab stays at the edge to bring them back.
struct AgendaPaceDock: View {
    let limits: AgendaUsageLimits
    @AppStorage("AgendaPaceDockHidden") private var hidden = false
    @State private var expanded = false
    @State private var drag: CGFloat = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let groups = limits.groups.map { group in
                (group, group.windows.map { AgendaLiveWindow($0, config: limits.config, now: context.date) })
            }
            ZStack(alignment: .bottomTrailing) {
                if hidden {
                    tab.transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                    dock(groups)
                        .offset(x: max(0, drag))
                        .highPriorityGesture(swipeAway)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: hidden)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: expanded)
    }

    private var swipeAway: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in drag = value.translation.width }
            .onEnded { value in
                if value.translation.width > 50 || value.predictedEndTranslation.width > 140 {
                    AgendaHaptics.tap()
                    expanded = false
                    hidden = true
                }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { drag = 0 }
            }
    }

    private var tab: some View {
        Capsule()
            .fill(AgendaPalette.elevated)
            .overlay { Capsule().strokeBorder(AgendaPalette.border, lineWidth: 1) }
            .overlay {
                Image(systemName: "chevron.compact.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(AgendaPalette.muted)
            }
            .frame(width: 22, height: 54)
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            .offset(x: 8)
            .contentShape(Rectangle().inset(by: -12))
            .onTapGesture { hidden = false }
            .gesture(DragGesture(minimumDistance: 8).onEnded { value in
                if value.translation.width < -20 { hidden = false }
            })
            .accessibilityElement()
            .accessibilityLabel("Show usage limits")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("pace-dock-tab")
    }

    private func dock(_ groups: [(AgendaUsageLimits.Group, [AgendaLiveWindow])]) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            if expanded {
                details(groups)
                    .transition(.scale(scale: 0.9, anchor: .bottomTrailing).combined(with: .opacity))
            }
            Button {
                AgendaHaptics.tap()
                expanded.toggle()
            } label: {
                // Dials large enough for the percentage to sit inside the
                // arch with room to spare.
                HStack(spacing: 11) {
                    ForEach(groups, id: \.0.id) { _, windows in
                        ForEach(windows, id: \.window.id) { live in
                            VStack(spacing: 3) {
                                AgendaPaceGauge(live: live, width: 66)
                                Text(live.window.short)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(AgendaPalette.faint)
                            }
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(AgendaPalette.elevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(AgendaPalette.border, lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(summary(groups))
            .accessibilityHint("Shows details. Swipe right to put away.")
            .accessibilityIdentifier("pace-dock")
            .accessibilityAction(named: "Put away") { hidden = true }
        }
    }

    private func summary(_ groups: [(AgendaUsageLimits.Group, [AgendaLiveWindow])]) -> String {
        groups.flatMap(\.1).map { live in
            live.isActive
                ? "\(live.window.label) limit \(Int(live.usedPct.rounded()))% used, \(live.pace.label.lowercased())"
                : "\(live.window.label) limit: no active window"
        }.joined(separator: ". ")
    }

    private func details(_ groups: [(AgendaUsageLimits.Group, [AgendaLiveWindow])]) -> some View {
        let title = groups.count > 1 ? "Usage limits" : "\(groups.first?.0.label ?? "Claude") usage limits"
        return VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AgendaPalette.text)
            ForEach(groups, id: \.0.id) { group, windows in
                if groups.count > 1 {
                    Text(group.label).font(.caption.weight(.semibold)).foregroundStyle(AgendaPalette.muted)
                }
                ForEach(windows, id: \.window.id) { live in
                    HStack(alignment: .top, spacing: 12) {
                        AgendaPaceGauge(live: live, width: 96)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(live.window.label) limit")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(AgendaPalette.text)
                            ForEach(detailLines(live), id: \.self) { line in
                                Text(line)
                                    .font(.system(size: 12))
                                    .foregroundStyle(AgendaPalette.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            Text("Outer arc: time elapsed in the window. Inner arc: share of the limit used.")
                .font(.system(size: 11))
                .foregroundStyle(AgendaPalette.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
        .background(AgendaPalette.elevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AgendaPalette.border, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.15), radius: 14, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pace-details")
    }

    private func detailLines(_ live: AgendaLiveWindow) -> [String] {
        let w = live.window
        guard live.isActive, let resets = w.resetsAt else {
            if live.status == .inactive {
                let since = w.lastResetAt.map { " since \(AgendaUsageFormat.clock($0, withDay: true))" } ?? ""
                return ["No active window\(since).", "A new one starts with your next Claude request."]
            }
            return ["No reading yet."]
        }
        let longWindow = w.windowSeconds > 86400
        let points = abs(Int(live.delta.rounded()))
        var lines = [
            live.pace == .on
                ? "Within target"
                : "\(points) point\(points == 1 ? "" : "s") \(live.pace == .under ? "below" : "above") target",
            "Resets in \(AgendaUsageFormat.duration(resets - Date().timeIntervalSince1970))"
                + " · \(AgendaUsageFormat.clock(resets, withDay: longWindow))",
            "\(Int(live.elapsedPct.rounded()))% of the window elapsed",
        ]
        if let projection = w.projection {
            if let exhausts = projection.exhaustsAt, exhausts < resets {
                lines.append("At this rate: limit reached ~\(AgendaUsageFormat.clock(exhausts, withDay: longWindow))")
            } else if let projected = projection.projectedPctAtReset {
                lines.append("At this rate: ~\(Int(min(projected, 999).rounded()))% used by reset")
            }
        }
        lines.append("\(live.status == .stale ? "Stale · " : "")Updated \(AgendaUsageFormat.age(live.ageSeconds))")
        return lines
    }
}
