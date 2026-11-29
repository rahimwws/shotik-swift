// The widget's v1.1 logic, mirroring server/test/support-widget.test.ts (the React Native flow.ts): the honest cancel flow,
// the subscription row, CSAT, action button states, and the en/ru catalog against PROTOCOL.md §3.12-3.13 word for word.

import XCTest
@testable import ShotikCore
@testable import ShotikSupport
@testable import ShotikSupportUI

final class WidgetFlowTests: XCTestCase {
    let offers: [CancelReason: Offer] = [
        .tooExpensive: Offer(json: ["kind": "chat", "label": "Ask for a better price"])!,
        .notUsing: Offer(json: ["kind": "chat", "label": "Pause instead"])!,
        .mistake: Offer(json: ["kind": "chat", "label": "never shown"])!,
    ]

    // Runs events from the start and collects every posted event and run.
    func play(_ events: [FlowEvent], _ o: [CancelReason: Offer]? = nil) -> (flow: CancelFlow, track: [Tracked], runs: [FlowRun]) {
        var flow = CancelFlow.start
        var track: [Tracked] = []
        var runs: [FlowRun] = []
        for e in events {
            let s = stepFlow(flow, e, offers: o ?? offers)
            flow = s.flow
            track += s.track
            if let r = s.run { runs.append(r) }
        }
        return (flow, track, runs)
    }

    func testCancelReasonThenTheFoundersOneAlternativeTakingItRunsAskForOfferAndPostsNothingItself() {
        let r = play([.open, .cancel, .pick(.tooExpensive)])
        XCTAssertEqual(r.flow.screen, .offer)
        XCTAssertEqual(r.flow.offer?.label, "Ask for a better price")
        XCTAssertEqual(r.track, [Tracked(kind: .cancelStarted), Tracked(kind: .cancelReason, data: ["reason": "too_expensive"]),
                                 Tracked(kind: .offerShown, data: ["reason": "too_expensive"])])
        XCTAssertEqual(r.runs, [])
        let take = stepFlow(r.flow, .accept, offers: offers)
        XCTAssertEqual(take.run, .offer)
        XCTAssertEqual(take.track, [])
        XCTAssertNil(take.flow.screen)
    }

    func testContinueToCancelNextToTheOfferGoesToTheStoreAndPostsCancelContinued() {
        let r = play([.open, .cancel, .pick(.tooExpensive), .continue])
        XCTAssertEqual(r.track.last, Tracked(kind: .cancelContinued))
        XCTAssertEqual(r.runs, [.manageSubscription])
        XCTAssertEqual(r.flow.screen, .sub)
    }

    func testAtMostOneOfferPerFlowEvenAfterGoingBackAndPickingAnotherReason() {
        let r = play([.open, .cancel, .pick(.tooExpensive), .back, .pick(.notUsing)])
        XCTAssertEqual(r.track.filter { $0.kind == .offerShown }.count, 1)
        XCTAssertEqual(r.runs, [.manageSubscription])
        XCTAssertEqual(Array(r.track.suffix(2)), [Tracked(kind: .cancelReason, data: ["reason": "not_using"]), Tracked(kind: .cancelContinued)])
    }

    func testSubscribedByMistakeGoesStraightToTheRefundScreenNeverToAnOfferAndBackReturnsToTheReasons() {
        let r = play([.open, .cancel, .pick(.mistake)])
        XCTAssertEqual(r.flow.screen, .refund)
        XCTAssertEqual(Array(r.track.dropFirst()), [Tracked(kind: .cancelReason, data: ["reason": "mistake"]), Tracked(kind: .refundHelp)])
        XCTAssertEqual(stepFlow(r.flow, .back, offers: offers).flow.screen, .reason)
        let ask = stepFlow(r.flow, .requestRefund, offers: offers)
        XCTAssertEqual(ask.track, [Tracked(kind: .refundRequested)])
        XCTAssertEqual(ask.run, .requestRefund)
    }

    func testSkipAndCancelInAppStoreGoToTheStoreWithoutAReasonAndNoOffersMeansNoOfferScreen() {
        let skip = play([.open, .cancel, .pick(nil)])
        XCTAssertEqual(skip.track, [Tracked(kind: .cancelStarted), Tracked(kind: .cancelContinued)])
        XCTAssertEqual(skip.runs, [.manageSubscription])
        let store = play([.open, .cancel, .store])
        XCTAssertEqual(store.track, [Tracked(kind: .cancelStarted), Tracked(kind: .cancelContinued)])
        let none = play([.open, .cancel, .pick(.bug)], [:])
        XCTAssertFalse(none.track.contains { $0.kind == .offerShown })
        XCTAssertEqual(none.runs, [.manageSubscription])
    }

    func testRefundFromTheSubscriptionScreenIsHelpFirstAndBackReturnsToTheSubscription() {
        let r = play([.open, .refund])
        XCTAssertEqual(r.flow.screen, .refund)
        XCTAssertEqual(r.track, [Tracked(kind: .refundHelp)])
        XCTAssertEqual(stepFlow(r.flow, .back, offers: offers).flow.screen, .sub)
        var onSub = r.flow
        onSub.screen = .sub
        XCTAssertNil(stepFlow(onSub, .back, offers: offers).flow.screen)
    }

    let en = SupportCopy.en
    let ru = SupportCopy.ru

