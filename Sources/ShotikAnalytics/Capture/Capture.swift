// Automatic capture on UIKit, swizzle-free. Touches: one passive gesture recognizer per window (never recognizes, cancels
// nothing, delays nothing) follows each touch from first pointer down to last pointer up; on touch end it only queues the
// points, the time, the touch's shape and a weak window, and one coalesced main-queue block classifies it (tap, long,
// swipe, pan, pinch or scroll, TouchRule in Pick.swift) and resolves identity after the event (Element.identify, capped
// at 2 ms). A scroll is read from the UIScrollView once its offset settles. Windows: found through scene and window notifications. Screens: the top view controller,
// checked after touches end and on scene activation (debounced), named by its title or class. Scroll depth: sampled
// from the scroll view under a drag when the finger lifts (no KVO). UI-state fingerprints: a walk of the key window
// after taps, swipes, scrolls and screen changes (debounced, never while a finger is down). Fields: the text input
// begin / change / end editing notifications. Replay: a walk of the key window (ReplayWalker) after screen changes,
// interactions, settled scrolls and state changes, at most once per second and never while a finger is down; the diff is
// built on the SDK queue. Lifecycle: open/close with a background task around the final flush.

#if canImport(UIKit) && !os(watchOS)
import ShotikCore
import UIKit

@MainActor
final class Capture: NSObject {
    static let shared = Capture()

    private var installed = false
    private var lifecycleInstalled = false
    private var screenCheck: DispatchWorkItem?
    private var autoScreen: String?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var snapWork: DispatchWorkItem?
    private var axWork: DispatchWorkItem?
    private let touches = TouchQueue<UIWindow>()
    private var walkWork: DispatchWorkItem?
    private var firstKick: CFTimeInterval = 0
    private var lastWalk: CFTimeInterval = 0
    private var walkGap: CFTimeInterval = 1
    private var loud = false
    private var focus: FieldSpan?
    private var settling: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var capWork: DispatchWorkItem?
    private var capAt: CFTimeInterval = 0
    private var capAgain = false
    private var lastCap: CFTimeInterval = 0
    private var capGap: CFTimeInterval = 1
    var fingerDown = false
    // Main-thread time spent in the synchronous part of the tap handler, for the perf budget (ms).
    private(set) var tapCost: [Double] = []

