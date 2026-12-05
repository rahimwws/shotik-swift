// The app-facing analytics API. Every call hops to the SDK queue and returns at once; calls made before Shotik.configure
// are held (up to 500) and replayed in order. Automatic capture (taps, screens, stalls, crashes, StoreKit, network) is
// installed right after configure, never inside it.

import Foundation
import ShotikCore
#if canImport(StoreKit)
import StoreKit
#endif

@objc(ShotikAnalyticsModule)
public final class ShotikAnalyticsModule: NSObject, ShotikModule {
    public static func shotikStart() { AnalyticsHub.shared.start() }
    public static func shotikReset() { AnalyticsHub.shared.client?.reset() }
}

final class AnalyticsHub: @unchecked Sendable {
    static let shared = AnalyticsHub()

    var client: Analytics?
    private var held: [@Sendable (Analytics) -> Void] = []
    private var foreground = false
    private var observing = false
    private(set) var config: ShotikConfig?

    func start() {
        guard let cfg = Shotik.config else { return }
        if let c = client, c.appKey == cfg.appKey, c.serverUrl == cfg.serverUrl { return }
        let lastScreen = client?.currentScreen
        client?.stop()
        let wasForeground = foreground
        foreground = false
        config = cfg
        Health.setExtra(cfg.healthTerms)
        #if canImport(Network)
        if cfg.replay && cfg.replayWifiOnly { WifiMonitor.shared.start() }
        let wifi: @Sendable () -> Bool = { WifiMonitor.shared.onWifi }
        #else
        let wifi: @Sendable () -> Bool = { false }
        #endif
        let c = Analytics(appKey: cfg.appKey, serverUrl: cfg.serverUrl, consent: cfg.consent, snapshots: cfg.snapshots, flushMs: cfg.flushMs,
                          sessionTimeoutMs: cfg.sessionTimeoutMs, debug: cfg.debug, replay: cfg.replay, wifiOnly: cfg.replayWifiOnly, wifi: wifi)
        client = c
        Shotik.analytics = c
        CrashHandler.install()
        if cfg.autoCapture { Net.install(skip: cfg.serverUrl) }
        let pending = held
        held = []
        #if canImport(UIKit) && !os(watchOS)
        observeLifecycle()
        if cfg.autoCapture {
            let labels = cfg.labels
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Element.labels = labels
                    Capture.shared.install()
                }
            }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { Capture.shared.installLifecycleOnly() } }
        }
        #else
        observeLifecycle()
        becameActive()
        #endif
        for fn in pending { fn(c) }
        if let lastScreen, c.currentScreen == nil { c.screenView(lastScreen) }
        if wasForeground { becameActive() }
        #if canImport(StoreKit)
        if cfg.autoCapture, #available(iOS 15.0, macOS 12.0, *) { StoreKitWatcher.shared.start() }
        #endif
    }

    func run(_ work: @escaping @Sendable (Analytics) -> Void) {
        Shotik.queue.async {
            let hub = AnalyticsHub.shared
            if let c = hub.client { work(c) } else if hub.held.count < 500 { hub.held.append(work) }
        }
    }

    // On the SDK queue.
    func becameActive() {
        guard !foreground, let c = client else { return }
        foreground = true
        c.foreground()
        Watchdog.shared.start()
        #if canImport(StoreKit)
        if config?.autoCapture == true, #available(iOS 15.0, macOS 12.0, *) { StoreKitWatcher.shared.scanSoon() }
        #endif
    }

    // On the SDK queue. done runs when the upload settled.
    func wentToBackground(_ done: @escaping @Sendable () -> Void) {
        guard foreground, let c = client else { return done() }
        foreground = false
        Watchdog.shared.stop()
        c.background(done)
    }

    private func observeLifecycle() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(forName: Shotik.overlayNotification, object: nil, queue: nil) { n in
            guard let name = n.userInfo?["name"] as? String, let open = n.userInfo?["open"] as? Bool else { return }
            AnalyticsHub.shared.run { $0.overlay(name, open: open) }
            #if canImport(UIKit) && !os(watchOS)
            DispatchQueue.main.async { MainActor.assumeIsolated { Capture.shared.overlayChanged() } }
            #endif
        }
        #if !(canImport(UIKit) && !os(watchOS))
        let nc = NotificationCenter.default
        nc.addObserver(forName: Notification.Name("NSApplicationDidBecomeActiveNotification"), object: nil, queue: nil) { _ in
            Shotik.queue.async { AnalyticsHub.shared.becameActive() }
        }
        nc.addObserver(forName: Notification.Name("NSApplicationDidResignActiveNotification"), object: nil, queue: nil) { _ in
            Shotik.queue.async { AnalyticsHub.shared.wentToBackground {} }
        }
        #endif
    }
}

public enum ShotikAnalytics {
    // Same as Shotik.configure: starts Analytics (and Support when linked).
    public static func configure(appKey: String, serverUrl: String? = nil) {
        Shotik.configure(appKey: appKey, serverUrl: serverUrl)
    }

    // A custom event. Props are free-form; never put personal data in them.
    public static func track(_ name: String, _ props: JSONObject? = nil) {
        AnalyticsHub.shared.run { $0.track(name, props) }
    }

