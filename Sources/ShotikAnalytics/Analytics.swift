// Shotik analytics core: a port of sdk/react-native/src/analytics/core.ts (PROTOCOL.md section 4). Sessions, screens and
// time on screen, taps with their response time and rage detection, UI-state fingerprints, fields, gestures and settled
// scrolls, scroll depth, stalls, failed and slow requests, store-truth purchases, the SDK's own cost, wireframe replay
// (Replay.swift), the offline queue and batched upload. Platform-free and
// queue-confined: every method runs on the SDK queue (the facade hops there), so it is tested with plain swift test.

import Foundation
import ShotikCore

let MAX_QUEUE = 2000
let BATCH = 300
let RAGE_N = 3
let RAGE_MS = 800
let RAGE_PT = 40.0
let RESP_MS = 1500
let NET_SLOW_MS = 3000.0
let ERRTAP_MS = 2000
let REPLAY_REQS = 8

// The newest tap waits for a response (a screen change or a request start) for up to RESP_MS, or until the next tap.
final class HeldTap {
    let t: Tap
    let ts: Int
    let screen: String?
    var resp: Int?
    var moved = false
    // A UI-state walk ran while it was held, so it is not waiting for another one.
    var checked = false
    // The earlier taps of a rage burst this tap completes.
    var burst: [HeldTap]?

    init(_ t: Tap, ts: Int, screen: String?) {
        self.t = t
        self.ts = ts
        self.screen = screen
    }
}

