// Timers on the SDK queue, behind a protocol so tests can drive time by hand.

import Foundation

public final class Cancellable: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var action: (@Sendable () -> Void)?

    public init(_ action: (@Sendable () -> Void)? = nil) { self.action = action }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let a = action
        action = nil
        lock.unlock()
        a?()
    }
}

// Carries a queue-confined value through a @Sendable callback that comes back to the same queue.
public struct Unchecked<T>: @unchecked Sendable {
    public let value: T
    public init(_ value: T) { self.value = value }
}

public protocol Scheduler: Sendable {
    // Unix ms.
    func now() -> Int
    // Runs work on the SDK queue after ms milliseconds.
    @discardableResult func after(_ ms: Int, _ work: @escaping @Sendable () -> Void) -> Cancellable
}

public final class QueueScheduler: Scheduler, @unchecked Sendable {
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    public func now() -> Int { Int(Date().timeIntervalSince1970 * 1000) }

    @discardableResult
    public func after(_ ms: Int, _ work: @escaping @Sendable () -> Void) -> Cancellable {
        let c = Cancellable()
        queue.asyncAfter(deadline: .now() + .milliseconds(max(0, ms))) {
            if !c.isCancelled { work() }
        }
        return c
    }
}
