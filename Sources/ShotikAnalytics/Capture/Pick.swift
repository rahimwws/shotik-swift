// Platform-free parts of tap capture, so the rules are tested on macOS too. The touch path appends to a TouchQueue the
// point, the time, a weak window, the screen at that moment and the .shotikTag under the finger (both cheap and both
// gone once the tap's action has navigated); the rest of the identity is resolved after the event.

import CoreGraphics
import Foundation

struct PendingTouch<W: AnyObject> {
    weak var window: W?
    let start: CGPoint
    let end: CGPoint
    let duration: Double
    let ts: Int
    let screen: String?
    let tag: TagHit?
    let shape: TouchShape
}

// One touch from its first pointer down to its last pointer up: the farthest a one-pointer move got from the start
// point, the most pointers down at once, a pinch's span and centroid when its second pointer went down and at the end, and
// whether the system cancelled it.
struct TouchShape: Sendable, Equatable {
    var far: Double = 0
    var n = 1
    var span0: Double?
    var span: Double?
    var c0: CGPoint?
    var c: CGPoint?
    var cancel = false

    mutating func pinch(_ a: CGPoint, _ b: CGPoint) {
        let s = Double(hypot(b.x - a.x, b.y - a.y))
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        if span0 == nil {
            span0 = s
            c0 = mid
        }
        span = s
        c = mid
    }

    // End span over start span.
    var scale: Double {
        guard let a = span0, let b = span, a > 0 else { return 1 }
        return b / a
    }
}

enum TouchClass: Equatable {
    case none, tap, long, pinch, swipe, pan, scroll
}

// PROTOCOL.md 4.1 touch classes. A tap: one pointer, <= 12 pt, <= 500 ms; a long press: one still pointer, > 500 ms; a
// pinch: two or more pointers; a move over 12 pt along an axis a scroll container scrolls is a scroll, else a swipe
// (<= 300 ms and >= 0.3 pt/ms) or a pan. A touch the system cancelled is a scroll when it moved > 3 pt along a scrolling
// axis, a long press when still and > 500 ms, else nothing.
enum TouchRule {
    static func classify(dx: Double, dy: Double, ms: Double, shape: TouchShape, scrolls: Bool) -> TouchClass {
        let moved = max(shape.far, hypot(dx, dy))
        let still = moved <= (shape.cancel ? 3 : 12)
        if shape.n > 1 { return shape.cancel ? .none : .pinch }
        if still && ms > 500 { return .long }
        if !still {
            if scrolls { return .scroll }
            if shape.cancel { return .none }
            return ms <= 300 && moved / max(1, ms) >= 0.3 ? .swipe : .pan
        }
        return shape.cancel ? .none : .tap
    }

    // The dominant axis of the move (screen y grows downwards, so up is a negative dy).
    static func direction(dx: Double, dy: Double) -> GestureDir {
        abs(dx) > abs(dy) ? (dx > 0 ? .right : .left) : (dy > 0 ? .down : .up)
    }
}

// A .shotikTag under the finger at touch time.
struct TagHit: Sendable, Equatable {
    var id: String
    var label: String?
}

// The current analytics screen, readable on the main thread without a hop to the SDK queue.
enum ScreenMirror {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var name: String?

    static var current: String? {
        lock.lock()
        defer { lock.unlock() }
        return name
    }

    static func set(_ n: String?) {
        lock.lock()
        name = n
        lock.unlock()
    }
}

// Whether replay captures are wanted (the core's replayOn), readable on the main thread so a walk is skipped when replay
// is off, consent is denied, the app is in the background or the server answered 403.
enum ReplayMirror {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value = false

    static var on: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    static func set(_ v: Bool) {
        lock.lock()
        value = v
        lock.unlock()
    }
}

struct TagCandidate {
    // The tagged view's own frame.
    var frame: CGRect
    // Index of the window's top-level subview the tag sits in (higher = in front, e.g. a presented sheet).
    var layer: Int
    // Registration order: later = attached later.
    var order: Int
    // The List/Form row (table or collection cell) the tag sits in, if any: its identity and frame. A row's whole width
    // is the tap target while the view inside it can be as narrow as its text.
    var row: Int? = nil
    var rowFrame: CGRect? = nil
}

enum TagPick {
    // Only tags in the front-most layer that covers the point count; there the smallest own frame wins, then the latest.
    // When no own frame contains the point, a tap elsewhere in a List/Form row belongs to the row's tag if the row has
    // exactly one (with several, each button is its own target, so none is guessed).
    static func pick(_ tags: [TagCandidate], at p: CGPoint, frontLayer: Int) -> Int? {
        if let own = smallest(tags, at: p, frontLayer: frontLayer) { return own }
        var byRow: [Int: [Int]] = [:]
        for (i, t) in tags.enumerated() where t.layer == frontLayer {
            if let r = t.row, t.rowFrame?.contains(p) == true { byRow[r, default: []].append(i) }
        }
        let rows = byRow.values.filter { $0.count == 1 }
        return byRow.count == 1 && rows.count == 1 ? rows[0][0] : nil
    }

