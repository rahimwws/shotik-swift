// The app-facing singleton. Every call hops to the SDK queue and returns at once. Calls made before Shotik.configure (an
// auth listener at launch, a push token) are held and applied when it runs, like the reference's support.ts.

import Foundation
import ShotikCore

@objc(ShotikSupportModule)
public final class ShotikSupportModule: NSObject, ShotikModule {
    public static func shotikStart() { SupportHub.shared.start() }
    public static func shotikReset() { SupportHub.shared.client?.reset() }
}

final class SupportHub: @unchecked Sendable {
    static let shared = SupportHub()

    var client: SupportClient?
    var options = SupportOptions()
    private var storeKitSent = false
    private var held: (user: UserInfo?, push: (String?, String)?, open: Bool, conversation: String?) = (nil, nil, false, nil)
    private var observing = false

    private let lock = NSLock()
    private var observers: [Int: @MainActor (SupportState) -> Void] = [:]
    private var nextObserver = 0
    private var latest = SupportState()
    private var deliverScheduled = false
    // What the widget may offer as a button, read on main (canRun).
    private var runnable: (host: Bool, appStoreId: String?, links: Bool) = (false, nil, false)

    func start() {
        guard let cfg = Shotik.config else { return }
        if let c = client, c.appKey == cfg.appKey, c.serverUrl == cfg.serverUrl { return }
        client?.stop()
        let c = SupportClient(appKey: cfg.appKey, serverUrl: cfg.serverUrl, options: wrapped(options))
        client = c
        c.subscribe { [weak self] s in self?.publish(s) }
        if let p = held.push { c.setPushToken(p.0, platform: p.1) }
        if let u = held.user { c.identify(u) }
        if held.open { c.open(held.conversation) }
        held = (nil, nil, false, nil)
        c.ensureIdentified()
        observeLifecycle()
        readStoreKit()
    }

    // Host hooks run on main and their answers come back to the SDK queue. Hooks left nil fall back to the StoreKit and
    // UIKit built-ins where the platform has them.
    func wrapped(_ o: SupportOptions) -> SupportOptions {
        var w = o
        #if canImport(StoreKit) && os(iOS) && !targetEnvironment(macCatalyst)
        let h = SupportOptions(aiConsent: o.aiConsent, appStoreId: o.appStoreId, storeKitSubscription: o.storeKitSubscription,
                               onAction: o.onAction ?? StoreActions.run(appStoreId: o.appStoreId), openUrl: o.openUrl ?? StoreActions.open,
                               requestReview: o.requestReview ?? StoreActions.requestReview, analytics: o.analytics)
        #else
        let h = o
        #endif
        let host = Unchecked(h)
        if h.onAction != nil {
            w.onAction = { action, done in
                let d = Unchecked(done)
                DispatchQueue.main.async { host.value.onAction?(action) { r in Shotik.queue.async { d.value(r) } } }
            }
        }
        if h.openUrl != nil { w.openUrl = { url in DispatchQueue.main.async { host.value.openUrl?(url) } } }
        if h.requestReview != nil { w.requestReview = { DispatchQueue.main.async { host.value.requestReview?() } } }
        return w
    }

    // Opt-in (SupportOptions.storeKitSubscription): the subscription from StoreKit 2, sent when it changed.
    func readStoreKit() {
        #if canImport(StoreKit) && os(iOS) && !targetEnvironment(macCatalyst)
        guard options.storeKitSubscription else { return }
        Task {
            let s = await StoreActions.subscription()
            SupportHub.shared.hold { hub in
                guard let c = hub.client, !hub.storeKitSent || c.state.subscription != s else { return }
                hub.storeKitSent = true
                c.setSubscription(s)
            }
        }
        #endif
    }

    func with(_ work: @escaping @Sendable (SupportClient) -> Void) {
        Shotik.queue.async {
            if let c = SupportHub.shared.client { work(c) }
        }
    }

    func hold(_ work: @escaping @Sendable (SupportHub) -> Void) {
        Shotik.queue.async { work(SupportHub.shared) }
    }

    func heldUser(_ u: UserInfo) { held.user = (held.user ?? UserInfo()).merged(u) }
    func heldPush(_ token: String?, _ platform: String) { held.push = (token, platform) }
    func heldOpen(_ id: String?) {
        held.open = true
        held.conversation = id
    }
    func clearHeldUser() { held.user = nil }

