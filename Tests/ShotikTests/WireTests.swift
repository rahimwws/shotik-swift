// PROTOCOL.md 9.1 and 9.2: the packed batch example, byte for byte, and the round trip.

import XCTest
@testable import ShotikAnalytics
@testable import ShotikCore

final class WireTests: XCTestCase {
    static let expected = """
    {"v":1,"a":"anon_m3k2…","u":null,"f":1764280000000,"c":{"platform":"ios","os":"26.1","model":"iPhone18,1","app":"1.4.2","build":"87","locale":"en-US","tz":"Asia/Kuala_Lumpur","w":402,"h":874},
     "t0":1764281000000,"d":["Onboarding","s_m3k2…","Paywall","PlanCard>Button#annual","Start trial"],
     "e":[[0,3,4,1,2,2,{"from":0}],[1800,5,5,1,2,-1,{"el":3,"x":201,"y":610,"nx":500,"ny":698,"label":4}],[240,5,6,1,2,-1,{"el":3,"x":203,"y":612,"nx":505,"ny":700,"label":4}]]}
    """

    static func example() -> Batch {
        let t0 = 1_764_281_000_000
        let s = "s_m3k2…"
        return Batch(
            anonymousId: "anon_m3k2…", userId: nil, firstSeen: 1_764_280_000_000,
            device: DeviceContext(platform: "ios", os: "26.1", model: "iPhone18,1", app: "1.4.2", build: "87", locale: "en-US", tz: "Asia/Kuala_Lumpur", w: 402, h: 874),
            events: [
                WireEvent(seq: 4, ts: t0, type: .screen, sessionId: s, screen: "Paywall", name: "Paywall", props: ["from": "Onboarding"]),
                WireEvent(seq: 5, ts: t0 + 1800, type: .tap, sessionId: s, screen: "Paywall",
                          props: ["el": "PlanCard>Button#annual", "x": 201, "y": 610, "nx": 500, "ny": 698, "label": "Start trial"]),
                WireEvent(seq: 6, ts: t0 + 2040, type: .tap, sessionId: s, screen: "Paywall",
                          props: ["el": "PlanCard>Button#annual", "x": 203, "y": 612, "nx": 505, "ny": 700, "label": "Start trial"]),
            ])
    }

    func testPackMatchesProtocolExampleByteForByte() {
        let packed = pack(Self.example())
        let compact = Self.expected.replacingOccurrences(of: "\n ", with: "").replacingOccurrences(of: "\n", with: "")
        XCTAssertEqual(packed.serialized(), compact)
        XCTAssertEqual(canonical(packed), canonical(JSON.parse(compact)!))
    }

    func testPackedTapFromAnalyticsMatchesExample() {
        let store = MemoryStorage()
        let clock = ManualScheduler(now: 1_764_281_000_000)
        let a = Analytics(appKey: "spk_t", serverUrl: "http://x", consent: .pending, storage: store, transport: FakeTransport(), scheduler: clock,
                          identity: ShotikIdentity(), random: { 0.9 }, device: { nil })
        a.screenView("Paywall")
        a.tap(Tap(el: "PlanCard>Button#annual", label: "Start trial", x: 201.4, y: 610, nx: 500, ny: 698))
        a.stop()
        let tap = a.queue.last!
        XCTAssertEqual(JSON.object(tap.props!).serialized(), ##"{"el":"PlanCard>Button#annual","x":201,"y":610,"nx":500,"ny":698,"label":"Start trial"}"##)
    }

    func testUnpackOfPackIsIdentity() {
        let b = Self.example()
        XCTAssertEqual(unpack(pack(b)), b)
        var c = b
        c.userId = "u_1"
        c.events.append(WireEvent(seq: 7, ts: 1_764_281_005_000, type: .leave, sessionId: "s_m3k2…", screen: "Paywall", name: "Paywall",
                                  props: ["dur": 5000, "depth": 0.5, "drag": 120, "stalls": 1, "maxStall": 450]))
        c.events.append(WireEvent(seq: 8, ts: 1_764_281_005_001, type: .custom, sessionId: "s_m3k2…", name: "plan", props: nil))
        XCTAssertEqual(unpack(JSON.parse(pack(c).serialized())!), c)
    }

    func testTypeCodesAreAppendOnly() {
        XCTAssertEqual(EventType.allCases.map(\.rawValue),
                       ["session", "open", "close", "screen", "leave", "tap", "rage", "scroll", "error", "slow", "purchase", "custom", "identify", "snapshot", "net", "field", "state", "gesture"])
    }

    func testWireNodeTrimsAbsentTail() {
        XCTAssertEqual(WireNode("v", 0, 0, 10, 10).json.serialized(), #"["v",0,0,10,10]"#)
        XCTAssertEqual(WireNode("b", 1, 2, 3, 4, fill: "#FFFFFF", radius: 12).json.serialized(), ##"["b",1,2,3,4,"#FFFFFF",12]"##)
        XCTAssertEqual(WireNode("i", 1, 2, 3, 4, radius: 6.5).json.serialized(), #"["i",1,2,3,4,null,6.5]"#)
    }
}

final class JSONTests: XCTestCase {
    func testRoundTripAndJSNumbers() {
        let text = #"{"a":[1,-2,0.5,1e+21,true,false,null,"x\"y\\z\n\u0001é😀"],"b":{"c":{}}}"#
        let j = JSON.parse(text)!
        XCTAssertEqual(j.serialized(), #"{"a":[1,-2,0.5,1e+21,true,false,null,"x\"y\\z\n\u0001é😀"],"b":{"c":{}}}"#)
        XCTAssertEqual(JSON.double(4.99).serialized(), "4.99")
        XCTAssertEqual(JSON.double(201.0).serialized(), "201")
        XCTAssertEqual(JSON.double(1.5e-7).serialized(), "1.5e-7")
        XCTAssertEqual(JSON.parse(#""\ud83d\ude00""#)?.string, "😀")
        XCTAssertNil(JSON.parse("{\"a\":}"))
        XCTAssertNil(JSON.parse("[1,2"))
    }

    func testObjectKeepsInsertionOrderAndIgnoresItForEquality() {
        var a = JSONObject()
        a["z"] = 1
        a["a"] = 2
        XCTAssertEqual(JSON.object(a).serialized(), #"{"z":1,"a":2}"#)
        XCTAssertEqual(a, ["a": 2, "z": 1])
        a["z"] = nil
        XCTAssertEqual(a.keys, ["a"])
    }
}
