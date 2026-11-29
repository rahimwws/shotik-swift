// The chat sheet: header with presence, the conversation list or one thread, and the v1.1 screens (Subscription with
// the honest cancel and the help-first refund, Delete my data). Layout, sizes and copy follow the reference's sheet.tsx
// row for row (REFS.md); the sheet itself is the system iOS sheet.

#if canImport(UIKit) && !os(watchOS)
import ShotikCore
import ShotikSupport
import SwiftUI

struct SupportSheet: View {
    let options: SupportWidgetOptions
    @ObservedObject private var model = SupportModel.shared
    @Environment(\.colorScheme) private var system
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.displayScale) private var scale
    @State private var composing = false
    @State private var draft = ""
    @State private var pending: [LocalAttachment] = []
    @State private var flow = CancelFlow.start
    // Action buttons by key (message id + action id, or "sub." + kind for the Subscription screens).
    @State private var runs: [String: RunState] = [:]
    @State private var erase: ErasePhase?

    private var t: SupportCopy { SupportCopy.forLocale(options.locale) }

    var body: some View {
        let c = Resolved(options.theme, system: system)
        let t = self.t
        let s = model.state
        let inThread = s.activeConversationId != nil || composing || s.conversations.isEmpty
        let rateLabel = options.appName.map { fill(t.rateApp, ["app": $0]) } ?? t.rateThisApp
        let home = HomeRows(c: c, t: t, s: s, reduce: reduce, rate: runs["sub.write_review"], rateLabel: rateLabel,
                            onOpen: { go(.open) }, onRate: { store(.writeReview, rateLabel) }, onErase: { erase = .confirm })
        let content = VStack(spacing: 0) {
            header(c, t, s, inThread: inThread)
            Rectangle().fill(c.line).frame(height: 1 / scale)
            if let phase = erase {
                EraseView(c: c, t: t, reduce: reduce, phase: phase, onDelete: deleteAll, onCancel: { erase = nil })
            } else if flow.screen != nil {
                SubscriptionView(c: c, t: t, s: s, flow: flow, runs: runs, reduce: reduce, go: go, store: store, onChat: chat)
            } else if inThread {
                ThreadView(c: c, t: t, team: options.teamName ?? t.team, quickReplies: options.quickReplies, reduce: reduce, draft: $draft, pending: $pending,
                           runs: runs, onRun: run, home: home) { composing = false }
            } else {
                list(c, t, s, home)
            }
        }
        .background(c.bg.ignoresSafeArea())
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .environment(\.colorScheme, c.dark ? .dark : .light)
        if #available(iOS 16.4, *) {
            content
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(c.radius + 10)
        } else if #available(iOS 16.0, *) {
            content.presentationDetents([.large]).presentationDragIndicator(.visible)
        } else {
            content
        }
    }

    private func run(_ key: String, _ action: SupportAction, _ conversationId: String?) {
        guard runs[key] != .pending else { return }
        runs[key] = .pending
        Task {
            let r = await perform(action, conversationId: conversationId)
            runs[key] = runState(r)
        }
    }

    private func store(_ kind: ActionKind, _ label: String) {
        run("sub." + kind.rawValue, SupportAction(id: "widget." + kind.rawValue, kind: kind, label: label), nil)
    }

    // One step of the cancel flow: post its events, then run the store action, or ask for the offer with the draft ready.
    private func go(_ e: FlowEvent) {
        let step = stepFlow(flow, e, offers: model.state.widget?.offers ?? [:])
        for x in step.track { ShotikSupport.track(x.kind, JSONObject(x.data.mapValues { JSON.string($0) })) }
        let was = flow
        flow = step.flow
        switch step.run {
        case .offer:
            guard let r = was.reason, let o = was.offer else { return }
            ShotikSupport.askForOffer(r)
            draft = fill(t.offerDraft, ["label": o.label])
            composing = true
        case .manageSubscription:
            store(.manageSubscription, t.manage)
        case .requestRefund:
            store(.requestRefund, t.refund)
        case nil:
            break
        }
    }

    private func chat() {
        flow = .start
        ShotikSupport.select(nil)
        composing = true
    }

    // Delete my data (§3.13): the client wipes the device first, so everything this sheet holds goes with it.
    private func deleteAll() {
        erase = .working
        Task {
            let r = await ShotikSupport.deleteMyData()
            draft = ""
            pending = []
            composing = false
            flow = .start
            runs = [:]
            erase = r == .done ? .done : .pending
        }
    }

    private func header(_ c: Resolved, _ t: SupportCopy, _ s: SupportState, inThread: Bool) -> some View {
        let title = options.title ?? t.title
        let queued = s.queuedCount
        let status: (Color, String) = switch s.status {
        case .live: (c.ok, t.online)
        case .offline: (c.danger, queued > 0 ? t.offline + " · " + fill(t.queuedN, ["n": String(queued)]) : t.offline)
        case .error: (c.danger, t.error + " · " + t.retry)
        default: (c.faint, t.connecting)
        }
        let back = erase == .confirm || (erase == nil && (flow.screen != nil || (inThread && !s.conversations.isEmpty)))
        return HStack(spacing: 10) {
            if back {
                Button {
                    if erase != nil {
                        erase = nil
                    } else if flow.screen != nil {
                        go(.back)
                    } else {
                        composing = false
                        ShotikSupport.select(nil)
                    }
                } label: {
                    Image(systemName: "chevron.backward").font(.system(size: 17, weight: .semibold)).foregroundColor(c.text)
                        .frame(width: 24, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(t.back)
            }
            Avatar(c: c, label: title, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).sk(16, .headline, bold: true, c).foregroundColor(c.text).lineLimit(1).accessibilityAddTraits(.isHeader)
                Button {
                    ShotikSupport.reconnect()
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(status.0).frame(width: 6, height: 6)
                        Text(status.1).sk(12, .caption, c).foregroundColor(c.sub).lineLimit(1)
                    }
                }
                .disabled(s.status != .error)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(s.status == .error ? .isButton : .updatesFrequently)
            }
            Spacer(minLength: 0)
            Button {
                ShotikSupport.close()
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundColor(c.sub)
                    .frame(width: 28, height: 28).background(Circle().fill(c.raised))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(t.close)
        }
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, 6)
    }

    private func list(_ c: Resolved, _ t: SupportCopy, _ s: SupportState, _ home: HomeRows) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    home
                    ForEach(s.conversations) { conv in
                        ConvRow(c: c, t: t, conv: conv, unread: s.unreadBy[conv.id] != nil) { ShotikSupport.select(conv.id) }
                    }
                }
                .padding(.vertical, 6)
            }
            Button {
                composing = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus").font(.system(size: 15, weight: .semibold))
                    Text(t.newMessage).sk(16, .body, bold: true, c)
                }
                .foregroundColor(c.onAccent)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Capsule().fill(c.accent))
            }
            .buttonStyle(Opacity())
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
    }
}