    func date(_ ms: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    func utc(_ y: Int, _ m: Int, _ d: Int) -> Int {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return Int(c.date(from: DateComponents(year: y, month: m, day: d))!.timeIntervalSince1970 * 1000)
    }

    func sub(_ change: (inout SupportSubscription) -> Void = { _ in }) -> SupportSubscription {
        var s = SupportSubscription(status: .active, product: "Pro yearly", price: "$39.99", renewsAt: utc(2027, 1, 5), willRenew: true)
        change(&s)
        return s
    }

    func testSubscriptionRowShowsPlanPriceAndTheDateThatMattersAndOnlyRenewingPlansOfferCancel() {
        let row = subscriptionSummary(sub(), en, date: date)
        XCTAssertEqual(row.plan, "Pro yearly")
        XCTAssertEqual(row.detail, "$39.99 · Renews 2027-01-05")
        XCTAssertEqual(subscriptionSummary(sub { $0.status = .trial; $0.trialEndsAt = self.utc(2026, 12, 2) }, ru, date: date).detail,
                       "$39.99 · Пробный период до 2026-12-02")
        XCTAssertEqual(subscriptionSummary(sub { $0.status = .cancelled; $0.expiresAt = self.utc(2027, 1, 5) }, en, date: date).detail, "$39.99 · Ends 2027-01-05")
        XCTAssertEqual(subscriptionSummary(sub { $0.status = .expired; $0.product = nil; $0.price = nil }, en, date: date).plan, "Subscription")
        XCTAssertTrue(canCancel(sub()))
        XCTAssertFalse(canCancel(sub { $0.willRenew = false }))
        XCTAssertFalse(canCancel(sub { $0.period = "lifetime" }))
        XCTAssertFalse(canCancel(sub { $0.status = .expired }))
        XCTAssertEqual(storeName(sub { $0.store = .play }), "Google Play")
        XCTAssertEqual(storeName(sub { $0.store = .appStore }), "App Store")
        XCTAssertEqual(storeName(nil), "App Store")
    }

    func testCsatIsAskedOnceAConversationIsResolvedAndUnratedThanksRightAfterRatingNeverOnOpenOnes() {
        func conv(status: String = "resolved", csat: Int? = nil) -> Conversation {
            Conversation(id: "sc_1", status: status, lastMessageAt: 0, lastAuthor: Author.founder, createdAt: 0, csat: csat)
        }
        XCTAssertEqual(csatPrompt(conv(), ratedHere: false), .ask)
        XCTAssertNil(csatPrompt(conv(csat: -1), ratedHere: false))
        XCTAssertEqual(csatPrompt(conv(csat: 1), ratedHere: true), .thanks)
        XCTAssertNil(csatPrompt(conv(status: "open"), ratedHere: false))
        XCTAssertNil(csatPrompt(nil, ratedHere: false))
    }

    func testActionButtonsKeepDoneAndFailedAndCancelledGoesBackToIdle() {
        XCTAssertEqual(runState(.done), .done)
        XCTAssertEqual(runState(.failed), .failed)
        XCTAssertNil(runState(.cancelled))
    }

    func strings(_ c: SupportCopy) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Mirror(reflecting: c).children.compactMap { ch in (ch.value as? String).map { (ch.label ?? "", $0) } })
    }

    func testCatalogEnAndRuKeyForKeyProtocolCopyWordForWordNoAllCaps() throws {
        XCTAssertEqual(strings(ru).keys.sorted(), strings(en).keys.sorted())
        XCTAssertEqual(strings(en).count, 77)
        for (k, v) in strings(ru) { XCTAssertFalse(v.trimmingCharacters(in: .whitespaces).isEmpty, "ru.\(k) is empty") }
        XCTAssertEqual(en.consent, "Replies may be drafted by AI and checked by the team.")
        XCTAssertEqual([en.consentAllow, en.consentPerson], ["Allow", "Only a person"])
        XCTAssertEqual(ru.consent, "Ответы может готовить ИИ, команда их проверяет.")
        XCTAssertEqual([ru.consentAllow, ru.consentPerson], ["Разрешить", "Только человек"])
        XCTAssertEqual(en.friction, "Something wrong? Write to us")
        XCTAssertEqual(ru.friction, "Что-то не так? Напишите нам")
        let caps = try NSRegularExpression(pattern: "\\b[A-ZА-Я]{3,}\\b")
        for c in [en, ru] {
            for (k, v) in strings(c) {
                let s = v.replacingOccurrences(of: "\\bAI\\b|\\bИИ\\b", with: "", options: .regularExpression)
                XCTAssertNil(caps.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), "\(k) is all caps: \(v)")
            }
        }
        XCTAssertEqual(fill(en.offerDraft, ["label": "X"]), "I'd like this offer: X")
    }

    func testDeleteMyDataRowConfirmAndResultCopyArePROTOCOL313WordForWord() {
        XCTAssertEqual([en.deleteData, en.deleteConfirm, en.deleteBtn, en.cancel], ["Delete my data", "Delete your chats and app usage data? This can't be undone.", "Delete", "Cancel"])
        XCTAssertEqual([en.deleted, en.deletePending], ["Your data is deleted.", "We'll finish deleting when you're back online."])
        XCTAssertEqual([ru.deleteData, ru.deleteConfirm, ru.deleteBtn, ru.cancel],
                       ["Удалить мои данные", "Удалить ваши переписки и данные об использовании приложения? Это нельзя отменить.", "Удалить", "Отмена"])
        XCTAssertEqual(ru.deletePending, "Удалим, когда появится сеть.")
    }
}
