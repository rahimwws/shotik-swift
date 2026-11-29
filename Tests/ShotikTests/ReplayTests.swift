// PROTOCOL.md 9.25 to 9.29: touch classes and gestures, settled scrolls with the pager page, replay diffs that rebuild the
// picture through a port of wire.ts applyChunk(), replay uploads (sampled, ring released by a signal, 403), signals, the
// 1 MB ring and crash persistence, Wi-Fi only and consent, and perf on close. Then forget(), and on UIKit the replay
// privacy gate and the mask flag.

import CoreGraphics
import XCTest
@testable import ShotikAnalytics
@testable import ShotikCore
#if canImport(UIKit) && !os(watchOS)
import SwiftUI
import UIKit
#endif

// The picture after applying chunks in order (PROTOCOL.md 4.7), a port of sdk/react-native/src/analytics/wire.ts
// applyChunk(): nodes as their wire arrays, scroll offsets by container key.
struct ReplayPicture {
    var screen: String
    var w: Int
    var h: Int
    var nodes: [JSON]
    var scroll: [String: [Int]]
}

func applyChunk(_ prev: ReplayPicture?, _ c: JSON) -> ReplayPicture? {
    var pic: ReplayPicture
    if let k = c["keyframe"] {
        pic = ReplayPicture(screen: k["screen"]?.string ?? "", w: k["w"]?.int ?? 0, h: k["h"]?.int ?? 0, nodes: k["nodes"]?.array ?? [], scroll: [:])
    } else if let prev {
        pic = prev
    } else {
        return nil
    }
    let keyOf = { (n: JSON) in n.array?.first?.string ?? "" }
    if let d = c["diff"] {
        let runs = d["add"]?.array ?? []
        var gone = Set((d["rm"]?.array ?? []).compactMap(\.string))
        for r in runs { for n in r["nodes"]?.array ?? [] { gone.insert(keyOf(n)) } }
        var nodes = pic.nodes.filter { !gone.contains(keyOf($0)) }
        for r in runs {
            let i = r["after"]?.string.map { a in (nodes.firstIndex { keyOf($0) == a } ?? -1) + 1 } ?? 0
            nodes.insert(contentsOf: r["nodes"]?.array ?? [], at: i)
        }
        var mv: [String: (JSON, JSON)] = [:]
        for m in d["mv"]?.array ?? [] {
            if let a = m.array, a.count == 3, let k = a[0].string { mv[k] = (a[1], a[2]) }
        }
        if !mv.isEmpty {
            nodes = nodes.map { n in
                guard var a = n.array, let p = mv[keyOf(n)] else { return n }
                a[2] = p.0
                a[3] = p.1
                return .array(a)
            }
        }
        pic.nodes = nodes
    }
    for s in c["scroll"]?.array ?? [] {
        if let node = s["node"]?.string { pic.scroll[node] = [s["x"]?.int ?? 0, s["y"]?.int ?? 0] }
    }
    return pic
}

func play(_ chunks: [JSON]) -> ReplayPicture? { chunks.reduce(nil) { applyChunk($0, $1) } }

final class Flag: @unchecked Sendable {
    var on = false
}

final class ReplayTests: XCTestCase {
    var clock = ManualScheduler()

    func key(_ kind: String, _ path: String) -> String { String(fnv1a(kind + path), radix: 36) }

    // A feed like ReplayWalker sees it: a header, a scroll view of rows in its content space (row background, avatar, two
    // text bars, a like button) at offset off, rows kept within the window grown by half a window, and a tab bar.
    func feed(_ seed: Int, _ off: Int, liked: Set<Int> = [], rows: Int = 40, screen: String = "feed") -> ReplayWalk {
        var nodes: [KeyedNode] = []
        func n(_ kind: String, _ path: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ fill: String? = nil, _ radius: Double? = nil, _ inKey: String? = nil) {
            nodes.append(KeyedNode(key: key(kind, path), kind: kind, x: x, y: y, w: w, h: h, fill: fill, radius: radius, inKey: inKey))
        }
        n("v", "0.0", 0, 0, 400, 100, "#FAFAFA")
        let list = key("s", "0.1")
        n("s", "0.1", 0, 100, 400, 620)
        for i in 0..<rows {
            let y = i * 88
            guard 100 - off + y + 88 > -400, 100 - off + y < 1200 else { continue }
            let p = "0.1.r" + String(i)
            n("v", p, 0, y, 400, 88, "#FFFFFF", nil, list)
            n("i", p + ".0", 16, y + 12, 64, 64, nil, 12, list)
            n("t", p + ".1", 96, y + 14, 160 + (i * 37 + seed) % 80, 17, "#111111", nil, list)
            n("t", p + ".2", 96, y + 38, 120 + (i * 53 + seed) % 100, 17, "#6B6B73", nil, list)
            n("b", p + ".3", 320, y + 26, 64, 36, liked.contains(i) ? "#E5484D" : "#F2F2F4", 18, list)
        }
        n("v", "0.2", 0, 720, 400, 80, "#FFFFFF")
        return ReplayWalk(screen: screen, w: 400, h: 800, nodes: nodes, scroll: [ReplayScroll(node: list, y: off)])
    }