    // A screen view by name; .shotikScreen("Paywall") in SwiftUI calls this.
    public static func screen(_ name: String) {
        ScreenNames.manual()
        ScreenMirror.set(name)
        let t0 = DispatchTime.now().uptimeNanoseconds
        AnalyticsHub.shared.run { a in
            a.screenView(name)
            Capture.screenChanged(name)
        }
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
                AnalyticsHub.shared.run { $0.screenReady(ms) }
            }
        }
    }

    public static func identify(_ userId: String?, traits: JSONObject? = nil) {
        AnalyticsHub.shared.run { $0.identify(userId, traits: traits) }
    }

    // Any store: price in major units (4.99), ISO 4217 currency.
    public static func purchase(product: String, status: PurchaseStatus, price: Double? = nil, currency: String? = nil, store: String = "app_store",
                                trial: Bool = false)
    {
        AnalyticsHub.shared.run { $0.purchase(product: product, status: status, price: price, currency: currency, store: store, trial: trial) }
    }

    // A paywall shown: id is the paywall (a placement, an offering id or the screen); exp and arm name the A/B test and the
    // variant (for RevenueCat Experiments, the offering the user got). Screens named like a paywall are reported on their own.
    public static func paywall(_ id: String, exp: String? = nil, arm: String? = nil) {
        AnalyticsHub.shared.run { $0.paywall(id, exp: exp, arm: arm) }
    }

    // The store sheet's outcome for one buy tap: priceString is the store's localized price as shown (at most 32 characters),
    // code the error code on failed and notShown, storefront the store's country code (ISO 3166 alpha-2 or alpha-3).
    public static func sheet(product: String, outcome: SheetOutcome, priceString: String? = nil, currency: String? = nil, code: String? = nil,
                             storefront: String? = nil, store: String = "app_store")
    {
        AnalyticsHub.shared.run { $0.purchase(product: product, status: outcome.status, currency: currency, store: store, priceString: priceString, code: code, storefront: storefront) }
    }

    public static func error(_ error: Error, fatal: Bool = false) {
        let name = String(describing: type(of: error))
        let message = String(describing: error)
        let stack = Thread.callStackSymbols.dropFirst()
        AnalyticsHub.shared.run { $0.error(name: name, message: message, stack: Array(stack), fatal: fatal) }
    }

    public static func setConsent(_ consent: ShotikConsent) {
        AnalyticsHub.shared.run { $0.setConsent(consent) }
    }

    public static func optIn() { setConsent(.granted) }
    public static func optOut() { setConsent(.denied) }

    // Sign-out: a new anonymous id and session for Analytics and Support.
    public static func reset() { Shotik.reset() }

    // Right to be forgotten, for a user's data deletion request: drops what is still on the device, has the server delete
    // everything recorded for this install (events, wireframes, replay) and starts over as a new anonymous install.
    // Consent doesn't gate it. false when the server can't be reached (the id is kept, so call it again to retry) or
    // before configure.
    @discardableResult
    public static func forget() async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            Shotik.queue.async {
                guard let a = AnalyticsHub.shared.client else { return c.resume(returning: false) }
                a.forget { c.resume(returning: $0) }
            }
        }
    }

    public static func flush() { AnalyticsHub.shared.run { $0.flush() } }

    // One test event (shotik_test) sent now: Shotik shows "Test event received" and never counts it. Use it to check the key
    // and the server URL after the install.
    public static func sendTestEvent() { AnalyticsHub.shared.run { $0.sendTestEvent() } }

    #if canImport(UIKit) && !os(watchOS)
    // Main-thread time of the synchronous tap handler per tap (ms, first 2000 taps), for the perf budget.
    @_spi(Diagnostics) @MainActor public static var tapHandlerMs: [Double] { Capture.shared.tapCost }
    #endif

    // Current ids (blocks briefly on the SDK queue; avoid in hot paths).
    public static var ids: (anonymousId: String, sessionId: String, userId: String?)? {
        Shotik.sync { AnalyticsHub.shared.client?.ids }
    }

    #if canImport(StoreKit)
    // Wraps Product.purchase(): records start and shown (the sheet), then done, cancel, pending or fail with the store's code. Purchases made without it are still captured
    // from StoreKit's transaction history.
    @available(iOS 15.0, macOS 12.0, *)
    @MainActor
    public static func purchase(product: Product, result: () async throws -> Product.PurchaseResult) async throws -> Product.PurchaseResult {
        let info = await StoreKitWatcher.info(product)
        let sf = await Storefront.current?.countryCode
        purchase(product: product.id, status: .start, price: info.price, currency: info.currency)
        sheet(product: product.id, outcome: .shown, priceString: product.displayPrice, currency: info.currency, storefront: sf)
        do {
            let r = try await result()
            switch r {
            case .success(let v):
                if case .verified(let t) = v { await StoreKitWatcher.shared.record(t, fallback: info) }
            case .userCancelled:
                purchase(product: product.id, status: .cancel, price: info.price, currency: info.currency)
            case .pending:
                sheet(product: product.id, outcome: .pending, priceString: product.displayPrice, currency: info.currency, storefront: sf)
            @unknown default:
                break
            }
            return r
        } catch {
            sheet(product: product.id, outcome: .failed, priceString: product.displayPrice, currency: info.currency, code: String((error as NSError).code), storefront: sf)
            throw error
        }
    }
    #endif
}

// Whether the app names its own screens; automatic names step aside for a second after a manual one.
enum ScreenNames {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastManual: UInt64 = 0

    static func manual() {
        lock.lock()
        lastManual = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    static var recentlyManual: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastManual != 0 && DispatchTime.now().uptimeNanoseconds - lastManual < 1_000_000_000
    }

    static var everManual: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastManual != 0
    }
}
