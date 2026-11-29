// Wireframe replay (PROTOCOL.md 4.7), a port of sdk/react-native/src/analytics/replay.ts: turns walks into keyframe and
// diff chunks and decides where they go. A sampled session sends every chunk; any other session keeps the last 30 s in a
// ring (<= 1 MB, starting at a keyframe) and releases it only when a signal fires (rage, dead, unresponsive or error tap,
// error, crash). Platform-free and queue-confined like the core; each chunk is encoded once, when it is built.

import Foundation
import ShotikCore

let RING_MS = 30_000
let MAX_REPLAY_BYTES = 1 << 20
let REPLAY_TAIL_MS = 5000
let REPLAY_BODY = 64 * 1024
let KEY_SHARE = 0.6
let REKEY_MS = RING_MS / 2

// [key, kind, x, y, w, h, fill?, radius?, in?]: trailing absent slots are left out and inner ones are null. With inKey
// (the key of the scroll container the node scrolls with) x, y are in that container's content space.
public struct KeyedNode: Sendable, Equatable {
    public var key: String
    public var kind: String
    public var x, y, w, h: Int
    public var fill: String?
    public var radius: Double?
    public var inKey: String?

    public init(key: String, kind: String, x: Int, y: Int, w: Int, h: Int, fill: String? = nil, radius: Double? = nil, inKey: String? = nil) {
        self.key = key
        self.kind = kind
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.fill = fill
        self.radius = radius
        self.inKey = inKey
    }

    public var json: JSON {
        var a: [JSON] = [.string(key), .string(kind), .int(x), .int(y), .int(w), .int(h)]
        if fill != nil || radius != nil || inKey != nil { a.append(fill.map(JSON.string) ?? .null) }
        if radius != nil || inKey != nil { a.append(radius.map(JSON.double) ?? .null) }
        if let inKey { a.append(.string(inKey)) }
        return .array(a)
    }

    // Everything but the position: a node that only moved travels in mv.
    func same(_ o: KeyedNode) -> Bool {
        kind == o.kind && w == o.w && h == o.h && fill == o.fill && radius == o.radius && inKey == o.inKey
    }
}

// A scroll container's content offset.
public struct ReplayScroll: Sendable, Equatable {
    public var node: String
    public var y: Int
    public var x: Int?

    public init(node: String, y: Int, x: Int? = nil) {
        self.node = node
        self.y = y
        self.x = x
    }

    var json: JSON {
        var o: JSONObject = ["node": .string(node), "y": .int(y)]
        if let x, x != 0 { o["x"] = .int(x) }
        return .object(o)
    }

    var at: String { String(x ?? 0) + "," + String(y) }
}

// One capture of the current screen, in draw order.
public struct ReplayWalk: Sendable {
    public var screen: String
    public var w: Int
    public var h: Int
    public var nodes: [KeyedNode]
    public var scroll: [ReplayScroll]

    public init(screen: String, w: Int, h: Int, nodes: [KeyedNode], scroll: [ReplayScroll]) {
        self.screen = screen
        self.w = w
        self.h = h
        self.nodes = nodes
        self.scroll = scroll
    }
}

// Ordered by strength: a later signal inside the 5 s tail relabels its release when it ranks higher.
public enum ReplayWhy: String, Sendable, CaseIterable {
    case sample, unresponsive, dead, errtap, rage, error, crash

    var rank: Int { ReplayWhy.allCases.firstIndex(of: self)! }
}

// A built chunk with its JSON (encoded once) and why it is being sent.
struct BuiltChunk: Sendable {
    let id: Int
    let c: JSON
    let s: String
    let bytes: Int
    let key: Bool
    var why: ReplayWhy
    let sess: String
    let t: Int
}

final class Replay: @unchecked Sendable {
    private(set) var out: [BuiltChunk] = []
    private(set) var off = false
    private var ring: [BuiltChunk] = []
    private var why: ReplayWhy = .sample
    private var sess = ""
    private var seq = 0
    private var prev: [String: KeyedNode]?
    private var prevOrder: [String] = []
    private var screen = ""
    private var offsets: [String: String] = [:]
    private var lastKey = 0
    private var tail = 0
    private var ids = 0

