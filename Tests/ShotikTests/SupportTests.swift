// PROTOCOL.md 9.7 to 9.12 for Support: offline send and replace by localId, local conversation remap, receipts, the
// stream state machine, unread, reset. Plus the send queue's failure rules, attachments uploaded once, restart, push.
// v1.1 (3.7-3.13) mirrors server/test/support.test.ts: consent, subscription, config, events, actions, reviews, friction, CSAT,
// save offers that reach the device as a label and go to the founder, and Delete my data.

import XCTest
@testable import ShotikCore
@testable import ShotikSupport

final class SupportTests: XCTestCase {
    var store = MemoryStorage()
    var clock = ManualScheduler()
    var net = FakeTransport()
    var sockets = FakeSockets()
    var identity = ShotikIdentity()
    lazy var server = FakeSupportServer(clock: { [unowned self] in self.clock.now() })
    var random = 0.5

    override func setUp() {
        net.handler = { [unowned self] in self.server.handle($0) }
    }

    func make(options: SupportOptions = SupportOptions(), appVersion: String = "1.4.2") -> SupportClient {
        let r = random
        return SupportClient(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590/", storage: store, transport: net, sockets: sockets, scheduler: clock,
                             identity: identity, random: { r },
                             device: { ShotikDevice(platform: "ios", osVersion: "26.1", model: "iPhone18,1", appVersion: appVersion, build: "87", locale: "ru-RU",
                                                    timezone: "Asia/Kuala_Lumpur") },
                             options: options)
    }

    func settle() {
        for _ in 0..<50 {
            net.drain()
            clock.advance(0)
            if net.inFlight == 0 { break }
        }
    }

    func live(_ c: SupportClient) {
        c.identify()
        settle()
        sockets.last!.receive(["t": "ready"])
        settle()
    }

    func testIdentifySendsDeviceAndConnectsWithKeyAndToken() {
        let c = make()
        live(c)
        XCTAssertEqual(c.state.status, .live)
        let body = server.identifies[0]
        XCTAssertEqual(body["anonymousId"]?.string, store.get(StorageKey.anon))
        XCTAssertEqual(body["appVersion"], "1.4.2 (87)")
        XCTAssertEqual(body["locale"], "ru-RU")
        XCTAssertEqual(body["device"], ["platform": "ios", "osVersion": "26.1", "model": "iPhone18,1", "appVersion": "1.4.2", "build": "87", "locale": "ru-RU",
                                        "timezone": "Asia/Kuala_Lumpur"])
        let url = sockets.last!.url.absoluteString
        XCTAssertTrue(url.hasPrefix("ws://127.0.0.1:4590/support/v1/stream?key=spk_test&user=su_"))
        XCTAssertEqual(net.requests[0].headers["x-shotik-key"], "spk_test")
        XCTAssertNil(net.requests[0].headers["x-shotik-user"])
        XCTAssertEqual(net.requests.last?.headers["x-shotik-user"], c.state.userId! + ".sig")
        XCTAssertNotNil(store.get(StorageKey.session))
        XCTAssertEqual(sockets.open.count, 1, "one socket in the foreground")
    }

    func testOfflineSendIsReplacedByServerMessageNotDuplicated() {
        let c = make()
        live(c)
        server.offline = true
        sockets.last!.serverClose(1006)
        XCTAssertEqual(c.state.status, .offline)
        let m = c.send("  Hi there  ")!
        XCTAssertEqual(m.body, "Hi there")
        XCTAssertEqual(m.pending, .sending)
        XCTAssertTrue(m.conversationId.hasPrefix("local_conv_"))
        XCTAssertTrue(m.localId!.hasPrefix("local_"))
        settle()
        let list = c.state.messages[m.conversationId]!
        XCTAssertEqual(receiptOf(list[0], in: list, conversation: nil, offline: c.state.status != .live), .queued)
        XCTAssertEqual(c.state.conversations.first?.id, m.conversationId, "a local conversation is listed until the server answers")
        server.offline = false
        clock.advance(500)
        settle()
        sockets.last!.receive(["t": "ready"])
        settle()
        XCTAssertEqual(c.pendingCount, 0)
        XCTAssertNil(c.state.messages[m.conversationId])
        let convId = c.state.conversations.first!.id
        XCTAssertTrue(convId.hasPrefix("sc_"))
        var msgs = c.state.messages[convId]!
        XCTAssertEqual(msgs.count, 1)
        XCTAssertTrue(msgs[0].id.hasPrefix("sm_"))
        XCTAssertEqual(msgs[0].localId, m.localId)
        XCTAssertNil(msgs[0].pending)
        let echo = server.messages[convId]![0]
        sockets.last!.receive(["t": "message", "message": .object(echo)])
        msgs = c.state.messages[convId]!
        XCTAssertEqual(msgs.count, 1, "the stream echo replaces, never duplicates")
        let sent = net.requests.first { $0.url.path == "/support/v1/conversations" && $0.method == "POST" }!.json!
        XCTAssertEqual(sent["meta"]?["localId"]?.string, m.localId)
    }

    func testLocalConversationIsRemappedForQueuedFollowUps() {
        let c = make()
        live(c)
        server.offline = true
        c.open()
        let a = c.send("first")!
        let b = c.send("second")!
        XCTAssertEqual(a.conversationId, b.conversationId)
        XCTAssertEqual(c.state.activeConversationId, a.conversationId)
        settle()
        server.offline = false
        net.reset()
        c.retry(a.localId!)
        settle()
        XCTAssertEqual(net.paths("POST").filter { $0.contains("/conversations") && !$0.hasSuffix("/read") },
                       ["/support/v1/conversations", "/support/v1/conversations/sc_1/messages"])
        XCTAssertEqual(c.state.activeConversationId, "sc_1")
        XCTAssertEqual(c.state.conversations.map(\.id), ["sc_1"])
        XCTAssertEqual(c.state.messages["sc_1"]?.map(\.body), ["first", "second"])
        XCTAssertEqual(c.state.messages["sc_1"]?.compactMap(\.pending), [])
    }

