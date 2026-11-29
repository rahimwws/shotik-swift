// The v1.1 screens inside the sheet: the home rows (Subscription, Rate {app}, Delete my data), the Subscription screen with
// the honest cancel and the help-first refund (PROTOCOL.md §3.10, flow in Flow.swift), and Delete my data (§3.13). Sizes and
// copy follow the reference's sheet.tsx (Menu, Btn, HomeRows, Subscription, Erase); every element has its row in REFS.md.

#if canImport(UIKit) && !os(watchOS)
import ShotikSupport
import SwiftUI

struct MenuItem {
    let key: String
    var over: String?
    let label: String
    var detail: String?
    var danger = false
    var state: RunState?
    let action: () -> Void
}

// Grouped rows with hairlines between them (Stardust / Citi Bike subscription rows, Headspace settings list).
struct RowGroup: View {
    let c: Resolved
    let t: SupportCopy
    let reduce: Bool
    let items: [MenuItem]
    @Environment(\.displayScale) private var scale

    var body: some View {
        if !items.isEmpty {
            let shape = RoundedRectangle(cornerRadius: c.radius - 4, style: .continuous)
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { i, x in
                    if i > 0 { Rectangle().fill(c.line).frame(height: 1 / scale) }
                    Button(action: x.action) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 0) {
                                if let over = x.over { Text(over).sk(12, .caption, c).foregroundColor(c.sub) }
                                Text(x.label).sk(15, .subheadline, bold: x.over != nil, c).foregroundColor(x.danger ? c.danger : c.text).lineLimit(2)
                                if let detail = x.detail, !detail.isEmpty { Text(detail).sk(13, .footnote, c).foregroundColor(c.sub).lineLimit(1) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            StateMark(c: c, state: x.state, reduce: reduce, chevron: true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPress(c: c))
                    .disabled(x.state == .pending)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel([x.over, x.label, x.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
                    .accessibilityValue(x.state.map { t.word($0) } ?? "")
                    .accessibilityAddTraits(.isButton)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(c.line, lineWidth: 1))
        }
    }
}

// One pill for every choice on these screens, so no option outweighs another (b904b978 equal pair): 46 tall, raised,
// 15/600; danger is the filled Delete. Pressed: fill -> line colour.
struct Btn: View {
    let c: Resolved
    let t: SupportCopy
    let label: String
    var state: RunState?
    let reduce: Bool
    var danger = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(label).sk(15, .subheadline, bold: true, c).foregroundColor(danger ? .white : c.text).multilineTextAlignment(.center).lineLimit(2)
                StateMark(c: c, state: state, reduce: reduce, bar: danger ? Color.white : nil)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Capsule())
        }
        .buttonStyle(BtnStyle(c: c, danger: danger, dim: disabled))
        .disabled(disabled || state == .pending)
        .accessibilityLabel(label)
        .accessibilityValue(state.map { t.word($0) } ?? "")
    }
}

struct BtnStyle: ButtonStyle {
    let c: Resolved
    let danger: Bool
    let dim: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Capsule().fill(danger ? c.danger : configuration.isPressed ? c.line : c.raised))
            .opacity(danger && configuration.isPressed ? 0.85 : dim ? 0.5 : 1)
    }
}

// An outlined 48 pt choice (the cancel reasons).
struct Outlined: ButtonStyle {
    let c: Resolved

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: c.radius - 4, style: .continuous)
        return configuration.label
            .background(shape.fill(configuration.isPressed ? c.raised : c.bg))
            .overlay(shape.strokeBorder(c.line, lineWidth: 1))
    }
}

func day(_ at: Int) -> String {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("yMMMd")
    return f.string(from: Date(timeIntervalSince1970: Double(at) / 1000))
}

// Home rows: the Subscription row (plan, price, next date) when the host gave one, "Rate {app}" when the review link can
// open, and Delete my data, always last (§3.10, §3.11, §3.13).
struct HomeRows: View {
    let c: Resolved
    let t: SupportCopy
    let s: SupportState
    let reduce: Bool
    let rate: RunState?
    let rateLabel: String
    let onOpen: () -> Void
    let onRate: () -> Void
    let onErase: () -> Void