    // One capture. Returns the chunk it built, or nil when nothing changed since the last one.
    @discardableResult
    func frame(sess: String, sampled: Bool, _ w: ReplayWalk, t: Int) -> JSON? {
        if off { return nil }
        if sess != self.sess {
            self.sess = sess
            seq = 0
            prev = nil
            ring = []
            tail = 0
        }
        let toRing = !sampled && t > tail
        var next: [String: KeyedNode] = [:]
        for n in w.nodes { next[n.key] = n }
        var key = prev == nil || w.screen != screen || (toRing && t - lastKey > REKEY_MS)
        var c: JSONObject?
        if !key, let prev {
            let scroll = w.scroll.filter { s in offsets[s.node] != s.at && (offsets[s.node] != nil || s.y != 0 || (s.x ?? 0) != 0) }
            let rm = prevOrder.filter { next[$0] == nil }
            var add: [(after: String?, nodes: [KeyedNode])] = []
            var mv: [(String, Int, Int)] = []
            var adds = 0
            var inRun = false
            for (i, n) in w.nodes.enumerated() {
                if let p = prev[n.key], p.same(n) {
                    if p.x != n.x || p.y != n.y { mv.append((n.key, n.x, n.y)) }
                    inRun = false
                    continue
                }
                adds += 1
                if !inRun {
                    add.append((i > 0 ? w.nodes[i - 1].key : nil, []))
                    inRun = true
                }
                add[add.count - 1].nodes.append(n)
            }
            if Double(adds) > KEY_SHARE * Double(w.nodes.count) {
                key = true
            } else if adds > 0 || !rm.isEmpty || !mv.isEmpty || !scroll.isEmpty {
                var o: JSONObject = ["sess": .string(sess), "seq": .int(seq + 1), "t": .int(t)]
                if adds > 0 || !rm.isEmpty || !mv.isEmpty {
                    var d = JSONObject()
                    if !add.isEmpty {
                        d["add"] = .array(add.map { r -> JSON in ["after": r.after.map(JSON.string) ?? .null, "nodes": .array(r.nodes.map(\.json))] })
                    }
                    if !rm.isEmpty { d["rm"] = .array(rm.map(JSON.string)) }
                    if !mv.isEmpty { d["mv"] = .array(mv.map { m -> JSON in [.string(m.0), .int(m.1), .int(m.2)] }) }
                    o["diff"] = .object(d)
                }
                if !scroll.isEmpty { o["scroll"] = .array(scroll.map(\.json)) }
                c = o
            }
        }
        if key {
            var o: JSONObject = ["sess": .string(sess), "seq": .int(seq + 1), "t": .int(t),
                                 "keyframe": ["screen": .string(w.screen), "w": .int(w.w), "h": .int(w.h), "nodes": .array(w.nodes.map(\.json))]]
            let sc = w.scroll.filter { $0.y != 0 || ($0.x ?? 0) != 0 }
            if !sc.isEmpty { o["scroll"] = .array(sc.map(\.json)) }
            c = o
            lastKey = t
        }
        prev = next
        prevOrder = w.nodes.map(\.key)
        screen = w.screen
        offsets = [:]
        for s in w.scroll { offsets[s.node] = s.at }
        guard let c else { return nil }
        seq += 1
        ids += 1
        let s = JSON.object(c).serialized()
        let b = BuiltChunk(id: ids, c: .object(c), s: s, bytes: s.utf8.count, key: key, why: sampled ? .sample : why, sess: sess, t: t)
        if toRing {
            ring.append(b)
            trimRing(t)
        } else {
            out.append(b)
            if Replay.cap(&out) { prev = nil }
        }
        return .object(c)
    }

    // A signal releases the ring to the outbox; chunks built in the next 5 s follow it.
    func signal(_ why: ReplayWhy, at t: Int) {
        if off { return }
        if t <= tail {
            guard why.rank > self.why.rank else { return }
            for i in out.indices where out[i].why == self.why && out[i].sess == sess { out[i].why = why }
            self.why = why
            return
        }
        self.why = why
        tail = t + REPLAY_TAIL_MS
        for var b in ring {
            b.why = why
            out.append(b)
        }
        ring = []
        if Replay.cap(&out) { prev = nil }
    }

    // Drops everything before the newest keyframe that is at least 30 s old (a keyframe is re-taken every 15 s, so the
    // ring spans 30-45 s), then keeps it under 1 MB.
    private func trimRing(_ t: Int) {
        var k = -1
        for (i, b) in ring.enumerated() where b.key && b.t <= t - RING_MS { k = i }
        if k > 0 { ring.removeFirst(k) }
        if Replay.cap(&ring) { prev = nil }
    }

    // Over 1 MB: drops the oldest chunks, then up to the next keyframe, so what stays starts decodable. true when it
    // emptied the list (the next capture is then a keyframe).
    private static func cap(_ list: inout [BuiltChunk]) -> Bool {
        var bytes = list.reduce(0) { $0 + $1.bytes }
        guard bytes > MAX_REPLAY_BYTES else { return false }
        var i = 0
        while i < list.count && bytes > MAX_REPLAY_BYTES {
            bytes -= list[i].bytes
            i += 1
        }
        while i < list.count && !list[i].key { i += 1 }
        list.removeFirst(i)
        return list.isEmpty
    }

    var ringBytes: Int { ring.reduce(0) { $0 + $1.bytes } }

    // The next request: consecutive outbox chunks with one why, up to 64 KB (a larger single chunk goes alone).
    func take() -> (why: ReplayWhy, items: [BuiltChunk])? {
        guard let first = out.first else { return nil }
        var items: [BuiltChunk] = []
        var n = 0
        for b in out {
            if b.why != first.why || (!items.isEmpty && n + b.bytes > REPLAY_BODY) { break }
            items.append(b)
            n += b.bytes
        }
        return (first.why, items)
    }

    func done(_ items: [BuiltChunk]) {
        let sent = Set(items.map(\.id))
        out.removeAll { sent.contains($0.id) }
    }

    // Chunks a crash saved, sent first on the next launch.
    func restore(_ why: ReplayWhy, _ chunks: [JSON]) {
        let saved = chunks.compactMap { c -> BuiltChunk? in
            guard c.object != nil else { return nil }
            ids += 1
            let s = c.serialized()
            return BuiltChunk(id: ids, c: c, s: s, bytes: s.utf8.count, key: c["keyframe"] != nil, why: why, sess: c["sess"]?.string ?? "", t: c["t"]?.int ?? 0)
        }
        out = saved + out
    }

    // Consent denied, or stop (a 403: replay off or over quota) until the next launch.
    func clear(stop: Bool = false) {
        out = []
        ring = []
        prev = nil
        if stop { off = true }
    }
}