    func installLifecycleOnly() {
        guard !lifecycleInstalled else { return }
        lifecycleInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(didBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        if UIApplication.shared.applicationState != .background { Shotik.queue.async { AnalyticsHub.shared.becameActive() } }
    }

    func install() {
        installLifecycleOnly()
        guard !installed else { return }
        installed = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(sceneActive), name: UIScene.didActivateNotification, object: nil)
        nc.addObserver(self, selector: #selector(windowChanged(_:)), name: UIWindow.didBecomeVisibleNotification, object: nil)
        nc.addObserver(self, selector: #selector(windowChanged(_:)), name: UIWindow.didBecomeKeyNotification, object: nil)
        for (began, changed, ended) in [(UITextField.textDidBeginEditingNotification, UITextField.textDidChangeNotification, UITextField.textDidEndEditingNotification),
                                        (UITextView.textDidBeginEditingNotification, UITextView.textDidChangeNotification, UITextView.textDidEndEditingNotification)]
        {
            nc.addObserver(self, selector: #selector(editBegan(_:)), name: began, object: nil)
            nc.addObserver(self, selector: #selector(edited(_:)), name: changed, object: nil)
            nc.addObserver(self, selector: #selector(editEnded(_:)), name: ended, object: nil)
        }
        attachAll()
        scheduleScreenCheck(0.3)
        scheduleAXRebuild(0.6)
        kick(0.7)
    }

    @objc private func didBecomeActive() {
        Shotik.queue.async { AnalyticsHub.shared.becameActive() }
        if installed {
            scheduleScreenCheck(0.3)
            scheduleAXRebuild(0.6)
        }
    }

    @objc private func didEnterBackground() {
        endField()
        let app = UIApplication.shared
        if bgTask == .invalid {
            bgTask = app.beginBackgroundTask(withName: "ai.shotik.flush") { [weak self] in self?.endTask() }
        }
        Shotik.queue.async {
            AnalyticsHub.shared.wentToBackground {
                DispatchQueue.main.async { MainActor.assumeIsolated { Capture.shared.endTask() } }
            }
        }
    }

    private func endTask() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    @objc private func sceneActive() {
        attachAll()
        scheduleScreenCheck(0.3)
    }

    @objc private func windowChanged(_ n: Notification) {
        if let w = n.object as? UIWindow { attach(w) }
        scheduleScreenCheck(0.3)
    }

    private func attachAll() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for w in scene.windows { attach(w) }
        }
    }

    private func attach(_ w: UIWindow) {
        let cls = NSStringFromClass(type(of: w))
        if cls.contains("Keyboard") || cls.contains("TextEffects") { return }
        if w.gestureRecognizers?.contains(where: { $0 is TapRecognizer }) == true { return }
        w.addGestureRecognizer(TapRecognizer())
        if w.isKeyWindow || keyWindow == nil { ShotikDevice.setWindowSize(width: w.bounds.width, height: w.bounds.height) }
    }

    var keyWindow: UIWindow? {
        var any: UIWindow?
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for w in scene.windows {
                if w.isKeyWindow { return w }
                if any == nil, !w.isHidden { any = w }
            }
        }
        return any
    }

    // MARK: Touches

    // The touch path: queue and return. The screen and the tag are read now, before the tap's action can navigate. A tap
    // or long press takes the tag under its end point, a one-pointer move the one where it started.
    func touchEnded(window: UIWindow, from start: CGPoint, to end: CGPoint, duration: TimeInterval, shape: TouchShape = TouchShape()) {
        let t0 = CACurrentMediaTime()
        let still = max(shape.far, Double(hypot(end.x - start.x, end.y - start.y))) <= 12
        let tag = shape.n == 1 ? TagRegistry.hit(window, still ? end : start) : nil
        if touches.add(window, start: start, end: end, duration: duration, ts: Int(Date().timeIntervalSince1970 * 1000), screen: ScreenMirror.current, tag: tag,
                       shape: shape)
        {
            DispatchQueue.main.async { MainActor.assumeIsolated { Capture.shared.drain() } }
        }
        if tapCost.count < 2000 { tapCost.append((CACurrentMediaTime() - t0) * 1000) }
    }

    // After the event: each touch's class, then identity for taps and gestures, a settle read for scrolls, scroll depth
    // for drags, and the fingerprint walk and replay capture they schedule.
    private func drain() {
        let batch = touches.take()
        guard !batch.isEmpty else { return }
        scheduleScreenCheck(0.45)
        for t in batch {
            guard let window = t.window else { continue }
            let t0 = CACurrentMediaTime()
            let dx = Double(t.end.x - t.start.x)
            let dy = Double(t.end.y - t.start.y)
            let ms = t.duration * 1000
            let hz = abs(dx) > abs(dy)
            let moved = max(t.shape.far, hypot(dx, dy)) > (t.shape.cancel ? 3 : 12)
            let host = moved && t.shape.n == 1 ? Element.scrollHost(window.hitTest(t.start, with: nil), hz: hz) : nil
            let kind = TouchRule.classify(dx: dx, dy: dy, ms: ms, shape: t.shape, scrolls: host != nil)
            if kind == .none { continue }
            if moved && t.shape.n == 1 && !t.shape.cancel { dragged(window, from: t.start, dy: CGFloat(dy)) }
            switch kind {
            case .tap:
                let size = window.bounds.size
                guard size.width > 0, size.height > 0 else { continue }
                let nx = Int((t.end.x / size.width * 1000).rounded())
                let ny = Int((t.end.y / size.height * 1000).rounded())
                Capture.emit(Element.identify(window: window, point: t.end, tag: t.tag), x: t.end.x, y: t.end.y, nx: nx, ny: ny, ts: t.ts, screen: t.screen)
                kick(0.4)
                capture(0.3, again: true)
            case .scroll:
                kick(hz ? 0.6 : 0.8, quiet: !hz)
                if let host { settle(host, hz: hz, ts: t.ts, screen: t.screen) }
            default:
                let d = Element.identify(window: window, point: kind == .long ? t.end : t.start, tag: t.tag)
                var g = Gesture(kind: .long, dx: dx, dy: dy, ms: ms, el: d.el, id: d.id, ts: t.ts - Int(ms.rounded()), screen: t.screen)
                switch kind {
                case .pinch:
                    let (c0, c1) = (t.shape.c0 ?? .zero, t.shape.c ?? .zero)
                    g.kind = .pinch
                    g.sc = t.shape.scale
                    g.dir = g.sc! > 1 ? .pinchOut : .pinchIn
                    g.dx = Double(c1.x - c0.x)
                    g.dy = Double(c1.y - c0.y)
                case .swipe, .pan:
                    g.kind = kind == .swipe ? .swipe : .pan
                    g.dir = TouchRule.direction(dx: dx, dy: dy)
                default:
                    break
                }
                let gesture = g
                Shotik.queue.async { AnalyticsHub.shared.client?.gesture(gesture) }
                if kind == .swipe || kind == .pan { kick(hz ? 0.6 : 0.8, quiet: !hz) } else { kick(0.4) }
                capture(0.3, again: true)
            }
            let cost = (CACurrentMediaTime() - t0) * 1000
            Shotik.queue.async { AnalyticsHub.shared.client?.measure(.tap, cost) }
        }
        scheduleAXRebuild(0.5)
    }

    // A scrolled container: read 0.6 s after the touch, then every 0.3 s until two reads agree (at most 8 more reads,
    // so momentum has settled). Nothing is sent when the screen changed before the read. A new touch on the same
    // container restarts it.
    private func settle(_ sv: UIScrollView, hz: Bool, ts: Int, screen: String?, prev: Double? = nil, n: Int = 0) {
        let k = ObjectIdentifier(sv)
        settling[k]?.cancel()
        let item = DispatchWorkItem { [weak self, weak sv] in
            MainActor.assumeIsolated {
                guard let self, let sv else { return }
                self.settling[k] = nil
                guard ScreenMirror.current == screen else { return }
                let r = Element.offset(sv, hz: hz)
                if let p = prev, abs(r.off - p) < 1 || n >= 8 {
                    let c = Element.container(sv)
                    let page = sv.isPagingEnabled ? r.vis : nil
                    Shotik.queue.async {
                        guard AnalyticsHub.shared.client?.scrolled(el: c.el, id: c.id, off: r.off, len: r.len, vis: r.vis, hz: hz, page: page, ts: ts, screen: screen) == true
                        else { return }
                        DispatchQueue.main.async { MainActor.assumeIsolated { Capture.shared.capture(0) } }
                    }
                    return
                }
                self.settle(sv, hz: hz, ts: ts, screen: screen, prev: r.off, n: n + 1)
            }
        }
        settling[k] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (prev == nil ? 0.6 : 0.3), execute: item)
    }

    // MARK: Replay

    // Schedules a replay capture after a trigger: at most one per capGap (1 s, or 500 x the last capture's ms). A screen
    // change (key) reschedules to its own time; again: after a capture that found changes, look once more 0.7 s later.
    func capture(_ after: TimeInterval, key: Bool = false, again: Bool = false) {
        guard installed, ReplayMirror.on else { return }
        let now = CACurrentMediaTime()
        let at = max(now + after, lastCap + capGap)
        if let w = capWork {
            if !key && capAt <= at {
                capAgain = capAgain || again
                return
            }
            w.cancel()
        }
        capAt = at
        capAgain = again
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.snapReplay() }
        }
        capWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, at - now), execute: item)
    }

    private func snapReplay() {
        capWork = nil
        if fingerDown { return capture(0.3, again: capAgain) }
        let again = capAgain
        capAgain = false
        guard let w = keyWindow else { return }
        let t0 = CACurrentMediaTime()
        let walk = ReplayWalker.walk(w)
        let ms = (CACurrentMediaTime() - t0) * 1000
        lastCap = CACurrentMediaTime()
        capGap = max(1, ms * 0.5)
        let width = Int(w.bounds.width.rounded())
        let height = Int(w.bounds.height.rounded())
        Shotik.queue.async {
            guard let a = AnalyticsHub.shared.client else { return }
            let t1 = DispatchTime.now().uptimeNanoseconds
            let made = a.replayFrame(ReplayWalk(screen: a.currentScreen ?? "", w: width, h: height, nodes: walk.nodes, scroll: walk.scroll))
            a.measure(.walk, ms + Double(DispatchTime.now().uptimeNanoseconds - t1) / 1e6)
            if made && again { DispatchQueue.main.async { MainActor.assumeIsolated { Capture.shared.capture(0.7) } } }
        }
    }

    private func dragged(_ window: UIWindow, from start: CGPoint, dy: CGFloat) {
        AXCache.invalidate()
        let sv = Element.scrollView(window.hitTest(start, with: nil))
        let depth = sv.flatMap(Capture.depth)
        Shotik.queue.async { AnalyticsHub.shared.client?.scroll(depth: depth, drag: Double(dy)) }
        guard let sv else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak sv] in
            guard let sv else { return }
            let d = Capture.depth(sv)
            Shotik.queue.async { AnalyticsHub.shared.client?.scroll(depth: d, drag: 0) }
        }
    }

    // The Support widget opened or closed: its elements replace the screen's.
    func overlayChanged() {
        AXCache.invalidate()
        scheduleAXRebuild(0.6)
    }

    // Reads the accessibility elements when the app is idle, so the next tap finds them cached.
    private func scheduleAXRebuild(_ delay: TimeInterval) {
        guard installed else { return }
        axWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let w = self?.keyWindow else { return }
                AXCache.build(w)
            }
        }
        axWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    static func depth(_ sv: UIScrollView) -> Double? {
        let h = sv.contentSize.height
        guard h > 0 else { return nil }
        return Double((sv.contentOffset.y + sv.bounds.height - sv.adjustedContentInset.bottom) / h)
    }

    nonisolated static func emit(_ d: Element.Found, x: CGFloat, y: CGFloat, nx: Int, ny: Int, ts: Int, screen touched: String?) {
        let tap = Tap(el: d.el, id: d.id, label: d.label, x: Double(x), y: Double(y), nx: nx, ny: ny, dead: d.dead, input: d.input, masked: d.masked, ts: ts,
                      screen: touched)
        Shotik.queue.async { AnalyticsHub.shared.client?.tap(tap) }
    }

    // MARK: UI state

    // Schedules a fingerprint walk after an interaction (walkTime in Pick.swift). quiet: only vertical scrolls since the
    // last walk, so it moves the baseline without sending a state.
    func kick(_ after: TimeInterval, quiet: Bool = false) {
        guard installed else { return }
        let now = CACurrentMediaTime()
        if !quiet { loud = true }
        if let w = walkWork { w.cancel() } else { firstKick = now }
        let at = walkTime(now: now, after: after, firstKick: firstKick, lastWalk: lastWalk, gap: walkGap)
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.walkState() }
        }
        walkWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, at - now), execute: item)
    }

    private func walkState() {
        walkWork = nil
        if fingerDown { return kick(0.3, quiet: !loud) }
        let quiet = !loud
        loud = false
        guard let w = keyWindow else { return }
        let t0 = CACurrentMediaTime()
        let fp = Fingerprint.walk(w)
        let ms = (CACurrentMediaTime() - t0) * 1000
        lastWalk = CACurrentMediaTime()
        walkGap = min(30, max(1, ms))
        Shotik.queue.async {
            guard let a = AnalyticsHub.shared.client else { return }
            if fp != nil { a.measure(.fp, ms) }
            if a.uiState(fp?.h, n: fp?.n ?? 0, quiet: quiet) { DispatchQueue.main.async { MainActor.assumeIsolated { Capture.shared.capture(0) } } }
        }
    }

    // MARK: Fields

    private struct FieldSpan {
        weak var view: UIView?
        var id: String?
        var el: String
        var secure: Bool
        var ts: Int
        var screen: String?
        var edits = 0
    }

    @objc private func editBegan(_ n: Notification) {
        guard let v = n.object as? UIView else { return }
        endField()
        let id = v.accessibilityIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        focus = FieldSpan(view: v, id: id, el: "TextInput" + (id.map { "#" + $0 } ?? ""), secure: (v as? UITextField)?.isSecureTextEntry == true,
                          ts: Int(Date().timeIntervalSince1970 * 1000), screen: ScreenMirror.current)
    }

    @objc private func edited(_ n: Notification) {
        if let v = n.object as? UIView, v === focus?.view { focus?.edits += 1 }
    }

    @objc private func editEnded(_ n: Notification) {
        if let v = n.object as? UIView, v === focus?.view { endField() }
    }

    // One field event per focus span: it ends on blur, on a screen change and on background. Only whether the input
    // holds text is read, never the text.
    private func endField() {
        guard let f = focus else { return }
        focus = nil
        let filled = (f.view as? UIKeyInput)?.hasText == true
        let ms = Double(Int(Date().timeIntervalSince1970 * 1000) - f.ts)
        let (id, el, ts, screen, edits) = (f.id, f.el, f.ts, f.screen, f.secure ? nil : f.edits)
        Shotik.queue.async { AnalyticsHub.shared.client?.field(id: id, el: el, ts: ts, ms: ms, edits: edits, filled: filled, screen: screen) }
    }

    // MARK: Screens

    func scheduleScreenCheck(_ delay: TimeInterval) {
        guard installed else { return }
        screenCheck?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.checkScreen() }
        }
        screenCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func checkScreen() {
        guard let w = keyWindow, let root = w.rootViewController else { return }
        ShotikDevice.setWindowSize(width: w.bounds.width, height: w.bounds.height)
        guard !ScreenNames.recentlyManual, let name = Screens.name(Screens.top(root), allowHosting: !ScreenNames.everManual), name != autoScreen else { return }
        autoScreen = name
        Shotik.queue.async {
            AnalyticsHub.shared.client?.screenView(name)
            Capture.screenChanged(name)
        }
    }

    // MARK: Wireframes

    // Called on the SDK queue after a screen change: an open field span ends, the new screen's fingerprint baseline is
    // walked, and when this session records wireframes the window is walked ~0.9 s later.
    nonisolated static func screenChanged(_ name: String) {
        let snap = AnalyticsHub.shared.client?.wantsSnapshot(name) == true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let c = Capture.shared
                if snap { c.queueSnapshot(name) }
                guard c.installed else { return }
                c.endField()
                c.kick(0.7)
                c.capture(0.6, key: true)
            }
        }
    }

    private func queueSnapshot(_ name: String) {
        snapWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.takeSnapshot(name) }
        }
        snapWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: item)
    }

    private func takeSnapshot(_ name: String) {
        guard let w = keyWindow else { return }
        let nodes = WireframeWalker.walk(w)
        guard !nodes.isEmpty else { return }
        let width = Int(w.bounds.width.rounded())
        let height = Int(w.bounds.height.rounded())
        let dark = w.traitCollection.userInterfaceStyle == .dark
        Shotik.queue.async {
            guard let a = AnalyticsHub.shared.client, a.currentScreen == name else { return }
            a.snapshot(screen: name, w: width, h: height, dark: dark, nodes: nodes)
        }
    }
}

