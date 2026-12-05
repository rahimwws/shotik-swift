// The app-facing entry point. configure() stores the config and hands everything else to one background serial queue:
// storage is read there, modules start there, and the network is touched only from there. On the main thread it costs a
// lock and a dispatch (measured in Tests/ShotikTests/ConfigureTests.swift and in the sample app).

import Foundation

// Sent as sdk: "swift/<version>" in the analytics device context. Releases are git tags; keep it equal to the release in
// sdk/swift/README.md (a unit test checks it).
public let SDK_VERSION = "0.3.1"

public enum ShotikConsent: String, Sendable {
    case granted, denied, pending
}

// Tap labels (PROTOCOL.md 7): a11y the element's own accessibility label or its identifier as words, visible also the
// visible text, none no labels.
public enum ShotikLabels: String, Sendable {
    case a11y, visible, none
}

public struct ShotikConfig: Sendable, Equatable {
    public var appKey: String
    // Without trailing slashes. Defaults to DEFAULT_SERVER; an empty string sends nothing.
    public var serverUrl: String
    // Analytics: nil keeps the persisted choice (default granted).
    public var consent: ShotikConsent?
    // Share of sessions that record wireframes (0...1).
    public var snapshots: Double
    public var flushMs: Int
    public var sessionTimeoutMs: Int
    // Automatic capture (taps, screens, stalls, crashes, StoreKit, network). Manual calls work either way.
    public var autoCapture: Bool
    public var debug: Bool
    public var labels: ShotikLabels
    // Wireframe replay (PROTOCOL.md 4.7); replayWifiOnly holds its uploads while the device isn't on Wi-Fi or Ethernet.
    public var replay: Bool
    public var replayWifiOnly: Bool
    // Extra words that turn a tap label into "[health]", on top of the built-in lexicon (which cannot be turned off).
    public var healthTerms: [String]

    public init(appKey: String, serverUrl: String? = nil, consent: ShotikConsent? = nil, snapshots: Double = 0.2, flushMs: Int = 10_000,
                sessionTimeoutMs: Int = 30 * 60_000, autoCapture: Bool = true, debug: Bool = false, labels: ShotikLabels = .a11y, replay: Bool = true,
                replayWifiOnly: Bool = false, healthTerms: [String] = [])
    {
        self.appKey = appKey
        var url = serverUrl ?? DEFAULT_SERVER
        while url.hasSuffix("/") { url.removeLast() }
        self.serverUrl = url
        self.consent = consent
        self.snapshots = snapshots
        self.flushMs = flushMs
        self.sessionTimeoutMs = sessionTimeoutMs
        self.autoCapture = autoCapture
        self.debug = debug
        self.labels = labels
        self.replay = replay
        self.replayWifiOnly = replayWifiOnly
        self.healthTerms = healthTerms
    }
}

// A module (Support, Analytics) that starts when configure runs. Found by its Objective-C class name, so Core never
// links a module the app did not link itself.
@objc public protocol ShotikModule: NSObjectProtocol {
    @objc static func shotikStart()
    @objc static func shotikReset()
}

// What one install shares between Support and Analytics: Delete my data erases both (PROTOCOL.md 3.13). ShotikAnalytics
// registers its client in Shotik.analytics when it starts, so the Support widget's row reaches it without the host wiring
// anything. Both methods run on the SDK queue; forget's done says whether the server deleted the install.
public protocol ErasableAnalytics: AnyObject {
    func forget(_ done: @escaping (Bool) -> Void)
    func reset()
}

public enum Shotik {
    // The install's analytics (set by ShotikAnalytics on the SDK queue, read there by Delete my data).
    nonisolated(unsafe) public static var analytics: ErasableAnalytics?

    // Every SDK state change happens on this queue.
    public static let queue: DispatchQueue = {
        let q = DispatchQueue(label: "ai.shotik.sdk", qos: .utility)
        q.setSpecific(key: queueKey, value: 1)
        return q
    }()

    static let queueKey = DispatchSpecificKey<Int>()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current: ShotikConfig?
    nonisolated(unsafe) private static var started = false

    public static var isOnQueue: Bool { DispatchQueue.getSpecific(key: queueKey) == 1 }

    // Runs work on the SDK queue now when already there (crash handlers), else synchronously.
    public static func sync<T>(_ work: () -> T) -> T {
        isOnQueue ? work() : queue.sync(execute: work)
    }

    public static var config: ShotikConfig? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public static func configure(appKey: String, serverUrl: String? = nil) {
        configure(ShotikConfig(appKey: appKey, serverUrl: serverUrl))
    }

