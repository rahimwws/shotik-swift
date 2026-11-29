// One thread: bubbles with author labels and action buttons, the receipts line under your last message, the typing row,
// quick replies with "Talk to a person", "Did this help?" on a resolved conversation, the handoff strip, the AI consent
// line, and the composer with attachments (Photo via PhotosPicker on iOS 16+, and Screenshot of the app taken when the
// widget opened).

#if canImport(UIKit) && !os(watchOS)
import PhotosUI
import ShotikCore
import ShotikSupport
import SwiftUI
import UIKit

enum Row: Identifiable {
    case msg(Message, label: String?, receipt: Receipt?, gap: CGFloat)
    case typing(String)
    case chips([String])
    case csat(CsatPrompt)

    var id: String {
        switch self {
        case .msg(let m, _, _, _): return m.localId ?? m.id
        case .typing: return "typing"
        case .chips: return "chips"
        case .csat: return "csat"
        }
    }
}

struct ThreadView: View {
    let c: Resolved
    let t: SupportCopy
    let team: String
    let quickReplies: [String]
    let reduce: Bool
    @Binding var draft: String
    @Binding var pending: [LocalAttachment]
    let runs: [String: RunState]
    let onRun: (String, SupportAction, String?) -> Void
    let home: HomeRows
    let onSent: () -> Void
    @ObservedObject private var model = SupportModel.shared
    // The conversation rated in this sheet, for the thanks line.
    @State private var rated: String?

    var body: some View {
        let s = model.state
        let id = s.activeConversationId
        let messages = id.flatMap { s.messages[$0] } ?? []
        let conv = id.flatMap { cid in s.conversations.first { $0.id == cid } }
        let handed = conv?.status == "needs_human"
        VStack(spacing: 0) {
            if messages.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Avatar(c: c, label: team, size: 44)
                    Text(t.greeting).sk(20, .title3, bold: true, c).foregroundColor(c.text).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                    Chips(c: c, items: quickReplies, reduce: reduce, center: true) { send($0, []) }
                    home.padding(.top, 8)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
            } else {
                GeometryReader { geo in
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(rows(messages, s, conv)) { row in
                                    rowView(row, width: geo.size.width - 28, id: id)
                                }
                                Color.clear.frame(height: 1).id("end")
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .bottom)
                        }
                        .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                        .onChange(of: messages.last?.id) { _ in
                            if reduce { proxy.scrollTo("end", anchor: .bottom) } else { withAnimation(Motion.bubble) { proxy.scrollTo("end", anchor: .bottom) } }
                        }
                        .onChange(of: s.typing[id ?? ""] != nil) { _ in proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
            }
            if handed {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5).fill(c.warn).frame(width: 3, height: 16)
                    Text(t.handedOff).sk(13, .footnote, c).foregroundColor(c.sub)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
            }
            if s.aiConsent == nil { consent }
            Composer(c: c, t: t, draft: $draft, pending: $pending, screenshot: model.screenshot) {
                send(draft, pending)
                draft = ""
                pending = []
            }
        }
        .onChange(of: messages.last?.id) { _ in announce(messages.last) }
    }

    // AI-drafted replies need the user's yes (Apple 5.1.2(i)): a raised line above the composer until they choose.
    private var consent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(t.consent).sk(13, .footnote, c).foregroundColor(c.sub).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ForEach([false, true], id: \.self) { allowed in
                    let label = allowed ? t.consentAllow : t.consentPerson
                    Button {
                        ShotikSupport.setAiConsent(allowed)
                    } label: {
                        Text(label).sk(14, .subheadline, bold: true, c).foregroundColor(c.text)
                    }
                    .buttonStyle(PillStyle(c: c, height: 32))
                    .accessibilityLabel(label)
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(RoundedRectangle(cornerRadius: c.radius - 4, style: .continuous).fill(c.raised))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .modifier(Reveal(reduce: reduce))
    }

    private func send(_ body: String, _ atts: [LocalAttachment]) {
        ShotikSupport.send(body, conversationId: model.state.activeConversationId, attachments: atts)
        onSent()
    }

    private func announce(_ m: Message?) {
        guard let m, m.author != Author.user, m.createdAt > model.openedAt, UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: (m.author == Author.ai ? t.ai : team) + ": " + m.body)
    }

    private func rows(_ messages: [Message], _ s: SupportState, _ conv: Conversation?) -> [Row] {
        var out: [Row] = []
        let offline = s.status != .live
        let lastMine = messages.lastIndex { $0.author == Author.user } ?? -1
        for (i, m) in messages.enumerated() {
            let prev = i > 0 ? messages[i - 1] : nil
            let first = prev == nil || prev!.author != m.author || m.createdAt - prev!.createdAt > 5 * 60_000
            let label = (m.author == Author.ai || m.author == Author.founder) && first ? (m.author == Author.ai ? t.ai : team) : nil
            let receipt = i == lastMine || m.pending != nil ? receiptOf(m, in: messages, conversation: conv, offline: offline) : nil
            out.append(.msg(m, label: label, receipt: receipt, gap: first ? 12 : 3))
        }
        let closed = conv?.status == "resolved" || conv?.status == "closed"
        if let id = s.activeConversationId, let who = s.typing[id] {
            out.append(.typing(who == .ai ? t.ai : team))
        } else if let last = messages.last, last.author == Author.ai, conv?.status != "needs_human", !closed {
            out.append(.chips(Array(last.quickReplies.prefix(3))))
        }
        if let id = s.activeConversationId, let phase = csatPrompt(conv, ratedHere: rated == id) { out.append(.csat(phase)) }
        return out
    }

    @ViewBuilder
    private func rowView(_ row: Row, width: CGFloat, id: String?) -> some View {
        switch row {
        case .msg(let m, let label, let receipt, let gap):
            Bubble(c: c, t: t, m: m, label: label, receipt: receipt, maxWidth: width * 0.82, fresh: m.createdAt > model.openedAt - 1000, reduce: reduce,
                   runs: runs) { key, a in onRun(key, a, m.conversationId) }
                .padding(.top, gap)
        case .typing(let who):
            VStack(alignment: .leading, spacing: 4) {
                Text(who).sk(12, .caption, c).foregroundColor(c.sub).padding(.leading, 4)
                Dots(color: c.sub, reduce: reduce)
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: c.radius, style: .continuous).fill(c.raised))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(fill(t.typing, ["who": who]))
        case .chips(let items):
            Chips(c: c, items: items, reduce: reduce, talk: t.talk, onPick: { send($0, []) }, onTalk: { if let id { ShotikSupport.handoff(id) } })
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12)
        case .csat(let phase):
            Csat(c: c, t: t, reduce: reduce, phase: phase) { score, comment in
                guard let id else { return }
                ShotikSupport.rate(id, score: score, comment: comment)
                rated = id
            }
        }
    }
}