// A request URL as host + path template: no scheme, credentials, query or fragment; ids, UUIDs, hex, digit runs, tokens
// of 8+ characters with 2+ digits, emails, anything redact() changes and percent-encoded or non-ASCII segments become :id
// (a file extension stays). A plain-word segment (a username) can't be detected and stays. At most 120 characters.
public func netTarget(_ url: String) -> (host: String, path: String) {
    func has(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
    func id(_ s: String) -> Bool {
        (has(s, "[0-9]") && (has(s, "^[0-9.,_-]+$") || has(s, "(?i)^[0-9a-f-]{16,}$")))
            || (s.count >= 8 && has(s, "^[A-Za-z0-9_-]+$") && has(s, "[0-9].*[0-9]")) || has(s, "(?i)@|%[0-9a-f]{2}|[^\\x00-\\x7f]")
            || redact(s) != s
    }
    func segment(_ s: String) -> String {
        if let ext = s.range(of: "(?i)\\.[a-z0-9]{1,5}$", options: .regularExpression), ext.lowerBound > s.startIndex,
           id(String(s[..<ext.lowerBound])), !has(s, "@|%40")
        {
            return ":id" + s[ext]
        }
        return id(s) ? ":id" : s
    }
    var host = ""
    var raw = Substring(url)
    if let scheme = url.range(of: "(?i)^([a-z][a-z0-9+.-]*:)?//", options: .regularExpression) {
        let rest = url[scheme.upperBound...]
        let end = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        host = String(rest[..<end])
        raw = rest[end...]
    }
    raw = raw[..<(raw.firstIndex { "?#".contains($0) } ?? raw.endIndex)]
    if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
    let path = String(raw.split(separator: "/", omittingEmptySubsequences: false).map { segment(String($0)) }.joined(separator: "/").prefix(120))
    return (host.lowercased(), path.isEmpty ? "/" : path)
}

public enum PurchaseStatus: String, Sendable {
    case start, done, cancel, fail, shown, pending
    case notShown = "not_shown"
    // the trial's auto-renew was turned off before it converted (PROTOCOL.md 4.1)
    case trialCancel = "trial_cancel"
}

// What happened at the store's purchase sheet for one buy tap; each outcome maps onto a purchase status.
public enum SheetOutcome: Sendable {
    case shown, confirmed, cancelled, failed, pending, notShown

    var status: PurchaseStatus {
        switch self {
        case .shown: return .shown
        case .confirmed: return .done
        case .cancelled: return .cancel
        case .failed: return .fail
        case .pending: return .pending
        case .notShown: return .notShown
        }
    }
}

public enum GestureKind: String, Sendable {
    case long, swipe, pan, pinch
}

public enum GestureDir: String, Sendable {
    case left, right, up, down
    case pinchIn = "in", pinchOut = "out"
}

// A touch that was neither a tap nor a scroll (PROTOCOL.md 4.1 touch classes). dx, dy: end minus start (a pinch's
// centroid); ts = the touch start, screen = the screen at the touch end. Never a position.
public struct Gesture: Sendable {
    public var kind: GestureKind
    public var dir: GestureDir?
    public var dx, dy, ms: Double
    public var el: String
    public var id: String?
    public var sc: Double?
    public var ts: Int?
    public var screen: String?

    public init(kind: GestureKind, dir: GestureDir? = nil, dx: Double, dy: Double, ms: Double, el: String, id: String? = nil, sc: Double? = nil, ts: Int? = nil,
                screen: String? = nil)
    {
        self.kind = kind
        self.dir = dir
        self.dx = dx
        self.dy = dy
        self.ms = ms
        self.el = el
        self.id = id
        self.sc = sc
        self.ts = ts
        self.screen = screen
    }
}

// Self-cost samples for perf on close: the touch-end handler, a replay capture (walk plus diff), a fingerprint walk.
public enum CostKind: Sendable {
    case tap, walk, fp
}

public struct Tap: Sendable {
    public var el: String
    // The developer's accessibilityIdentifier, sent as the id prop.
    public var id: String?
    public var label: String?
    public var x: Double
    public var y: Double
    public var nx: Int
    public var ny: Int
    public var dead = false
    public var input = false
    // Inside a mask or a secure text field: x, y, nx, ny feed rage detection but never leave the device.
    public var masked = false
    public var ts: Int?
    // The screen the finger was on; nil = the current screen. Capture sets it at touch time, before the tap's action
    // can navigate away.
    public var screen: String?

    public init(el: String, id: String? = nil, label: String? = nil, x: Double, y: Double, nx: Int, ny: Int, dead: Bool = false, input: Bool = false,
                masked: Bool = false, ts: Int? = nil, screen: String? = nil)
    {
        self.masked = masked
        self.screen = screen
        self.el = el
        self.id = id
        self.label = label
        self.x = x
        self.y = y
        self.nx = nx
        self.ny = ny
        self.dead = dead
        self.input = input
        self.ts = ts
    }
}

// An active store subscription (StoreKit transaction): product, its latest purchase and first purchase (ms), trial period.
public struct Entitled: Sendable {
    public var product: String
    public var at: Int
    public var first: Int?
    public var trial: Bool
    public var price: Double?
    public var currency: String?

    public init(product: String, at: Int, first: Int? = nil, trial: Bool = false, price: Double? = nil, currency: String? = nil) {
        self.product = product
        self.at = at
        self.first = first
        self.trial = trial
        self.price = price
        self.currency = currency
    }
}

public final class Analytics: ErasableAnalytics, @unchecked Sendable {
    public let appKey: String
    public let serverUrl: String
    let flushMs: Int
    let sessionTimeoutMs: Int
    let snapshotShare: Double
    let debug: Bool
    private let storage: ShotikStorage
    private let transport: HTTPTransport
    private let scheduler: Scheduler
    private let identity: ShotikIdentity
    private let random: @Sendable () -> Double
    private let device: @Sendable () -> DeviceContext?

    private(set) var queue: [WireEvent] = []
    private var snaps: [Wireframe] = []
    private var anon = ""
    private var userId: String?
    private var firstSeen = 0
    private var sessionId = ""
    private var lastActive = 0
    private var seq = 0
    private var sampled = false
    public private(set) var consent: ShotikConsent
    private var screen: String? {
        didSet { ScreenMirror.set(screen) }
    }
    private var screenAt = 0
    private var underlay: String?
    private var stats = (depth: 0.0, drag: 0.0, stalls: 0, maxStall: 0)
    private var taps: [(x: Double, y: Double, t: Int, h: HeldTap)] = []
    private var held: HeldTap?
    private var waiting: [HeldTap] = []
    private var states = false
    private var stateH: String?
    private var marks = JSONObject()
    // The paywall last shown: purchases carry it as pw for 30 minutes.
    private var paywallShown: (id: String, at: Int, manual: Bool)?
    private var warned = Set<String>()
    private var lastOff: [String: Int] = [:]
    private var lastTap: (ts: Int, screen: String?) = (Int.min / 2, nil)
    private var cost = (tap: [Double](), walk: [Double](), fp: [Double](), rb: 0, eb: 0)
    let replay = Replay()
    let replayEnabled: Bool
    let wifiOnly: Bool
    private let wifi: @Sendable () -> Bool
    private var snapped = Set<String>()
    private var timer: Cancellable?
    private var warnedStore = false
    private var sending = false
    // Bumped by forget(): an upload that was in flight then doesn't put its wireframes back.
    private var epoch = 0
    private(set) var backoff = 0
    // The events batch size: halved on 413 (300 -> 150 -> ... -> 1), back to BATCH after a success.
    private(set) var batchSize = BATCH
    // No upload before this time (ms): a 429 or 503 Retry-After.
    private var holdUntil = 0
    private var active = true
    private var fresh = true

    public init(appKey: String, serverUrl: String, consent: ShotikConsent? = nil, snapshots: Double = 0.2, flushMs: Int = 10_000,
                sessionTimeoutMs: Int = 30 * 60_000, debug: Bool = false, replay: Bool = true, wifiOnly: Bool = false, storage: ShotikStorage = Shotik.storage,
                transport: HTTPTransport = Shotik.transport, scheduler: Scheduler = Shotik.scheduler, identity: ShotikIdentity = .shared,
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
                device: @escaping @Sendable () -> DeviceContext? = { DeviceContext(ShotikDevice.current) }, wifi: @escaping @Sendable () -> Bool = { false })
    {
        replayEnabled = replay
        self.wifiOnly = wifiOnly
        self.wifi = wifi
        self.appKey = appKey
        var url = serverUrl
        while url.hasSuffix("/") { url.removeLast() }
        self.serverUrl = url
        self.consent = consent ?? .granted
        snapshotShare = snapshots
        self.flushMs = flushMs
        self.sessionTimeoutMs = sessionTimeoutMs
        self.debug = debug
        self.storage = storage
        self.transport = transport
        self.scheduler = scheduler
        self.identity = identity
        self.random = random
        self.device = device
        load()
    }

    private func load() {
        anon = identity.anonymousId(storage)
        if let s = storage.get(StorageKey.analyticsState).flatMap(JSON.parse), s.object != nil {
            fresh = false
            firstSeen = s["f"]?.int ?? 0
            sessionId = s["s"]?.string ?? ""
            lastActive = s["l"]?.int ?? 0
            seq = s["q"]?.int ?? 0
            sampled = (s["p"]?.int ?? 0) != 0
            userId = userId ?? s["u"]?.string
        }
        if let raw = storage.get(StorageKey.analyticsQueue) {
            if let q = JSON.parse(raw)?.array {
                let events = q.compactMap(WireEvent.init(json:))
                if events.count != q.count {
                    let bad = q.filter { WireEvent(json: $0) == nil }
                    storage.set(StorageKey.analyticsQueue + ".bad", JSON.array(Array(bad.prefix(200))).serialized())
                    warnStore("events")
                }
                queue = Array((events + queue).suffix(MAX_QUEUE))
            } else {
                storage.set(StorageKey.analyticsQueue + ".bad", raw)
                warnStore("queue")
            }
        }
        if let c = storage.get(StorageKey.consent), c == "granted" || c == "denied" { consent = ShotikConsent(rawValue: c)! }
        if let m = storage.get(StorageKey.purchases).flatMap(JSON.parse)?.object { marks = m }
        if let r = storage.get(StorageKey.replay).flatMap(JSON.parse) {
            if let chunks = r["chunks"]?.array { self.replay.restore(ReplayWhy(rawValue: r["why"]?.string ?? "") ?? .crash, chunks) }
            storage.remove(StorageKey.replay)
        }
        if firstSeen == 0 { firstSeen = scheduler.now() }
        touch()
        schedule()
        mirror()
    }

    // Starts a new session after sessionTimeoutMs (30 min) of inactivity.
    private func touch() {
        let t = scheduler.now()
        if sessionId.isEmpty || t - lastActive > sessionTimeoutMs {
            let first = fresh
            fresh = false
            sessionId = "s_" + ShotikID.make("", randomChunks: 2)
            seq = 0
            sampled = random() < snapshotShare
            snapped.removeAll()
            cost = ([], [], [], 0, 0)
            lastActive = t
            push(.session, props: first ? ["first": 1] : nil)
        }
        lastActive = t
    }

    private func push(_ type: EventType, _ name: String? = nil, props: JSONObject? = nil, ts: Int? = nil, on: String? = nil) {
        if consent == .denied { return }
        seq += 1
        queue.append(WireEvent(seq: seq, ts: ts ?? scheduler.now(), type: type, sessionId: sessionId, screen: on ?? screen, name: name, props: props, anon: anon, uid: userId))
        if queue.count > MAX_QUEUE { queue.removeFirst(queue.count - MAX_QUEUE) }
        if debug { print("[shotik]", type.rawValue, name ?? "", screen ?? "", props.map { JSON.object($0).serialized() } ?? "") }
        save()
        if queue.count >= BATCH { flush() }
    }

    // Every change is written at once, so a kill never loses more than the event being tracked.
    private func save() {
        persist()
    }

    private func warnStore(_ what: String) {
        guard !warnedStore else { return }
        warnedStore = true
        print("[shotik] stored analytics \(what) could not be read; the unreadable part is kept")
    }

    // Writes state and queue now (background, fatal errors, and the debounced save).
    public func persist() {
        let state: JSON = ["f": .int(firstSeen), "s": .string(sessionId), "l": .int(lastActive), "q": .int(seq), "p": .int(sampled ? 1 : 0),
                           "u": userId.map(JSON.string) ?? .null]
        storage.set(StorageKey.analyticsState, state.serialized())
        storage.set(StorageKey.analyticsQueue, JSON.array(queue.map(\.json)).serialized())
    }

    private func schedule() {
        timer?.cancel()
        timer = scheduler.after(max(Backoff.flush(flushMs, backoff: backoff), holdUntil - scheduler.now())) { [weak self] in
            guard let self else { return }
            self.timer = nil
            self.flush { [weak self] in
                if let self, self.active { self.schedule() }
            }
        }
    }

    // MARK: Public API

    // Personal-data keys are dropped (one console line per key in debug) and string values redacted (Privacy.swift).
    private func clean(_ props: JSONObject) -> JSONObject {
        var dev = debug
        #if DEBUG
        dev = true
        #endif
        return cleanProps(props) { k in
            guard dev, warned.insert(k).inserted else { return }
            print("[shotik] dropped the prop \"" + k + "\": keys like email, phone, name, token, password or address never leave the device")
        }
    }

    // A connection check: one test event (shotik_test), sent now through the same queue, key and route as everything else,
    // flagged kind 'test', so Shotik shows "Test event received" and never counts it as a session, a user or a metric.
    public func sendTestEvent(_ done: (() -> Void)? = nil) {
        if consent == .denied { done?(); return }
        seq += 1
        queue.append(WireEvent(seq: seq, ts: scheduler.now(), type: .custom, sessionId: sessionId.isEmpty ? "test_" + anon : sessionId, name: "shotik_test", test: true, anon: anon, uid: userId))
        save()
        flush(done)
    }

    public func track(_ name: String, _ props: JSONObject? = nil) {
        touch()
        push(.custom, redact(name), props: props.map(clean))
    }

    public func identify(_ userId: String?, traits: JSONObject? = nil) {
        self.userId = userId
        push(.identify, props: traits.map { ["traits": .object(clean($0))] })
    }

    // Screen change: closes the previous screen with its time and scroll depth.
    public func screenView(_ name: String) {
        if name == screen { return }
        touch()
        let from = screen
        drain(all: true)
        respond(screen: true)
        leave()
        stateH = nil
        screen = name
        screenAt = scheduler.now()
        push(.screen, name, props: from.map { ["from": .string($0)] })
        // auto-capture: a screen named like a paywall is a paywall view, unless the app reports its paywalls itself
        if name.range(of: "paywall", options: .caseInsensitive) != nil && !(paywallShown?.manual ?? false) { paywallView(name, exp: nil, arm: nil, manual: false) }
    }

    // A paywall shown (paywall_view): id is the paywall (a placement, an offering id or the screen), exp and arm the A/B test it
    // belongs to (a RevenueCat Experiments test: exp the experiment, arm the offering the user got).
    public func paywall(_ id: String, exp: String? = nil, arm: String? = nil) {
        paywallView(id, exp: exp, arm: arm, manual: true)
    }

    private func paywallView(_ id: String, exp: String?, arm: String?, manual: Bool) {
        let paywall = String(id.prefix(64))
        guard !paywall.isEmpty else { return }
        touch()
        paywallShown = (paywall, scheduler.now(), manual || (paywallShown?.manual ?? false))
        var p: JSONObject = ["paywall": .string(paywall)]
        if let exp { p["exp"] = .string(String(exp.prefix(64))) }
        if let arm { p["arm"] = .string(String(arm.prefix(64))) }
        if !manual { p["auto"] = 1 }
        push(.custom, "paywall_view", props: p)
    }

    private func leave() {
        guard let s = screen else { return }
        var p: JSONObject = ["dur": .int(scheduler.now() - screenAt)]
        if stats.depth > 0 { p["depth"] = .double((stats.depth * 100).rounded() / 100) }
        if stats.drag > 0 { p["drag"] = .int(Int(stats.drag.rounded())) }
        if stats.stalls > 0 {
            p["stalls"] = .int(stats.stalls)
            p["maxStall"] = .int(stats.maxStall)
        }
        push(.leave, s, props: p)
        stats = (0, 0, 0, 0)
    }

    public var currentScreen: String? { screen }

    // An SDK overlay over the app's screen (the Support widget): while open it is the current screen, so taps in it are
    // not counted on the screen underneath. Closing leaves it and returns to that screen without a new screen view.
    public func overlay(_ name: String, open: Bool) {
        if open {
            guard screen != name else { return }
            underlay = screen
            screenView(name)
        } else {
            guard screen == name else { return }
            touch()
            drain(all: true)
            respond(screen: true)
            leave()
            stateH = nil
            screen = underlay
            underlay = nil
            screenAt = scheduler.now()
        }
    }

    public func screenReady(_ ms: Double) {
        if ms > 700 { push(.slow, screen, props: ["ms": .int(Int(ms.rounded())), "kind": "ready"]) }
    }

    public func stall(_ ms: Double) {
        stats.stalls += 1
        stats.maxStall = max(stats.maxStall, Int(ms.rounded()))
        if ms > 1000 { push(.slow, screen, props: ["ms": .int(Int(ms.rounded())), "kind": "stall"]) }
    }

    // A tap with its element identity. dead = nothing under the touch handles presses; it stays dead unless the screen
    // changes within RESP_MS. The tap is queued once it is resolved: on its response, the next tap, or RESP_MS later
    // (checked on every flush), with its own ts and screen. resp = ms to the first screen change or request start,
    // attributed to the newest tap only; a tap that stays dead carries none. Rage needs 3 taps within 800 ms and 40 pt, at
    // least one of them without a resp. Capture reports a tap after the touch, so a screen that changed between the touch
    // and the report is that tap's response.
    public func tap(_ t: Tap) {
        touch()
        let now = t.ts ?? scheduler.now()
        release()
        let h = HeldTap(t, ts: now, screen: t.screen ?? screen)
        lastTap = (now, h.screen)
        taps = taps.filter { now - $0.t < RAGE_MS && hypot($0.x - t.x, $0.y - t.y) < RAGE_PT }
        if taps.count == RAGE_N - 1 { h.burst = taps.map { $0.h } }
        taps.append((t.x, t.y, now, h))
        held = h
        if let s = t.screen, s != screen, screenAt > now, screenAt - now <= RESP_MS {
            h.resp = screenAt - now
            h.moved = true
            release()
        }
    }

    private func respond(screen moved: Bool) {
        guard let h = held else { return }
        let dt = scheduler.now() - h.ts
        if dt > RESP_MS { return release() }
        if h.resp == nil { h.resp = max(0, dt) }
        if moved {
            h.moved = true
            release()
        }
    }

    private func settle(all: Bool) {
        if let h = held, all || scheduler.now() - h.ts > RESP_MS { release() }
        drain(all: all)
    }

    // While UI-state fingerprints run (uiState was called), a resolved tap with no response waits for the next walk.
    private func release() {
        guard let h = held else { return }
        held = nil
        if states && !h.checked && h.resp == nil && !h.t.dead && !h.t.input { return waiting.append(h) }
        emit(h)
    }

    private func drain(all: Bool) {
        let now = scheduler.now()
        while let w = waiting.first, all || now - w.ts > RESP_MS { emit(waiting.removeFirst()) }
    }

    private func emit(_ h: HeldTap) {
        let t = h.t
        let dead = t.dead && !h.moved
        if dead { h.resp = nil }
        var p: JSONObject = ["el": .string(t.el)]
        if !t.masked {
            p["x"] = .int(Int(t.x.rounded()))
            p["y"] = .int(Int(t.y.rounded()))
            p["nx"] = .int(t.nx)
            p["ny"] = .int(t.ny)
        }
        if let i = t.id, !i.isEmpty { p["id"] = .string(i) }
        if let l = t.label, !l.isEmpty { p["label"] = .string(l) }
        if dead { p["dead"] = 1 }
        if t.input { p["input"] = 1 }
        if let r = h.resp { p["resp"] = .int(r) }
        push(.tap, props: p, ts: h.ts, on: h.screen)
        let rage = h.burst.map { b in h.resp == nil || b.contains { $0.resp == nil } } ?? false
        if rage {
            var r: JSONObject = ["el": .string(t.el)]
            if let i = t.id, !i.isEmpty { r["id"] = .string(i) }
            if let l = t.label, !l.isEmpty { r["label"] = .string(l) }
            r["n"] = .int(RAGE_N)
            if !t.masked {
                r["x"] = .int(Int(t.x.rounded()))
                r["y"] = .int(Int(t.y.rounded()))
            }
            push(.rage, props: r, ts: h.ts, on: h.screen)
        }
        if rage || dead || (!t.input && h.resp == nil) { replay.signal(rage ? .rage : dead ? .dead : .unresponsive, at: scheduler.now()) }
    }

    // A UI-state fingerprint walk finished (h nil: none possible). The first one on a screen is its baseline; a different
    // h later on the same screen is a state event and the response of every tap waiting for this walk. quiet (after a
    // vertical scroll) only moves the baseline.
    @discardableResult
    public func uiState(_ h: String?, n: Int = 0, quiet: Bool = false) -> Bool {
        states = true
        let changed = h != nil && stateH != nil && h != stateH && !quiet
        if let h { stateH = h }
        if changed {
            let now = scheduler.now()
            for w in waiting where now - w.ts <= RESP_MS { w.resp = now - w.ts }
            respond(screen: false)
        }
        held?.checked = true
        drain(all: true)
        if changed, let h { push(.state, props: ["h": .string(h), "n": .int(n)]) }
        return changed
    }

    // One focus span of a text input: ts = focus time, ms focused, edits (nil for secure inputs), filled. Never a value or
    // a length.
    public func field(id: String?, el: String, ts: Int, ms: Double, edits: Int?, filled: Bool, screen: String?) {
        touch()
        var p: JSONObject = [:]
        if let id, !id.isEmpty { p["id"] = .string(id) }
        p["el"] = .string(el)
        p["ms"] = .int(max(0, Int(ms.rounded())))
        if let edits { p["edits"] = .int(min(20, edits)) }
        if filled { p["filled"] = 1 }
        push(.field, props: p, ts: ts, on: screen)
    }

    // A request started (the URLProtocol): a response to the newest tap.
    public func netStart() {
        respond(screen: false)
    }

    // A finished request; only failures (status >= 400, 0 = network error) and slow calls (> 3 s) become net events.
    public func net(method: String, url: String, status: Int, ms: Double) {
        if status > 0 && status < 400 && ms <= NET_SLOW_MS { return }
        let target = netTarget(url)
        push(.net, props: ["m": .string(String(method.uppercased().prefix(10))), "host": .string(target.host), "path": .string(target.path), "s": .int(status),
                           "ms": .int(Int(ms.rounded()))])
        if (status == 0 || status >= 400) && scheduler.now() - lastTap.ts <= ERRTAP_MS && lastTap.screen == screen { replay.signal(.errtap, at: scheduler.now()) }
    }

    // A gesture (PROTOCOL.md 4.1 touch classes): props in protocol order, deltas only.
    public func gesture(_ g: Gesture) {
        touch()
        var p: JSONObject = ["k": .string(g.kind.rawValue)]
        if let d = g.dir { p["dir"] = .string(d.rawValue) }
        p["dx"] = .int(Int(g.dx.rounded()))
        p["dy"] = .int(Int(g.dy.rounded()))
        p["ms"] = .int(Int(g.ms.rounded()))
        p["el"] = .string(g.el)
        if let id = g.id, !id.isEmpty { p["id"] = .string(id) }
        if let sc = g.sc { p["sc"] = .double((sc * 100).rounded() / 100) }
        push(.gesture, props: p, ts: g.ts, on: g.screen)
    }

    // A container a touch scrolled settled at a new offset (ts = the touch end). Sent once per offset per container and
    // screen (>= 1 pt from the last one sent, 0 at first), and only while that screen is still current. page: the pager's
    // page length (the visible length with paging enabled), so pg = round(off / page). true when it was sent.
    @discardableResult
    public func scrolled(el: String, id: String, off: Double, len: Double, vis: Double, hz: Bool, page: Double? = nil, ts: Int, screen: String?) -> Bool {
        guard screen == self.screen else { return false }
        let key = (screen ?? "") + "|" + id
        let o = Int(off.rounded())
        if o == lastOff[key] ?? 0 { return false }
        if lastOff.count > 200 { lastOff.removeAll() }
        lastOff[key] = o
        touch()
        var p: JSONObject = ["el": .string(el), "id": .string(id), "off": .int(o), "len": .int(Int(len.rounded())), "vis": .int(Int(vis.rounded()))]
        if hz { p["hz"] = 1 }
        if let page, page > 0 { p["pg"] = .int(Int((off / page).rounded())) }
        push(.scroll, props: p, ts: ts, on: screen)
        return true
    }

    // Self-cost samples (ms), the last 256 per kind, for perf on close.
    public func measure(_ kind: CostKind, _ ms: Double) {
        func add(_ a: inout [Double]) {
            a.append(ms)
            if a.count > 256 { a.removeFirst() }
        }
        switch kind {
        case .tap: add(&cost.tap)
        case .walk: add(&cost.walk)
        case .fp: add(&cost.fp)
        }
    }

    // { tap, walk, fp } p95 ms with 3 decimals (absent without samples), rb and eb the replay and event bytes uploaded.
    private func perf() -> JSONObject {
        func p95(_ a: [Double]) -> JSON? {
            guard !a.isEmpty else { return nil }
            let s = a.sorted()
            return .double((s[Int((Double(s.count) * 0.95).rounded(.up)) - 1] * 1000).rounded() / 1000)
        }
        var o = JSONObject()
        o["tap"] = p95(cost.tap)
        o["walk"] = p95(cost.walk)
        o["fp"] = p95(cost.fp)
        o["rb"] = .int(cost.rb)
        o["eb"] = .int(cost.eb)
        return o
    }

    // MARK: Replay

    public var replayOn: Bool { replayEnabled && active && consent != .denied && !replay.off }

    private func mirror() { ReplayMirror.set(replayOn) }

    // One replay capture (the walk of the current screen); true when it built a chunk (something changed).
    @discardableResult
    public func replayFrame(_ w: ReplayWalk) -> Bool {
        guard replayOn else { return false }
        return replay.frame(sess: sessionId, sampled: sampled, w, t: scheduler.now()) != nil
    }

    public func scroll(depth: Double?, drag: Double) {
        if let d = depth { stats.depth = max(stats.depth, min(1, d)) }
        stats.drag += abs(drag)
    }

    // msg <= 200 chars, stack: top 5 frames <= 120 chars each, addresses and URLs removed.
    public func error(name: String, message: String, stack: [String] = [], fatal: Bool = false) {
        let frames = stack.prefix(5).map { line -> String in
            var l = line.trimmingCharacters(in: .whitespaces)
            l = l.replacingOccurrences(of: "https?://[^\\s)]+/", with: "", options: .regularExpression)
            l = l.replacingOccurrences(of: "0x[0-9a-fA-F]+", with: "", options: .regularExpression)
            l = l.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            return String(l.prefix(120))
        }
        var p: JSONObject = ["msg": .string(String(redact(message).prefix(200)))]
        if fatal { p["fatal"] = 1 }
        p["stack"] = .array(frames.map(JSON.string))
        push(.error, name, props: p)
        replay.signal(fatal ? .crash : .error, at: scheduler.now())
        guard fatal else { return }
        persist()
        let out = replay.out
        if !out.isEmpty {
            let saved: JSON = ["a": .string(anon), "why": "crash", "chunks": .array(out.map(\.c))]
            storage.set(StorageKey.replay, saved.serialized())
        }
    }

    // trial only on done, when the store transaction shows the bought product in a free trial (never because the product
    // has an intro offer). renew: a renewal or re-subscribe (revenue, never a new purchase); conv: the first paid period
    // after a trial this install saw; at: the store's purchase time (ms), which servers dedupe done events on.
    public func purchase(product: String, status: PurchaseStatus, price: Double? = nil, currency: String? = nil, store: String? = "app_store", trial: Bool = false,
                         renew: Bool = false, conv: Bool = false, at: Int? = nil, priceString: String? = nil, code: String? = nil, storefront: String? = nil, pw: String? = nil)
    {
        touch()
        var p: JSONObject = ["product": .string(product), "status": .string(status.rawValue)]
        if let price { p["price"] = .double(price) }
        if let currency { p["currency"] = .string(currency) }
        if let store { p["store"] = .string(store) }
        if trial && status == .done { p["trial"] = 1 }
        if renew { p["renew"] = 1 }
        if conv { p["conv"] = 1 }
        if let at { p["at"] = .int(at) }
        if let priceString { p["ps"] = .string(String(priceString.prefix(32))) }
        if let code { p["code"] = .string(String(code.prefix(40))) }
        if let storefront { p["sf"] = .string(String(storefront.prefix(3))) }
        let shown = paywallShown.flatMap { status != .trialCancel && !renew && scheduler.now() - $0.at < 30 * 60_000 ? $0.id : nil }
        if let pw = pw ?? shown { p["pw"] = .string(String(pw.prefix(64))) }
        push(.purchase, product, props: p)
    }

    // Store truth: each subscription's latest purchase against a per-product watermark (shotik.analytics.purchases). A
    // newer one is a done (renew unless it is the subscription's first purchase, conv on the first paid period after a
    // trial this install saw). Purchases from before this install's first launch, and quiet ones (the app's own purchase
    // call, which sends its own done), only move the watermark.
    public func entitled(_ list: [Entitled], quiet: Bool = false, store: String = "app_store") {
        var dirty = false
        for e in list {
            let m = marks[e.product]?.object
            guard !e.product.isEmpty, e.at > 0 else { continue }
            if let t = m?["t"]?.int, t >= e.at { continue }
            if !quiet && e.at >= firstSeen {
                purchase(product: e.product, status: .done, price: e.price, currency: e.currency, store: store, trial: e.trial,
                         renew: m != nil || (e.first.map { e.at - $0 > 60_000 } ?? false), conv: m?["tr"]?.int == 1 && !e.trial, at: e.at)
            }
            let mark: JSON = e.trial ? ["t": .int(e.at), "tr": 1] : ["t": .int(e.at)]
            marks[e.product] = mark
            dirty = true
        }
        if dirty { storage.set(StorageKey.purchases, JSON.object(marks).serialized()) }
    }

    // A trial this install saw (its watermark at the trial's purchase) whose auto-renew is now off: trial_cancel, once per trial.
    public func trialRenewal(product: String, at: Int, willRenew: Bool, store: String = "app_store") {
        guard !willRenew, var m = marks[product]?.object, m["t"]?.int == at, m["tr"]?.int == 1, m["tc"] == nil else { return }
        purchase(product: product, status: .trialCancel, store: store, at: at)
        m["tc"] = 1
        marks[product] = .object(m)
        storage.set(StorageKey.purchases, JSON.object(marks).serialized())
    }

    // Wireframes are recorded once per screen per sampled session.
    public func wantsSnapshot(_ screen: String) -> Bool {
        sampled && consent == .granted && !snapped.contains(screen)
    }

    public func snapshot(screen: String, w: Int, h: Int, dark: Bool?, nodes: [WireNode]) {
        guard wantsSnapshot(screen) else { return }
        snapped.insert(screen)
        snaps.append(Wireframe(sessionId: sessionId, screen: screen, ts: scheduler.now(), w: w, h: h, dark: dark, nodes: nodes))
        push(.snapshot, screen, props: ["n": .int(nodes.count)])
    }

    public func foreground() {
        touch()
        push(.open)
        if let s = screen {
            screenAt = scheduler.now()
            push(.screen, s, props: ["resume": 1])
        }
        active = true
        mirror()
        schedule()
    }

    // Leave and close, persist, then upload what is queued. No timer stays armed in the background.
    public func background(_ done: (() -> Void)? = nil) {
        settle(all: true)
        leave()
        push(.close, props: ["perf": .object(perf())])
        active = false
        mirror()
        timer?.cancel()
        timer = nil
        persist()
        flush(done)
    }

    public func setConsent(_ c: ShotikConsent) {
        consent = c
        storage.set(StorageKey.consent, c.rawValue)
        if c == .denied {
            queue = []
            snaps = []
            replay.clear()
            persist()
        } else if c == .granted {
            flush()
        }
        mirror()
    }

    // Sign-out: a new anonymous id and session, nothing of the old user kept. The old events go out first.
    public func reset() {
        flush()
        renew()
    }

    // Right to be forgotten (PROTOCOL.md 7): drops what is still on the device (the queue, wireframes, the replay ring and
    // a crash-saved ring), asks the server to delete what it recorded for this install (POST /analytics/v1/forget: events,
    // wireframes, replay) and, once it has, starts over as a new anonymous install. Consent doesn't gate it. done(false)
    // when the server could not be reached; the id is kept so a second call retries.
    public func forget(_ done: @escaping (Bool) -> Void) {
        drop()
        let body: JSON = ["anonymousId": .string(anon)]
        post("/analytics/v1/forget", body.data, ["content-type": "application/json", "x-shotik-key": appKey]) { [self] status in
            let ok = (200..<300).contains(status)
            if ok {
                drop()
                renew()
            }
            done(ok)
        }
    }

    private func drop() {
        epoch += 1
        queue = []
        snaps = []
        held = nil
        waiting = []
        taps = []
        replay.clear()
        storage.remove(StorageKey.replay)
        storage.remove(StorageKey.analyticsQueue + ".bad")
        persist()
    }

    private func renew() {
        userId = nil
        let current = identity.anonymousId(storage)
        anon = current == anon ? identity.renew(storage) : current
        sessionId = ""
        firstSeen = scheduler.now()
        touch()
    }

    // An event's identity: the one stamped when it was tracked, else the current one (a queue saved by an older version).
    private func identityOf(_ e: WireEvent?) -> (anon: String, uid: String?) {
        guard let e, let a = e.anon else { return (anon, userId) }
        return (a, e.uid)
    }

    public func flush(_ done: (() -> Void)? = nil) {
        settle(all: false)
        if sending || consent != .granted || scheduler.now() < holdUntil || (queue.isEmpty && snaps.isEmpty && replay.out.isEmpty) {
            done?()
            return
        }
        sending = true
        let head = identityOf(queue.first)
        var events: [WireEvent] = []
        for e in queue {
            if events.count >= batchSize || identityOf(e).anon != head.anon { break }
            events.append(e)
        }
        let who = (anon: head.anon, uid: events.last.map { identityOf($0).uid } ?? head.uid)
        let batchSnaps = Array(snaps.prefix(4))
        snaps.removeFirst(batchSnaps.count)
        let anonymousId = anon
        let e = epoch
        let headers = ["content-type": "application/json", "x-shotik-key": appKey]
        // keep: the wireframes not delivered yet, back at the front for the next flush.
        let finish = { [self] (keep: [Wireframe]?, bump: Bool) in
            if let keep {
                if e == epoch { snaps.insert(contentsOf: keep, at: 0) }
                if bump { backoff = min(backoff + 1, 5) }
            } else {
                backoff = 0
                persist()
            }
            sending = false
            done?()
            if backoff == 0, let next = queue.first {
                let w = identityOf(next)
                if queue.count >= batchSize || w.anon != who.anon { flush() }
            }
        }
        // Replay chunks (PROTOCOL.md 4.7), up to 8 requests per flush. 403: replay is off or over quota for this app, so
        // nothing more is captured or sent until the next launch. Wi-Fi only: held while off Wi-Fi.
        func sendReplay(_ n: Int) {
            guard n < REPLAY_REQS, !replay.off, !wifiOnly || wifi(), let b = replay.take() else { return finish(nil, true) }
            let body = "{\"v\":1,\"a\":" + JSON.string(anonymousId).serialized() + ",\"why\":\"" + b.why.rawValue + "\",\"chunks\":[" + b.items.map(\.s).joined(separator: ",") + "]}"
            post("/analytics/v1/replay", Data(body.utf8), headers) { [self] status in
                if status == 403 {
                    replay.clear(stop: true)
                    mirror()
                    return finish(nil, true)
                }
                if status == 0 || status >= 500 || status == 429 { return finish([], true) }
                if (200..<300).contains(status) { cost.rb += body.utf8.count }
                replay.done(b.items)
                sendReplay(n + 1)
            }
        }
        func sendSnaps(_ i: Int) {
            guard i < batchSnaps.count else { return sendReplay(0) }
            post("/analytics/v1/snapshots", batchSnaps[i].body(anonymousId: anonymousId).data, headers) { status in
                if status == 0 || status >= 500 || status == 429 { return finish(Array(batchSnaps[i...]), true) }
                sendSnaps(i + 1)
            }
        }
        guard !events.isEmpty else { return sendSnaps(0) }
        let body = pack(Batch(anonymousId: who.anon, userId: who.uid, firstSeen: firstSeen, device: device(), sentAt: scheduler.now(), events: events)).data
        post("/analytics/v1/events", body, headers) { [self] status in
            if status == 413 && events.count > 1 {
                batchSize = max(1, events.count / 2)
                return finish(batchSnaps, false)
            }
            if status == 0 || status >= 500 || status == 429 { return finish(batchSnaps, true) }
            if !(200..<300).contains(status), debug { print("[shotik] dropped batch", status) }
            if (200..<300).contains(status) {
                cost.eb += body.count
                batchSize = BATCH
            }
            let sent = Set(events.map { $0.sessionId + "#" + String($0.seq) })
            queue.removeAll { sent.contains($0.sessionId + "#" + String($0.seq)) }
            sendSnaps(0)
        }
    }

    // Status 0 = network error. The callback runs on the SDK queue.
    private func post(_ path: String, _ body: Data, _ headers: [String: String], _ done: @escaping (Int) -> Void) {
        guard Cloud.allowed(serverUrl), let url = URL(string: serverUrl + path) else { return done(0) }
        let cb = Unchecked(done)
        transport.send(HTTPRequest(method: "POST", url: url, headers: headers, body: body)) { [self] r in
            switch r {
            case .failure: cb.value(0)
            case .success(let res):
                if let ms = res.retryAfterMs { holdUntil = scheduler.now() + ms }
                cb.value(res.status)
            }
        }
    }

    public func stop() {
        settle(all: true)
        active = false
        mirror()
        timer?.cancel()
        timer = nil
        persist()
    }

    public var ids: (anonymousId: String, sessionId: String, userId: String?) { (anon, sessionId, userId) }
    public var pending: Int { queue.count }
    public var isSending: Bool { sending }
    public var snapshotsQueued: Int { snaps.count }
}