    public static func configure(_ config: ShotikConfig) {
        lock.lock()
        let same = current == config
        current = config
        lock.unlock()
        if same { return }
        queue.async { boot() }
    }

    // Sign-out for every linked module: a new anonymous id; Support drops its session, queue and read marks, Analytics
    // flushes and starts a new session.
    public static func reset() {
        queue.async {
            for m in modules() { m.shotikReset() }
        }
    }

    static let moduleNames = ["ShotikAnalyticsModule", "ShotikSupportModule"]

    // Posted by an SDK overlay (the Support widget) when it opens or closes; userInfo ["name": String, "open": Bool].
    // Analytics treats the overlay as the current screen while it is open.
    public static let overlayNotification = Notification.Name("ai.shotik.overlay")

    static func modules() -> [ShotikModule.Type] {
        moduleNames.compactMap { NSClassFromString($0) as? ShotikModule.Type }
    }

    static func boot() {
        if Shotik.config?.debug == true { log("configure", Shotik.config?.serverUrl ?? "") }
        for m in modules() { m.shotikStart() }
    }

    // Storage used by every module; tests swap in MemoryStorage before configure.
    nonisolated(unsafe) public static var storage: ShotikStorage = SystemStorage()
    nonisolated(unsafe) public static var transport: HTTPTransport = URLSessionTransport(queue: queue)
    nonisolated(unsafe) public static var sockets: WebSocketFactory = URLSessionWebSockets(queue: queue)
    nonisolated(unsafe) public static var scheduler: Scheduler = QueueScheduler(queue: queue)

    public static func log(_ items: String...) {
        guard config?.debug == true else { return }
        print("[shotik]", items.joined(separator: " "))
    }
}

// The install's anonymous id, shared by Support and Analytics (shotik.support.anon). Queue-confined.
public final class ShotikIdentity: @unchecked Sendable {
    public static let shared = ShotikIdentity()
    private var cached: String?

    public func anonymousId(_ storage: ShotikStorage = Shotik.storage) -> String {
        if let c = cached { return c }
        if let s = storage.get(StorageKey.anon), !s.isEmpty {
            cached = s
            return s
        }
        return renew(storage)
    }

    @discardableResult
    public func renew(_ storage: ShotikStorage = Shotik.storage) -> String {
        let id = ShotikID.make("anon_")
        cached = id
        storage.set(StorageKey.anon, id)
        return id
    }

    public func forget() { cached = nil }
}

public enum ShotikID {
    // prefix + base36 time + random, like the reference's localId().
    public static func make(_ prefix: String, randomChunks: Int = 1) -> String {
        var s = prefix + String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
        for _ in 0..<randomChunks { s += chunk() }
        return s
    }

    public static func chunk() -> String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        return String((0..<8).map { _ in alphabet[Int.random(in: 0..<36)] })
    }
}

public enum StorageKey {
    public static let anon = "shotik.support.anon"
    public static let session = "shotik.support.session"
    public static let supportQueue = "shotik.support.queue"
    public static let read = "shotik.support.read"
    public static let push = "shotik.support.push"
    public static let aiConsent = "shotik.support.aiConsent"
    public static let review = "shotik.support.review"
    public static let supportErase = "shotik.support.erase"
    public static let analyticsState = "shotik.analytics.state"
    public static let analyticsQueue = "shotik.analytics.queue"
    public static let consent = "shotik.analytics.consent"
    public static let storeKit = "shotik.analytics.storekit"
    public static let purchases = "shotik.analytics.purchases"
    public static let replay = "shotik.analytics.replay"
    public static let secure: Set<String> = [session]
}

public enum Backoff {
    // Reconnect: min(30 s, 500 ms * 2^n) * uniform(0.8, 1.2).
    public static func reconnect(_ n: Int, random: Double) -> Int {
        Int((Double(min(30_000, 500 * pow2(n))) * (0.8 + random * 0.4)).rounded())
    }

    // Send retry: min(30 s, 500 ms * 2^attempts).
    public static func send(_ attempts: Int) -> Int { min(30_000, 500 * pow2(attempts)) }

    // Analytics flush interval: flushMs * 2^backoff, backoff capped at 5.
    public static func flush(_ flushMs: Int, backoff: Int) -> Int { flushMs * pow2(min(backoff, 5)) }

    static func pow2(_ n: Int) -> Int { n >= 20 ? 1 << 20 : 1 << max(0, n) }
}