    func client(snapshots: Double = 0, consent: ShotikConsent? = nil, replay: Bool = true, wifiOnly: Bool = false, wifi: Flag = Flag(),
                storage: MemoryStorage = MemoryStorage(), net: FakeTransport = FakeTransport()) -> Analytics
    {
        Analytics(appKey: "spk_test", serverUrl: "http://127.0.0.1:4590", consent: consent, snapshots: snapshots, replay: replay, wifiOnly: wifiOnly, storage: storage,
                  transport: net, scheduler: clock, identity: ShotikIdentity(), random: { 0.5 }, device: { DeviceContext(platform: "ios") }, wifi: { wifi.on })
    }

    func uploads(_ net: FakeTransport) -> [JSON] {
        net.requests.filter { $0.url.path == "/analytics/v1/replay" }.compactMap(\.json)
    }

    func send(_ a: Analytics, _ net: FakeTransport) -> [JSON] {
        let before = uploads(net).count
        a.flush()
        net.drain()
        return Array(uploads(net).dropFirst(before))
    }

    func testTouchClassesAndGestureEventsConformance25() {
        XCTAssertEqual(TouchRule.classify(dx: 0, dy: 0, ms: 700, shape: TouchShape(), scrolls: false), .long, "a still 700 ms press is a long press, not a tap")
        XCTAssertEqual(TouchRule.classify(dx: 2, dy: 1, ms: 120, shape: TouchShape(), scrolls: false), .tap)
        XCTAssertEqual(TouchRule.classify(dx: -80, dy: 4, ms: 150, shape: TouchShape(), scrolls: false), .swipe)
        XCTAssertEqual(TouchRule.direction(dx: -80, dy: 4), .left)
        XCTAssertEqual(TouchRule.classify(dx: 0, dy: -100, ms: 600, shape: TouchShape(), scrolls: false), .pan)
        XCTAssertEqual(TouchRule.direction(dx: 0, dy: -100), .up)
        XCTAssertEqual(TouchRule.classify(dx: 0, dy: -200, ms: 300, shape: TouchShape(), scrolls: true), .scroll, "a vertical drag in a vertical scroll view")
        var pinch = TouchShape()
        pinch.n = 2
        pinch.pinch(CGPoint(x: 100, y: 300), CGPoint(x: 200, y: 300))
        pinch.pinch(CGPoint(x: 75, y: 310), CGPoint(x: 225, y: 310))
        XCTAssertEqual(TouchRule.classify(dx: -25, dy: 10, ms: 320, shape: pinch, scrolls: false), .pinch)
        XCTAssertEqual(pinch.scale, 1.5)
        var cancel = TouchShape()
        cancel.cancel = true
        cancel.far = 5
        XCTAssertEqual(TouchRule.classify(dx: 0, dy: 5, ms: 100, shape: cancel, scrolls: true), .scroll, "a cancel by the scroll view still counts")
        cancel.far = 0
        XCTAssertEqual(TouchRule.classify(dx: 0, dy: 0, ms: 200, shape: cancel, scrolls: false), TouchClass.none)
        XCTAssertEqual(TouchRule.classify(dx: 0, dy: 0, ms: 700, shape: cancel, scrolls: false), .long)
        let a = client(consent: .pending)
        a.screenView("home")
        a.gesture(Gesture(kind: .pinch, dir: .pinchOut, dx: 1.4, dy: -2.6, ms: 320.4, el: "Map", id: "map", sc: 1.5049, ts: 1_800_000_000_100))
        a.gesture(Gesture(kind: .long, dx: 0, dy: 0, ms: 700, el: "Button", ts: 1_800_000_001_000))
        let g = a.queue.filter { $0.type == .gesture }
        XCTAssertEqual(g[0].props?.keys, ["k", "dir", "dx", "dy", "ms", "el", "id", "sc"])
        XCTAssertEqual(g[0].props, ["k": "pinch", "dir": "out", "dx": 1, "dy": -3, "ms": 320, "el": "Map", "id": "map", "sc": 1.5])
        XCTAssertEqual(g[0].ts, 1_800_000_000_100)
        XCTAssertEqual(g[1].props, ["k": "long", "dx": 0, "dy": 0, "ms": 700, "el": "Button"])
        XCTAssertEqual(EventType.gesture.code, 17)
    }

