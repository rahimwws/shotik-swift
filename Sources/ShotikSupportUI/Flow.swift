// The widget's v1.1 logic without SwiftUI, ported from sdk/react-native/src/flow.ts so swift test runs it on macOS: the honest
// cancel flow (PROTOCOL.md §3.10), the subscription summary, the CSAT prompt (§3.12) and action button states (§3.9).

import ShotikSupport

enum CancelScreen: Sendable, Equatable {
    case sub, reason, offer, refund
}

struct CancelFlow: Sendable, Equatable {
    var screen: CancelScreen?
    var reason: CancelReason?
    // The one alternative shown in this flow (kept here: showing it empties widget.offers for the cooldown).
    var offer: Offer?
    var offered = false
    // Where the refund screen goes back to: the subscription screen, or the reasons after "Subscribed by mistake".
    var from: CancelScreen?

    static let start = CancelFlow()
}

let cancelReasons: [CancelReason] = [.tooExpensive, .notUsing, .bug, .mistake, .other]

enum FlowEvent: Sendable, Equatable {
    case open, cancel, refund, store, accept, `continue`, requestRefund, back
    // A reason, or nil for Skip.
    case pick(CancelReason?)
}

// What the widget runs after a step: a store action, or askForOffer (which posts offer_accepted itself).
enum FlowRun: Sendable, Equatable {
    case manageSubscription, requestRefund, offer
}

struct Tracked: Sendable, Equatable {
    var kind: SupportEventKind
    var data: [String: String] = [:]
}

struct FlowStep: Sendable, Equatable {
    var flow: CancelFlow
    var track: [Tracked] = []
    var run: FlowRun?
}

func stepFlow(_ f: CancelFlow, _ e: FlowEvent, offers: [CancelReason: Offer]) -> FlowStep {
    func to(_ change: (inout CancelFlow) -> Void, _ track: [Tracked] = [], _ run: FlowRun? = nil) -> FlowStep {
        var next = f
        change(&next)
        return FlowStep(flow: next, track: track, run: run)
    }
    let toStore = [Tracked(kind: .cancelContinued)]
    switch e {
    case .open:
        return to { $0.screen = .sub; $0.from = nil }
    case .cancel:
        return to({ $0.screen = .reason; $0.reason = nil }, [Tracked(kind: .cancelStarted)])
    case .refund:
        return to({ $0.screen = .refund; $0.from = f.screen ?? .sub }, [Tracked(kind: .refundHelp)])
    case .pick(let r):
        let said = r.map { [Tracked(kind: .cancelReason, data: ["reason": $0.rawValue])] } ?? []
        if r == .mistake { return to({ $0.reason = r; $0.screen = .refund; $0.from = .reason }, said + [Tracked(kind: .refundHelp)]) }
        if let r, !f.offered, let offer = offers[r] {
            return to({ $0.reason = r; $0.screen = .offer; $0.offer = offer; $0.offered = true }, said + [Tracked(kind: .offerShown, data: ["reason": r.rawValue])])
        }
        return to({ $0.reason = r; $0.screen = .sub }, said + toStore, .manageSubscription)
    case .store, .continue:
        return to({ $0.screen = .sub }, toStore, .manageSubscription)
    case .accept:
        return to({ $0.screen = nil }, [], f.offer != nil && f.reason != nil ? .offer : nil)
    case .requestRefund:
        return to({ $0.screen = .sub }, [Tracked(kind: .refundRequested)], .requestRefund)
    case .back:
        let back: CancelScreen? = switch f.screen {
        case .offer: .reason
        case .reason: .sub
        case .refund: f.from
        default: nil
        }
        return to { $0.screen = back }
    }
}

// Only a renewing plan can be cancelled; lifetime purchases and ended plans can't.
func canCancel(_ sub: SupportSubscription) -> Bool {
    [.trial, .active, .grace, .billingRetry].contains(sub.status) && sub.willRenew != false && sub.period != "lifetime"
}

func storeName(_ sub: SupportSubscription?) -> String { sub?.store == .play ? "Google Play" : "App Store" }

// The Subscription row: plan, then price and the next date that matters.
func subscriptionSummary(_ sub: SupportSubscription, _ t: SupportCopy, date: (Int) -> String) -> (plan: String, detail: String) {
    let when: String
    if sub.status == .expired || sub.status == .refunded {
        when = t.ended
    } else if sub.status == .trial, let at = sub.trialEndsAt {
        when = fill(t.trialEnds, ["date": date(at)])
    } else if sub.status == .cancelled || sub.willRenew == false {
        when = sub.expiresAt.map { fill(t.ends, ["date": date($0)]) } ?? ""
    } else {
        when = sub.renewsAt.map { fill(t.renews, ["date": date($0)]) } ?? ""
    }
    let plan = sub.product.flatMap { $0.isEmpty ? nil : $0 } ?? t.subscription
    return (plan, [sub.price ?? "", when].filter { !$0.isEmpty }.joined(separator: " · "))
}

enum CsatPrompt: Sendable, Equatable {
    case ask, thanks
}

// "Did this help?" once a conversation is resolved and not rated yet; "Thanks" right after the user rated it.
func csatPrompt(_ conv: Conversation?, ratedHere: Bool) -> CsatPrompt? {
    if ratedHere { return .thanks }
    return conv?.status == "resolved" && conv?.csat == nil ? .ask : nil
}

enum RunState: Sendable, Equatable {
    case pending, done, failed
}

// A cancelled action (the user closed the store sheet) goes back to its idle look.
func runState(_ r: ActionResult) -> RunState? {
    switch r {
    case .done: return .done
    case .failed: return .failed
    case .cancelled: return nil
    }
}
