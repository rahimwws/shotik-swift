// Against the real Shotik server (server/src/index.ts), when SHOTIK_LIVE_URL, SHOTIK_LIVE_KEY and SHOTIK_LIVE_TOKEN (a
// founder session, for typing) are set. Real URLSession HTTP and WebSocket, a private queue, memory storage.

import XCTest
@testable import ShotikCore
@testable import ShotikSupport

final class LiveTests: XCTestCase {
    let env = ProcessInfo.processInfo.environment
    let q = DispatchQueue(label: "shotik.live")

    func wait(_ what: String, _ seconds: Double = 8, _ cond: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !cond() {
            if Date() > end { return XCTFail("timeout waiting for " + what) }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    func testLiveServer() throws {
        guard let url = env["SHOTIK_LIVE_URL"], let key = env["SHOTIK_LIVE_KEY"], let founder = env["SHOTIK_LIVE_TOKEN"] else {
            throw XCTSkip("SHOTIK_LIVE_URL / SHOTIK_LIVE_KEY / SHOTIK_LIVE_TOKEN not set")
        }
        let store = MemoryStorage()
        let device: @Sendable () -> ShotikDevice? = {
            ShotikDevice(platform: "ios", osVersion: "26.1", model: "iPhone18,1", appVersion: "1.4.2", build: "87", locale: "ru-RU", timezone: "Asia/Kuala_Lumpur")
        }
        let c = SupportClient(appKey: key, serverUrl: url, storage: store, transport: URLSessionTransport(queue: q), sockets: URLSessionWebSockets(queue: q),
                              scheduler: QueueScheduler(queue: q), identity: ShotikIdentity(), device: device)
        func st() -> SupportState { q.sync { c.state } }
        q.sync { c.identify() }
        wait("live") { st().status == .live }
        XCTAssertTrue(st().userId?.hasPrefix("su_") == true)

        q.sync { c.open() }
        let local = q.sync { c.send("Hello from the Swift SDK live test") }!
        wait("delivered") { q.sync { c.pendingCount } == 0 && st().activeConversationId?.hasPrefix("sc_") == true }
        let conv = st().activeConversationId!
        let msgs = st().messages[conv] ?? []
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs.first?.localId, local.localId)
        XCTAssertTrue(msgs.first?.id.hasPrefix("sm_") == true)

        var typing = URLRequest(url: URL(string: url + "/v1/support/typing")!)
        typing.httpMethod = "POST"
        typing.setValue("Bearer " + founder, forHTTPHeaderField: "authorization")
        typing.httpBody = Data(#"{"conversationId":"\#(conv)","who":"ai"}"#.utf8)
        _ = try syncRequest(typing)
        wait("typing frame") { st().typing[conv] == .ai }

        let png = try tinyPNG()
        let att = try XCTUnwrap(ShotikImage.attachment(from: png))
        q.sync { _ = c.send("", conversationId: conv, attachments: [att]) }
        wait("photo delivered") { q.sync { c.pendingCount } == 0 && (st().messages[conv]?.count ?? 0) == 2 }
        let photo = st().messages[conv]!.last!
        let path = try XCTUnwrap(photo.images.first?.path)
        XCTAssertTrue(path.hasPrefix("/support/v1/attachments/sa_"))
        let (img, res) = try syncRequest(URLRequest(url: URL(string: q.sync { c.url(path) })!))
        XCTAssertEqual(res.statusCode, 200)
        XCTAssertEqual(res.value(forHTTPHeaderField: "content-type"), "image/jpeg")
        XCTAssertEqual(Array(img.prefix(2)), [0xFF, 0xD8])

        q.sync { c.setPushToken("live-test-token") }
        q.sync { c.handoff(conv) }
        wait("handoff") { st().conversations.first { $0.id == conv }?.status == "needs_human" && st().messages[conv]?.last?.author == "system" }
        XCTAssertEqual(st().messages[conv]?.last?.body, "Позвали человека", "handoff note in the user's language (ru-RU)")

        var read = false
        q.sync { c.markRead(conv) }
        wait("read") {
            read = st().unreadBy[conv] == nil
            return read
        }

        q.sync { c.disconnect() }
        XCTAssertEqual(st().status, .offline)
        q.sync { c.foreground() }
        wait("live again") { st().status == .live }

        store.set(StorageKey.session, #"{"userToken":"su_bad.sig","userId":"su_bad","externalId":null}"#)
        let d = SupportClient(appKey: key, serverUrl: url, storage: store, transport: URLSessionTransport(queue: q), sockets: URLSessionWebSockets(queue: q),
                              scheduler: QueueScheduler(queue: q), identity: ShotikIdentity(), device: device)
        q.sync { d.foreground() }
        wait("4003 then re-identify and live") { q.sync { d.state.status } == .live && q.sync { d.state.userId } == st().userId }

        let bad = SupportClient(appKey: "spk_nope", serverUrl: url, storage: MemoryStorage(), transport: URLSessionTransport(queue: q),
                                sockets: URLSessionWebSockets(queue: q), scheduler: QueueScheduler(queue: q), identity: ShotikIdentity(), device: device)
        q.sync { bad.identify() }
        wait("unknown key") { q.sync { bad.state.status } == .error }
        XCTAssertEqual(q.sync { bad.state.error }, "unknown app key")
        q.sync {
            c.stop()
            d.stop()
            bad.stop()
        }
    }

    func syncRequest(_ r: URLRequest) throws -> (Data, HTTPURLResponse) {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: (Data, HTTPURLResponse)?
        URLSession.shared.dataTask(with: r) { d, res, _ in
            if let d, let res = res as? HTTPURLResponse { out = (d, res) }
            sem.signal()
        }.resume()
        sem.wait()
        return try XCTUnwrap(out)
    }

    func tinyPNG() throws -> Data {
        let ctx = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 0.48, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dst)
        return out as Data
    }
}
