// Tap capture: the id prop and key order (PROTOCOL.md 4.1), the Support overlay as a screen, the screen surviving a
// reconfigure, the accessibility pick rules, and the cost of the touch path.

import CoreGraphics
import QuartzCore
import XCTest
@testable import ShotikAnalytics
@testable import ShotikCore
@testable import ShotikSupport

final class CaptureTests: XCTestCase {
    var store = MemoryStorage()
    var clock = ManualScheduler()
    var net = FakeTransport()

    func make() -> Analytics {
        Analytics(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590", consent: .pending, storage: store, transport: net, scheduler: clock,
                  identity: ShotikIdentity(), random: { 0.5 }, device: { DeviceContext(platform: "ios") })
    }

    func testTapAndRageCarryIdInCoreTsKeyOrder() {
        let a = make()
        for i in 0..<3 {
            a.tap(Tap(el: "Button#continue", id: "continue", label: "Continue", x: 200 + Double(i), y: 700, nx: 500, ny: 800, dead: true, input: false))
        }
        a.tap(Tap(el: "View", x: 10, y: 10, nx: 25, ny: 11))
        let tap = a.queue.first { $0.type == .tap }!
        XCTAssertEqual(JSON.object(tap.props!).serialized(),
                       #"{"el":"Button#continue","x":200,"y":700,"nx":500,"ny":800,"id":"continue","label":"Continue","dead":1}"#)
        let rage = a.queue.first { $0.type == .rage }!
        XCTAssertEqual(JSON.object(rage.props!).serialized(), #"{"el":"Button#continue","id":"continue","label":"Continue","n":3,"x":202,"y":700}"#)
        a.stop()
        XCTAssertNil(a.queue.last?.props?["id"], "no id when the element has none")
    }

    func testSupportOverlayIsTheScreenWhileOpenAndLeavesOnClose() {
        let a = make()
        a.screenView("Settings")
        clock.advance(2000)
        a.overlay("Support", open: true)
        a.tap(Tap(el: "Button#send", x: 1, y: 1, nx: 1, ny: 1))
        clock.advance(5000)
        a.overlay("Support", open: false)
        a.tap(Tap(el: "Button#sign-in", x: 1, y: 1, nx: 1, ny: 1))
        a.stop()
        let ev = a.queue.filter { $0.type != .session }
        XCTAssertEqual(ev.map(\.type), [.screen, .leave, .screen, .tap, .leave, .tap])
        XCTAssertEqual(ev[2].name, "Support")
        XCTAssertEqual(ev[2].props, ["from": "Settings"])
        XCTAssertEqual(ev[3].screen, "Support", "taps in the widget are not Settings taps")
        XCTAssertEqual(ev[4].screen, "Support")
        XCTAssertEqual(ev[4].props?["dur"], 5000)
        XCTAssertEqual(ev[5].screen, "Settings", "closing returns to the screen underneath without a new screen view")
        XCTAssertEqual(a.queue.filter { $0.type == .screen && $0.name == "Settings" }.count, 1)
    }

    func testScreenSurvivesReconfigure() {
        Shotik.storage = MemoryStorage()
        Shotik.transport = FakeTransport()
        Shotik.sockets = FakeSockets()
        Shotik.configure(appKey: "spk_first", serverUrl: "http://127.0.0.1:1")
        ShotikAnalytics.screen("Onboarding")
        Shotik.configure(appKey: "spk_second", serverUrl: "http://127.0.0.1:2")
        Shotik.queue.sync {}
        Shotik.queue.sync {
            XCTAssertEqual(AnalyticsHub.shared.client?.appKey, "spk_second")
            XCTAssertEqual(AnalyticsHub.shared.client?.currentScreen, "Onboarding")
            XCTAssertEqual(AnalyticsHub.shared.client?.queue.last { $0.type == .screen }?.name, "Onboarding")
        }
    }

    func testFrontMostRootWinsAndSmallestInteractiveElement() {
        // Settings underneath (an Email field across the screen), the Support sheet on top from y 100.
        let settings = AXRootFrame(frame: CGRect(x: 0, y: 0, width: 400, height: 900), nodes: [
            AXCandidate(frame: CGRect(x: 0, y: 600, width: 400, height: 60), interactive: true),
        ])
        let sheet = AXRootFrame(frame: CGRect(x: 0, y: 100, width: 400, height: 800), nodes: [
            AXCandidate(frame: CGRect(x: 0, y: 100, width: 400, height: 800), interactive: false),
            AXCandidate(frame: CGRect(x: 340, y: 610, width: 44, height: 44), interactive: true),
            AXCandidate(frame: CGRect(x: 0, y: 590, width: 400, height: 80), interactive: true),
        ])
        let roots = [sheet, settings]
        XCTAssertEqual(AXPick.pick(roots, at: CGPoint(x: 360, y: 630)).map { [$0.root, $0.node ?? -1] }, [0, 1], "Send in the sheet, not Email below")
        XCTAssertEqual(AXPick.pick(roots, at: CGPoint(x: 100, y: 630)).map { [$0.root, $0.node ?? -1] }, [0, 2])
        XCTAssertEqual(AXPick.pick(roots, at: CGPoint(x: 100, y: 300)).map { [$0.root, $0.node ?? -1] }, [0, 0], "plain text: not interactive")
        XCTAssertEqual(AXPick.pick(roots, at: CGPoint(x: 100, y: 50)).map { [$0.root, $0.node ?? -1] }, [1, -1], "above the sheet: the screen, empty space")
        XCTAssertNil(AXPick.pick(roots, at: CGPoint(x: 500, y: 50)))
        // A labelled container ("Welcome Welcome") around the button: the button wins.
        let onboarding = AXRootFrame(frame: CGRect(x: 0, y: 0, width: 400, height: 900), nodes: [
            AXCandidate(frame: CGRect(x: 0, y: 0, width: 400, height: 900), interactive: false),
            AXCandidate(frame: CGRect(x: 24, y: 780, width: 352, height: 50), interactive: true),
        ])
        XCTAssertEqual(AXPick.pick([onboarding], at: CGPoint(x: 200, y: 800))?.node, 1)
    }

    func testTouchPathOnlyQueuesAndSchedulesOnePerBurst() {
        final class W {}
        let w = W()
        let q = TouchQueue<W>()
        XCTAssertTrue(q.add(w, start: .zero, end: .zero, duration: 0.1, ts: 1, screen: nil, tag: nil))
        XCTAssertFalse(q.add(w, start: .zero, end: .zero, duration: 0.1, ts: 2, screen: nil, tag: nil))
        XCTAssertEqual(q.take().map(\.ts), [1, 2])
        XCTAssertTrue(q.add(w, start: .zero, end: .zero, duration: 0.1, ts: 3, screen: nil, tag: nil), "a new burst schedules again")
        var cost: [Double] = []
        for i in 0..<1000 {
            let t0 = CACurrentMediaTime()
            if q.add(w, start: CGPoint(x: i, y: i), end: CGPoint(x: i, y: i), duration: 0.1, ts: Int(Date().timeIntervalSince1970 * 1000),
                     screen: ScreenMirror.current, tag: nil) {
                DispatchQueue.main.async {}
            }
            cost.append((CACurrentMediaTime() - t0) * 1000)
            if i % 2 == 1 { _ = q.take() }
        }
        let s = cost.sorted()
        let p95 = s[949]
        print(String(format: "[perf] touch path: median %.5f ms, p95 %.5f ms, max %.5f ms (1000 synthetic taps)", s[500], p95, s.last!))
        XCTAssertLessThan(p95, 0.1)
    }

    func testTouchRecordKeepsScreenAndTagFromTouchTime() {
        final class W {}
        let w = W()
        let q = TouchQueue<W>()
        _ = q.add(w, start: .zero, end: .zero, duration: 0.1, ts: 1, screen: "Onboarding", tag: TagHit(id: "get-started", label: "Get started"))
        let t = q.take()[0]
        XCTAssertEqual(t.screen, "Onboarding")
        XCTAssertEqual(t.tag, TagHit(id: "get-started", label: "Get started"))
    }

    func testTapIsRecordedOnTheScreenItHappenedOn() {
        let a = make()
        a.screenView("Onboarding")
        a.screenView("Paywall")
        for i in 0..<3 {
            a.tap(Tap(el: "Tag#get-started", id: "get-started", x: 200 + Double(i), y: 700, nx: 500, ny: 800, screen: "Onboarding"))
        }
        a.tap(Tap(el: "View", x: 1, y: 1, nx: 1, ny: 1))
        let taps = a.queue.filter { $0.type == .tap || $0.type == .rage }
        XCTAssertEqual(taps.map(\.screen), ["Onboarding", "Onboarding", "Onboarding", "Onboarding"], "taps and the rage keep the touch-time screen")
        a.stop()
        XCTAssertEqual(a.queue.last?.screen, "Paywall", "without one, the current screen")
    }

    func testScreenMirrorFollowsScreensAndOverlay() {
        let a = make()
        a.screenView("Settings")
        XCTAssertEqual(ScreenMirror.current, "Settings")
        a.overlay("Support", open: true)
        XCTAssertEqual(ScreenMirror.current, "Support")
        a.overlay("Support", open: false)
        XCTAssertEqual(ScreenMirror.current, "Settings")
    }

    func testTagsInTheFrontLayerWinSmallestThenLatest() {
        let settingsRow = TagCandidate(frame: CGRect(x: 0, y: 600, width: 400, height: 60), layer: 0, order: 1)
        let sheetSend = TagCandidate(frame: CGRect(x: 340, y: 610, width: 44, height: 44), layer: 1, order: 2)
        let sheetComposer = TagCandidate(frame: CGRect(x: 0, y: 590, width: 400, height: 80), layer: 1, order: 3)
        let tags = [settingsRow, sheetSend, sheetComposer]
        XCTAssertEqual(TagPick.pick(tags, at: CGPoint(x: 360, y: 630), frontLayer: 1), 1, "the sheet's Send, not the row under the sheet")
        XCTAssertEqual(TagPick.pick(tags, at: CGPoint(x: 100, y: 630), frontLayer: 1), 2)
        XCTAssertNil(TagPick.pick([settingsRow], at: CGPoint(x: 100, y: 630), frontLayer: 1), "covered by the sheet: no tag")
        XCTAssertEqual(TagPick.pick([settingsRow], at: CGPoint(x: 100, y: 630), frontLayer: 0), 0)
        let a = TagCandidate(frame: CGRect(x: 0, y: 0, width: 50, height: 50), layer: 0, order: 1)
        let b = TagCandidate(frame: CGRect(x: 0, y: 0, width: 50, height: 50), layer: 0, order: 2)
        XCTAssertEqual(TagPick.pick([a, b], at: CGPoint(x: 10, y: 10), frontLayer: 0), 1, "same size: attached later wins")
        var many: [TagCandidate] = []
        for i in 0..<64 { many.append(TagCandidate(frame: CGRect(x: 0, y: i * 10, width: 400, height: 10), layer: 0, order: i)) }
        var cost: [Double] = []
        for i in 0..<1000 {
            let t0 = CACurrentMediaTime()
            _ = TagPick.pick(many, at: CGPoint(x: 10, y: (i % 64) * 10 + 5), frontLayer: 0)
            cost.append((CACurrentMediaTime() - t0) * 1000)
        }
        let s = cost.sorted()
        print(String(format: "[perf] tag pick over 64 tags: median %.5f ms, p95 %.5f ms", s[500], s[949]))
        XCTAssertLessThan(s[949], 0.05)
    }

    func testFallbackNeverNamesOrLabelsFromSwiftUIContainers() {
        let swiftUI = ChainView(swiftUI: true, control: false, input: false, interactive: false)
        let navContainer = ChainView(swiftUI: false, control: false, input: false, interactive: true)
        let cell = ChainView(swiftUI: false, control: false, input: false, interactive: true)
        let uikitButton = ChainView(swiftUI: false, control: true, input: false, interactive: true)
        let field = ChainView(swiftUI: false, control: true, input: true, interactive: true)
        let plain = ChainView(swiftUI: false, control: false, input: false, interactive: false)
        let continueTap = ChainRule.handler([swiftUI, swiftUI, swiftUI, navContainer, swiftUI])
        XCTAssertNil(continueTap.index, "the UIKit container around the hosting view is not the element (was Control, \"Welcome Welcome\")")
        XCTAssertTrue(continueTap.swiftUI)
        XCTAssertNil(ChainRule.handler([swiftUI, cell, swiftUI]).index, "a Form row cell hosting SwiftUI is not the element")
        XCTAssertEqual(ChainRule.handler([field, swiftUI, swiftUI]).index, 0, "a UIKit text field inside SwiftUI still counts")
        XCTAssertEqual(ChainRule.handler([plain, uikitButton, cell]).index, 1, "plain UIKit: nearest interactive view")
        let deadTap = ChainRule.handler([plain, plain])
        XCTAssertNil(deadTap.index)
        XCTAssertFalse(deadTap.swiftUI)
    }

    func testTagInAFormRowOwnsTheWholeRow() {
        // Device round 2: Settings > Account, Button("Sign in as test user") in a Form row. The row (cell) spans
        // x 16...386, y 260...312, but the button's own frame hugs its text (x 36...191), so the tap at (201, 286) was in
        // the row and outside the tag: el "View". Help worked because its label has a Spacer and spans the row.
        let signIn = TagCandidate(frame: CGRect(x: 36, y: 275, width: 155, height: 22), layer: 0, order: 1, row: 1,
                                  rowFrame: CGRect(x: 16, y: 260, width: 370, height: 52))
        let signOut = TagCandidate(frame: CGRect(x: 36, y: 327, width: 70, height: 22), layer: 0, order: 2, row: 2,
                                   rowFrame: CGRect(x: 16, y: 312, width: 370, height: 52))
        let help = TagCandidate(frame: CGRect(x: 36, y: 540, width: 330, height: 36), layer: 0, order: 3, row: 3,
                                rowFrame: CGRect(x: 16, y: 532, width: 370, height: 52))
        let settings = [signIn, signOut, help]
        XCTAssertEqual(TagPick.pick(settings, at: CGPoint(x: 201, y: 286), frontLayer: 0), 0, "Sign in: the tap in its row")
        XCTAssertEqual(TagPick.pick(settings, at: CGPoint(x: 300, y: 340), frontLayer: 0), 1)
        XCTAssertEqual(TagPick.pick(settings, at: CGPoint(x: 201, y: 558), frontLayer: 0), 2, "Help: its own frame")
        XCTAssertNil(TagPick.pick(settings, at: CGPoint(x: 201, y: 286), frontLayer: 1), "a sheet in front covers the row")
        // Two buttons in one row are separate targets: the empty part of that row names neither.
        let left = TagCandidate(frame: CGRect(x: 36, y: 400, width: 80, height: 30), layer: 0, order: 4, row: 4,
                                rowFrame: CGRect(x: 16, y: 390, width: 370, height: 50))
        let right = TagCandidate(frame: CGRect(x: 280, y: 400, width: 80, height: 30), layer: 0, order: 5, row: 4,
                                 rowFrame: CGRect(x: 16, y: 390, width: 370, height: 50))
        XCTAssertNil(TagPick.pick([left, right], at: CGPoint(x: 200, y: 415), frontLayer: 0))
        XCTAssertEqual(TagPick.pick([left, right], at: CGPoint(x: 300, y: 415), frontLayer: 0), 1)
        // Outside any row, a tag never grows beyond its own frame.
        let plain = TagCandidate(frame: CGRect(x: 36, y: 700, width: 80, height: 30), layer: 0, order: 6)
        XCTAssertNil(TagPick.pick([plain], at: CGPoint(x: 201, y: 715), frontLayer: 0))
    }

    // A session's own event comes before every other event of that session, whatever order setup ran in: calls held
    // before configure, a queue persisted by the previous launch, a timeout, events that don't touch the session, a reset.
    func testEverySessionEventPrecedesItsSessionsEvents() {
        func check(_ q: [WireEvent], _ what: String) {
            var first: [String: Int] = [:]
            for (i, e) in q.enumerated() where first[e.sessionId] == nil { first[e.sessionId] = i }
            for (i, e) in q.enumerated() where e.type == .session {
                XCTAssertEqual(first[e.sessionId], i, "\(what): session \(e.sessionId) has events before its session event")
                XCTAssertEqual(e.seq, 1, what)
            }
        }
        let a = make()
        a.screenView("Onboarding")
        a.identify("u1")
        a.persist()
        clock.advance(31 * 60_000)
        let b = make()
        b.identify("u1")
        b.error(name: "E", message: "m")
        b.tap(Tap(el: "View", x: 1, y: 1, nx: 1, ny: 1))
        check(b.queue, "persisted queue + timeout")
        b.reset()
        b.track("after_reset")
        check(b.queue, "reset")
        XCTAssertEqual(b.queue.filter { $0.type == .session }.count, 3)

        Shotik.storage = MemoryStorage()
        Shotik.transport = FakeTransport()
        Shotik.sockets = FakeSockets()
        Shotik.queue.sync {
            AnalyticsHub.shared.client?.stop()
            AnalyticsHub.shared.client = nil
        }
        ShotikAnalytics.identify("early")
        ShotikAnalytics.track("early")
        ShotikAnalytics.screen("Welcome")
        Shotik.configure(appKey: "spk_order", serverUrl: "http://127.0.0.1:1")
        Shotik.queue.sync {}
        Shotik.queue.sync {
            let q = AnalyticsHub.shared.client?.queue ?? []
            XCTAssertEqual(q.first?.type, .session, "held calls replay after the session opens")
            check(q, "held before configure")
        }
    }
}