    // Socket only in the foreground: close on background, reconnect and catch up on active.
    private func observeLifecycle() {
        guard !observing else { return }
        observing = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: Notification.Name("UIApplicationDidBecomeActiveNotification"), object: nil, queue: nil) { _ in
            SupportHub.shared.with { $0.foreground() }
            SupportHub.shared.hold { $0.readStoreKit() }
        }
        nc.addObserver(forName: Notification.Name("UIApplicationDidEnterBackgroundNotification"), object: nil, queue: nil) { _ in
            SupportHub.shared.with { $0.disconnect() }
        }
    }

    // State fan-out to the UI: coalesced into one main-queue delivery per burst of changes.
    private func publish(_ s: SupportState) {
        lock.lock()
        latest = s
        let schedule = !deliverScheduled && !observers.isEmpty
        if schedule { deliverScheduled = true }
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { SupportHub.shared.deliver() }
        }
    }

    @MainActor
    private func deliver() {
        lock.lock()
        deliverScheduled = false
        let s = latest
        let fns = Array(observers.values)
        lock.unlock()
        for fn in fns { fn(s) }
    }

    func observe(_ fn: @escaping @MainActor (SupportState) -> Void) -> Int {
        lock.lock()
        nextObserver += 1
        let id = nextObserver
        observers[id] = fn
        let s = latest
        lock.unlock()
        DispatchQueue.main.async { MainActor.assumeIsolated { fn(s) } }
        return id
    }

    func unobserve(_ id: Int) {
        lock.lock()
        observers[id] = nil
        lock.unlock()
    }

    var current: SupportState {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func setRunnable(_ o: SupportOptions) {
        lock.lock()
        runnable = (o.onAction != nil, o.appStoreId, o.openUrl != nil)
        lock.unlock()
    }

    // The host's onAction runs every kind. Without one, the StoreKit built-ins run the store kinds, and links open when
    // there is a URL (write_review needs appStoreId; the review prompt never answers a tap).
    func canRun(_ kind: ActionKind, value: String?) -> Bool {
        lock.lock()
        let r = runnable
        lock.unlock()
        if r.host { return true }
        let link = SupportClient.fallbackUrl(SupportAction(id: kind.rawValue, kind: kind, label: "", value: value), appStoreId: r.appStoreId) != nil
        #if canImport(StoreKit) && os(iOS) && !targetEnvironment(macCatalyst)
        switch kind {
        case .custom: return false
        case .openUrl, .writeReview: return link
        default: return true
        }
        #else
        return r.links && link
        #endif
    }
}

public final class ShotikObservation: @unchecked Sendable {
    private let id: Int

    init(_ id: Int) { self.id = id }

    public func cancel() { SupportHub.shared.unobserve(id) }

    deinit { cancel() }
}

public enum ShotikSupport {
    // Same as Shotik.configure: starts Support (and Analytics when linked).
    public static func configure(appKey: String, serverUrl: String? = nil) {
        Shotik.configure(appKey: appKey, serverUrl: serverUrl)
    }

    // With v1.1 options: AI consent the app already has, the App Store id, StoreKit subscription reading, and hooks for
    // actions, links and the review prompt (they run on main; nil ones use the StoreKit built-ins).
    public static func configure(appKey: String, serverUrl: String? = nil, options: SupportOptions) {
        let o = Unchecked(options)
        SupportHub.shared.hold { hub in
            hub.options = o.value
            hub.setRunnable(o.value)
            hub.client?.options = hub.wrapped(o.value)
        }
        Shotik.configure(appKey: appKey, serverUrl: serverUrl)
    }

    // Identify after the app's own sign-in. Anonymous chats move to the signed-in user.
    public static func identify(userId: String? = nil, name: String? = nil, email: String? = nil, attributes: JSONObject? = nil) {
        let u = UserInfo(userId: userId, name: name, email: email, attributes: attributes)
        SupportHub.shared.hold { hub in
            if let c = hub.client { c.identify(u) } else { hub.heldUser(u) }
        }
    }

    // Sign-out: a new anonymous id for Support and Analytics.
    public static func reset() {
        SupportHub.shared.hold { $0.clearHeldUser() }
        Shotik.reset()
    }

    // APNs token as hex (or any provider's token string); nil clears it.
    public static func setPushToken(_ token: String?, platform: String = "ios") {
        SupportHub.shared.hold { hub in
            if let c = hub.client { c.setPushToken(token, platform: platform) } else { hub.heldPush(token, platform) }
        }
    }

    public static func setPushToken(deviceToken: Data) {
        setPushToken(deviceToken.map { String(format: "%02x", $0) }.joined(), platform: "ios")
    }

    public static func open(_ conversationId: String? = nil) {
        SupportHub.shared.hold { hub in
            guard let c = hub.client else { return hub.heldOpen(conversationId) }
            c.open(conversationId)
            if !c.hasSession && c.state.status == .idle { c.identify() }
        }
    }

