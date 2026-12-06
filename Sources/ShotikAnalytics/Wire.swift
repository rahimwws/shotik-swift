// Shotik analytics wire format, a port of sdk/react-native/src/analytics/wire.ts (PROTOCOL.md 4.3). A batch is
// dictionary-packed: every repeated string (session, screen, element, event name) is sent once per batch and referenced
// by index, timestamps are deltas.

import Foundation
import ShotikCore

public let WIRE_VERSION = 1

// Event types. Codes are the array position, so append only.
public enum EventType: String, CaseIterable, Sendable {
    case session, open, close, screen, leave, tap, rage, scroll, error, slow, purchase, custom, identify, snapshot, net, field, state, gesture

    public var code: Int { EventType.allCases.firstIndex(of: self)! }
    public init?(code: Int) {
        guard code >= 0 && code < EventType.allCases.count else { return nil }
        self = EventType.allCases[code]
    }
}

// Release context (additive, PROTOCOL.md 4.3): ota, ch and rt stay nil (iOS has no over-the-air update mechanism), sdk is
// "swift/" + SDK_VERSION, tzo the UTC offset in minutes (east positive, UTC+8 = 480), dev true in DEBUG builds.
public struct DeviceContext: Sendable, Equatable {
    public var platform, os, model, app, build, locale, tz: String?
    public var w, h: Int?
    public var ota, ch, rt, sdk: String?
    public var tzo: Int?
    public var dev = false

    public init(platform: String? = nil, os: String? = nil, model: String? = nil, app: String? = nil, build: String? = nil, locale: String? = nil,
                tz: String? = nil, w: Int? = nil, h: Int? = nil, ota: String? = nil, ch: String? = nil, rt: String? = nil, sdk: String? = nil,
                tzo: Int? = nil, dev: Bool = false)
    {
        self.platform = platform
        self.os = os
        self.model = model
        self.app = app
        self.build = build
        self.locale = locale
        self.tz = tz
        self.w = w
        self.h = h
        self.ota = ota
        self.ch = ch
        self.rt = rt
        self.sdk = sdk
        self.tzo = tzo
        self.dev = dev
    }

    public init(_ d: ShotikDevice) {
        #if DEBUG
        let dev = true
        #else
        let dev = false
        #endif
        self.init(platform: d.platform, os: d.osVersion, model: d.model, app: d.appVersion, build: d.build, locale: d.locale, tz: d.timezone, w: d.width, h: d.height,
                  sdk: "swift/" + SDK_VERSION, tzo: TimeZone.current.secondsFromGMT() / 60, dev: dev)
    }

    public var json: JSON {
        var o = JSONObject()
        for (k, v) in [("platform", platform), ("os", os), ("model", model), ("app", app), ("build", build), ("locale", locale), ("tz", tz)] {
            if let v { o[k] = .string(v) }
        }
        if let w { o["w"] = .int(w) }
        if let h { o["h"] = .int(h) }
        for (k, v) in [("ota", ota), ("ch", ch), ("rt", rt), ("sdk", sdk)] {
            if let v { o[k] = .string(v) }
        }
        if let tzo { o["tzo"] = .int(tzo) }
        if dev { o["dev"] = 1 }
        return .object(o)
    }

    public init(json: JSON) {
        self.init(platform: json["platform"]?.string, os: json["os"]?.string, model: json["model"]?.string, app: json["app"]?.string,
                  build: json["build"]?.string, locale: json["locale"]?.string, tz: json["tz"]?.string, w: json["w"]?.int, h: json["h"]?.int,
                  ota: json["ota"]?.string, ch: json["ch"]?.string, rt: json["rt"]?.string, sdk: json["sdk"]?.string, tzo: json["tzo"]?.int,
                  dev: json["dev"]?.int == 1)
    }
}

public struct WireEvent: Sendable, Equatable {
    public var seq: Int
    public var ts: Int
    public var type: EventType
    public var sessionId: String
    public var screen: String?
    public var name: String?
    public var props: JSONObject?
    // A connection check (kind 'test', a trailing 1 in the packed row): the server shows it and never counts it.
    public var test: Bool
    // Who the event belongs to, stamped when it is tracked (nil anon: a queue saved by an older version, sent under the
    // current identity). A batch carries one identity, so the queue is sent one identity at a time.
    public var anon: String?
    public var uid: String?

    public init(seq: Int, ts: Int, type: EventType, sessionId: String, screen: String? = nil, name: String? = nil, props: JSONObject? = nil, test: Bool = false, anon: String? = nil, uid: String? = nil) {
        self.anon = anon
        self.uid = uid
        self.seq = seq
        self.ts = ts
        self.type = type
        self.sessionId = sessionId
        self.screen = screen
        self.name = name
        self.props = props
        self.test = test
    }

    // Unpacked form, as persisted under shotik.analytics.queue.
    public var json: JSON {
        var o: JSONObject = ["seq": .int(seq), "ts": .int(ts), "type": .string(type.rawValue), "sessionId": .string(sessionId)]
        if let screen { o["screen"] = .string(screen) }
        if let name { o["name"] = .string(name) }
        if let props { o["props"] = .object(props) }
        if test { o["kind"] = .string("test") }
        if let anon {
            o["a"] = .string(anon)
            if let uid { o["u"] = .string(uid) }
        }
        return .object(o)
    }

