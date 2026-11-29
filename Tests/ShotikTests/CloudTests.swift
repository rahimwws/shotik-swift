// Cloud transport rules (APPC-20): the default server, plain-http limits in release builds, Retry-After, 413 batch
// halving, and health labels. A fake transport answers; the clock is advanced by hand.

import XCTest
@testable import ShotikAnalytics
@testable import ShotikCore
@testable import ShotikSupport

private final class Lines: @unchecked Sendable {
    var all: [String] = []
}

final class CloudTests: XCTestCase {
    var store = MemoryStorage()
    var clock = ManualScheduler()
    var net = FakeTransport()
    var identity = ShotikIdentity()

    override func tearDown() {
        Cloud.warn = { print("[shotik]", $0) }
        Cloud.resetWarnings()
        Health.setExtra([])
    }

    func make(serverUrl: String = "http://127.0.0.1:4590/") -> Analytics {
        Analytics(appKey: "spk_test", serverUrl: serverUrl, storage: store, transport: net, scheduler: clock, identity: identity, random: { 0.5 },
                  device: { DeviceContext(platform: "ios", os: "26.1", w: 402, h: 874) })
    }

    func eventRequests() -> [HTTPRequest] { net.requests.filter { $0.url.path == "/analytics/v1/events" } }

    func sizes() -> [Int] { eventRequests().compactMap { $0.json.flatMap(unpack)?.events.count } }

    func reply(_ code: Int, _ headers: [String: String] = [:]) -> Result<HTTPResponse, Error> {
        .success(HTTPResponse(status: code, json: ["error": "err"], headers: headers))
    }

    // MARK: Server URL

    func testServerUrlDefaultsToTheCloudConstant() {
        XCTAssertEqual(DEFAULT_SERVER, "https://ingest.shotik.app")
        XCTAssertEqual(ShotikConfig(appKey: "spk_a").serverUrl, DEFAULT_SERVER)
        XCTAssertEqual(ShotikConfig(appKey: "spk_a", serverUrl: "https://x.example/").serverUrl, "https://x.example")
        XCTAssertEqual(ShotikConfig(appKey: "spk_a", serverUrl: "").serverUrl, "", "an explicit empty URL stays empty")
    }

    func testEmptyServerUrlSendsNothingAndWarnsOnce() {
        let lines = Lines()
        Cloud.warn = { lines.all.append($0) }
        Cloud.resetWarnings()
        let a = make(serverUrl: "")
        a.track("x")
        a.flush()
        a.flush()
        net.drain()
        XCTAssertEqual(net.requests.count, 0)
        XCTAssertEqual(lines.all.count, 1)
    }

    func testPlainHttpInReleaseBuildsOnlyForLocalNetworks() {
        let lines = Lines()
        Cloud.warn = { lines.all.append($0) }
        Cloud.resetWarnings()
        for url in ["https://shotik.app", "https://203.0.113.9", "http://localhost:4590", "http://127.0.0.1:4590", "http://127.1.2.3", "http://[::1]:4590",
                    "http://mac.local:4590", "http://10.0.0.5", "http://172.16.0.1", "http://172.31.255.255", "http://192.168.1.20:4590",
                    "http://169.254.10.10", "http://[fc00::1]", "http://[fd12:3456::1]"]
        {
            XCTAssertTrue(Cloud.allowed(url, release: true), url)
        }
        XCTAssertEqual(lines.all.count, 0)
        for url in ["http://example.com", "http://172.15.0.1", "http://172.32.0.1", "http://192.169.1.1", "http://11.0.0.1", "http://[2001:db8::1]",
                    "http://shotik.app", "ftp://127.0.0.1", "http://256.168.1.1", "http://[fe80::1]", "http://local.example.com", "http://user@8.8.8.8:80"]
        {
            XCTAssertFalse(Cloud.allowed(url, release: true), url)
        }
        XCTAssertGreaterThan(lines.all.count, 0)
        XCTAssertEqual(Set(lines.all).count, lines.all.count, "each warning once")
        XCTAssertTrue(Cloud.allowed("http://example.com", release: false), "debug builds allow anything")
    }

    func testRepeatedDisallowedHostWarnsOnce() {
        let lines = Lines()
        Cloud.warn = { lines.all.append($0) }
        Cloud.resetWarnings()
        for _ in 0..<3 { XCTAssertFalse(Cloud.allowed("http://example.com", release: true)) }
        XCTAssertEqual(lines.all.count, 1)
    }

