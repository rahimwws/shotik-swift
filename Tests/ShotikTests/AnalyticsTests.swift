// PROTOCOL.md 9.3 to 9.6: sessions, rage, the queue and its upload rules, consent. Plus stalls, leave, purchases and
// the persisted (sessionId, seq) pair. Analytics v3, 9.13 to 9.19: snapshot retries, release context, resp, rage with
// responses, net, the iOS lifecycle and trial purchases. 9.20 to 9.24: redaction and the prop-key filter, labels and
// masked taps, UI-state fingerprints, fields and store-truth purchases.

import XCTest
@testable import ShotikAnalytics
@testable import ShotikCore

final class AnalyticsTests: XCTestCase {
    var store = MemoryStorage()
    var clock = ManualScheduler()
    var net = FakeTransport()
    var identity = ShotikIdentity()

    func make(consent: ShotikConsent? = nil, snapshots: Double = 0.2, random: Double = 0.5) -> Analytics {
        Analytics(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590/", consent: consent, snapshots: snapshots, storage: store, transport: net,
                  scheduler: clock, identity: identity, random: { random }, device: { DeviceContext(platform: "ios", os: "26.1", w: 402, h: 874) })
    }

    func batches() -> [Batch] {
        net.requests.filter { $0.url.path == "/analytics/v1/events" }.compactMap { $0.json.flatMap(unpack) }
    }

    func storedEvent(_ name: String) -> JSON {
        JSON.object(["seq": .int(1), "ts": .int(clock.now() - 5000), "type": .string("custom"), "name": .string(name), "sessionId": .string("s_old")])
    }

    func testEveryTrackedEventIsInTheStoredQueueAtOnce() {
        let a = make()
        a.track("x")
        let stored = store.get(StorageKey.analyticsQueue) ?? ""
        XCTAssertTrue(stored.contains("\"x\""), "written with the event, not a second later")
    }

    func testAStoredStateThatCannotBeReadDoesNotDropTheStoredQueue() {
        store.set(StorageKey.analyticsState, "not json{")
        store.set(StorageKey.analyticsQueue, JSON.array([storedEvent("old")]).serialized())
        let a = make()
        a.track("new")
        XCTAssertTrue((store.get(StorageKey.analyticsQueue) ?? "").contains("\"old\""))
    }

    func testStoredEventsThatCannotBeReadAreKeptUnderABackupKeyAndTheOthersRestored() {
        store.set(StorageKey.analyticsQueue, JSON.array([storedEvent("one"), .string("garbage"), .int(7), storedEvent("two")]).serialized())
        let a = make()
        let stored = store.get(StorageKey.analyticsQueue) ?? ""
        XCTAssertTrue(stored.contains("\"one\"") && stored.contains("\"two\""))
        XCTAssertEqual(store.get(StorageKey.analyticsQueue + ".bad"), JSON.array([.string("garbage"), .int(7)]).serialized())
        a.forget { _ in }
        XCTAssertNil(store.get(StorageKey.analyticsQueue + ".bad"), "delete my data wipes the kept part too")
    }

    func testAStoredQueueThatIsNotJSONIsKeptAsItWasUnderTheBackupKey() {
        store.set(StorageKey.analyticsQueue, "[{\"seq\":")
        _ = make()
        XCTAssertEqual(store.get(StorageKey.analyticsQueue + ".bad"), "[{\"seq\":")
    }

    func testFirstSessionThenTimeoutStartsNewSessionAtSeqOne() {
        let a = make(consent: .pending)
        XCTAssertEqual(a.queue.first?.type, .session)
        XCTAssertEqual(a.queue.first?.props, ["first": 1])
        XCTAssertEqual(a.queue.first?.seq, 1)
        let s1 = a.ids.sessionId
        a.track("one")
        clock.advance(29 * 60_000)
        a.track("two")
        XCTAssertEqual(a.ids.sessionId, s1)
        clock.advance(31 * 60_000)
        a.track("three")
        XCTAssertNotEqual(a.ids.sessionId, s1)
        let fresh = a.queue.filter { $0.sessionId == a.ids.sessionId }
        XCTAssertEqual(fresh.map(\.type), [.session, .custom])
        XCTAssertEqual(fresh.map(\.seq), [1, 2])
        XCTAssertNil(fresh[0].props)
        a.persist()
        let b = make(consent: .pending)
        XCTAssertEqual(b.ids.sessionId, a.ids.sessionId)
        b.track("four")
        XCTAssertEqual(b.queue.last?.seq, 3)
        clock.advance(31 * 60_000)
        b.track("five")
        XCTAssertNil(b.queue.last(where: { $0.type == .session })?.props, "first: 1 only on the install's first session")
    }

    func testThreeTapsWithin800msAnd40ptEmitOneRage() {
        let a = make(consent: .pending)
        for i in 0..<3 {
            a.tap(Tap(el: "Button#buy", label: "Buy", x: 100 + Double(i) * 5, y: 200, nx: 250, ny: 230))
            clock.advance(200)
        }
        a.tap(Tap(el: "Button#buy", label: "Buy", x: 110, y: 200, nx: 250, ny: 230))
        let rage = a.queue.filter { $0.type == .rage }
        XCTAssertEqual(rage.count, 1)
        XCTAssertEqual(rage[0].props, ["el": "Button#buy", "label": "Buy", "n": 3, "x": 110, "y": 200])
        store = MemoryStorage()
        let b = make(consent: .pending)
        for i in 0..<3 {
            b.tap(Tap(el: "View", x: 10, y: 10 + Double(i) * 50, nx: 1, ny: 1))
            clock.advance(100)
        }
        XCTAssertEqual(b.queue.filter { $0.type == .rage }.count, 0, "taps 50 pt apart are not rage")
    }

    func testQueueKeepsNewest2000() {
        let a = make(consent: .pending)
        for i in 0..<2001 { a.track("e\(i)") }
        XCTAssertEqual(a.pending, 2000)
        XCTAssertEqual(a.queue.first?.name, "e1")
        XCTAssertEqual(net.requests.count, 0)
    }