    func testSettledScrollWithThePagerPageOnceConformance26() {
        let a = client(consent: .pending)
        a.screenView("home")
        XCTAssertTrue(a.scrolled(el: "ScrollView#plans", id: "plans", off: 800.2, len: 1200, vis: 400, hz: true, page: 400, ts: 1_800_000_000_200, screen: "home"))
        XCTAssertFalse(a.scrolled(el: "ScrollView#plans", id: "plans", off: 800.4, len: 1200, vis: 400, hz: true, page: 400, ts: 1_800_000_000_900, screen: "home"),
                       "the same offset again sends nothing")
        XCTAssertFalse(a.scrolled(el: "TableView", id: "h1", off: 0, len: 3000, vis: 700, hz: false, ts: 1_800_000_001_000, screen: "home"), "0 at first")
        XCTAssertFalse(a.scrolled(el: "TableView", id: "h1", off: 300, len: 3000, vis: 700, hz: false, ts: 1_800_000_001_000, screen: "paywall"),
                       "nothing once the screen changed")
        XCTAssertTrue(a.scrolled(el: "TableView", id: "h1", off: 300, len: 3000, vis: 700, hz: false, ts: 1_800_000_001_000, screen: "home"))
        let s = a.queue.filter { $0.type == .scroll }
        XCTAssertEqual(s.map(\.props), [["el": "ScrollView#plans", "id": "plans", "off": 800, "len": 1200, "vis": 400, "hz": 1, "pg": 2],
                                         ["el": "TableView", "id": "h1", "off": 300, "len": 3000, "vis": 700]])
        XCTAssertEqual(s[0].props?.keys, ["el", "id", "off", "len", "vis", "hz", "pg"])
        XCTAssertEqual(s[0].ts, 1_800_000_000_200)
        XCTAssertEqual(EventType.scroll.code, 7)
    }

    func testReplayDiffRebuildsThePictureConformance27() {
        let R = Replay()
        let t = 1_000_000
        let one = feed(2, 0)
        let k = R.frame(sess: "s_1", sampled: true, one, t: t)!
        XCTAssertNotNil(k["keyframe"])
        XCTAssertNil(k["diff"])
        XCTAssertNil(R.frame(sess: "s_1", sampled: true, feed(2, 0), t: t + 1000), "an unchanged walk builds nothing")
        var two = feed(2, 176, liked: [3])
        let tabs = two.nodes.firstIndex { $0.kind == "v" && $0.y == 720 }!
        let tabKey = two.nodes[tabs].key
        two.nodes[tabs] = KeyedNode(key: tabKey, kind: "v", x: 0, y: 716, w: 400, h: 80, fill: "#FFFFFF")
        let gone = two.nodes.firstIndex { $0.kind == "i" && $0.y == 88 + 12 }!
        let goneKey = two.nodes[gone].key
        two.nodes.remove(at: gone)
        let d = R.frame(sess: "s_1", sampled: true, two, t: t + 2000)!
        XCTAssertNotNil(d["diff"])
        XCTAssertNil(d["keyframe"])
        XCTAssertEqual(d["seq"], 2)
        XCTAssertEqual(d["diff"]?["rm"], [.string(goneKey)])
        XCTAssertEqual(d["diff"]?["mv"], [[.string(tabKey), 0, 716]])
        let runs = (d["diff"]?["add"]?.array ?? []).flatMap { $0["nodes"]?.array ?? [] }
        let kept = runs.filter { ($0.array?[3].int ?? 0) < 13 * 88 }
        XCTAssertEqual(kept.map { [$0.array![1], $0.array![6]] }, [["b", "#E5484D"]],
                       "of the rows already there only the recolored like button is sent: scrolled rows keep their content coordinates")
        XCTAssertEqual(runs.count - kept.count, 10, "plus the two rows the scroll revealed")
        XCTAssertEqual(d["scroll"], [["node": .string(key("s", "0.1")), "y": 176]])
        let decoded = [k, d].map { JSON.parse($0.serialized())! }
        let pic = play(decoded)!
        XCTAssertEqual(pic.nodes, two.nodes.map(\.json), "applying the diff gives the second walk, in draw order")
        XCTAssertEqual(pic.scroll, [key("s", "0.1"): [0, 176]])
        XCTAssertNotNil(R.frame(sess: "s_1", sampled: true, feed(2, 0, rows: 3, screen: "signup"), t: t + 3000)?["keyframe"], "a new screen is a keyframe")
        XCTAssertNotNil(R.frame(sess: "s_1", sampled: true, feed(7, 0, liked: Set(0..<40), screen: "signup"), t: t + 4000)?["keyframe"],
                        "a diff adding more than 60% of the nodes is a keyframe")
        let s2 = R.frame(sess: "s_2", sampled: true, feed(7, 0, screen: "signup"), t: t + 5000)!
        XCTAssertEqual(s2["seq"], 1)
        XCTAssertNotNil(s2["keyframe"], "a new session starts a new picture at seq 1")
    }