    var body: some View {
        let sum = s.subscription.flatMap { sub -> (plan: String, detail: String)? in sub.status == .none ? nil : subscriptionSummary(sub, t, date: day) }
        RowGroup(c: c, t: t, reduce: reduce, items: [
            sum.map { MenuItem(key: "sub", over: t.subscription, label: $0.plan, detail: $0.detail, action: onOpen) },
            ShotikSupport.canRun(.writeReview) ? MenuItem(key: "rate", label: rateLabel, state: rate, action: onRate) : nil,
            MenuItem(key: "erase", label: t.deleteData, danger: true, action: onErase),
        ].compactMap { $0 })
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

// Subscription, cancel reason, the one alternative, and the help-first refund screen (§3.10).
struct SubscriptionView: View {
    let c: Resolved
    let t: SupportCopy
    let s: SupportState
    let flow: CancelFlow
    let runs: [String: RunState]
    let reduce: Bool
    let go: (FlowEvent) -> Void
    let store: (ActionKind, String) -> Void
    let onChat: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) { screen }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 16)
        }
    }

    private func head(_ text: String) -> some View {
        Text(text).sk(20, .title3, bold: true, c).foregroundColor(c.text).accessibilityAddTraits(.isHeader)
    }

    private func row(_ kind: ActionKind, _ label: String) -> MenuItem? {
        ShotikSupport.canRun(kind) ? MenuItem(key: kind.rawValue, label: label, state: runs["sub." + kind.rawValue], action: { store(kind, label) }) : nil
    }

    @ViewBuilder private var screen: some View {
        let sub = s.subscription
        switch flow.screen {
        case .sub:
            head(t.subscription)
            if let sum = sub.map({ subscriptionSummary($0, t, date: day) }) {
                let shape = RoundedRectangle(cornerRadius: c.radius - 4, style: .continuous)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sum.plan).sk(17, .headline, bold: true, c).foregroundColor(c.text)
                    if !sum.detail.isEmpty { Text(sum.detail).sk(13, .footnote, c).foregroundColor(c.sub) }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(shape.strokeBorder(c.line, lineWidth: 1))
                .accessibilityElement(children: .combine)
            }
            RowGroup(c: c, t: t, reduce: reduce, items: [
                row(.manageSubscription, t.manage),
                row(.restore, t.restore),
                row(.redeemCode, t.redeem),
                MenuItem(key: "refund", label: t.refund, action: { go(.refund) }),
                sub.map(canCancel) == true ? MenuItem(key: "cancel", label: t.cancelSub, danger: true, action: { go(.cancel) }) : nil,
            ].compactMap { $0 })
        case .reason:
            head(t.reasonTitle)
            VStack(spacing: 8) {
                ForEach(cancelReasons, id: \.self) { r in
                    Button {
                        go(.pick(r))
                    } label: {
                        Text(t.reason(r)).sk(15, .subheadline, c).foregroundColor(c.text)
                            .padding(.horizontal, 14)
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(Outlined(c: c))
                }
            }
            HStack(spacing: 8) {
                Btn(c: c, t: t, label: t.skip, reduce: reduce) { go(.pick(nil)) }
                Btn(c: c, t: t, label: fill(t.cancelIn, ["store": storeName(sub)]), state: runs["sub.manage_subscription"], reduce: reduce) { go(.store) }
            }
        case .offer:
            head(t.offerTitle)
            VStack(spacing: 8) {
                Btn(c: c, t: t, label: flow.offer?.label ?? "", reduce: reduce) { go(.accept) }
                Btn(c: c, t: t, label: t.continueCancel, state: runs["sub.manage_subscription"], reduce: reduce) { go(.continue) }
            }
        case .refund:
            head(t.refund)
            Text(t.refundHelp).sk(14, .subheadline, c).foregroundColor(c.sub).padding(.top, -6)
            RowGroup(c: c, t: t, reduce: reduce, items: [row(.restore, t.restore), MenuItem(key: "chat", label: t.chatWithUs, action: onChat)].compactMap { $0 })
            Btn(c: c, t: t, label: t.refund, state: runs["sub.request_refund"], reduce: reduce) { go(.requestRefund) }
                .padding(.top, 4)
        case nil:
            EmptyView()
        }
    }
}

enum ErasePhase: Equatable {
    case confirm, working, done, pending
}

// Delete my data: an inline confirm with Cancel and Delete side by side (Phantom), then one result and a single Close
// (Fresha for done, Shop for a request that finishes later). While deleting, Delete shows the sliding bar and Cancel dims.
struct EraseView: View {
    let c: Resolved
    let t: SupportCopy
    let reduce: Bool
    let phase: ErasePhase
    let onDelete: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let result = phase == .done || phase == .pending
        VStack(spacing: 0) {
            VStack(spacing: 16) {
                ZStack {
                    Circle().fill(phase == .done ? c.ok : phase == .pending ? c.raised : c.danger)
                    Image(systemName: phase == .done ? "checkmark" : phase == .pending ? "clock" : "trash")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(phase == .pending ? c.sub : .white)
                }
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
                Text(phase == .done ? t.deleted : phase == .pending ? t.deletePending : t.deleteConfirm)
                    .sk(20, .title3, bold: true, c).foregroundColor(c.text).multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(Reveal(reduce: reduce))
            .id(result)
            if result {
                Btn(c: c, t: t, label: t.close, reduce: reduce) { ShotikSupport.close() }
            } else {
                HStack(spacing: 8) {
                    Btn(c: c, t: t, label: t.cancel, reduce: reduce, disabled: phase == .working, action: onCancel)
                    Btn(c: c, t: t, label: t.deleteBtn, state: phase == .working ? .pending : nil, reduce: reduce, danger: true, action: onDelete)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }
}
#endif