    func testReceipts() {
        let conv = Conversation(id: "c", lastMessageAt: 3, createdAt: 1, founderUnread: 1)
        let m1 = Message(id: "m1", conversationId: "c", author: "user", body: "a", createdAt: 1, deliveredAt: 2)
        let m2 = Message(id: "m2", conversationId: "c", author: "user", body: "b", createdAt: 2)
        let m3 = Message(id: "l3", conversationId: "c", author: "user", body: "c", createdAt: 3, localId: "l3", pending: .sending)
        let m4 = Message(id: "l4", conversationId: "c", author: "user", body: "d", createdAt: 4, localId: "l4", pending: .failed)
        let r = Message(id: "r", conversationId: "c", author: "founder", body: "ok", createdAt: 5)
        let list = [m1, m2, m3, m4, r]
        XCTAssertEqual(receiptOf(m3, in: list, conversation: conv), .sending)
        XCTAssertEqual(receiptOf(m3, in: list, conversation: conv, offline: true), .queued)
        XCTAssertEqual(receiptOf(m4, in: list, conversation: conv), .failed)
        XCTAssertEqual(receiptOf(m1, in: list, conversation: conv), .seen, "not among the last founderUnread user messages")
        XCTAssertEqual(receiptOf(m2, in: list, conversation: conv), .sent)
        var delivered = m2
        delivered.deliveredAt = 9
        XCTAssertEqual(receiptOf(delivered, in: [m1, delivered], conversation: conv), .delivered)
        XCTAssertEqual(receiptOf(m2, in: list, conversation: nil), .sent)
        XCTAssertEqual(receiptOf(m1, in: list, conversation: nil), .delivered)
        XCTAssertNil(receiptOf(r, in: list, conversation: conv))
    }

    func testStreamReadyTypingAnd4003AndBackoffWithJitter() {
        random = 0
        let c = make()
        c.identify()
        settle()
        XCTAssertEqual(c.state.status, .connecting)
        sockets.last!.receive(["t": "ready"])
        XCTAssertEqual(c.state.status, .live)
        sockets.last!.receive(["t": "typing", "conversationId": "sc_9", "who": "ai", "ttl": 6000])
        XCTAssertEqual(c.state.typing["sc_9"], .ai)
        clock.advance(5999)
        XCTAssertEqual(c.state.typing["sc_9"], .ai)
        clock.advance(1)
        XCTAssertNil(c.state.typing["sc_9"])
        sockets.last!.receive(["t": "typing", "conversationId": "sc_9", "who": "founder", "ttl": 6000])
        sockets.last!.receive(["t": "typing", "conversationId": "sc_9", "who": "founder", "ttl": 0])
        XCTAssertNil(c.state.typing["sc_9"], "ttl 0 clears")
        sockets.last!.receive(["t": "typing", "conversationId": "sc_9", "who": "founder", "ttl": 6000])
        sockets.last!.receive(["t": "message", "message": ["id": "sm_x", "conversationId": "sc_9", "author": "founder", "body": "Hello", "createdAt": 5]])
        XCTAssertNil(c.state.typing["sc_9"], "a reply clears typing")
        sockets.last!.receive(.string("pong"))
        clock.advance(25_000)
        XCTAssertEqual(sockets.last!.sent, ["ping"])
        clock.advance(25_000)
        XCTAssertEqual(sockets.last!.sent, ["ping", "ping"])

        let before = server.identifies.count
        sockets.last!.serverClose(4003)
        XCTAssertEqual(c.state.status, .identifying)
        XCTAssertFalse(c.hasSession)
        settle()
        XCTAssertEqual(server.identifies.count, before + 1, "4003 drops the session and identifies again")
        sockets.last!.receive(["t": "ready"])
        XCTAssertEqual(c.state.status, .live)
        XCTAssertEqual(c.reconnectAttempts, 0)
        settle()

        let n = sockets.conns.count
        sockets.last!.serverClose(1006)
        XCTAssertEqual(c.state.status, .offline)
        XCTAssertEqual(clock.armed.first, 400, "500 ms * 2^0 * 0.8 at the low end of the jitter")
        clock.advance(399)
        XCTAssertEqual(sockets.conns.count, n)
        clock.advance(1)
        XCTAssertEqual(sockets.conns.count, n + 1)
        sockets.last!.serverClose(1006)
        XCTAssertEqual(clock.armed.first, 800)
        XCTAssertEqual(Backoff.reconnect(0, random: 1), 600)
        XCTAssertEqual(Backoff.reconnect(10, random: 0.5), 30_000)
        XCTAssertEqual(Backoff.send(3), 4000)
        clock.advance(800)
        sockets.last!.receive(["t": "ready"])
        XCTAssertEqual(c.reconnectAttempts, 0, "ready resets the backoff")
    }

    func testUnreadPerConversationAndTotalClearsWhenRead() {
        server.addMessage("sc_a", ["body": "Question"])
        server.reply("sc_a", "Answer")
        server.addMessage("sc_b", ["body": "Other"])
        server.reply("sc_b", "Hi", author: "ai")
        server.reply("sc_b", "More", author: "ai")
        let c = make()
        live(c)
        XCTAssertEqual(c.state.unreadBy, ["sc_a": 1, "sc_b": 1], "one per conversation before messages load")
        XCTAssertEqual(c.state.unread, 2)
        c.loadMessages("sc_b")
        settle()
        XCTAssertEqual(c.state.unreadBy["sc_b"], 2, "replies newer than the read mark")
        c.open("sc_a")
        settle()
        XCTAssertNil(c.state.unreadBy["sc_a"])
        XCTAssertEqual(c.state.unread, 2)
        XCTAssertTrue(server.reads.contains("sc_a"))
        sockets.last!.receive(["t": "message", "message": .object(server.reply("sc_a", "Live"))])
        XCTAssertNil(c.state.unreadBy["sc_a"], "a reply into the open thread is read at once")
        c.close()
        clock.advance(10)
        sockets.last!.receive(["t": "message", "message": .object(server.reply("sc_a", "Later"))])
        XCTAssertEqual(c.state.unreadBy["sc_a"], 1)
        XCTAssertEqual(c.state.unread, 3)
        XCTAssertNotNil(store.get(StorageKey.read))
    }