    public static func close() { SupportHub.shared.with { $0.close() } }
    public static func select(_ conversationId: String?) { SupportHub.shared.with { $0.select(conversationId) } }
    public static func send(_ body: String, conversationId: String? = nil, attachments: [LocalAttachment] = []) {
        SupportHub.shared.with { $0.send(body, conversationId: conversationId, attachments: attachments) }
    }
    public static func retry(_ localId: String) { SupportHub.shared.with { $0.retry(localId) } }
    public static func handoff(_ conversationId: String) { SupportHub.shared.with { $0.handoff(conversationId) } }
    public static func markRead(_ conversationId: String) { SupportHub.shared.with { $0.markRead(conversationId) } }
    public static func pull() { SupportHub.shared.with { $0.pull() } }
    // AI-drafted replies: true lets the founder's AI draft answers, false keeps the chat person-only.
    public static func setAiConsent(_ allowed: Bool) { SupportHub.shared.with { $0.setAiConsent(allowed) } }
    // The subscription from the app's billing (RevenueCat, StoreKit); nil when there is none.
    public static func setSubscription(_ subscription: SupportSubscription?) { SupportHub.shared.with { $0.setSubscription(subscription) } }
    public static func track(_ kind: SupportEventKind, _ data: JSONObject = JSONObject(), conversationId: String? = nil) {
        SupportHub.shared.with { $0.track(kind, data, conversationId: conversationId) }
    }
    // Whether the widget can run this action here: the Rate row and the Subscription screen's rows show only what can.
    public static func canRun(_ kind: ActionKind, value: String? = nil) -> Bool { SupportHub.shared.canRun(kind, value: value) }
    // Runs an action from a message; done gets the outcome on main.
    public static func runAction(_ action: SupportAction, conversationId: String? = nil, _ done: (@MainActor @Sendable (ActionResult) -> Void)? = nil) {
        SupportHub.shared.with { c in
            c.runAction(action, conversationId: conversationId) { r in
                guard let done else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { done(r) } }
            }
        }
    }
    public static func rate(_ conversationId: String, score: Int, comment: String? = nil) {
        SupportHub.shared.with { $0.rate(conversationId, score: score, comment: comment) }
    }
    // A success moment (a goal reached, a finished lesson). The review prompt shows only when the founder's rules pass.
    public static func reviewMoment(_ name: String) { SupportHub.shared.with { _ = $0.reviewMoment(name) } }
    // A failed purchase, a rage tap or a repeated error: may show the "Something wrong?" chip.
    public static func friction(_ f: Friction) { SupportHub.shared.with { $0.friction(f) } }
    public static func openFriction() { SupportHub.shared.with { $0.openFriction() } }
    public static func dismissFriction() { SupportHub.shared.with { $0.dismissFriction() } }
    // The user took the save offer for this cancel reason: a new conversation that goes to the founder.
    public static func askForOffer(_ reason: CancelReason) { SupportHub.shared.with { $0.askForOffer(reason) } }

    // Delete my data (PROTOCOL.md 3.13): wipes the device and the install's analytics at once, then has the server erase
    // the install. .pending while that request waits for the network; it retries on its own, after a restart too.
    @discardableResult
    public static func deleteMyData() async -> EraseResult {
        await withCheckedContinuation { (c: CheckedContinuation<EraseResult, Never>) in
            SupportHub.shared.hold { hub in
                guard let client = hub.client else { return c.resume(returning: .done) }
                client.deleteMyData { c.resume(returning: $0) }
            }
        }
    }

    // Status "Couldn't connect · Retry": identify again now.
    public static func reconnect() { SupportHub.shared.with { $0.identify() } }

    // <scheme>://support (or <scheme>:support) opens the widget. Returns true when the URL was for Support.
    @discardableResult
    public static func handle(url: URL) -> Bool {
        guard url.host?.lowercased() == "support" || (url.host == nil && url.path.lowercased().hasSuffix("support")) else { return false }
        open()
        return true
    }

    // State on the main queue, coalesced; the first call delivers the current state.
    public static func observe(_ fn: @escaping @MainActor (SupportState) -> Void) -> ShotikObservation {
        ShotikObservation(SupportHub.shared.observe(fn))
    }

    // The last state the main queue saw.
    public static var state: SupportState { SupportHub.shared.current }

    // A server path (attachments) as a URL.
    public static func url(_ path: String) -> URL? {
        if path.range(of: "^[a-zA-Z]+:", options: .regularExpression) != nil { return URL(string: path) }
        return Shotik.config.flatMap { URL(string: $0.serverUrl + path) }
    }
}