struct Opacity: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.85 : 1)
    }
}

struct ConvRow: View {
    let c: Resolved
    let t: SupportCopy
    let conv: Conversation
    let unread: Bool
    let action: () -> Void

    var body: some View {
        let pill: (String, Color)? = conv.status == "needs_human" ? (t.person, c.warn) : (conv.status == "resolved" || conv.status == "closed") ? (t.resolved, c.ok) : nil
        let who = conv.lastAuthor == "user" ? t.you + ": " : conv.lastAuthor == "ai" ? t.ai + ": " : ""
        return Button(action: action) {
            HStack(spacing: 12) {
                Avatar(c: c, label: conv.subject ?? "?", size: 36, ai: conv.lastAuthor == "ai")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(conv.subject ?? t.newMessage).sk(15, .subheadline, bold: unread, c).foregroundColor(c.text).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(clock(conv.lastMessageAt)).sk(12, .caption, c, mono: true).foregroundColor(c.faint)
                    }
                    HStack(spacing: 8) {
                        Text(who + (conv.lastPreview ?? "")).sk(14, .subheadline, c).foregroundColor(unread ? c.text : c.sub).lineLimit(1)
                        Spacer(minLength: 0)
                        if let pill {
                            Text(pill.0).sk(11, .caption2, bold: true, c).foregroundColor(pill.1)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Capsule().fill(pill.1.opacity(0.13)))
                        }
                        if unread { Circle().fill(c.accent).frame(width: 8, height: 8) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress(c: c))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

struct RowPress: ButtonStyle {
    let c: Resolved
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? c.raised : .clear)
    }
}

func clock(_ at: Int) -> String {
    let d = Date(timeIntervalSince1970: Double(at) / 1000)
    let f = DateFormatter()
    if Calendar.current.isDateInToday(d) {
        f.timeStyle = .short
        f.dateStyle = .none
    } else {
        f.setLocalizedDateFormatFromTemplate("MMMd")
    }
    return f.string(from: d)
}
#endif