    func testResetGivesNewAnonymousIdAndClearsEverything() {
        let c = make()
        live(c)
        server.offline = true
        c.send("queued")
        c.markRead("sc_1")
        let anon = store.get(StorageKey.anon)
        c.reset()
        XCTAssertNotEqual(store.get(StorageKey.anon), anon)
        XCTAssertEqual(c.anonymousId, store.get(StorageKey.anon))
        XCTAssertNil(store.get(StorageKey.session))
        XCTAssertNil(store.get(StorageKey.supportQueue))
        XCTAssertNil(store.get(StorageKey.read))
        XCTAssertEqual(c.pendingCount, 0)
        XCTAssertFalse(c.hasSession)
        XCTAssertEqual(c.state.status, .idle)
        XCTAssertEqual(c.state.conversations, [])
        XCTAssertEqual(c.state.messages, [:])
        XCTAssertTrue(sockets.open.isEmpty, "the socket closes")
        server.offline = false
        c.foreground()
        settle()
        XCTAssertEqual(server.identifies.last?["anonymousId"]?.string, store.get(StorageKey.anon))
    }

    func testTransientFailuresKeepTheMessageWaitingUntilTheServerIsBack() {
        let c = make()
        live(c)
        c.open("sc_x")
        server.conversations["sc_x"] = ["id": "sc_x", "status": "open", "lastMessageAt": 0, "createdAt": 0]
        server.forced["/messages"] = 503
        _ = c.send("hello", conversationId: "sc_x")!
        settle()
        var delay = 1000
        for status in [500, 429, 502, 429, 503] {
            XCTAssertEqual(c.state.messages["sc_x"]?.last?.pending, .waiting, "waiting, never failed")
            XCTAssertEqual(receiptOf(c.state.messages["sc_x"]!.last!, in: c.state.messages["sc_x"]!, conversation: nil), .queued)
            XCTAssertEqual(c.pendingCount, 1, "still queued")
            XCTAssertTrue(clock.armed.contains(delay), "and retrying on its own after \(delay) ms")
            server.forced["/messages"] = status
            clock.advance(delay)
            settle()
            delay = min(30_000, delay * 2)
        }
        XCTAssertEqual(c.state.messages["sc_x"]?.last?.pending, .waiting, "still waiting after 6 transient failures")
        XCTAssertEqual(c.state.queuedCount, 1)
        server.forced = [:]
        clock.advance(delay)
        settle()
        XCTAssertEqual(c.pendingCount, 0, "goes out once the server is back")
        XCTAssertNil(c.state.messages["sc_x"]?.last?.pending)
    }

    func testBadRequestFailsOnlyThatMessage() {
        let c = make()
        live(c)
        server.conversations["sc_x"] = ["id": "sc_x", "status": "open", "lastMessageAt": 0, "createdAt": 0]
        server.forced["/support/v1/conversations/sc_x/messages"] = 400
        let bad = c.send("bad", conversationId: "sc_x")!
        let good = c.send("good")!
        settle()
        XCTAssertEqual(c.state.messages["sc_x"]?.first { $0.localId == bad.localId }?.pending, .failed)
        XCTAssertEqual(c.pendingCount, 0)
        XCTAssertNil(c.state.messages[good.conversationId])
        XCTAssertTrue(c.state.conversations.contains { $0.id.hasPrefix("sc_") && $0.id != "sc_x" })
    }

    func testNotImplementedFailsOnlyThatMessageAndTheTextsBehindItGoOutInOrder() {
        let c = make()
        live(c)
        server.conversations["sc_x"] = ["id": "sc_x", "status": "open", "lastMessageAt": 0, "createdAt": 0]
        server.conversations["sc_y"] = ["id": "sc_y", "status": "open", "lastMessageAt": 0, "createdAt": 0]
        server.forced["/support/v1/conversations/sc_x/messages"] = 501
        let shot = c.send("shot", conversationId: "sc_x")!
        let a = c.send("text A", conversationId: "sc_y")!
        let b = c.send("text B", conversationId: "sc_y")!
        settle()
        XCTAssertEqual(c.state.messages["sc_x"]?.first { $0.localId == shot.localId }?.pending, .failed, "the 501 item shows failed")
        XCTAssertEqual(c.pendingCount, 0, "and is out of the queue")
        XCTAssertEqual(c.state.messages["sc_y"]?.map(\.body), ["text A", "text B"], "the texts behind it went out in order")
        XCTAssertEqual(c.state.messages["sc_y"]?.compactMap(\.pending), [])
        XCTAssertEqual(server.messages["sc_y"]?.count, 2)
        XCTAssertEqual(a.conversationId, "sc_y")
        XCTAssertEqual(b.conversationId, "sc_y")
    }

    func testRequestTimeoutKeepsTheMessageWaiting() {
        let c = make()
        live(c)
        server.conversations["sc_x"] = ["id": "sc_x", "status": "open", "lastMessageAt": 0, "createdAt": 0]
        server.forced["/support/v1/conversations/sc_x/messages"] = 408
        let m = c.send("slow", conversationId: "sc_x")!
        settle()
        XCTAssertEqual(c.state.messages["sc_x"]?.first { $0.localId == m.localId }?.pending, .waiting)
        XCTAssertEqual(c.pendingCount, 1)
    }

