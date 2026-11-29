// Wi-Fi only replay uploads (PROTOCOL.md 4.7): an NWPathMonitor started only when the app asks for replayWifiOnly. Until
// its first path arrives the device counts as off Wi-Fi, so uploads wait for the next flush.

#if canImport(Network)
import Foundation
import Network
import ShotikCore

final class WifiMonitor: @unchecked Sendable {
    static let shared = WifiMonitor()
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var wifi = false

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            WifiMonitor.shared.set(path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)))
        }
        m.start(queue: Shotik.queue)
        monitor = m
    }

    private func set(_ v: Bool) {
        lock.lock()
        wifi = v
        lock.unlock()
    }

    var onWifi: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wifi
    }
}
#endif