    func testServerErrorKeepsEventsAndBacksOff() {
        net.handler = { _ in status(500) }
        let a = make()
        a.track("x")
        clock.advance(10_000)
        net.drain()
        XCTAssertEqual(batches().count, 1)
        XCTAssertEqual(a.pending, 2)
        XCTAssertEqual(a.backoff, 1)
        clock.advance(19_999)
        net.drain()
        XCTAssertEqual(batches().count, 1, "next try after 10 s * 2^1")
        clock.advance(1)
        net.drain()
        XCTAssertEqual(batches().count, 2)
        XCTAssertEqual(a.backoff, 2)
        for _ in 0..<10 {
            clock.advance(400_000)
            net.drain()
        }
        XCTAssertEqual(a.backoff, 5, "backoff capped at 5 (320 s)")
        net.handler = { _ in ok(["accepted": 2, "duplicate": 0]) }
        clock.advance(320_000)
        net.drain()
        XCTAssertEqual(a.pending, 0)
        XCTAssertEqual(a.backoff, 0)
        net.handler = { _ in networkDown }
        a.track("y")
        let n = a.pending
        clock.advance(10_000)
        net.drain()
        XCTAssertEqual(a.pending, n, "network errors keep events too")
        net.handler = { _ in status(429) }
        clock.advance(20_000)
        net.drain()
        XCTAssertEqual(a.pending, n, "429 keeps events")
    }

    func testBadRequestDropsTheBatch() {
        net.handler = { _ in status(400) }
        let a = make()
        a.track("x")
        a.flush()
        net.drain()
        XCTAssertEqual(a.pending, 0)
        XCTAssertEqual(a.backoff, 0)
    }

    func testThreeHundredQueuedFlushAtOnceAndAgainWhileFull() {
        net.handler = { _ in ok(["accepted": 300, "duplicate": 0]) }
        let a = make()
        for i in 0..<298 { a.track("e\(i)") }
        XCTAssertEqual(net.requests.count, 0)
        a.track("e298")
        XCTAssertEqual(net.requests.count, 1, "the 300th event flushes without waiting for the timer")
        XCTAssertEqual(batches()[0].events.count, 300)
        for i in 0..<400 { a.track("f\(i)") }
        net.drain()
        XCTAssertEqual(batches().map(\.events.count), [300, 300], "queue >= 300 after a success flushes again at once")
        XCTAssertEqual(a.pending, 100)
        clock.advance(10_000)
        net.drain()
        XCTAssertEqual(a.pending, 0)
        XCTAssertEqual(batches().map(\.events.count), [300, 300, 100])
    }

    func testOneRequestPerFlushInterval() {
        net.handler = { _ in ok(["accepted": 1, "duplicate": 0]) }
        let a = make()
        for i in 0..<60 {
            a.track("t\(i)")
            clock.advance(1000)
            net.drain()
        }
        XCTAssertEqual(net.requests.count, 6, "60 s of activity = 6 uploads at 10 s")
    }

    func testConsentPendingHoldsGrantedSendsDeniedClears() {
        net.handler = { _ in ok(["accepted": 1, "duplicate": 0]) }
        let a = make(consent: .pending)
        a.track("held")
        clock.advance(60_000)
        a.flush()
        net.drain()
        XCTAssertEqual(net.requests.count, 0)
        XCTAssertEqual(a.pending, 2)
        a.setConsent(.granted)
        net.drain()
        XCTAssertEqual(batches().first?.events.map(\.type), [.session, .custom])
        XCTAssertEqual(a.pending, 0)
        XCTAssertEqual(store.get(StorageKey.consent), "granted")
        a.track("later")
        a.setConsent(.denied)
        XCTAssertEqual(a.pending, 0)
        a.track("never")
        XCTAssertEqual(a.pending, 0)
        XCTAssertEqual(make().consent, .denied, "the persisted choice wins over the default")
    }

    func testSendTestEventIsOneFlaggedShotikTestSentNowAndNothingUnderDenied() {
        net.handler = { _ in ok(["accepted": 1, "duplicate": 0, "test": 1]) }
        let a = make()
        a.sendTestEvent()
        net.drain()
        let rows = net.requests.filter { $0.url.path == "/analytics/v1/events" }.compactMap { $0.json?["e"]?.array }.flatMap { $0 }
        XCTAssertEqual(rows.compactMap(\.array).filter { $0.count > 7 }.map { $0[7].int }, [1])
        let test = batches().flatMap(\.events).filter(\.test)
        XCTAssertEqual(test.map(\.name), ["shotik_test"])
        XCTAssertFalse(test[0].sessionId.isEmpty)
        let before = net.requests.count
        a.setConsent(.denied)
        a.sendTestEvent()
        net.drain()
        XCTAssertEqual(net.requests.count, before)
    }

    func testBatchShapeHeadersAndDevice() {
        net.handler = { _ in ok(["accepted": 1, "duplicate": 0]) }
        let a = make()
        a.identify("user_1", traits: ["plan": "pro"])
        a.flush()
        let r = net.requests[0]
        XCTAssertEqual(r.url.absoluteString, "http://127.0.0.1:4590/analytics/v1/events")
        XCTAssertEqual(r.headers["x-shotik-key"], "spk_test")
        XCTAssertEqual(r.headers["content-type"], "application/json")
        XCTAssertNil(r.headers["content-encoding"])
        let j = r.json!
        XCTAssertEqual(j["v"], 1)
        XCTAssertEqual(j["u"], "user_1")
        XCTAssertEqual(j["a"]?.string, identity.anonymousId(store))
        XCTAssertEqual(j["c"], ["platform": "ios", "os": "26.1", "w": 402, "h": 874])
        XCTAssertEqual(batches()[0].events[1].props, ["traits": ["plan": "pro"]])
    }