struct Bubble: View {
    let c: Resolved
    let t: SupportCopy
    let m: Message
    let label: String?
    let receipt: Receipt?
    let maxWidth: CGFloat
    let fresh: Bool
    let reduce: Bool
    let runs: [String: RunState]
    let onRun: (String, SupportAction) -> Void
    @State private var shown = false

    var body: some View {
        if m.author == Author.system {
            Text(m.body).sk(12, .caption, c).foregroundColor(c.sub).multilineTextAlignment(.center)
                .padding(.vertical, 4).frame(maxWidth: .infinity)
        } else {
            let mine = m.author == Author.user
            let receiptText = receipt.map { r in r == .failed ? t.failed : t.receipt(r) + ([.seen, .delivered, .sent].contains(r) ? " · " + clock(m.createdAt) : "") }
            let animate = fresh && !reduce
            let acts = mine ? [] : m.actions
            VStack(alignment: mine ? .trailing : .leading, spacing: 0) {
                if let label {
                    HStack(spacing: 5) {
                        if m.author == Author.ai { Image(systemName: "diamond.fill").font(.system(size: 6)).foregroundColor(c.accent) }
                        Text(label).sk(12, .caption, c).foregroundColor(c.sub)
                    }
                    .padding(.leading, 4).padding(.bottom, 4)
                }
                ForEach(Array(m.images.enumerated()), id: \.offset) { _, a in
                    let w: CGFloat = 200
                    let h: CGFloat = a.width.flatMap { aw in a.height.map { ah in min(260, (w * CGFloat(ah) / CGFloat(max(1, aw))).rounded()) } } ?? 150
                    MessageImageView(key: a.uri ?? a.path ?? "", width: w, height: h, radius: c.radius - 4, placeholder: c.raised)
                        .opacity(m.pending != nil ? 0.6 : 1)
                        .padding(.bottom, 3)
                }
                if !m.body.isEmpty {
                    Text(m.body).sk(16, .body, c).foregroundColor(mine ? c.onAccent : c.text)
                        .padding(.horizontal, 13).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: c.radius, style: .continuous).fill(mine ? c.accent : c.raised))
                        .opacity(m.pending == .failed ? 0.6 : 1)
                        .textSelection(.enabled)
                }
                if !acts.isEmpty {
                    Wrap(spacing: 6, center: false) {
                        ForEach(acts) { a in
                            let key = m.id + ":" + a.id
                            let state = runs[key]
                            Button {
                                onRun(key, a)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(a.label).sk(15, .subheadline, c).foregroundColor(c.text).lineLimit(1)
                                    StateMark(c: c, state: state, reduce: reduce)
                                }
                            }
                            .buttonStyle(PillStyle(c: c, border: state == .failed ? c.danger.opacity(0.4) : nil))
                            .disabled(state == .pending)
                            .accessibilityLabel(a.label)
                            .accessibilityValue(state.map { t.word($0) } ?? "")
                        }
                    }
                    .padding(.top, 1)
                }
                if let receiptText {
                    Button {
                        if let l = m.localId { ShotikSupport.retry(l) }
                    } label: {
                        HStack(spacing: 4) {
                            if receipt == .queued { Image(systemName: "clock").font(.system(size: 10)).foregroundColor(c.faint) }
                            Text(receiptText).sk(12, .caption, c).foregroundColor(receipt == .failed ? c.danger : c.faint)
                        }
                        .padding(.top, 4).padding(.trailing, 4)
                        .frame(minHeight: receipt == .failed ? 44 : nil)
                    }
                    .disabled(receipt != .failed)
                }
            }
            .frame(maxWidth: maxWidth, alignment: mine ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
            .opacity(animate && !shown ? 0 : 1)
            .offset(y: animate && !shown ? 4 : 0)
            .onAppear {
                if animate { withAnimation(Motion.bubble) { shown = true } }
            }
            .accessibilityElement(children: acts.isEmpty ? .combine : .contain)
            .accessibilityLabel(acts.isEmpty ? (mine ? t.you : label ?? "") + ": " + (m.body.isEmpty ? t.photo : m.body) + (receiptText.map { ". " + $0 } ?? "") : "")
            .accessibilityAddTraits(receipt == .failed ? .isButton : [])
        }
    }
}

