// Small building blocks: avatar, typing dots, chips with their entrance, the floating launcher, and the v1.1 pieces
// (reveal, the pending bar and state marks of action buttons, the friction chip). Glyphs are SF Symbols picked to match
// the reference's glyphs (REFS.md).

#if canImport(UIKit) && !os(watchOS)
import ShotikSupport
import SwiftUI
import UIKit

struct Avatar: View {
    let c: Resolved
    let label: String
    var size: CGFloat = 28
    var ai = false

    var body: some View {
        ZStack {
            Circle().fill(ai ? c.raised : c.accent)
            if ai {
                Image(systemName: "diamond.fill").font(.system(size: size * 0.3)).foregroundColor(c.accent)
            } else {
                Text(String(label.prefix(1)).uppercased()).font(.system(size: size * 0.42, weight: .semibold)).foregroundColor(c.onAccent)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// Three 7 pt dots fading in a wave: 900 ms loop, 150 ms apart, opacity 0.3 -> 1 -> 0.3. Reduce Motion: static.
struct Dots: View {
    let color: Color
    let reduce: Bool

    var body: some View {
        if reduce {
            row { _ in 0.6 }
        } else {
            TimelineView(.animation) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Motion.dotsPeriod) / Motion.dotsPeriod
                row { i in Dots.opacity(t, start: Double(i) * Motion.dotsGap / Motion.dotsPeriod) }
            }
        }
    }

    private func row(_ opacity: @escaping (Int) -> Double) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { i in
                Circle().fill(color).frame(width: 7, height: 7).opacity(opacity(i))
            }
        }
        .padding(.vertical, 4)
    }

    static func opacity(_ t: Double, start s: Double) -> Double {
        let points: [(Double, Double)] = [(0, 0.3), (s, 0.3), (s + 0.2, 1), (s + 0.45, 0.3), (1, 0.3)]
        for k in 1..<points.count where t <= points[k].0 {
            let (x0, y0) = points[k - 1]
            let (x1, y1) = points[k]
            return x1 == x0 ? y1 : y0 + (y1 - y0) * (t - x0) / (x1 - x0)
        }
        return 0.3
    }
}

// Outlined pills, 34 pt tall, 15 pt text, wrapping; "Talk to a person" is the last one, in the accent. Entrance: 200 ms
// fade + y 6 -> 0, 40 ms stagger.
struct Chips: View {
    let c: Resolved
    let items: [String]
    let reduce: Bool
    var talk: String?
    var center = false
    let onPick: (String) -> Void
    var onTalk: (() -> Void)?
    @State private var shown = false

    var body: some View {
        let all = items + (talk.map { [$0] } ?? [])
        Wrap(spacing: 8, center: center) {
            ForEach(Array(all.enumerated()), id: \.offset) { i, q in
                let isTalk = talk != nil && i == all.count - 1
                Button {
                    if isTalk { onTalk?() } else { onPick(q) }
                } label: {
                    Text(q)
                        .sk(15, .subheadline, c)
                        .foregroundColor(isTalk ? c.accent : c.text)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background(Capsule().strokeBorder(isTalk ? c.accent.opacity(0.33) : c.line, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(Pressed(c: c))
                .frame(minHeight: 44)
                .opacity(shown || reduce ? 1 : 0)
                .offset(y: shown || reduce ? 0 : 6)
                .animation(reduce ? nil : .easeOut(duration: Motion.chips).delay(Double(i) * Motion.chipStagger), value: shown)
            }
        }
        .onAppear { shown = true }
    }
}

struct Pressed: ButtonStyle {
    let c: Resolved
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(Capsule().fill(configuration.isPressed ? c.raised : .clear))
    }
}

// Wrapping row: SwiftUI Layout on iOS 16+, a column on iOS 15.
struct Wrap<Content: View>: View {
    let spacing: CGFloat
    let center: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 16.0, *) {
            FlowLayout(spacing: spacing, center: center) { content() }
        } else {
            VStack(alignment: center ? .center : .leading, spacing: 0) { content() }
        }
    }
}

@available(iOS 16.0, *)
struct FlowLayout: Layout {
    let spacing: CGFloat
    let center: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(proposal.width ?? .infinity, subviews)
        let h = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1)) / 2
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(bounds.width, subviews) {
            var x = center ? bounds.minX + (bounds.width - row.width) / 2 : bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += row.height + spacing / 2
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        var cur: (items: [Int], width: CGFloat, height: CGFloat) = ([], 0, 0)
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.unspecified)
            let w = cur.items.isEmpty ? s.width : cur.width + spacing + s.width
            if w > width, !cur.items.isEmpty {
                rows.append(cur)
                cur = ([i], s.width, s.height)
            } else {
                cur = (cur.items + [i], w, max(cur.height, s.height))
            }
        }
        if !cur.items.isEmpty { rows.append(cur) }
        return rows
    }
}

// Floating launcher: 56 pt accent circle with a chat glyph, unread count badge with a ring in the page colour at the top
// end, soft shadow; press springs to 0.92.
struct Launcher: View {
    let c: Resolved
    let t: SupportCopy
    let unread: Int
    let action: () -> Void
    @GestureState private var pressed = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "ellipsis.bubble.fill")
                .font(.system(size: 24, weight: .semibold))
                .foregroundColor(c.onAccent)
                .frame(width: 56, height: 56)
                .background(Circle().fill(c.accent))
                .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 6)
        }
        .buttonStyle(LauncherPress())
        .overlay(alignment: .topTrailing) {
            if unread > 0 {
                Text(unread > 99 ? "99+" : String(unread))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Capsule().fill(c.danger))
                    .overlay(Capsule().strokeBorder(c.bg, lineWidth: 2))
                    .offset(x: 4, y: -4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(t.open)
        .accessibilityValue(unread > 0 ? fill(t.unreadN, ["n": String(unread)]) : "")
    }
}