    func testScreensLeaveDurationDepthDragAndStalls() {
        let a = make(consent: .pending)
        a.screenView("Onboarding")
        clock.advance(1500)
        a.scroll(depth: 0.456, drag: -80)
        a.scroll(depth: 0.3, drag: 40)
        a.stall(450)
        a.stall(1200)
        a.screenView("Paywall")
        let leave = a.queue.first { $0.type == .leave }!
        XCTAssertEqual(leave.name, "Onboarding")
        XCTAssertEqual(leave.props, ["dur": 1500, "depth": 0.46, "drag": 120, "stalls": 2, "maxStall": 1200])
        XCTAssertEqual(a.queue.filter { $0.type == .slow }.map(\.props), [["ms": 1200, "kind": "stall"]])
        let screen = a.queue.last { $0.type == .screen }!
        XCTAssertEqual(screen.type, .screen)
        XCTAssertEqual(screen.props, ["from": "Onboarding"])
        XCTAssertEqual(screen.screen, "Paywall")
        a.background()
        a.foreground()
        XCTAssertEqual(a.queue.suffix(4).map(\.type), [.leave, .close, .open, .screen])
        XCTAssertEqual(a.queue.last?.props, ["resume": 1])
        a.screenReady(900)
        XCTAssertEqual(a.queue.last?.props, ["ms": 900, "kind": "ready"])
    }

    func testBackgroundCancelsTimersAndFlushesOnce() {
        net.handler = { _ in ok(["accepted": 1, "duplicate": 0]) }
        let a = make()
        a.track("x")
        a.background()
        XCTAssertEqual(net.requests.count, 1)
        net.drain()
        XCTAssertEqual(clock.armed, [], "no timer armed in the background")
        a.foreground()
        XCTAssertTrue(clock.armed.contains(10_000))
    }