// Sees every touch in its window and lets it through: never recognizes, never cancels or delays touches, never
// prevents another recognizer. It follows one touch from the first pointer down to the last pointer up: the farthest a
// single pointer moved, how many were down at once, and a pinch's first two pointers.
final class TapRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private var start: (point: CGPoint, time: TimeInterval)?
    private var live: [UITouch] = []
    private var shape = TouchShape()

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let w = view else { return }
        Capture.shared.fingerDown = true
        if start == nil, let t = touches.first {
            start = (t.location(in: w), t.timestamp)
            shape = TouchShape()
        }
        for t in touches where !live.contains(where: { $0 === t }) { live.append(t) }
        shape.n = max(shape.n, live.count)
        if live.count > 1 { shape.pinch(live[0].location(in: w), live[1].location(in: w)) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let s = start, let w = view else { return }
        if shape.n > 1 {
            if live.count > 1 { shape.pinch(live[0].location(in: w), live[1].location(in: w)) }
            return
        }
        guard let t = touches.first else { return }
        let p = t.location(in: w)
        shape.far = max(shape.far, Double(hypot(p.x - s.point.x, p.y - s.point.y)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        lift(touches, cancel: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        lift(touches, cancel: true)
    }

    // The last pointer up ends the touch; a cancel (the system took the touch away) is reported as one.
    private func lift(_ touches: Set<UITouch>, cancel: Bool) {
        live.removeAll { touches.contains($0) }
        if cancel { shape.cancel = true }
        guard live.isEmpty else { return }
        if let s = start, let t = touches.first, let w = view as? UIWindow {
            Capture.shared.touchEnded(window: w, from: s.point, to: t.location(in: w), duration: t.timestamp - s.time, shape: shape)
        }
        start = nil
        state = .failed
        Capture.shared.fingerDown = false
    }

    override func reset() {
        start = nil
        live = []
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#else
enum Capture {
    static func screenChanged(_ name: String) {}
}
#endif