    private static func smallest(_ tags: [TagCandidate], at p: CGPoint, frontLayer: Int) -> Int? {
        var best: Int?
        for (i, t) in tags.enumerated() where t.layer == frontLayer && t.frame.contains(p) {
            guard let b = best else {
                best = i
                continue
            }
            let a = t.frame.width * t.frame.height, ab = tags[b].frame.width * tags[b].frame.height
            if a < ab || (a == ab && t.order > tags[b].order) { best = i }
        }
        return best
    }
}

// One view on the hit-test chain, from the touched view up.
struct ChainView {
    var swiftUI: Bool
    var control: Bool
    var input: Bool
    var interactive: Bool
}

enum ChainRule {
    // The view that handles the tap. Once the chain reaches SwiftUI, only UIKit controls and inputs below that point
    // count (UIKit islands inside SwiftUI): SwiftUI internals and the UIKit containers around a hosting view say
    // nothing about the element, so they never name it, label it or call the tap dead.
    static func handler(_ chain: [ChainView]) -> (index: Int?, swiftUI: Bool) {
        if let k = chain.firstIndex(where: \.swiftUI) {
            return (chain[..<k].firstIndex { $0.input || $0.control }, true)
        }
        return (chain.firstIndex { $0.interactive || $0.input }, false)
    }
}

// Touches waiting for identity. add returns true when the caller has to schedule the drain (one per burst).
final class TouchQueue<W: AnyObject> {
    private var items: [PendingTouch<W>] = []
    private var scheduled = false

    init() {
        items.reserveCapacity(8)
    }

    func add(_ window: W, start: CGPoint, end: CGPoint, duration: Double, ts: Int, screen: String?, tag: TagHit?, shape: TouchShape = TouchShape()) -> Bool {
        if items.count < 32 { items.append(PendingTouch(window: window, start: start, end: end, duration: duration, ts: ts, screen: screen, tag: tag, shape: shape)) }
        if scheduled { return false }
        scheduled = true
        return true
    }

    func take() -> [PendingTouch<W>] {
        scheduled = false
        let out = items
        items.removeAll(keepingCapacity: true)
        return out
    }
}

struct AXCandidate {
    var frame: CGRect
    var interactive: Bool
}

struct AXRootFrame {
    var frame: CGRect
    var nodes: [AXCandidate]
}

enum AXPick {
    // roots are front-most first. The first root that contains the point decides, so a presented sheet wins over the
    // screen under it; inside it the smallest interactive element wins, else the smallest element. node is nil when the
    // root has no element there (a tap on empty space in that root).
    static func pick(_ roots: [AXRootFrame], at p: CGPoint) -> (root: Int, node: Int?)? {
        guard let r = roots.firstIndex(where: { $0.frame.contains(p) }) else { return nil }
        var best: (i: Int, area: CGFloat, act: Bool)?
        for (i, n) in roots[r].nodes.enumerated() where n.frame.contains(p) {
            let area = n.frame.width * n.frame.height
            if let b = best, (b.act && !n.interactive) || (b.act == n.interactive && area >= b.area) { continue }
            best = (i, area, n.interactive)
        }
        return (r, best?.i)
    }
}

// FNV-1a 32 over UTF-16 code units, like the reference's charCodeAt loop.
func fnv1a(_ s: String) -> UInt32 {
    var h: UInt32 = 0x811c_9dc5
    for u in s.utf16 { h = (h ^ UInt32(u)) &* 0x0100_0193 }
    return h
}

// The UI-state fingerprint (PROTOCOL.md 4.1 state): the sorted, deduped element keys joined with newlines, FNV-1a 32 as
// 8 lowercase hex characters, and the set size.
func fingerprint(_ keys: [String]) -> (h: String, n: Int) {
    var s = ""
    var n = 0
    var last: String?
    for k in keys.sorted() where k != last {
        s += k + "\n"
        n += 1
        last = k
    }
    let hex = String(fnv1a(s), radix: 16)
    return (String(repeating: "0", count: 8 - hex.count) + hex, n)
}

// When the next fingerprint walk runs: ms after the interaction, debounced up to 1 s after the first kick of a burst, and
// never sooner than gap after the last walk (1 s, or 1000 x the last walk's ms). Times in seconds.
func walkTime(now: Double, after: Double, firstKick: Double, lastWalk: Double, gap: Double) -> Double {
    max(min(now + after, firstKick + 1), lastWalk + gap)
}