    func testPurchaseAndErrorProps() {
        let a = make(consent: .pending)
        a.purchase(product: "pro.annual", status: .done, price: 49.99, currency: "USD", trial: true)
        XCTAssertEqual(a.queue.last?.name, "pro.annual")
        XCTAssertEqual(JSON.object(a.queue.last!.props!).serialized(), #"{"product":"pro.annual","status":"done","price":49.99,"currency":"USD","store":"app_store","trial":1}"#)
        a.error(name: "NSInvalidArgumentException", message: String(repeating: "x", count: 300),
                stack: ["0   CoreFoundation   0x0000000180abc123 __exceptionPreprocess + 164", "1 https://example.com/a/b.js:1"], fatal: true)
        let p = a.queue.last!.props!
        XCTAssertEqual(p["msg"]?.string?.count, 200)
        XCTAssertEqual(p["fatal"], 1)
        XCTAssertEqual(p["stack"]?.array?.first?.string, "0 CoreFoundation __exceptionPreprocess + 164")
        XCTAssertEqual(p["stack"]?.array?.last?.string, "1 b.js:1")
        XCTAssertNotNil(store.get(StorageKey.analyticsQueue), "a fatal error persists at once")
    }

    func testSheetOutcomesMapToPurchaseStatuses() {
        let a = make(consent: .pending)
        a.purchase(product: "pro.annual", status: SheetOutcome.shown.status, currency: "USD", priceString: "$49.99", storefront: "USA")
        a.purchase(product: "pro.annual", status: SheetOutcome.pending.status, priceString: "$49.99")
        a.purchase(product: "pro.annual", status: SheetOutcome.failed.status, code: "3")
        a.purchase(product: "pro.annual", status: SheetOutcome.notShown.status, code: "NO_PRODUCT")
        let props = a.queue.suffix(4).map { JSON.object($0.props!).serialized() }
        XCTAssertEqual(props[0], #"{"product":"pro.annual","status":"shown","currency":"USD","store":"app_store","ps":"$49.99","sf":"USA"}"#)
        XCTAssertTrue(props[1].contains(#""status":"pending""#))
        XCTAssertTrue(props[2].contains(#""status":"fail""#) && props[2].contains(#""code":"3""#))
        XCTAssertTrue(props[3].contains(#""status":"not_shown""#) && props[3].contains(#""code":"NO_PRODUCT""#))
    }

    func testSnapshotsSampledOncePerScreenAndUploadedAfterEvents() {
        net.handler = { _ in ok(["accepted": 1]) }
        let a = make(snapshots: 1, random: 0.1)
        XCTAssertTrue(a.wantsSnapshot("Paywall"))
        a.snapshot(screen: "Paywall", w: 402, h: 874, dark: false, nodes: [WireNode("v", 0, 0, 402, 874, fill: "#FFFFFF")])
        XCTAssertFalse(a.wantsSnapshot("Paywall"))
        a.flush()
        net.drain()
        XCTAssertEqual(net.paths(), ["/analytics/v1/events", "/analytics/v1/snapshots"])
        let s = net.requests[1].json!
        XCTAssertEqual(s["anonymousId"]?.string, a.ids.anonymousId)
        XCTAssertEqual(s["nodes"], [["v", 0, 0, 402, 874, "#FFFFFF"]])
        XCTAssertEqual(a.queue.count, 0)
        store = MemoryStorage()
        let b = make(snapshots: 0.2, random: 0.5)
        XCTAssertFalse(b.wantsSnapshot("Paywall"), "unsampled session")
    }

    func testResetFlushesUnderOldIdThenStartsNewSession() {
        net.handler = { _ in ok(["accepted": 1]) }
        let a = make()
        a.identify("u1")
        let old = a.ids
        a.reset()
        XCTAssertEqual(batches().first?.anonymousId, old.anonymousId)
        XCTAssertNotEqual(a.ids.anonymousId, old.anonymousId)
        XCTAssertNotEqual(a.ids.sessionId, old.sessionId)
        XCTAssertNil(a.ids.userId)
        XCTAssertEqual(store.get(StorageKey.anon), a.ids.anonymousId)
        XCTAssertEqual(a.queue.last?.type, .session)
    }

    func testEventsQueuedOfflineBeforeALogoutKeepTheirOwnUserAndAnonymousId() {
        net.handler = { _ in networkDown }
        let a = make()
        a.identify("user-A")
        a.track("o1")
        let anonA = a.ids.anonymousId
        a.reset()
        net.drain()
        a.identify("user-B")
        a.track("o3")
        let anonB = a.ids.anonymousId
        XCTAssertNotEqual(anonA, anonB)
        net.handler = { _ in ok(["accepted": 1]) }
        a.flush()
        net.drain()
        XCTAssertEqual(a.pending, 0)
        let ok = batches().filter { $0.events.contains { $0.name == "o1" || $0.name == "o3" } }
        let one = ok.filter { $0.events.contains { $0.name == "o1" } }
        let three = ok.filter { $0.events.contains { $0.name == "o3" } }
        XCTAssertEqual(one.map { $0.anonymousId + "|" + ($0.userId ?? "-") }.last, anonA + "|user-A")
        XCTAssertEqual(three.map { $0.anonymousId + "|" + ($0.userId ?? "-") }.last, anonB + "|user-B")
        XCTAssertFalse(ok.contains { b in b.events.contains { $0.name == "o1" } && b.events.contains { $0.name == "o3" } })
    }

    func testEveryBatchCarriesTheSenderClockAndARetryRebuildsIt() {
        net.handler = { _ in networkDown }
        let a = make()
        a.track("x")
        let first = clock.t
        a.flush()
        net.drain()
        net.handler = { _ in ok(["accepted": 1]) }
        clock.advance(7 * 60_000)
        a.flush()
        net.drain()
        let sent = net.requests.compactMap { $0.json?["s"]?.int }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, first)
        XCTAssertGreaterThan(sent.last ?? 0, first, "the retry carries the clock of its own attempt")
        XCTAssertEqual(a.pending, 0)
    }

    func press(_ x: Double = 100, _ y: Double = 100, id: String = "b", dead: Bool = false, input: Bool = false) -> Tap {
        Tap(el: "Button", id: id, label: "Go", x: x, y: y, nx: 250, ny: 125, dead: dead, input: input)
    }

    func testSnapshotUploadRetriesOn5xxAnd429DropsOnOther4xx() {
        var codes: [String: [Int]] = ["home": [503, 429], "about": [400]]
        var sent: [String] = []
        net.handler = { r in
            guard r.url.path == "/analytics/v1/snapshots", let screen = r.json?["screen"]?.string else { return ok(["accepted": 1]) }
            let code = codes[screen]?.isEmpty == false ? codes[screen]!.removeFirst() : 200
            sent.append(screen + ":" + String(code))
            return code == 200 ? ok(["ok": true]) : status(code)
        }
        let a = make(snapshots: 1, random: 0.1)
        for s in ["home", "about", "help"] {
            a.screenView(s)
            a.snapshot(screen: s, w: 400, h: 800, dark: nil, nodes: [WireNode("v", 0, 0, 400, 800)])
        }
        for _ in 0..<4 {
            a.flush()
            net.drain()
        }
        XCTAssertEqual(sent, ["home:503", "home:429", "home:200", "about:400", "help:200"], "a delivered one is never sent again")
        XCTAssertEqual(a.snapshotsQueued, 0)
    }

    func testDeviceContextCarriesSdkTzoAndDevOnEveryBatch() {
        let d = DeviceContext(ShotikDevice(platform: "ios", osVersion: "26.1", model: "iPhone18,1", appVersion: "1.4.2", build: "87", locale: "en-US",
                                           timezone: "Asia/Kuala_Lumpur", width: 402, height: 874))
        XCTAssertEqual(d.sdk, "swift/" + SDK_VERSION)
        XCTAssertEqual(d.tzo, TimeZone.current.secondsFromGMT() / 60, "minutes east of UTC")
        XCTAssertNil(d.ota, "no over-the-air updates on iOS")
        XCTAssertNil(d.ch)
        XCTAssertNil(d.rt)
        #if DEBUG
        XCTAssertTrue(d.dev)
        let keys = ["platform", "os", "model", "app", "build", "locale", "tz", "w", "h", "sdk", "tzo", "dev"]
        #else
        XCTAssertFalse(d.dev)
        let keys = ["platform", "os", "model", "app", "build", "locale", "tz", "w", "h", "sdk", "tzo"]
        #endif
        XCTAssertEqual(d.json.object?.keys, keys, "PROTOCOL.md 4.3 key order")
        XCTAssertEqual(DeviceContext(json: d.json), d)
        XCTAssertNil(DeviceContext(platform: "ios").json["dev"], "dev is left out when false")

        net.handler = { _ in ok(["accepted": 1]) }
        let a = Analytics(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590/", storage: store, transport: net, scheduler: clock, identity: identity,
                          random: { 0.5 }, device: { d })
        a.track("one")
        a.flush()
        net.drain()
        a.track("two")
        a.flush()
        net.drain()
        XCTAssertEqual(batches().count, 2)
        for b in batches() {
            XCTAssertEqual(b.device?.sdk, "swift/" + SDK_VERSION)
            XCTAssertEqual(b.device?.tzo, d.tzo)
        }
    }

    func testSdkVersionMatchesTheReleaseInTheReadme() throws {
        let readme = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("README.md")
        let text = try String(contentsOf: readme, encoding: .utf8)
        let r = try XCTUnwrap(text.range(of: #"from: "[0-9]+\.[0-9]+\.[0-9]+""#, options: .regularExpression))
        XCTAssertEqual(String(text[r]), "from: \"" + SDK_VERSION + "\"", "bump SDK_VERSION and the README install line together")
    }

    func testRespIsMsToTheNextScreenOrRequestForTheNewestTapOnly() {
        let a = make(consent: .pending)
        let t0 = clock.now()
        a.screenView("home")
        clock.advance(1000)
        a.tap(press())
        clock.advance(400)
        a.screenView("detail")
        clock.advance(1000)
        a.tap(press(10, 10))
        clock.advance(250)
        a.netStart()
        clock.advance(2000)
        a.tap(press(50, 50))
        clock.advance(1600)
        a.screenView("home")
        clock.advance(1000)
        a.tap(press(300, 300))
        clock.advance(100)
        a.tap(press(200, 600))
        clock.advance(300)
        a.netStart()
        clock.advance(1300)
        a.flush()
        let tp = a.queue.filter { $0.type == .tap }
        XCTAssertEqual(tp.map { $0.props?["resp"]?.int }, [400, 250, nil, nil, 300])
        XCTAssertEqual(tp.map(\.screen), ["home", "detail", "detail", "home", "home"])
        let first = a.queue.firstIndex { $0.type == .tap }!
        XCTAssertEqual(a.queue[first..<first + 3].map { $0.type.rawValue + ":" + ($0.name ?? "") }, ["tap:", "leave:home", "screen:detail"],
                       "the tap is queued before the screen change it caused")
        XCTAssertEqual(tp[0].ts, t0 + 1000)
    }

    func testAWaitingTapIsQueuedOnFlushAfter1500msAndOnBackgroundAtOnce() {
        let a = make(consent: .pending)
        a.screenView("home")
        a.tap(press())
        clock.advance(500)
        a.flush()
        XCTAssertEqual(a.queue.filter { $0.type == .tap }.count, 0, "still waiting for a response")
        clock.advance(1100)
        a.flush()
        XCTAssertEqual(a.queue.filter { $0.type == .tap }.count, 1)
        a.tap(press())
        a.background()
        XCTAssertEqual(a.queue.suffix(3).map(\.type), [.tap, .leave, .close])
    }

    func testDeadTapsStayDeadUnlessTheScreenChangesAndNeverCarryResp() {
        let a = make(consent: .pending)
        a.screenView("home")
        a.tap(press(10, 10, dead: true))
        clock.advance(300)
        a.tap(press(200, 200, dead: true))
        clock.advance(1200)
        a.screenView("next")
        clock.advance(100)
        a.tap(press(10, 10, dead: true))
        clock.advance(200)
        a.netStart()
        clock.advance(1400)
        a.tap(press(300, 300, dead: true))
        clock.advance(1600)
        a.screenView("home")
        let tp = a.queue.filter { $0.type == .tap }
        XCTAssertEqual(tp.map { [$0.props?["dead"]?.int, $0.props?["resp"]?.int] }, [[1, nil], [nil, 1200], [1, nil], [1, nil]])
    }

    func testRageNeedsATapWithoutAResponse() {
        let a = make(consent: .pending)
        a.screenView("stepper")
        for _ in 0..<3 {
            a.tap(press(100, 100, id: "plus"))
            clock.advance(50)
            a.netStart()
            clock.advance(150)
        }
        clock.advance(2000)
        for _ in 0..<3 {
            a.tap(press(100, 300, id: "cta"))
            clock.advance(200)
        }
        clock.advance(2000)
        for i in 0..<3 {
            a.tap(press(100, 500, id: "mix"))
            clock.advance(100)
            if i < 2 { a.netStart() }
            clock.advance(100)
        }
        clock.advance(2000)
        a.flush()
        let ev = a.queue
        let rage = ev.filter { $0.type == .rage }
        XCTAssertEqual(rage.compactMap { $0.props?["id"]?.string }, ["cta", "mix"], "a stepper that answers every tap is not rage")
        let lastCta = ev.last { $0.type == .tap && $0.props?["id"] == "cta" }!
        XCTAssertEqual(rage[0].ts, lastCta.ts)
        XCTAssertEqual(ev.firstIndex(of: rage[0]), ev.firstIndex(of: lastCta)! + 1)
        XCTAssertEqual(rage[0].props?.keys, ["el", "id", "label", "n", "x", "y"])
    }

    func testTapPropsKeepTheirWireOrderWithRespLast() {
        let a = make(consent: .pending)
        a.screenView("home")
        a.tap(press(1, 2, dead: true, input: true))
        clock.advance(100)
        a.screenView("x")
        a.tap(press(1, 2, dead: true))
        a.background()
        let tp = a.queue.filter { $0.type == .tap }
        XCTAssertEqual(tp[0].props?.keys, ["el", "x", "y", "nx", "ny", "id", "label", "input", "resp"])
        XCTAssertEqual(tp[1].props?.keys, ["el", "x", "y", "nx", "ny", "id", "label", "dead"])
    }

    func testNetOnlyFailuresAndSlowCallsWithATemplatedPathAndNoQuery() {
        let a = make(consent: .pending)
        a.screenView("paywall")
        a.net(method: "get", url: "https://api.example.com/v1/offerings?user=anna@x.io", status: 200, ms: 120)
        a.net(method: "post", url: "https://user:pw@API.example.com/v1/users/123/orders/3f2c1d4e-9a8b-4c7d-8e6f-123456789abc/items?x=1#f", status: 500, ms: 80)
        a.net(method: "GET", url: "https://api.example.com/v1/feed", status: 0, ms: 15_000)
        a.net(method: "GET", url: "https://cdn.example.com/img/5f8d0d55b54764421b7156c3.png", status: 200, ms: 3500)
        a.net(method: "PUT", url: "/relative/path/42", status: 404, ms: 30)
        a.net(method: "GET", url: "https://u:p@API.x.com/v1/users/123/orders/3f2c1d4e-9a8b-4c7d-8e6f-123456789abc?q=1", status: 500, ms: 40.4)
        let ev = a.queue.filter { $0.type == .net }
        XCTAssertEqual(ev.map(\.props), [
            ["m": "POST", "host": "api.example.com", "path": "/v1/users/:id/orders/:id/items", "s": 500, "ms": 80],
            ["m": "GET", "host": "api.example.com", "path": "/v1/feed", "s": 0, "ms": 15000],
            ["m": "GET", "host": "cdn.example.com", "path": "/img/:id.png", "s": 200, "ms": 3500],
            ["m": "PUT", "host": "", "path": "/relative/path/:id", "s": 404, "ms": 30],
            ["m": "GET", "host": "api.x.com", "path": "/v1/users/:id/orders/:id", "s": 500, "ms": 40],
        ])
        XCTAssertEqual(ev[0].props?.keys, ["m", "host", "path", "s", "ms"])
        XCTAssertTrue(ev.allSatisfy { $0.screen == "paywall" })
        let text = JSON.array(ev.map(\.json)).serialized()
        XCTAssertFalse(text.contains("anna") || text.contains("pw") || text.contains("u:p"))
        XCTAssertEqual(EventType.net.code, 14)
    }

    func testNetTargetTemplatesIdsAndKeepsWordsAndVersions() {
        XCTAssertEqual(netTarget("https://h/v2/oauth2-callback").path, "/v2/oauth2-callback")
        XCTAssertEqual(netTarget("https://h/users/42/avatar").path, "/users/:id/avatar")
        XCTAssertEqual(netTarget("https://h/days/2026-11-29").path, "/days/:id")
        XCTAssertEqual(netTarget("https://h/u/01HZX3K4Q9V7RS2M8T5N6P0YBC").path, "/u/:id")
        XCTAssertEqual(netTarget("https://h/by-email/anna%40mail.com").path, "/by-email/:id")
        XCTAssertEqual(netTarget("https://h/a/deadbeefdeadbeef00").path, "/a/:id")
        XCTAssertEqual(netTarget("https://h:8443").path, "/")
        XCTAssertEqual(netTarget("https://h:8443/x").host, "h:8443")
        XCTAssertEqual(netTarget("https://h/" + String(repeating: "word/", count: 40)).path.count, 120)
    }

    func testURLProtocolForwardsTheResponseAndReportsEveryRequest() {
        let log = NetLog()
        let saved = (Net.forwarder, Net.started, Net.finished, Net.skip)
        defer {
            Net.forwarder = saved.0
            Net.started = saved.1
            Net.finished = saved.2
            Net.skip = saved.3
        }
        let inner = URLSessionConfiguration.ephemeral
        inner.protocolClasses = [StubProtocol.self]
        Net.forwarder = NetForwarder(configuration: inner)
        Net.started = { log.add("start") }
        Net.finished = { m, url, s, _ in log.add(m + " " + url + " " + String(s)) }
        Net.skip = "http://127.0.0.1:4590"
        let outer = URLSessionConfiguration.ephemeral
        outer.protocolClasses = [NetProtocol.self]
        let session = URLSession(configuration: outer)
        let got = NetLog()
        for path in ["/v1/users/42/500", "/v1/feed/200"] {
            let done = expectation(description: path)
            session.dataTask(with: URL(string: "https://api.example.com" + path)!) { data, response, _ in
                got.add(String((response as? HTTPURLResponse)?.statusCode ?? -1) + " " + String(decoding: data ?? Data(), as: UTF8.self))
                done.fulfill()
            }.resume()
            wait(for: [done], timeout: 5)
        }
        session.invalidateAndCancel()
        XCTAssertEqual(got.all, ["500 body", "200 body"], "the caller gets what the server sent")
        XCTAssertEqual(log.all, ["start", "GET https://api.example.com/v1/users/42/500 500", "start", "GET https://api.example.com/v1/feed/200 200"])
        XCTAssertFalse(NetProtocol.canInit(with: URLRequest(url: URL(string: "http://127.0.0.1:4590/analytics/v1/events")!)), "the Shotik server is left alone")
        XCTAssertFalse(NetProtocol.canInit(with: URLRequest(url: URL(string: "wss://api.example.com/socket")!)))
        let marked = NSMutableURLRequest(url: URL(string: "https://api.example.com/x")!)
        URLProtocol.setProperty(true, forKey: NetProtocol.mark, in: marked)
        XCTAssertFalse(NetProtocol.canInit(with: marked as URLRequest), "its own forwarded request is not taken again")
        XCTAssertTrue(NetProtocol.canInit(with: URLRequest(url: URL(string: "https://api.example.com/x")!)))
    }

    func testInactiveIsNotBackgroundOnlyBackgroundClosesTheVisit() {
        let a = make(consent: .pending)
        Shotik.queue.sync {
            let hub = AnalyticsHub.shared
            let previous = hub.client
            hub.wentToBackground {}
            hub.client = a
            hub.becameActive()
            a.screenView("paywall")
            let n = a.queue.count
            hub.becameActive()
            XCTAssertEqual(a.queue.count, n, "active -> inactive -> active (the purchase sheet) emits nothing")
            hub.wentToBackground {}
            hub.becameActive()
            XCTAssertEqual(a.queue.suffix(4).map(\.type), [.leave, .close, .open, .screen])
            XCTAssertEqual(a.queue.last?.props, ["resume": 1])
            hub.wentToBackground {}
            hub.client = previous
        }
    }

    func testTrialOnlyOnDone() {
        let a = make(consent: .pending)
        a.purchase(product: "pro.annual", status: .start, price: 49.99, currency: "USD", trial: true)
        a.purchase(product: "pro.annual", status: .cancel, price: 49.99, currency: "USD", trial: true)
        a.purchase(product: "pro.annual", status: .done, price: 49.99, currency: "USD")
        a.purchase(product: "pro.annual", status: .done, price: 0, currency: "USD", trial: true)
        XCTAssertEqual(a.queue.filter { $0.type == .purchase }.map { $0.props?["trial"] }, [nil, nil, nil, 1])
    }

    func testRedactionMatchesConformance20() {
        XCTAssertEqual(redact("Mail anna@x.io, call +1 (555) 123-4567, order 123456, id 0193d1c2-5b7e-7c1a-9f3e-2a4b6c8d0e1f, eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig, https://a.io/p?t=1"),
                       "Mail [email], call [phone], order [n], id [id], [token], https://a.io/p")
        XCTAssertEqual(redact("hash deadbeefcafebabe1234, key sk_live_51HxYzAbCdEfGh12345678, Authorization: Bearer abc.def-123, /me?token=abc"),
                       "hash [id], key [token], Authorization: Bearer [token], /me")
        XCTAssertEqual(redact("555 123 4567 / 2026-11-29 / 1764281000000"), "[phone] / [n] / [n]")
        for keep in ["Network request failed", "Cannot read property 'x' of undefined", "v1.4.2 (87)", "Total $9.99 for 12 days", "at 12:30"] {
            XCTAssertEqual(redact(keep), keep)
        }
    }

    func testCustomPropsAndTraitsDropPersonalKeysAndRedactStrings() {
        let a = make(consent: .pending)
        a.track("signup anna@x.io", ["email": "anna@x.io", "user_name": "Anna", "plan": "pro", "note": "call +1 555 123 4567", "n": 3,
                                     "deep": ["Phone": "1", "ok": "order 98765"], "list": ["a@b.co", 2, ["token": "t", "k": 1]]])
        a.identify("u1", traits: ["email": "anna@x.io", "plan": "pro", "homeAddress": "x"])
        let c = a.queue.first { $0.type == .custom }!
        XCTAssertEqual(c.name, "signup [email]")
        XCTAssertEqual(c.props, ["plan": "pro", "note": "call [phone]", "n": 3, "deep": ["ok": "order [n]"], "list": ["[email]", 2, ["k": 1]]])
        XCTAssertEqual(a.queue.first { $0.type == .identify }?.props, ["traits": ["plan": "pro"]])
        XCTAssertFalse(JSON.array(a.queue.map(\.json)).serialized().contains("anna"))
    }

    func testErrorMessagesAndNetPathsAreRedacted() {
        let a = make(consent: .pending)
        a.error(name: "Error", message: "No user anna@x.io (id 0193d1c2-5b7e-7c1a-9f3e-2a4b6c8d0e1f) at https://api.x.io/u?t=secret")
        XCTAssertEqual(a.queue.last?.props?["msg"], "No user [email] (id [id]) at https://api.x.io/u")
        XCTAssertEqual(netTarget("https://h/users/John%20Smith/posts").path, "/users/:id/posts")
        XCTAssertEqual(netTarget("https://h/users/Анна").path, "/users/:id")
        XCTAssertEqual(netTarget("https://h/t/eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0").path, "/t/:id")
        XCTAssertEqual(netTarget("https://h/users/anna/posts").path, "/users/anna/posts", "a plain-word name is not detectable (PROTOCOL 7)")
    }

    func testLabelsFollowTheOptionAndMaskedTapsKeepNoPosition() {
        XCTAssertNil(tapLabel(.a11y, a11y: nil, id: nil, visible: "Start trial"), "by default a button's text is not its label")
        XCTAssertEqual(tapLabel(.a11y, a11y: "Start trial", id: nil, visible: "Start trial"), "Start trial")
        XCTAssertEqual(tapLabel(.visible, a11y: nil, id: nil, visible: "Start trial"), "Start trial")
        XCTAssertEqual(tapLabel(.a11y, a11y: nil, id: "startTrialButton", visible: "Go"), "Start trial button")
        XCTAssertNil(tapLabel(.none, a11y: "Start trial", id: "start", visible: "Start trial"))
        XCTAssertEqual(tapLabel(.visible, a11y: nil, id: nil, visible: "Order 12345 for anna@x.io, 2 items"), "Order [n] for [email], # items")
        XCTAssertEqual(idWords("start-trial"), "Start trial")
        XCTAssertEqual(idWords("plan_card.annual"), "Plan card annual")
        let a = make(consent: .pending)
        a.screenView("pin")
        for _ in 0..<3 {
            a.tap(Tap(el: "View", id: "pin", x: 100, y: 100, nx: 250, ny: 125, dead: true, masked: true))
            clock.advance(100)
        }
        a.tap(press(10, 20))
        a.stop()
        let tp = a.queue.filter { $0.type == .tap }.map { $0.props?.keys ?? [] }
        XCTAssertEqual(tp[0], ["el", "id", "dead"])
        XCTAssertEqual(tp[3], ["el", "x", "y", "nx", "ny", "id", "label"])
        XCTAssertEqual(a.queue.first { $0.type == .rage }?.props?.keys, ["el", "id", "n"])
    }

    func testStateFirstWalkOnAScreenIsItsBaselineAChangedOneIsSentAQuietOneOnlyMovesIt() {
        let a = make(consent: .pending)
        a.screenView("onboarding")
        a.uiState("0000000a", n: 3)
        clock.advance(1000)
        a.uiState("0000000a", n: 3)
        clock.advance(1000)
        a.uiState("0000000b", n: 4)
        clock.advance(1000)
        a.uiState("0000000c", n: 9, quiet: true)
        clock.advance(1000)
        a.uiState("0000000c", n: 9)
        a.screenView("paywall")
        a.uiState("0000000b", n: 4)
        clock.advance(1000)
        a.uiState(nil)
        a.uiState("0000000d", n: 2)
        let st = a.queue.filter { $0.type == .state }
        XCTAssertEqual(st.map(\.screen), ["onboarding", "paywall"])
        XCTAssertEqual(st.map(\.props), [["h": "0000000b", "n": 4], ["h": "0000000d", "n": 2]])
        XCTAssertEqual(EventType.state.code, 16)
        XCTAssertEqual(fingerprint(["b", "a", "b"]).n, 2)
        XCTAssertEqual(fingerprint(["b", "a"]).h, fingerprint(["a", "b", "a"]).h)
        XCTAssertEqual(fingerprint([]).h, String(fnv1a(""), radix: 16))
        XCTAssertEqual(fingerprint(["a"]).h.count, 8)
        XCTAssertEqual(fnv1a("a"), 0xe40c_292c, "FNV-1a 32 test vector")
    }

    func testAStateChangeAnswersEveryWaitingTapSoAFastStepperIsNotRage() {
        let a = make(consent: .pending)
        a.screenView("onboarding")
        a.uiState("00000001", n: 2)
        for _ in 0..<3 {
            a.tap(press(200, 700, id: "next"))
            clock.advance(200)
        }
        clock.advance(200)
        a.uiState("00000002", n: 2)
        clock.advance(2000)
        a.flush()
        var ev = a.queue
        XCTAssertEqual(ev.filter { $0.type == .tap }.map { $0.props?["resp"]?.int }, [800, 600, 400])
        XCTAssertEqual(ev.filter { $0.type == .rage }.count, 0)
        XCTAssertEqual(ev.filter { $0.type == .state }.map(\.props), [["h": "00000002", "n": 2]])
        let n = ev.count
        for _ in 0..<3 {
            a.tap(press(200, 700, id: "next"))
            clock.advance(200)
        }
        clock.advance(200)
        a.uiState("00000002", n: 2)
        clock.advance(2000)
        a.flush()
        ev = Array(a.queue.dropFirst(n))
        XCTAssertEqual(ev.filter { $0.type == .tap }.map { $0.props?["resp"]?.int }, [nil, nil, nil], "an unchanged walk answers nothing")
        XCTAssertEqual(ev.filter { $0.type == .rage }.count, 1)
    }

    func testWaitingTapsAScreenChangeAnswersOnlyTheNewestAndDeadTapsNeverWait() {
        let a = make(consent: .pending)
        a.screenView("a")
        a.uiState("00000001", n: 1)
        a.tap(press(10, 10, id: "one"))
        clock.advance(100)
        a.tap(press(300, 300, id: "two"))
        clock.advance(100)
        a.screenView("b")
        a.tap(press(10, 10, id: "dead", dead: true))
        clock.advance(100)
        a.tap(press(300, 300, id: "late"))
        clock.advance(100)
        a.tap(press(10, 10, id: "last"))
        clock.advance(1700)
        a.flush()
        let tp = a.queue.filter { $0.type == .tap }.map { [$0.props?["id"]?.string, $0.props?["resp"].map { String($0.int ?? -1) }, $0.props?["dead"].map { _ in "1" }] }
        XCTAssertEqual(tp, [["one", nil, nil], ["two", "100", nil], ["dead", nil, "1"], ["late", nil, nil], ["last", nil, nil]])
    }

    func testFieldIsOneEventPerFocusSpanWithTheFocusTimeAsTs() {
        let a = make(consent: .pending)
        a.screenView("signup")
        let t0 = 1_800_000_000_000
        a.field(id: "email", el: "TextInput#email", ts: t0, ms: 2500.4, edits: 3, filled: true, screen: "signup")
        a.field(id: nil, el: "TextInput", ts: t0 + 3000, ms: 900, edits: 57, filled: false, screen: "signup")
        a.field(id: "pw", el: "TextInput#pw", ts: t0 + 4000, ms: 1200, edits: nil, filled: true, screen: "signup")
        let f = a.queue.filter { $0.type == .field }
        XCTAssertEqual(f.map { $0.ts - t0 }, [0, 3000, 4000])
        XCTAssertEqual(f.map(\.screen), ["signup", "signup", "signup"])
        XCTAssertEqual(f.map(\.props), [["id": "email", "el": "TextInput#email", "ms": 2500, "edits": 3, "filled": 1], ["el": "TextInput", "ms": 900, "edits": 20],
                                         ["id": "pw", "el": "TextInput#pw", "ms": 1200, "filled": 1]])
        XCTAssertEqual(f[0].props?.keys, ["id", "el", "ms", "edits", "filled"])
        XCTAssertEqual(EventType.field.code, 15)
    }

    func testStoreTruthRenewalsAndTrialConversionsFromTheWatermarkOnceEach() {
        let t = clock.now()
        let day = 86_400_000
        func buys(_ a: Analytics) -> [JSONObject?] { a.queue.filter { $0.type == .purchase }.map(\.props) }
        var a = make(consent: .pending)
        a.entitled([Entitled(product: "old.life", at: t - 30 * day, first: t - 30 * day)])
        a.entitled([Entitled(product: "pro.monthly", at: t + 1000, first: t + 1000, trial: true)])
        a.entitled([Entitled(product: "pro.monthly", at: t + 1000, first: t + 1000, trial: true)])
        XCTAssertEqual(buys(a), [["product": "pro.monthly", "status": "done", "store": "app_store", "trial": 1, "at": .int(t + 1000)]])
        a.stop()
        a = make(consent: .pending)
        a.entitled([Entitled(product: "pro.monthly", at: t + 7 * day, first: t), Entitled(product: "old.life", at: t - 30 * day)])
        a.entitled([Entitled(product: "pro.monthly", at: t + 37 * day, first: t)])
        a.entitled([Entitled(product: "pro.yearly", at: t + 40 * day, first: t)], quiet: true)
        a.entitled([Entitled(product: "pro.yearly", at: t + 40 * day, first: t)])
        let all = buys(a)
        XCTAssertEqual(all.count, 3, "the watermark survives a restart; a quiet purchase and its later echo send nothing")
        XCTAssertEqual(Array(all.suffix(2)), [["product": "pro.monthly", "status": "done", "store": "app_store", "renew": 1, "conv": 1, "at": .int(t + 7 * day)],
                                              ["product": "pro.monthly", "status": "done", "store": "app_store", "renew": 1, "at": .int(t + 37 * day)]])
        XCTAssertEqual(all[1]?.keys, ["product", "status", "store", "renew", "conv", "at"])
        XCTAssertNotNil(store.get(StorageKey.purchases))
    }
}

final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let res = HTTPURLResponse(url: url, statusCode: Int(url.lastPathComponent) ?? 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: res, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("body".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class NetLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func add(_ s: String) {
        lock.lock()
        items.append(s)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