    public init?(json: JSON) {
        guard let seq = json["seq"]?.int, let ts = json["ts"]?.int else { return nil }
        self.init(seq: seq, ts: ts, type: EventType(rawValue: json["type"]?.string ?? "") ?? .custom, sessionId: json["sessionId"]?.string ?? "",
                  screen: json["screen"]?.string, name: json["name"]?.string, props: json["props"]?.object, test: json["kind"]?.string == "test",
                  anon: json["a"]?.string, uid: json["a"]?.string == nil ? nil : json["u"]?.string)
    }
}

public struct Batch: Sendable, Equatable {
    public var anonymousId: String
    public var userId: String?
    public var firstSeen: Int?
    public var device: DeviceContext?
    // The sender's clock (ms since epoch) when this request was built; the server corrects timestamps by its distance from its own.
    public var sentAt: Int?
    public var events: [WireEvent]

    public init(anonymousId: String, userId: String? = nil, firstSeen: Int? = nil, device: DeviceContext? = nil, sentAt: Int? = nil, events: [WireEvent]) {
        self.sentAt = sentAt
        self.anonymousId = anonymousId
        self.userId = userId
        self.firstSeen = firstSeen
        self.device = device
        self.events = events
    }
}

let PACKED_PROPS: Set<String> = ["el", "label", "from"]

// [dt, type, seq, session, screen, name, props, 1 on a test event]; string slots are dictionary indexes, -1 = absent. Like wire.ts, an
// event's prop strings enter the dictionary before its session, screen and name.
public func pack(_ b: Batch) -> JSON {
    var d: [JSON] = []
    var ix: [String: Int] = [:]
    func s(_ v: String?) -> Int {
        guard let v else { return -1 }
        if let i = ix[v] { return i }
        ix[v] = d.count
        d.append(.string(v))
        return d.count - 1
    }
    let t0 = b.events.first?.ts ?? 0
    var prev = t0
    var e: [JSON] = []
    e.reserveCapacity(b.events.count)
    for ev in b.events {
        let dt = ev.ts - prev
        prev = ev.ts
        var p: JSON = .int(0)
        if let props = ev.props {
            var o = JSONObject()
            for (k, v) in props {
                if PACKED_PROPS.contains(k), let str = v.string { o[k] = .int(s(str)) } else { o[k] = v }
            }
            p = .object(o)
        }
        let session = s(ev.sessionId)
        let screen = s(ev.screen)
        let name = s(ev.name)
        e.append(ev.test ? [.int(dt), .int(ev.type.code), .int(ev.seq), .int(session), .int(screen), .int(name), p, .int(1)]
                         : [.int(dt), .int(ev.type.code), .int(ev.seq), .int(session), .int(screen), .int(name), p])
    }
    var out: JSONObject = ["v": .int(WIRE_VERSION), "a": .string(b.anonymousId), "u": b.userId.map(JSON.string) ?? .null]
    if let f = b.firstSeen { out["f"] = .int(f) }
    if let c = b.device { out["c"] = c.json }
    out["t0"] = .int(t0)
    if let s = b.sentAt { out["s"] = .int(s) }
    out["d"] = .array(d)
    out["e"] = .array(e)
    return .object(out)
}

public func unpack(_ p: JSON) -> Batch? {
    guard let a = p["a"]?.string, let e = p["e"]?.array else { return nil }
    let d = (p["d"]?.array ?? []).map { $0.string ?? "" }
    func str(_ i: Int?) -> String? {
        guard let i, i >= 0, i < d.count else { return nil }
        return d[i]
    }
    var ts = p["t0"]?.int ?? 0
    var events: [WireEvent] = []
    for row in e {
        guard let r = row.array, r.count >= 7 else { continue }
        ts += r[0].int ?? 0
        var props: JSONObject?
        if let o = r[6].object {
            var pr = JSONObject()
            for (k, v) in o { pr[k] = PACKED_PROPS.contains(k) && v.int != nil ? (str(v.int).map(JSON.string) ?? .null) : v }
            props = pr
        }
        events.append(WireEvent(seq: r[2].int ?? 0, ts: ts, type: EventType(code: r[1].int ?? -1) ?? .custom, sessionId: str(r[3].int) ?? "",
                                screen: str(r[4].int), name: str(r[5].int), props: props, test: r.count > 7 && r[7].int == 1))
    }
    return Batch(anonymousId: a, userId: p["u"]?.string, firstSeen: p["f"]?.int, device: p["c"].map(DeviceContext.init(json:)), events: events)
}

// Session wireframe node: [kind, x, y, w, h, fill?, radius?]. Kinds: v view, t text, i image, b button, n input, s scroll, m masked.
public struct WireNode: Sendable, Equatable {
    public var kind: String
    public var x, y, w, h: Int
    public var fill: String?
    public var radius: Double?

    public init(_ kind: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int, fill: String? = nil, radius: Double? = nil) {
        self.kind = kind
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.fill = fill
        self.radius = radius
    }

    public var json: JSON {
        var a: [JSON] = [.string(kind), .int(x), .int(y), .int(w), .int(h)]
        if fill != nil || radius != nil { a.append(fill.map(JSON.string) ?? .null) }
        if let radius { a.append(.double(radius)) }
        return .array(a)
    }
}

public struct Wireframe: Sendable, Equatable {
    public var sessionId: String
    public var screen: String
    public var ts: Int
    public var w: Int
    public var h: Int
    public var dark: Bool?
    public var nodes: [WireNode]

    func body(anonymousId: String) -> JSON {
        var o: JSONObject = ["anonymousId": .string(anonymousId), "sessionId": .string(sessionId), "screen": .string(screen), "ts": .int(ts), "w": .int(w),
                             "h": .int(h)]
        if let dark { o["dark"] = .bool(dark) }
        o["nodes"] = .array(nodes.map(\.json))
        return .object(o)
    }
}