    func testUnauthorizedOnSendIdentifiesAgainThenDelivers() {
        let c = make()
        live(c)
        let before = server.identifies.count
        server.forced["/support/v1/conversations"] = 401
        c.send("hi")
        clock.advance(0)
        net.drain()
        server.forced = [:]
        settle()
        XCTAssertEqual(server.identifies.count, before + 1)
        XCTAssertEqual(c.pendingCount, 0)
    }

    func testAttachmentUploadsOnceAcrossRetries() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shotik-test.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: file)
        let c = make()
        live(c)
        server.forced["/support/v1/conversations"] = 503
        let m = c.send("", attachments: [LocalAttachment(uri: file.absoluteString, type: "image/jpeg", width: 4, height: 3)])!
        XCTAssertEqual(m.images.first?.uri, file.absoluteString)
        settle()
        XCTAssertEqual(server.uploads, 1)
        clock.advance(1000)
        settle()
        XCTAssertEqual(server.uploads, 1, "the queue item keeps the uploaded attachment")
        XCTAssertTrue(store.get(StorageKey.supportQueue)!.contains("sa_1"))
        server.forced = [:]
        clock.advance(2000)
        settle()
        XCTAssertEqual(server.uploads, 1)
        let conv = c.state.conversations.first!.id
        let msg = c.state.messages[conv]!.first!
        XCTAssertEqual(msg.images.first?.path, "/support/v1/attachments/sa_1?s=sig")
        XCTAssertEqual(msg.images.first?.uri, file.absoluteString, "the local file keeps showing without a download")
        let upload = net.requests.first { $0.url.path == "/support/v1/attachments" }!
        XCTAssertTrue(upload.headers["content-type"]!.hasPrefix("multipart/form-data; boundary="))
        XCTAssertEqual(c.url(msg.images[0].path!), "http://127.0.0.1:4590/support/v1/attachments/sa_1?s=sig")
    }

    func testSignedInUserStaysSignedInAcrossARestartUntilReset() {
        let c = make()
        c.identify(UserInfo(userId: "u-7"))
        settle()
        c.stop()
        let d = make()
        d.identify()
        settle()
        XCTAssertEqual(server.identifies.map { $0["userId"]?.string }, ["u-7", "u-7"], "the launch identify keeps the signed-in user")
        d.reset()
        d.identify()
        settle()
        XCTAssertNil(server.identifies.last?["userId"]?.string, "reset() signs out")
    }

    func testQueueSurvivesRestart() {
        let c = make()
        live(c)
        server.offline = true
        let m = c.send("survive")!
        settle()
        c.stop()
        let d = make()
        d.identify()
        XCTAssertEqual(d.state.messages[m.conversationId]?.first?.localId, m.localId, "restored as an optimistic message")
        XCTAssertEqual(d.state.messages[m.conversationId]?.first?.pending, .waiting, "it already failed once offline, so it waits")
        server.offline = false
        clock.advance(1000)
        settle()
        sockets.last!.receive(["t": "ready"])
        settle()
        XCTAssertEqual(d.pendingCount, 0)
        XCTAssertEqual(server.messages.values.joined().filter { $0["body"] == "survive" }.count, 1)
    }

    func testPushTokenAndHandoffAndDisconnect() {
        let c = make()
        c.setPushToken("abc", platform: "ios")
        live(c)
        XCTAssertEqual(server.pushTokens.last, ["token": "abc", "platform": "ios"])
        c.setPushToken(nil)
        settle()
        XCTAssertEqual(server.pushTokens.last, ["token": nil])
        let m = c.send("help")!
        settle()
        _ = m
        let conv = c.state.conversations.first!.id
        c.handoff(conv)
        settle()
        XCTAssertEqual(c.state.conversations.first?.status, "needs_human")
        XCTAssertEqual(c.state.messages[conv]?.last?.author, "system")
        c.disconnect()
        XCTAssertEqual(c.state.status, .offline)
        XCTAssertTrue(sockets.open.isEmpty, "no socket in the background")
        XCTAssertFalse(clock.armed.contains(25_000), "no ping timer in the background")
        c.foreground()
        XCTAssertEqual(sockets.open.count, 1)
    }

    func testUnknownAppKeyStopsWithError() {
        net.handler = { r in r.url.path.hasSuffix("identify") ? status(401, "unknown app key") : status(404) }
        let c = make()
        c.identify()
        settle()
        XCTAssertEqual(c.state.status, .error)
        XCTAssertEqual(c.state.error, "unknown app key")
        XCTAssertEqual(clock.armed, [], "no retry until reconfigured")
    }

    func testEmptySendReturnsNil() {
        let c = make()
        XCTAssertNil(c.send("   \n"))
    }

    func testIdentifyCarriesAiConsentAndSubscription() {
        let c = make()
        live(c)
        XCTAssertNil(c.state.aiConsent)
        XCTAssertNil(server.identifies[0]["aiConsent"], "omitted while unknown")
        XCTAssertNil(server.identifies[0]["subscription"], "omitted until the app sets it")
        let sub = SupportSubscription(status: .active, product: "walkito.yearly", period: "P1Y", price: "$39.99", renewsAt: 1_798_934_400_000, willRenew: true,
                               store: .appStore)
        c.setSubscription(sub)
        XCTAssertEqual(c.state.subscription, sub)
        settle()
        XCTAssertEqual(server.identifies.count, 2, "setSubscription identifies again")
        XCTAssertEqual(server.identifies[1]["subscription"], ["status": "active", "product": "walkito.yearly", "period": "P1Y", "price": "$39.99",
                                                              "renewsAt": 1_798_934_400_000, "willRenew": true, "store": "app_store"])
        c.setSubscription(nil)
        settle()
        XCTAssertEqual(server.identifies[2]["subscription"], JSON.null)
        c.stop()

        store = MemoryStorage()
        identity = ShotikIdentity()
        let d = make(options: SupportOptions(aiConsent: true))
        d.identify()
        XCTAssertEqual(d.state.aiConsent, true, "consent the app already collected")
        settle()
        XCTAssertEqual(server.identifies.last?["aiConsent"], true)
        XCTAssertNil(server.identifies.last?["subscription"])
    }

    func testSetAiConsentPersistsAndIdentifiesAgain() {
        let c = make()
        live(c)
        let before = server.identifies.count
        c.setAiConsent(false)
        XCTAssertEqual(c.state.aiConsent, false)
        XCTAssertEqual(store.get(StorageKey.aiConsent), "false")
        settle()
        XCTAssertEqual(server.identifies.count, before + 1)
        XCTAssertEqual(server.identifies.last?["aiConsent"], false)
        c.stop()

        let d = make(options: SupportOptions(aiConsent: true))
        d.identify()
        XCTAssertEqual(d.state.aiConsent, false, "the user's own answer beats the app's default")
        settle()
        XCTAssertEqual(server.identifies.last?["aiConsent"], false)
        d.setAiConsent(true)
        settle()
        XCTAssertEqual(server.identifies.last?["aiConsent"], true)
        XCTAssertEqual(store.get(StorageKey.aiConsent), "true")
        d.reset()
        XCTAssertNil(store.get(StorageKey.aiConsent))
        XCTAssertEqual(d.state.aiConsent, true, "back to the app's consent after sign-out")
    }

    func testConfigIsFetchedAfterIdentify() {
        let c = make()
        live(c)
        XCTAssertTrue(net.paths("GET").contains("/support/v1/config"))
        let w = c.state.widget!
        XCTAssertEqual(w.offers[.tooExpensive]?.kind, .chat)
        XCTAssertEqual(w.offers[.tooExpensive]?.label, "30% off", "the founder's words only, never the code")
        XCTAssertTrue(w.offerEligible)
        XCTAssertEqual(w.review.moments, ["goal_reached": 2])
        XCTAssertEqual(w.review.minDaysSinceInstall, 0)
        XCTAssertEqual(w.review.quietDaysAfterRefundOrCancel, 30)
        XCTAssertEqual(w.quietScreens, ["paywall"])
        XCTAssertEqual(w.customActions, [CustomAction(id: "restore_streak", label: "Restore streak")])
        c.track(.offerShown, ["reason": "too_expensive"])
        XCTAssertEqual(c.state.widget?.offers, [:], "no second offer")
        XCTAssertEqual(c.state.widget?.offerEligible, false)
        c.stop()

        server.widget = ["offers": ["bug": ["kind": "chat", "label": "Chat with the founder"], "too_expensive": ["kind": "discount", "label": "?"]]]
        let d = make()
        live(d)
        XCTAssertEqual(d.state.widget?.offers.count, 1, "offer kinds this SDK does not know are left out")
        XCTAssertEqual(d.state.widget?.offers[.bug]?.kind, .chat)
        XCTAssertEqual(d.state.widget?.offerEligible, false)
        XCTAssertEqual(d.state.widget?.review.minDaysSinceInstall, 3, "the server's defaults")
        XCTAssertEqual(d.state.widget?.review.maxPerYear, 3)
        XCTAssertEqual(d.state.widget?.review.quietDaysAfterFriction, 7)
        XCTAssertEqual(d.state.widget?.review.quietDaysAfterRefundOrCancel, 30)
        XCTAssertEqual(d.state.widget?.quietScreens, [])
    }

    func testEventsArePostedWithTheirKindsAndConversation() {
        let c = make()
        c.track(.cancelStarted)
        XCTAssertTrue(server.events.isEmpty, "held until identify answers")
        settle()
        XCTAssertEqual(server.events.compactMap { $0["kind"]?.string }, ["cancel_started"])
        sockets.last!.receive(["t": "ready"])
        settle()
        let m = c.send("I want to cancel")!
        c.track(.cancelReason, ["reason": "too_expensive"], conversationId: m.conversationId)
        settle()
        XCTAssertNil(server.events.last?["conversationId"], "a local conversation id is never sent")
        let conv = c.state.conversations.first!.id
        for k in [SupportEventKind.offerShown, .offerAccepted, .cancelContinued, .refundHelp, .refundRequested] {
            c.track(k, ["reason": "too_expensive"], conversationId: conv)
        }
        settle()
        XCTAssertEqual(server.events.compactMap { $0["kind"]?.string },
                       ["cancel_started", "cancel_reason", "offer_shown", "offer_accepted", "cancel_continued", "refund_help", "refund_requested"])
        XCTAssertEqual(server.events.last, ["kind": "refund_requested", "data": ["reason": "too_expensive"], "conversationId": .string(conv)])
        XCTAssertEqual(net.requests.last { $0.url.path == "/support/v1/events" }?.headers["x-shotik-user"], c.state.userId! + ".sig")
        XCTAssertEqual(server.messages[conv]?.filter { $0["author"] == "event" }.count, 5, "with a conversation they land in the founder's timeline")
    }

    func testRunActionCallsOnActionAndReportsTheOutcome() {
        var acted: [String] = []
        var opened: [String] = []
        let c = make(options: SupportOptions(onAction: { a, done in
            acted.append(a.kind.rawValue + ":" + (a.value ?? ""))
            done(a.kind == .redeemCode ? .done : nil)
        }, openUrl: { opened.append($0) }))
        live(c)
        c.send("I want to cancel, it costs too much")
        settle()
        let conv = c.state.conversations.first!.id
        let actions: [JSON] = [
            ["id": "a1", "kind": "manage_subscription", "label": "Manage"],
            ["id": "a2", "kind": "redeem_code", "label": "30% off", "value": "STAY30"],
            ["id": "a3", "kind": "teleport", "label": "?"],
            ["id": "a4", "kind": "custom", "label": "Restore streak", "value": "restore_streak"],
            ["id": "a5", "kind": "restore", "label": "Restore"],
        ]
        let msg: JSON = ["id": "sm_ai", "conversationId": .string(conv), "author": "ai", "body": "Here is 30% off", "createdAt": .int(clock.now()),
                         "meta": ["actions": .array(actions)]]
        sockets.last!.receive(["t": "message", "message": msg])
        let got = c.state.messages[conv]!.last!.actions
        XCTAssertEqual(got.map(\.id), ["a1", "a2", "a4"], "unknown kinds left out, at most 3")
        XCTAssertEqual(got[1], SupportAction(id: "a2", kind: .redeemCode, label: "30% off", value: "STAY30"))
        var results: [ActionResult] = []
        c.runAction(got[1], conversationId: conv) { results.append($0) }
        c.runAction(got[2], conversationId: conv) { results.append($0) }
        c.runAction(got[0], conversationId: conv) { results.append($0) }
        settle()
        XCTAssertEqual(results, [.done, .done, .done], "a custom action the host ran without an answer counts as done")
        XCTAssertEqual(acted, ["redeem_code:STAY30", "custom:restore_streak", "manage_subscription:"])
        XCTAssertEqual(opened, ["https://apps.apple.com/account/subscriptions"], "nil from onAction opens the fallback")
        let reported = server.events.filter { $0["kind"] == "action" }
        XCTAssertEqual(reported.count, 3)
        XCTAssertEqual(reported.first, ["kind": "action", "conversationId": .string(conv),
                                        "data": ["actionId": "a2", "action": "redeem_code", "label": "30% off", "result": "done"]])
    }

    func testRunActionWithoutAHandlerOpensTheStoreFallbacks() {
        var opened: [String] = []
        let c = make(options: SupportOptions(appStoreId: "6450000000", openUrl: { opened.append($0) }))
        live(c)
        let run = { (kind: ActionKind, value: String?) -> ActionResult in
            var out = ActionResult.cancelled
            c.runAction(SupportAction(id: kind.rawValue, kind: kind, label: "x", value: value)) { out = $0 }
            return out
        }
        XCTAssertEqual(run(.manageSubscription, nil), .done)
        XCTAssertEqual(run(.requestRefund, nil), .done)
        XCTAssertEqual(run(.redeemCode, "STAY 30"), .done)
        XCTAssertEqual(run(.writeReview, nil), .done)
        XCTAssertEqual(run(.openUrl, "https://walkito.app/help"), .done)
        XCTAssertEqual(run(.openUrl, "http://walkito.app"), .failed, "https only")
        XCTAssertEqual(run(.custom, "restore_streak"), .failed, "a custom action needs the app's handler")
        XCTAssertEqual(run(.restore, nil), .failed)
        XCTAssertEqual(opened, ["https://apps.apple.com/account/subscriptions", "https://reportaproblem.apple.com",
                                "https://apps.apple.com/redeem?ctx=offercodes&id=6450000000&code=STAY%2030",
                                "https://apps.apple.com/app/id6450000000?action=write-review", "https://walkito.app/help"])
        settle()
        XCTAssertEqual(server.events.compactMap { $0["data"]?["result"]?.string }, ["done", "done", "done", "done", "done", "failed", "failed", "failed"])
        XCTAssertNil(server.events.first?["conversationId"])
        c.stop()

        let bare = make()
        XCTAssertNil(bare.fallbackUrl(SupportAction(id: "r", kind: .writeReview, label: "Rate")), "no App Store id, no review link")
        XCTAssertNil(bare.fallbackUrl(SupportAction(id: "c", kind: .redeemCode, label: "Code", value: "STAY30")))
        var result: ActionResult?
        bare.runAction(SupportAction(id: "m", kind: .manageSubscription, label: "Manage")) { result = $0 }
        XCTAssertEqual(result, .failed, "nothing to open the link with")
    }

    func testReviewMomentAsksOnlyWhenEveryRulePassesAndKeepsTheLedger() {
        var asked = 0
        let ask = SupportOptions(requestReview: { asked += 1 })
        let happy = make(options: ask)
        live(happy)
        XCTAssertFalse(happy.reviewMoment("goal_reached"), "one success is not enough")
        XCTAssertTrue(happy.reviewMoment("goal_reached"))
        XCTAssertFalse(happy.reviewMoment("goal_reached"), "once per version")
        XCTAssertFalse(happy.reviewMoment("streak"), "a moment the founder did not pick never asks")
        XCTAssertEqual(asked, 1)
        settle()
        XCTAssertEqual(server.events.filter { $0["kind"] == "review_prompt" }.compactMap { $0["data"] }, [["moment": "goal_reached", "version": "1.4.2"]])
        let ledger = JSON.parse(store.get(StorageKey.review)!)!
        XCTAssertEqual(ledger["counts"], ["goal_reached": 3, "streak": 1])
        XCTAssertEqual(ledger["versions"], ["1.4.2"])
        XCTAssertEqual(ledger["prompts"], JSON.array([.int(clock.now())]))
        happy.stop()

        let next = make(options: ask, appVersion: "1.5.0")
        live(next)
        XCTAssertTrue(next.reviewMoment("goal_reached"), "the ledger survives a restart, and a new version may ask again")
        next.track(.refundRequested)
        next.stop()
        let refunded = make(options: ask, appVersion: "1.6.0")
        live(refunded)
        XCTAssertFalse(refunded.reviewMoment("goal_reached"), "quiet for 30 days after a refund or cancel")
        refunded.stop()
        clock.advance(30 * 86_400_000)
        let later = make(options: ask, appVersion: "1.7.0")
        live(later)
        XCTAssertTrue(later.reviewMoment("goal_reached"))
        later.stop()
        let capped = make(options: ask, appVersion: "1.8.0")
        live(capped)
        XCTAssertFalse(capped.reviewMoment("goal_reached"), "at most 3 a year")
        XCTAssertEqual(asked, 3)
        capped.stop()

        store = MemoryStorage()
        identity = ShotikIdentity()
        server.widget = ["review": ["moments": ["goal_reached": 2], "minDaysSinceInstall": 3]]
        let fresh = make(options: ask)
        live(fresh)
        fresh.reviewMoment("goal_reached")
        XCTAssertFalse(fresh.reviewMoment("goal_reached"), "too soon after install")
        fresh.stop()
        clock.advance(3 * 86_400_000)
        let settled = make(options: ask)
        live(settled)
        XCTAssertTrue(settled.reviewMoment("goal_reached"))
        let silent = make()
        live(silent)
        XCTAssertFalse(silent.reviewMoment("goal_reached"), "no requestReview hook, no ask")
        XCTAssertEqual(asked, 4)
    }

    func testFrictionChipOncePerSessionQuietScreensAndNotNow() {
        var asked = 0
        let sad = make(options: SupportOptions(requestReview: { asked += 1 }))
        live(sad)
        sad.friction(Friction(kind: .purchaseFail, screen: "paywall"))
        XCTAssertNil(sad.state.friction, "quiet on the paywall")
        let sync = Friction(kind: .error, screen: "home", element: "SyncError")
        sad.friction(sync)
        sad.friction(sync)
        XCTAssertNil(sad.state.friction, "two errors are not a pattern")
        sad.friction(sync)
        XCTAssertEqual(sad.state.friction, sync)
        settle()
        XCTAssertEqual(server.events.last, ["kind": "friction_shown", "data": ["friction": "error", "screen": "home", "element": "SyncError"]])
        sad.reviewMoment("goal_reached")
        XCTAssertFalse(sad.reviewMoment("goal_reached"), "no review ask after friction")
        XCTAssertEqual(asked, 0)
        sad.openFriction()
        XCTAssertNil(sad.state.friction)
        XCTAssertTrue(sad.state.open)
        XCTAssertNil(sad.state.activeConversationId)
        sad.send("Sync keeps failing")
        settle()
        let created = net.requests.first { $0.url.path == "/support/v1/conversations" && $0.method == "POST" }!.json!
        XCTAssertEqual(created["meta"]?["trigger"], ["kind": "error", "screen": "home", "element": "SyncError"])
        let conv = sad.state.conversations.first!.id
        sad.send("More details", conversationId: conv)
        settle()
        XCTAssertNil(net.requests.last { $0.url.path.hasSuffix("/messages") && $0.method == "POST" }!.json!["meta"]?["trigger"], "only the first message")
        sad.friction(Friction(kind: .rage, screen: "home", element: "Sync"))
        XCTAssertNil(sad.state.friction, "once per session")
        settle()
        XCTAssertEqual(server.events.compactMap { $0["kind"]?.string }, ["friction_shown", "friction_opened"])
        sad.stop()

        let next = make()
        live(next)
        next.friction(Friction(kind: .rage, screen: "home", element: "Sync"))
        XCTAssertEqual(next.state.friction?.kind, .rage, "a new session")
        next.dismissFriction()
        XCTAssertNil(next.state.friction)
        settle()
        XCTAssertEqual(server.events.last, ["kind": "friction_dismissed", "data": ["friction": "rage"]])
        next.stop()
        let week = make()
        live(week)
        week.friction(Friction(kind: .purchaseFail, screen: "home"))
        XCTAssertNil(week.state.friction, "Not now holds for 7 days")
        week.stop()
        clock.advance(7 * 86_400_000)
        let later = make()
        live(later)
        later.friction(Friction(kind: .purchaseFail, screen: "home"))
        XCTAssertEqual(later.state.friction, Friction(kind: .purchaseFail, screen: "home"))
    }

    func testRatePostsTheRating() {
        let c = make()
        live(c)
        c.send("Thanks, switched")
        settle()
        let conv = c.state.conversations.first!.id
        XCTAssertNil(c.state.conversations.first?.csat)
        server.conversations[conv]!["status"] = "resolved"
        sockets.last!.receive(["t": "conversation", "conversation": server.conv(conv)])
        XCTAssertEqual(c.state.conversations.first?.status, "resolved")
        var answered = false
        c.rate(conv, score: 1, comment: "Quick fix") { error in
            XCTAssertNil(error)
            answered = true
        }
        XCTAssertEqual(c.state.conversations.first?.csat, 1, "shown at once")
        settle()
        XCTAssertTrue(answered)
        XCTAssertEqual(server.ratings[conv], ["score": 1, "comment": "Quick fix"])
        XCTAssertTrue(net.paths("POST").contains("/support/v1/conversations/" + conv + "/rating"))
        c.rate(conv, score: 5)
        settle()
        XCTAssertEqual(server.ratings[conv]?["score"], 1, "only 1 or -1")
        server.conversations[conv]!["csat"] = -1
        c.pull()
        settle()
        XCTAssertEqual(c.state.conversations.first?.csat, -1, "Conversation carries csat from the server")
    }

    func testEventAuthorMessagesAreNeverShown() {
        let c = make(options: SupportOptions(onAction: { _, done in done(.done) }))
        live(c)
        c.send("help")
        settle()
        let conv = c.state.conversations.first!.id
        c.runAction(SupportAction(id: "a1", kind: .restore, label: "Restore"), conversationId: conv)
        settle()
        XCTAssertEqual(server.messages[conv]?.filter { $0["author"] == "event" }.count, 1, "the founder's timeline has it")
        c.pull()
        settle()
        XCTAssertFalse(c.state.messages[conv]!.contains { $0.author == Author.event })
        let preview = c.state.conversations.first?.lastPreview
        sockets.last!.receive(["t": "message", "message": .object(server.messages[conv]!.last!)])
        XCTAssertFalse(c.state.messages[conv]!.contains { $0.author == Author.event }, "not from the stream either")
        XCTAssertEqual(c.state.conversations.first?.lastPreview, preview)
        net.handler = { [unowned self] r in
            r.method == "GET" && r.url.path.hasSuffix("/messages") ? ok(["messages": .array(self.server.messages[conv]!.map(JSON.object))]) : self.server.handle(r)
        }
        c.loadMessages(conv)
        settle()
        XCTAssertEqual(c.state.messages[conv]!.map(\.author), ["user"], "a server that leaks one still shows nothing")
        XCTAssertNil(c.state.unreadBy[conv])
    }

    func testSaveOfferReachesTheDeviceAsALabelAndAskForOfferGoesToTheFounder() {
        let c = make()
        live(c)
        c.askForOffer(.notUsing)
        XCTAssertFalse(c.state.open, "no offer for that reason")
        c.track(.offerShown, ["reason": "too_expensive"])
        XCTAssertEqual(c.state.widget?.offers, [:], "showing it starts the cooldown")
        c.askForOffer(.tooExpensive)
        XCTAssertTrue(c.state.open, "the reason shown on screen still counts")
        XCTAssertNil(c.state.activeConversationId)
        c.send("I would like the 30% off")
        settle()
        XCTAssertEqual(server.events.compactMap { $0["kind"]?.string }, ["offer_shown", "offer_accepted"])
        XCTAssertEqual(server.events.last?["data"], ["reason": "too_expensive"])
        let created = net.requests.first { $0.url.path == "/support/v1/conversations" && $0.method == "POST" }!.json!
        XCTAssertEqual(created["meta"]?["trigger"], ["kind": "offer", "element": "too_expensive"])
    }

    final class FakeAnalytics: ErasableAnalytics {
        var reachable = false
        var forgets = 0
        var resets = 0
        var anon = ""
        let adopt: () -> String

        init(adopt: @escaping () -> String) { self.adopt = adopt }

        func forget(_ done: @escaping (Bool) -> Void) {
            forgets += 1
            if reachable { anon = adopt() }
            done(reachable)
        }

        func reset() {
            resets += 1
            anon = adopt()
        }
    }

    func testDeleteMyDataWipesTheDeviceAtOnceThenErasesTheInstallAndRetriesOfflineAfterARestart() {
        let a = FakeAnalytics { [unowned self] in self.identity.anonymousId(self.store) }
        let c = make(options: SupportOptions(aiConsent: true, analytics: a))
        live(c)
        c.setPushToken("apns-token")
        c.send("How do I change my goal?")
        settle()
        let userId = c.state.userId!
        let token = userId + ".sig"
        let anon = store.get(StorageKey.anon)
        XCTAssertFalse(c.state.conversations.isEmpty)

        server.offline = true
        var results: [EraseResult] = []
        c.deleteMyData { results.append($0) }
        settle()
        XCTAssertEqual(results, [.pending])
        XCTAssertNil(c.state.userId, "the device forgot at once")
        XCTAssertTrue(c.state.conversations.isEmpty)
        XCTAssertEqual(c.pendingCount, 0)
        XCTAssertEqual([a.forgets, a.resets], [1, 1], "analytics starts a new install even though its forget could not reach the server")
        XCTAssertNotEqual(store.get(StorageKey.anon), anon)
        XCTAssertEqual(a.anon, store.get(StorageKey.anon), "support and analytics share the new install id")
        XCTAssertEqual(store.get(StorageKey.supportErase).flatMap(JSON.parse), [.string(token)], "the request waits on the device")
        for k in [StorageKey.session, StorageKey.supportQueue, StorageKey.aiConsent, StorageKey.review, StorageKey.push] { XCTAssertNil(store.get(k), k) }
        XCTAssertTrue(server.erased.isEmpty)
        let tries = { self.net.requests.filter { $0.url.path == "/support/v1/erase" }.count }
        XCTAssertEqual(tries(), 1)
        clock.advance(1999)
        settle()
        XCTAssertEqual(tries(), 1)
        clock.advance(1)
        settle()
        XCTAssertEqual(tries(), 2, "2 s, then doubling")
        clock.advance(3999)
        settle()
        XCTAssertEqual(tries(), 2)
        clock.advance(1)
        settle()
        XCTAssertEqual(tries(), 3)
        c.stop()

        server.offline = false
        a.reachable = true
        let again = make(options: SupportOptions(analytics: a))
        again.identify()
        settle()
        XCTAssertEqual(server.erased, [token], "sent with the old user token after the restart")
        let erase = net.requests.last { $0.url.path == "/support/v1/erase" }!
        XCTAssertEqual([erase.method, erase.headers["x-shotik-key"], String(decoding: erase.body ?? Data(), as: UTF8.self)], ["POST", "spk_test", "{}"])
        XCTAssertNil(store.get(StorageKey.supportErase))
        XCTAssertNotEqual(again.state.userId, userId, "a fresh anonymous user afterwards")
        sockets.last!.receive(["t": "ready"])
        settle()

        var done: EraseResult?
        again.deleteMyData { done = $0 }
        settle()
        XCTAssertEqual(done, .done)
        XCTAssertEqual(server.erased.count, 2)
        XCTAssertEqual([a.forgets, a.resets], [2, 1], "a forget that reached the server starts the new install itself")

        let b = make(options: SupportOptions(analytics: a))
        live(b)
        server.forced["/support/v1/erase"] = 503
        b.deleteMyData { done = $0 }
        settle()
        XCTAssertEqual(done, .pending, "a 5xx waits")
        server.forced["/support/v1/erase"] = 401
        b.foreground()
        settle()
        XCTAssertNil(store.get(StorageKey.supportErase), "any other answer drops the token")
        b.stop()
    }
}