// "Did this help?" with Yes / No pills (Wolt), a one-line comment after No (WHOOP), then a small thanks line (AllTrails).
struct Csat: View {
    let c: Resolved
    let t: SupportCopy
    let reduce: Bool
    let phase: CsatPrompt
    let onRate: (Int, String?) -> Void
    @State private var commenting = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if phase == .thanks {
                Text(t.csatThanks).sk(12, .caption, c).foregroundColor(c.sub).multilineTextAlignment(.center).padding(.vertical, 4)
            } else {
                Text(t.csatAsk).sk(12, .caption, c).foregroundColor(c.sub).multilineTextAlignment(.center)
                if commenting {
                    field
                } else {
                    HStack(spacing: 8) {
                        ForEach([1, -1], id: \.self) { score in
                            let word = score == 1 ? t.csatYes : t.csatNo
                            Button {
                                if score == 1 { onRate(1, nil) } else { commenting = true }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: score == 1 ? "hand.thumbsup" : "hand.thumbsdown").font(.system(size: 14)).foregroundColor(c.text)
                                    Text(word).sk(15, .subheadline, c).foregroundColor(c.text)
                                }
                            }
                            .buttonStyle(PillStyle(c: c))
                            .accessibilityLabel(t.csatAsk + " " + word)
                        }
                    }
                    .padding(.top, 3)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
        .modifier(Reveal(reduce: reduce))
        .id(phase)
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 0) {
            TextField(t.csatComment, text: $text)
                .sk(16, .body, c)
                .foregroundColor(c.text)
                .padding(.leading, 14)
                .padding(.vertical, 6)
                .focused($focused)
                .submitLabel(.send)
                .onSubmit(sendNo)
                .onChange(of: text) { v in if v.count > 500 { text = String(v.prefix(500)) } }
                .accessibilityLabel(t.csatComment)
            Button(action: sendNo) {
                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundColor(c.onAccent)
                    .frame(width: 32, height: 32).background(Circle().fill(c.accent))
            }
            .padding(.leading, 6)
            .accessibilityLabel(t.send)
        }
        .padding(.trailing, 5)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: c.radius + 4, style: .continuous).fill(c.bg))
        .overlay(RoundedRectangle(cornerRadius: c.radius + 4, style: .continuous).strokeBorder(c.line, lineWidth: 1))
        .frame(maxWidth: 280)
        .padding(.top, 8)
        .onAppear { focused = true }
    }

    private func sendNo() {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        onRate(-1, s.isEmpty ? nil : s)
    }
}

struct Composer: View {
    let c: Resolved
    let t: SupportCopy
    @Binding var draft: String
    @Binding var pending: [LocalAttachment]
    let screenshot: UIImage?
    let onSend: () -> Void
    @State private var menu = false
    @State private var picker = false
    @State private var thumbs: [String: UIImage] = [:]

