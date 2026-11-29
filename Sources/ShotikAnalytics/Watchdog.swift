// Uncaught Objective-C exceptions: recorded as a fatal error and the queue persisted synchronously, then the previous
// handler runs. Swift traps (fatalError, force unwraps) are signals and stay with the app's crash reporter.

import Foundation
import ShotikCore

enum CrashHandler {
    nonisolated(unsafe) static var previous: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        previous = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { e in
            let name = e.name.rawValue
            let reason = e.reason ?? ""
            let stack = e.callStackSymbols
            Shotik.sync {
                AnalyticsHub.shared.client?.error(name: name, message: reason, stack: stack, fatal: true)
            }
            CrashHandler.previous?(e)
        }
    }
}

// Main-thread watchdog: a background timer pings the main queue every 500 ms; an answer later than 300 ms is a stall of
// that length (over 1000 ms it is also a slow event). Runs only while the app is in the foreground.
final class Watchdog: @unchecked Sendable {
    static let shared = Watchdog()
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var waiting = false

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    func stop() {
        lock.lock()
        timer?.cancel()
        timer = nil
        waiting = false
        lock.unlock()
    }

    private func tick() {
        lock.lock()
        if waiting {
            lock.unlock()
            return
        }
        waiting = true
        lock.unlock()
        let sent = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [weak self] in
            let ms = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e6
            guard let self else { return }
            self.lock.lock()
            self.waiting = false
            self.lock.unlock()
            if ms > 300 && ms < 60_000 { AnalyticsHub.shared.run { $0.stall(ms) } }
        }
    }
}