struct LauncherPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduce
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduce ? 0.92 : 1)
            .animation(Motion.press, value: configuration.isPressed)
    }
}
// Fade + y 6 -> 0 for things that appear in place (consent line, rating, chip, delete results); Reduce Motion: fade only.
struct Reveal: ViewModifier {
    let reduce: Bool
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduce ? 0 : Motion.revealY)
            .onAppear { withAnimation(Motion.reveal) { shown = true } }
    }
}

// Pending action: a 6 pt bar sliding in a 16x3 track (dee68144 "loads then lands on a check"), the typing dots' 900 ms
// period, eased in and out, x 0 -> 10 -> 0. Reduce Motion: a static bar.
struct LoadingBar: View {
    let color: Color
    let reduce: Bool

    var body: some View {
        if reduce {
            track(x: 5, opacity: 0.6)
        } else {
            TimelineView(.animation) { ctx in
                track(x: LoadingBar.x(ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Motion.dotsPeriod) / Motion.dotsPeriod), opacity: 1)
            }
        }
    }

    private func track(x: CGFloat, opacity: Double) -> some View {
        Capsule().fill(color.opacity(0.2)).frame(width: 16, height: 3)
            .overlay(alignment: .leading) { Capsule().fill(color).frame(width: 6, height: 3).opacity(opacity).offset(x: x) }
            .clipShape(Capsule())
            .accessibilityHidden(true)
    }

    // React Native's Easing.inOut(Easing.ease) over the loop, mapped 0 -> 10 -> 0.
    static func x(_ t: Double) -> CGFloat {
        let p = t < 0.5 ? ease(t * 2) / 2 : 1 - ease((1 - t) * 2) / 2
        return CGFloat(p < 0.5 ? 20 * p : 20 * (1 - p))
    }

    // Easing.ease: cubic-bezier(0.42, 0, 1, 1), solved for x by bisection.
    static func ease(_ x: Double) -> Double {
        var lo = 0.0, hi = 1.0, u = x
        for _ in 0..<20 {
            u = (lo + hi) / 2
            let bx = 3 * (1 - u) * (1 - u) * u * 0.42 + 3 * (1 - u) * u * u + u * u * u
            if bx < x { lo = u } else { hi = u }
        }
        return 3 * (1 - u) * u * u + u * u * u
    }
}

// Pending: the sliding bar; done: a tick in ok; failed: an alert mark in danger (dee68144). Idle shows nothing, or a
// row's chevron.
struct StateMark: View {
    let c: Resolved
    let state: RunState?
    let reduce: Bool
    var bar: Color?
    var chevron = false

    var body: some View {
        Group {
            switch state {
            case .pending: LoadingBar(color: bar ?? c.sub, reduce: reduce)
            case .done: Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundColor(c.ok)
            case .failed: Image(systemName: "exclamationmark.circle").font(.system(size: 13, weight: .medium)).foregroundColor(c.danger)
            case nil:
                if chevron { Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundColor(c.faint) }
            }
        }
        .accessibilityHidden(true)
    }
}

extension SupportCopy {
    func word(_ s: RunState) -> String { s == .pending ? actionPending : s == .done ? actionDone : actionFailed }
}

// The outlined pill of quick replies, action buttons, CSAT and the consent choices: drawn at its height, tappable at 44.
struct PillStyle: ButtonStyle {
    let c: Resolved
    var height: CGFloat = 34
    var border: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 14)
            .frame(minHeight: height)
            .background(Capsule().fill(configuration.isPressed ? c.raised : c.bg))
            .overlay(Capsule().strokeBorder(border ?? c.line, lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

// runAction with the outcome awaited on main, for buttons that show their state.
@MainActor
func perform(_ action: SupportAction, conversationId: String? = nil) async -> ActionResult {
    await withCheckedContinuation { (k: CheckedContinuation<ActionResult, Never>) in
        ShotikSupport.runAction(action, conversationId: conversationId) { k.resume(returning: $0) }
    }
}

// Non-modal help chip after friction (77f37af3 feedback pill + d2671762 toast close): 44 tall, page fill, hairline, soft
// shadow; the text opens support, the 32 pt raised circle is "Not now".
struct FrictionChip: View {
    let c: Resolved
    let t: SupportCopy
    let reduce: Bool
    @Environment(\.displayScale) private var scale

    var body: some View {
        HStack(spacing: 4) {
            Button {
                ShotikSupport.openFriction()
            } label: {
                Text(t.friction).sk(15, .subheadline, c).foregroundColor(c.text).lineLimit(1).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(Opacity())
            .accessibilityLabel(t.friction)
            Button {
                ShotikSupport.dismissFriction()
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundColor(c.sub)
                    .frame(width: 32, height: 32).background(Circle().fill(c.raised))
                    .frame(height: 44).contentShape(Rectangle())
            }
            .buttonStyle(Opacity())
            .padding(.leading, 4)
            .accessibilityLabel(t.frictionClose)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .background(Capsule().fill(c.bg))
        .overlay(Capsule().strokeBorder(c.line, lineWidth: 1 / scale))
        .shadow(color: .black.opacity(0.12), radius: 16, x: 0, y: 6)
        .modifier(Reveal(reduce: reduce))
    }
}
#endif