    // MARK: Retry-After

    func testRetryAfterParsesSecondsAndHttpDatesAndCapsAtAnHour() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(Cloud.retryAfterMs("120"), 120_000)
        XCTAssertNil(Cloud.retryAfterMs("0"))
        XCTAssertNil(Cloud.retryAfterMs(""))
        XCTAssertEqual(Cloud.retryAfterMs("999999"), 3_600_000)
        XCTAssertEqual(Cloud.retryAfterMs("99999999999999999999999"), 3_600_000)
        XCTAssertNil(Cloud.retryAfterMs(nil))
        XCTAssertNil(Cloud.retryAfterMs("soon"))
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        XCTAssertEqual(Cloud.retryAfterMs(f.string(from: now.addingTimeInterval(90)), now: now), 90_000)
        XCTAssertNil(Cloud.retryAfterMs(f.string(from: now.addingTimeInterval(-90)), now: now))
        XCTAssertEqual(Cloud.retryAfterMs(f.string(from: now.addingTimeInterval(86_400)), now: now), 3_600_000)
    }

    func testResponseReadsRetryAfterOnlyOn429And503() {
        XCTAssertEqual(HTTPResponse(status: 429, headers: ["retry-after": "7"]).retryAfterMs, 7000)
        XCTAssertEqual(HTTPResponse(status: 503, headers: ["retry-after": "7"]).retryAfterMs, 7000)
        XCTAssertNil(HTTPResponse(status: 500, headers: ["retry-after": "7"]).retryAfterMs)
        XCTAssertNil(HTTPResponse(status: 503).retryAfterMs)
    }

    func testAnalyticsWaitsAtLeastRetryAfterOn429And503() {
        for code in [429, 503] {
            net = FakeTransport()
            store = MemoryStorage()
            clock = ManualScheduler()
            net.handler = { [self] _ in reply(code, ["retry-after": "120"]) }
            let a = make()
            a.track("x")
            clock.advance(10_000)
            net.drain()
            XCTAssertEqual(eventRequests().count, 1)
            XCTAssertEqual(a.pending, 2, "kept for the retry")
            a.flush()
            net.drain()
            XCTAssertEqual(eventRequests().count, 1, "a manual flush also waits")
            clock.advance(119_999)
            net.drain()
            XCTAssertEqual(eventRequests().count, 1, "\(code): not before Retry-After, though the backoff is only 20 s")
            clock.advance(1)
            net.drain()
            XCTAssertEqual(eventRequests().count, 2)
        }
    }

    func testWithoutRetryAfterTheUsualBackoffApplies() {
        net.handler = { [self] _ in reply(503) }
        let a = make()
        a.track("x")
        clock.advance(10_000)
        net.drain()
        XCTAssertEqual(a.backoff, 1)
        clock.advance(19_999)
        net.drain()
        XCTAssertEqual(eventRequests().count, 1)
        clock.advance(1)
        net.drain()
        XCTAssertEqual(eventRequests().count, 2)
    }

    func testRetryAfterIsCappedAtOneHour() {
        net.handler = { [self] _ in reply(429, ["retry-after": "86400"]) }
        let a = make()
        a.track("x")
        clock.advance(10_000)
        net.drain()
        clock.advance(3_599_999)
        net.drain()
        XCTAssertEqual(eventRequests().count, 1)
        clock.advance(1)
        net.drain()
        XCTAssertEqual(eventRequests().count, 2)
    }

    func testSupportSendWaitsAtLeastRetryAfter() {
        let c = SupportClient(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590", storage: store, transport: net, sockets: FakeSockets(), scheduler: clock,
                              identity: identity, random: { 0.5 }, device: { nil })
        net.handler = { [self] _ in reply(503, ["retry-after": "120"]) }
        c.identify()
        net.drain()
        XCTAssertEqual(clock.armed, [120_000], "the reconnect timer waits for Retry-After, not 400 ms")
    }

    func testSupportSendsAndIdentifyWaitForRetryAfter() {
        let c = SupportClient(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590", storage: store, transport: net, sockets: FakeSockets(), scheduler: clock,
                              identity: identity, random: { 0.5 }, device: { nil })
        net.handler = { [self] _ in reply(429, ["retry-after": "30"]) }
        let seen = Lines()
        c.request("POST", "/support/v1/identify", json: .object(JSONObject())) { r in
            if case .failure(let e) = r { seen.all.append("\(e.status)") }
        }
        net.drain()
        XCTAssertEqual(net.requests.count, 1)
        XCTAssertEqual(seen.all, ["429"])
        c.request("POST", "/support/v1/identify", json: .object(JSONObject())) { r in
            if case .failure(let e) = r { seen.all.append("\(e.status) \(e.retryAfterMs ?? 0)") }
        }
        net.drain()
        XCTAssertEqual(net.requests.count, 1, "no request inside the Retry-After window")
        XCTAssertEqual(seen.all.last, "429 30000")
        clock.advance(30_001)
        net.handler = { _ in .success(HTTPResponse(status: 200, json: ["ok": true])) }
        c.request("POST", "/support/v1/identify", json: .object(JSONObject())) { _ in }
        net.drain()
        XCTAssertEqual(net.requests.count, 2)
    }

    func testSupportEraseRetryWaitsAtLeastRetryAfter() {
        for code in [429, 503] {
            store = MemoryStorage()
            clock = ManualScheduler()
            net = FakeTransport()
            store.set(StorageKey.supportErase, "[\"tok\"]")
            net.handler = { [self] r in r.url.path == "/support/v1/erase" ? reply(code, ["retry-after": "120"]) : reply(500) }
            let c = SupportClient(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590", storage: store, transport: net, sockets: FakeSockets(), scheduler: clock,
                                  identity: identity, random: { 0.5 }, device: { nil })
            let tries = { self.net.requests.filter { $0.url.path == "/support/v1/erase" }.count }
            c.identify()
            net.drain()
            XCTAssertEqual(tries(), 1)
            clock.advance(119_999)
            net.drain()
            XCTAssertEqual(tries(), 1, "\(code): not before Retry-After, though the backoff is only 2 s")
            clock.advance(1)
            net.drain()
            XCTAssertEqual(tries(), 2)
            XCTAssertEqual(store.get(StorageKey.supportErase).flatMap(JSON.parse), [.string("tok")], "kept for the retry")
            c.stop()
        }
    }

    // MARK: 413

    func testEventsBatchHalvesOn413AndReturnsTo300AfterASuccess() {
        net.handler = { [self] r in
            let n = r.json.flatMap(unpack)?.events.count ?? 0
            return n > 100 ? reply(413) : ok(["accepted": .int(n), "duplicate": 0])
        }
        let a = make()
        for i in 0..<400 { a.track("e\(i)") }
        net.drain()
        XCTAssertEqual(Array(sizes().prefix(3)), [300, 150, 75])
        XCTAssertEqual(a.batchSize, 300, "back to 300 after a success")
        XCTAssertLessThan(a.pending, 300)
    }

    func testSingleEventThat413sIsDroppedAndTheRestGoOn() {
        net.handler = { [self] r in
            let b = r.json.flatMap(unpack)
            return b?.events.contains { $0.name == "huge" } == true ? reply(413) : ok(["accepted": 1, "duplicate": 0])
        }
        let a = make()
        a.track("huge")
        a.track("small")
        a.flush()
        net.drain()
        for _ in 0..<4 {
            clock.advance(10_000)
            net.drain()
        }
        XCTAssertEqual(a.pending, 0, "the huge event was dropped, the others sent")
        XCTAssertEqual(a.backoff, 0, "413 is not a backoff")
        XCTAssertEqual(sizes().first.map { $0 > 1 }, true)
        XCTAssertTrue(sizes().contains(1))
    }

    func testEventsBatchThatAlways413sHalvesDownToOneThenDropsSingles() {
        net.handler = { [self] _ in reply(413) }
        let a = make()
        for i in 0..<300 { a.track("e\(i)") }
        for _ in 0..<50 where a.pending > 0 {
            a.flush()
            net.drain()
        }
        XCTAssertEqual(Array(sizes().prefix(9)), [300, 150, 75, 37, 18, 9, 4, 2, 1])
        XCTAssertTrue(sizes().dropFirst(8).allSatisfy { $0 == 1 }, "never below one")
        XCTAssertEqual(a.pending, 0, "each single event that 413s is dropped")
        XCTAssertEqual(a.backoff, 0, "413 is not a backoff")
    }

    func testSnapshot413IsDroppedLikeAny4xxNotHalved() {
        net.handler = { r in r.url.path == "/analytics/v1/snapshots" ? status(413) : ok(["accepted": 1, "duplicate": 0]) }
        let a = Analytics(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590/", snapshots: 1, storage: store, transport: net, scheduler: clock,
                          identity: identity, random: { 0.1 }, device: { DeviceContext(platform: "ios") })
        for s in ["home", "about"] {
            a.screenView(s)
            a.snapshot(screen: s, w: 400, h: 800, dark: nil, nodes: [WireNode("v", 0, 0, 400, 800)])
        }
        for _ in 0..<3 {
            a.flush()
            net.drain()
        }
        let sent = net.requests.filter { $0.url.path == "/analytics/v1/snapshots" }.compactMap { $0.json?["screen"]?.string }
        XCTAssertEqual(sent, ["home", "about"], "each sent once, never retried")
        XCTAssertEqual(a.snapshotsQueued, 0)
        XCTAssertEqual(a.batchSize, 300, "only events halve")
        XCTAssertEqual(a.backoff, 0)
    }

    // MARK: Health labels

    func testHealthTermsBecomeHealthLabelsInEnglishAndRussian() {
        for text in ["Heart rate ##", "Log my heel pain", "Plantar Fasciitis", "Lower back", "Blood pressure", "Pregnancy week #", "Моя пятка болит", "БОЛЬ в спине",
                     "Таблетки", "Беременность", "Давление", "Ваш вес", "Take medication", "Anxiety check-in", "Моё колено", "Журнал симптомов", "BMI"]
        {
            XCTAssertEqual(tapLabel(.a11y, a11y: text, id: nil, visible: nil), "[health]", text)
        }
        for text in ["Start trial", "Paint the wall", "Весь список", "Месячная подписка", "Стоп", "Backup", "Back", "Billing period", "Terms and Conditions",
                     "Continue", "Restore purchases", "Продолжить", "Весна", "Pro plan 7 days"] {
            XCTAssertNotEqual(tapLabel(.a11y, a11y: text, id: nil, visible: nil), "[health]", text)
        }
    }

    func testHealthFilterRunsAfterRedactionAndKeepsLabelsOff() {
        XCTAssertEqual(tapLabel(.visible, a11y: nil, id: nil, visible: "Heel pain 12345"), "[health]")
        XCTAssertNil(tapLabel(.none, a11y: "Heel pain", id: nil, visible: "Heel pain"))
        XCTAssertEqual(tapLabel(.a11y, a11y: "Start trial", id: "kneeButton", visible: nil), "Start trial", "the id is not part of an explicit label")
    }

    func testAppHealthTermsAreAddedToTheLexicon() {
        XCTAssertEqual(tapLabel(.a11y, a11y: "Tarot reading", id: nil, visible: nil), "Tarot reading")
        Health.setExtra(["Tarot"])
        XCTAssertEqual(tapLabel(.a11y, a11y: "Tarot reading", id: nil, visible: nil), "[health]")
        XCTAssertEqual(tapLabel(.a11y, a11y: "Heel pain", id: nil, visible: nil), "[health]", "the built-in lexicon stays")
        Health.setExtra(["plantar", "orthot*", "стелька"])
        for text in ["Plantar plate", "Custom orthotics", "Моя стелька", "Knee"] {
            XCTAssertEqual(tapLabel(.a11y, a11y: text, id: nil, visible: nil), "[health]", text)
        }
        XCTAssertEqual(tapLabel(.a11y, a11y: "Plantarium", id: nil, visible: nil), "Plantarium", "a plain term is a whole word")
        Health.setExtra([])
        XCTAssertEqual(tapLabel(.visible, a11y: nil, id: nil, visible: "Plan 12 weeks"), "Plan ## weeks")
        XCTAssertEqual(tapLabel(.visible, a11y: nil, id: nil, visible: "Pulse 72 bpm"), "[health]")
        XCTAssertEqual(HEALTH_TERMS.count, 98)
        XCTAssertEqual(ShotikConfig(appKey: "spk_a", healthTerms: ["tarot"]).healthTerms, ["tarot"])
    }
}