    var body: some View {
        let ready = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pending.isEmpty
        let options = attachOptions
        VStack(alignment: .leading, spacing: 0) {
            if !pending.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(pending.enumerated()), id: \.offset) { i, a in
                        ZStack(alignment: .topTrailing) {
                            Group {
                                if let img = thumbs[a.uri] { Image(uiImage: img).resizable().scaledToFill() } else { c.raised }
                            }
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: c.radius / 2, style: .continuous))
                            Button {
                                pending.remove(at: i)
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundColor(c.bg)
                                    .frame(width: 20, height: 20).background(Circle().fill(c.text)).overlay(Circle().strokeBorder(c.bg, lineWidth: 2))
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .offset(x: 18, y: -18)
                            .accessibilityLabel(t.remove)
                        }
                    }
                }
                .padding(.bottom, 8).padding(.horizontal, 4)
            }
            HStack(alignment: .bottom, spacing: 0) {
                if options.isEmpty {
                    Color.clear.frame(width: 12, height: 32)
                } else {
                    Button {
                        if options.count == 1 { run(options[0].0) } else { menu = true }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 17, weight: .medium)).foregroundColor(c.sub)
                            .frame(width: 38, height: 32).contentShape(Rectangle())
                    }
                    .frame(minHeight: 44, alignment: .bottom)
                    .accessibilityLabel(t.attach)
                    .confirmationDialog(t.attach, isPresented: $menu, titleVisibility: .hidden) {
                        ForEach(options, id: \.0) { o in Button(o.1) { run(o.0) } }
                        Button(t.cancel, role: .cancel) {}
                    }
                }
                field
                Button(action: onSend) {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundColor(ready ? c.onAccent : c.faint)
                        .frame(width: 32, height: 32).background(Circle().fill(ready ? c.accent : c.raised))
                        .frame(width: 44, height: 44, alignment: .bottomTrailing).contentShape(Rectangle())
                }
                .disabled(!ready)
                .padding(.leading, 6)
                .accessibilityLabel(t.send)
            }
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: c.radius + 4, style: .continuous).fill(c.bg))
            .overlay(RoundedRectangle(cornerRadius: c.radius + 4, style: .continuous).strokeBorder(c.line, lineWidth: 1))
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .modifier(PhotoPicker(isPresented: $picker) { add($0, name: "photo.jpg") })
    }

    @ViewBuilder private var field: some View {
        if #available(iOS 16.0, *) {
            TextField(t.placeholder, text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .sk(16, .body, c)
                .foregroundColor(c.text)
                .padding(.vertical, 6)
                .accessibilityLabel(t.placeholder)
        } else {
            TextField(t.placeholder, text: $draft)
                .sk(16, .body, c)
                .foregroundColor(c.text)
                .padding(.vertical, 6)
                .accessibilityLabel(t.placeholder)
        }
    }

    private var attachOptions: [(String, String)] {
        var out: [(String, String)] = []
        if #available(iOS 16.0, *) { out.append(("photo", t.photo)) }
        if screenshot != nil { out.append(("shot", t.screenshot)) }
        return out
    }

    private func run(_ id: String) {
        if id == "photo" { picker = true }
        if id == "shot", let img = screenshot {
            let box = Unchecked(img)
            Task {
                let data = await Task.detached(priority: .userInitiated) { box.value.jpegData(compressionQuality: 0.9) }.value
                if let data { add(data, name: "screenshot.jpg") }
            }
        }
    }

    private func add(_ data: Data, name: String) {
        let box = Unchecked(data)
        Task {
            let made = await Task.detached(priority: .userInitiated) { Unchecked(ShotikImage.attachment(from: box.value, name: name)) }.value
            guard let a = made.value else { return }
            if let thumb = await ImageStore.shared.load(a.uri, maxPixel: 168) { thumbs[a.uri] = thumb }
            if pending.count < 4 { pending.append(a) }
        }
    }
}

// The system photo picker (PhotosPicker, iOS 16+). On iOS 15 the attach menu offers Screenshot only.
struct PhotoPicker: ViewModifier {
    @Binding var isPresented: Bool
    let onPick: (Data) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.modifier(PhotoPicker16(isPresented: $isPresented, onPick: onPick))
        } else {
            content
        }
    }
}

@available(iOS 16.0, *)
struct PhotoPicker16: ViewModifier {
    @Binding var isPresented: Bool
    let onPick: (Data) -> Void
    @State private var item: PhotosPickerItem?

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $isPresented, selection: $item, matching: .images, photoLibrary: .shared())
            .onChange(of: item) { picked in
                guard let picked else { return }
                item = nil
                Task {
                    if let data = try? await picked.loadTransferable(type: Data.self) { onPick(data) }
                }
            }
    }
}
#endif