    func testNewNodesAreInsertedAfterTheirPredecessorSoDrawOrderHolds() {
        let R = Replay()
        let a = feed(1, 0, rows: 3)
        var b = a
        b.nodes.insert(KeyedNode(key: "sheet", kind: "v", x: 0, y: 400, w: 400, h: 400, fill: "#000000"), at: b.nodes.count)
        b.nodes.insert(KeyedNode(key: "badge", kind: "v", x: 10, y: 10, w: 8, h: 8, fill: "#FF0000"), at: 1)
        let k = R.frame(sess: "s", sampled: true, a, t: 1)!
        let d = R.frame(sess: "s", sampled: true, b, t: 1001)!
        XCTAssertEqual(play([k, d])?.nodes, b.nodes.map(\.json))
        let c = R.frame(sess: "s", sampled: true, a, t: 2001)!
        XCTAssertEqual(play([k, d, c])?.nodes, a.nodes.map(\.json))
    }

    func testKeyedNodeTrimsAbsentTailAndKeepsInnerNulls() {
        XCTAssertEqual(KeyedNode(key: "k3x9a", kind: "t", x: 16, y: 120, w: 180, h: 17).json.serialized(), #"["k3x9a","t",16,120,180,17]"#)
        XCTAssertEqual(KeyedNode(key: "q0b", kind: "v", x: 0, y: 0, w: 402, h: 64, fill: "#FFFFFF").json.serialized(), ##"["q0b","v",0,0,402,64,"#FFFFFF"]"##)
        XCTAssertEqual(KeyedNode(key: "7fz2", kind: "b", x: 16, y: 900, w: 370, h: 52, radius: 12, inKey: "m1p0").json.serialized(),
                       #"["7fz2","b",16,900,370,52,null,12,"m1p0"]"#)
    }

    func testReplayUploadSampledUnsampledAnd403Conformance28() {
        let net = FakeTransport()
        let s = client(snapshots: 1, net: net)
        s.screenView("feed")
        XCTAssertTrue(s.replayFrame(feed(1, 0)))
        clock.advance(1000)
        s.replayFrame(feed(1, 300))
        let up = send(s, net)
        XCTAssertEqual(up.map { $0["why"] }, ["sample"])
        XCTAssertEqual(up[0]["chunks"]?.array?.map { $0["seq"] }, [1, 2])
        XCTAssertEqual(up[0]["v"], 1)
        XCTAssertEqual(up[0]["a"]?.string, s.ids.anonymousId)
        XCTAssertEqual(up[0]["chunks"]?.array?.first?["sess"]?.string, s.ids.sessionId)

        let unet = FakeTransport()
        let u = client(net: unet)
        u.screenView("feed")
        for i in 0..<90 {
            u.replayFrame(feed(1, i * 40))
            clock.advance(1000)
        }
        XCTAssertEqual(send(u, unet).count, 0, "calm: nothing leaves")
        for _ in 0..<3 {
            u.tap(Tap(el: "Row", id: "row", x: 100, y: 300, nx: 250, ny: 375))
            clock.advance(150)
        }
        clock.advance(1600)
        let rel = send(u, unet)
        XCTAssertEqual(Set(rel.compactMap { $0["why"]?.string }), ["rage"], "a rage burst first releases on its unresponsive taps, then relabels")
        let ch = rel.flatMap { $0["chunks"]?.array ?? [] }
        XCTAssertNotNil(ch.first?["keyframe"], "the released ring starts at a keyframe")
        let age = clock.now() - (ch.first?["t"]?.int ?? 0)
        XCTAssertTrue(age >= 30_000 && age <= 50_000, "the last 30 s from the keyframe before them (re-keyed every 15 s): \(age)")
        let seqs = ch.compactMap { $0["seq"]?.int }
        XCTAssertEqual(seqs, Array(seqs[0]..<(seqs[0] + seqs.count)), "consecutive from the keyframe")
        XCTAssertEqual(play(ch)?.nodes, feed(1, 89 * 40).nodes.map(\.json), "the released chunks rebuild the last picture")
        u.replayFrame(feed(1, 5000))
        clock.advance(1000)
        XCTAssertEqual(send(u, unet).count, 1, "chunks in the 5 s after a signal follow it")

        let qnet = FakeTransport()
        qnet.handler = { r in r.url.path == "/analytics/v1/replay" ? status(403) : ok(["accepted": 1, "duplicate": 0]) }
        let q = client(snapshots: 1, net: qnet)
        q.screenView("feed")
        q.replayFrame(feed(1, 0))
        _ = send(q, qnet)
        XCTAssertFalse(q.replayOn, "403: replay off until the next launch")
        XCTAssertFalse(q.replayFrame(feed(1, 300)))
        _ = send(q, qnet)
        XCTAssertEqual(uploads(qnet).count, 1)
    }

    func testReplay403OffOrQuotaDropsHeldChunksStopsReplayEventsStillGo() {
        for error in ["replay_off", "replay_quota"] {
            let net = FakeTransport()
            net.handler = { r in r.url.path == "/analytics/v1/replay" ? status(403, error) : ok(["accepted": 1, "duplicate": 0]) }
            let s = client(snapshots: 1, net: net)
            s.screenView("feed")
            s.replayFrame(feed(1, 0))
            clock.advance(1000)
            s.replayFrame(feed(1, 300))
            _ = send(s, net)
            XCTAssertEqual(uploads(net).count, 1, error)
            XCTAssertFalse(s.replayOn, error)
            XCTAssertFalse(s.replayFrame(feed(1, 600)), "no more replay this process")
            s.track("after")
            _ = send(s, net)
            XCTAssertEqual(uploads(net).count, 1, "never retried")
            XCTAssertGreaterThanOrEqual(net.requests.filter { $0.url.path == "/analytics/v1/events" }.count, 2, "events unaffected")
        }
    }

    func testReplay413IsDroppedLikeAny4xxNotHalved() {
        let net = FakeTransport()
        net.handler = { r in r.url.path == "/analytics/v1/replay" ? status(413) : ok(["accepted": 1, "duplicate": 0]) }
        let s = client(snapshots: 1, net: net)
        s.screenView("feed")
        s.replayFrame(feed(1, 0))
        clock.advance(1000)
        s.replayFrame(feed(1, 300))
        XCTAssertEqual(send(s, net).first?["chunks"]?.array?.count, 2)
        XCTAssertEqual(send(s, net).count, 0, "413: the chunks are dropped, not retried or split")
        XCTAssertTrue(s.replayOn, "unlike 403, replay stays on")
        XCTAssertEqual(s.batchSize, 300, "only events halve")
        XCTAssertEqual(s.backoff, 0)
    }

    func testSignalsReleaseTheRingRespondedTapsDoNotAndReplayOffCapturesNothing() {
        func why(_ act: (Analytics) -> Void) -> [String] {
            let net = FakeTransport()
            let c = client(net: net)
            c.screenView("feed")
            c.replayFrame(feed(1, 0))
            clock.advance(500)
            act(c)
            clock.advance(1600)
            return send(c, net).compactMap { $0["why"]?.string }
        }
        let tp = Tap(el: "Button", id: "b", x: 1, y: 1, nx: 1, ny: 1)
        XCTAssertEqual(why { $0.tap(Tap(el: "View", x: 1, y: 1, nx: 1, ny: 1, dead: true)) }, ["dead"])
        XCTAssertEqual(why { $0.tap(tp) }, ["unresponsive"])
        XCTAssertEqual(why { a in
            a.tap(tp)
            self.clock.advance(100)
            a.netStart()
            self.clock.advance(300)
            a.net(method: "GET", url: "https://api.x.io/v1/save", status: 500, ms: 300)
        }, ["errtap"])
        XCTAssertEqual(why { $0.error(name: "Error", message: "boom") }, ["error"])
        XCTAssertEqual(why { a in
            a.tap(tp)
            self.clock.advance(200)
            a.netStart()
        }, [])
        XCTAssertEqual(why { a in
            a.tap(tp)
            self.clock.advance(200)
            a.screenView("detail")
        }, [])
        XCTAssertEqual(why { $0.tap(Tap(el: "TextInput", x: 1, y: 1, nx: 1, ny: 1, input: true)) }, [])
        let off = client(snapshots: 1, replay: false)
        XCTAssertFalse(off.replayFrame(feed(1, 0)))
    }

    func testRingStaysUnder1MBFromAKeyframeAndACrashPersistsItForTheNextLaunch() {
        let R = Replay()
        var t = 0
        for i in 0..<400 {
            t += 50
            R.frame(sess: "s", sampled: false, feed(i, (i % 7) * 900, screen: "feed" + String(i % 2)), t: t)
        }
        XCTAssertLessThanOrEqual(R.ringBytes, MAX_REPLAY_BYTES)
        XCTAssertGreaterThan(R.ringBytes, MAX_REPLAY_BYTES / 2)
        R.signal(.rage, at: t)
        XCTAssertTrue(R.out.first?.key == true)

        let st = MemoryStorage()
        let c = client(storage: st)
        c.screenView("pay")
        c.replayFrame(feed(1, 0, rows: 3, screen: "pay"))
        clock.advance(1000)
        c.replayFrame(feed(1, 0, liked: [1], rows: 3, screen: "pay"))
        c.error(name: "NSException", message: "fatal", fatal: true)
        let saved = st.get(StorageKey.replay).flatMap(JSON.parse)
        XCTAssertEqual(saved?["why"], "crash")
        XCTAssertEqual(saved?["chunks"]?.array?.count, 2)
        c.stop()
        let net = FakeTransport()
        let next = client(storage: st, net: net)
        let up = send(next, net)
        XCTAssertEqual(up.map { [$0["why"], JSON.int($0["chunks"]?.array?.count ?? 0)] }, [["crash", 2]])
        XCTAssertNotNil(up.first?["chunks"]?.array?.first?["keyframe"])
        XCTAssertNil(st.get(StorageKey.replay))
    }

    func testWifiOnlyHoldsUploadsAndConsentPendingHoldsDeniedDrops() {
        let net = FakeTransport()
        let wifi = Flag()
        let a = client(snapshots: 1, wifiOnly: true, wifi: wifi, net: net)
        a.screenView("feed")
        a.replayFrame(feed(1, 0))
        XCTAssertEqual(send(a, net).count, 0, "held off Wi-Fi")
        wifi.on = true
        XCTAssertEqual(send(a, net).count, 1)

        let pnet = FakeTransport()
        let p = client(snapshots: 1, consent: .pending, net: pnet)
        p.screenView("feed")
        XCTAssertTrue(p.replayFrame(feed(1, 0)))
        XCTAssertEqual(send(p, pnet).count, 0, "pending holds")
        p.setConsent(.granted)
        pnet.drain()
        XCTAssertEqual(uploads(pnet).count, 1)
        p.setConsent(.denied)
        XCTAssertFalse(p.replayFrame(feed(1, 300)), "denied stops capture")
        XCTAssertFalse(p.replayOn)
    }

    func testPerfOnCloseConformance29() {
        let a = client(consent: .pending)
        a.screenView("home")
        a.measure(.tap, 0.02)
        a.measure(.tap, 0.05)
        a.measure(.walk, 0.9)
        clock.advance(1000)
        a.background()
        XCTAssertEqual(a.queue.last { $0.type == .close }?.props, ["perf": ["tap": 0.05, "walk": 0.9, "rb": 0, "eb": 0]])

        let net = FakeTransport()
        let b = client(snapshots: 1, net: net)
        b.screenView("feed")
        b.replayFrame(feed(1, 0))
        b.flush()
        net.drain()
        let eb = net.requests.filter { $0.url.path == "/analytics/v1/events" }.reduce(0) { $0 + ($1.body?.count ?? 0) }
        let rb = net.requests.filter { $0.url.path == "/analytics/v1/replay" }.reduce(0) { $0 + ($1.body?.count ?? 0) }
        XCTAssertGreaterThan(rb, 0)
        b.background()
        let perf = b.queue.last { $0.type == .close }?.props?["perf"]
        XCTAssertEqual(perf?["eb"]?.int, eb, "bytes sent before this close; its own flush counts in the next one")
        XCTAssertEqual(perf?["rb"]?.int, rb)
    }

    func testForgetDropsTheDeviceDataDeletesTheInstallAndStartsANewOne() {
        let net = FakeTransport()
        let reach = Flag()
        net.handler = { r in
            r.url.path == "/analytics/v1/forget" && !reach.on ? .failure(URLError(.notConnectedToInternet)) : ok(["accepted": 1, "duplicate": 0])
        }
        let st = MemoryStorage()
        let a = client(snapshots: 1, storage: st, net: net)
        a.screenView("feed")
        a.replayFrame(feed(1, 0))
        st.set(StorageKey.replay, #"{"why":"crash","chunks":[]}"#)
        let old = a.ids.anonymousId
        var results: [Bool] = []
        a.forget { results.append($0) }
        XCTAssertTrue(a.queue.isEmpty, "the queue is dropped before the server answers")
        XCTAssertNil(st.get(StorageKey.replay), "and the crash-saved ring")
        net.drain()
        XCTAssertEqual(results, [false], "offline")
        XCTAssertEqual(a.ids.anonymousId, old, "the id is kept for the retry")
        reach.on = true
        a.forget { results.append($0) }
        net.drain()
        XCTAssertEqual(results, [false, true])
        let asks = net.requests.filter { $0.url.path == "/analytics/v1/forget" }
        XCTAssertEqual(asks.map { $0.json?["anonymousId"]?.string }, [old, old])
        XCTAssertEqual(asks.first?.headers["x-shotik-key"], "spk_test")
        XCTAssertNotEqual(a.ids.anonymousId, old, "a new anonymous install")
        a.flush()
        net.drain()
        let rest = net.requests.filter { $0.url.path != "/analytics/v1/forget" }
        XCTAssertFalse(rest.isEmpty, "the new install's session goes out")
        for r in rest {
            XCTAssertFalse(String(decoding: r.body ?? Data(), as: UTF8.self).contains(old), "nothing recorded before forget is sent afterwards")
            XCTAssertNotEqual(r.url.path, "/analytics/v1/replay")
            XCTAssertNotEqual(r.url.path, "/analytics/v1/snapshots")
        }

        let dnet = FakeTransport()
        let d = client(consent: .denied, net: dnet)
        var answered: Bool?
        d.forget { answered = $0 }
        dnet.drain()
        XCTAssertEqual(answered, true, "consent doesn't gate it")
        XCTAssertEqual(dnet.requests.map(\.url.path), ["/analytics/v1/forget"])
    }
}

#if canImport(UIKit) && !os(watchOS)
// The replay privacy release gate (PROTOCOL.md 6), a port of the RN test "replay privacy: a TextInput value never appears
// in a replay frame or upload", and the mask flag on any view. They need UIKit, so they run on an iOS destination, not
// under macOS swift test.
extension ReplayTests {
    // A sign-up screen with v typed into every text slot: a text field, a text view, a secure field, a field inside a
    // shotikMasked view, a field under a marker like the one .shotikMask() overlays, and a label (two with more).
    @MainActor
    func signup(_ v: String, more: Bool = false) -> UIWindow {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        w.isHidden = false
        func field(_ y: CGFloat, secure: Bool = false) -> UITextField {
            let f = UITextField(frame: CGRect(x: 16, y: y, width: 368, height: 48))
            f.text = v
            f.placeholder = v
            f.accessibilityLabel = v
            f.accessibilityValue = v
            f.isSecureTextEntry = secure
            f.backgroundColor = UIColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 1)
            f.layer.cornerRadius = 10
            return f
        }
        func label(_ y: CGFloat) -> UILabel {
            let l = UILabel(frame: CGRect(x: 16, y: y, width: 300, height: 17))
            l.text = v
            l.accessibilityLabel = v
            l.textColor = .black
            return l
        }
        w.addSubview(field(100))
        let tv = UITextView(frame: CGRect(x: 16, y: 160, width: 368, height: 96))
        tv.text = v
        w.addSubview(tv)
        w.addSubview(field(270, secure: true))
        let masked = UIView(frame: CGRect(x: 0, y: 330, width: 400, height: 60))
        masked.shotikMasked = true
        masked.addSubview(field(6))
        w.addSubview(masked)
        let overlaid = UIView(frame: CGRect(x: 0, y: 400, width: 400, height: 60))
        overlaid.addSubview(field(6))
        let marker = UIView(frame: overlaid.bounds)
        marker.isUserInteractionEnabled = false
        marker.shotikMasked = true
        overlaid.addSubview(marker)
        w.addSubview(overlaid)
        w.addSubview(label(480))
        if more { w.addSubview(label(520)) }
        return w
    }

    @MainActor
    func testReplayPrivacyATextFieldTextViewOrSwiftUITextFieldValueNeverAppearsInAFrameOrUpload() {
        let leaks = { (s: String) in s.range(of: "anna|petrova|mail\\.ru|hunter|qwerty|\\+7 916", options: [.regularExpression, .caseInsensitive]) != nil }
        func frame(_ w: UIWindow) -> ReplayWalk {
            let r = ReplayWalker.walk(w)
            return ReplayWalk(screen: "signup", w: 400, h: 800, nodes: r.nodes, scroll: r.scroll)
        }
        let net = FakeTransport()
        let a = client(snapshots: 1, net: net)
        a.screenView("signup")
        XCTAssertTrue(a.replayFrame(frame(signup("anna.petrova@mail.ru"))))
        clock.advance(1000)
        XCTAssertTrue(a.replayFrame(frame(signup("anna.petrova@mail.ru hunter2 qwerty +7 916", more: true))))
        let up = send(a, net)
        let bodies = net.requests.filter { $0.url.path == "/analytics/v1/replay" }.map { String(decoding: $0.body ?? Data(), as: UTF8.self) }
        let chunks = up.flatMap { $0["chunks"]?.array ?? [] }
        XCTAssertFalse(bodies.isEmpty, "replay was sent")
        XCTAssertEqual(chunks.count, 2)
        XCTAssertNotNil(chunks.first?["keyframe"])
        XCTAssertNotNil(chunks.last?["diff"], "through a keyframe and a diff")
        for b in bodies { XCTAssertFalse(leaks(b), b) }
        let pic = play(chunks)
        XCTAssertEqual(pic?.nodes.compactMap { $0.array?[1].string }, ["n", "n", "m", "m", "m", "t", "t"],
                       "inputs are empty boxes, the secure field and both masked views one box, the text a bar")
        XCTAssertFalse(leaks(JSON.array(pic?.nodes ?? []).serialized()))

        let typed = "anna.petrova@mail.ru hunter2"
        let host = UIHostingController(rootView: VStack {
            TextField("", text: .constant(typed))
            SecureField("", text: .constant(typed))
            TextField("", text: .constant(typed)).shotikMask()
            Text(typed)
        })
        let sw = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        sw.rootViewController = host
        sw.isHidden = false
        host.view.layoutIfNeeded()
        let walked = ReplayWalker.walk(sw)
        let one = Replay().frame(sess: "s", sampled: true, ReplayWalk(screen: "signup", w: 400, h: 800, nodes: walked.nodes, scroll: walked.scroll), t: 1)
        XCTAssertFalse(leaks(one?.serialized() ?? ""), "SwiftUI TextField, SecureField and Text")
    }

    @MainActor
    func testMaskFlagOnAnyViewMasksItInReplayWireframesAndTaps() {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        w.isHidden = false
        let card = UIButton(type: .system)
        card.frame = CGRect(x: 16, y: 100, width: 368, height: 120)
        card.setTitle("Balance 12 400", for: .normal)
        card.addSubview(UIImageView(frame: CGRect(x: 8, y: 8, width: 40, height: 40)))
        card.shotikMasked = true
        w.addSubview(card)
        let open = UIView(frame: CGRect(x: 16, y: 300, width: 368, height: 60))
        open.backgroundColor = .white
        w.addSubview(open)
        let nodes = ReplayWalker.walk(w).nodes
        XCTAssertEqual(nodes.map(\.kind), ["m", "v"])
        XCTAssertEqual(nodes.first.map { [$0.x, $0.y, $0.w, $0.h] }, [16, 100, 368, 120])
        XCTAssertEqual(WireframeWalker.walk(w).map(\.kind), ["m", "v"])
        let hit = Element.identify(window: w, point: CGPoint(x: 100, y: 150), tag: nil)
        XCTAssertTrue(hit.masked)
        XCTAssertNil(hit.label)
        card.shotikMasked = false
        XCTAssertEqual(ReplayWalker.walk(w).nodes.first?.kind, "b", "unmasked it is a button again")
    }
}
#endif
