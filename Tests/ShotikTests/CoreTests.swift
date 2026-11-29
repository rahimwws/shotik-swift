// configure() on the calling thread, measured; module discovery; image downscaling; storage keys.

import XCTest
@testable import ShotikAnalytics
@testable import ShotikCore
@testable import ShotikSupport

final class CoreTests: XCTestCase {
    func testConfigureIsCheapOnTheCallingThreadAndStartsLinkedModules() {
        let fake = FakeTransport()
        fake.handler = { _ in status(503) }
        Shotik.storage = MemoryStorage()
        Shotik.transport = fake
        Shotik.sockets = FakeSockets()
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        var ms: [Double] = []
        for i in 0..<20 {
            let t0 = mach_absolute_time()
            Shotik.configure(appKey: "spk_\(i)", serverUrl: "http://127.0.0.1:1/")
            let t1 = mach_absolute_time()
            ms.append(Double(t1 - t0) * Double(info.numer) / Double(info.denom) / 1e6)
        }
        let sorted = ms.sorted()
        let p95 = sorted[Int(Double(sorted.count) * 0.95) - 1]
        print(String(format: "[perf] configure on caller: first %.4f ms, median %.4f ms, p95 %.4f ms, max %.4f ms (20 calls)", ms[0], sorted[10], p95, sorted.last!))
        XCTAssertLessThan(p95, 5)
        XCTAssertEqual(Shotik.config?.serverUrl, "http://127.0.0.1:1")
        Shotik.queue.sync {}
        Shotik.queue.sync {
            XCTAssertEqual(AnalyticsHub.shared.client?.appKey, "spk_19", "ShotikAnalyticsModule found by class name")
            XCTAssertEqual(SupportHub.shared.client?.appKey, "spk_19", "ShotikSupportModule found by class name")
        }
    }

    func testCallsBeforeConfigureAreHeldAndReplayedInOrder() {
        Shotik.storage = MemoryStorage()
        Shotik.transport = FakeTransport()
        Shotik.sockets = FakeSockets()
        Shotik.queue.sync {
            AnalyticsHub.shared.client?.stop()
            AnalyticsHub.shared.client = nil
        }
        ShotikAnalytics.track("early_1")
        ShotikAnalytics.track("early_2")
        Shotik.configure(appKey: "spk_held", serverUrl: "http://127.0.0.1:1")
        Shotik.queue.sync {}
        Shotik.queue.sync {
            let names = AnalyticsHub.shared.client?.queue.filter { $0.type == .custom }.map(\.name)
            XCTAssertEqual(names, ["early_1", "early_2"])
        }
    }

    func testImagesAreDownscaledTo2048JPEG() throws {
        let w = 3000, h = 1000
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0.4, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let png = NSMutableData()
        let dst = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        let a = try XCTUnwrap(ShotikImage.attachment(from: png as Data))
        XCTAssertEqual(a.width, 2048)
        XCTAssertEqual(a.height, 683)
        XCTAssertEqual(a.type, "image/jpeg")
        let data = try Data(contentsOf: URL(string: a.uri)!)
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8])
        let small = try XCTUnwrap(ShotikImage.jpeg(png as Data, maxPixel: 100))
        XCTAssertEqual(small.width, 100)
    }

    func testStorageKeysMatchTheProtocol() {
        XCTAssertEqual([StorageKey.anon, StorageKey.session, StorageKey.supportQueue, StorageKey.read, StorageKey.push, StorageKey.analyticsState,
                        StorageKey.analyticsQueue, StorageKey.consent],
                       ["shotik.support.anon", "shotik.support.session", "shotik.support.queue", "shotik.support.read", "shotik.support.push",
                        "shotik.analytics.state", "shotik.analytics.queue", "shotik.analytics.consent"])
        XCTAssertEqual(StorageKey.secure, ["shotik.support.session"])
    }

    func testOneAnonymousIdSharedBySupportAndAnalytics() {
        let store = MemoryStorage()
        let identity = ShotikIdentity()
        let s = SupportClient(appKey: "k", serverUrl: "http://x", storage: store, transport: FakeTransport(), sockets: FakeSockets(), scheduler: ManualScheduler(),
                              identity: identity)
        s.identify()
        let a = Analytics(appKey: "k", serverUrl: "http://x", consent: .pending, storage: store, transport: FakeTransport(), scheduler: ManualScheduler(),
                          identity: identity)
        XCTAssertEqual(s.anonymousId, a.ids.anonymousId)
        a.reset()
        s.reset()
        XCTAssertEqual(s.anonymousId, a.ids.anonymousId, "one reset, one new id, whichever module resets first")
        XCTAssertTrue(a.ids.anonymousId.hasPrefix("anon_"))
    }

    func testPushTokenHexAndDeepLink() {
        XCTAssertTrue(ShotikSupport.handle(url: URL(string: "shotiksample://support")!))
        XCTAssertFalse(ShotikSupport.handle(url: URL(string: "shotiksample://paywall")!))
        XCTAssertEqual(encodeURIComponent("a b&c=d/é"), "a%20b%26c%3Dd%2F%C3%A9")
    }
}
