// Cloud transport rules (APPC-20): the default server, which URLs may be used, and Retry-After. Shared by Analytics and
// Support, so both send (or hold back) the same way.

import Foundation

// The Shotik cloud, used when the app passes no serverUrl. One build-time constant.
public let DEFAULT_SERVER = "https://ingest.shotik.app"

public enum Cloud {
    // Release builds restrict plain http; debug builds allow any URL.
    #if DEBUG
    public static let release = false
    #else
    public static let release = true
    #endif

    // Retry-After is honoured up to one hour.
    public static let maxRetryAfterMs = 3_600_000

    // Where warnings go (once per message); tests replace it.
    nonisolated(unsafe) public static var warn: @Sendable (String) -> Void = { print("[shotik]", $0) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var warned = Set<String>()

    public static func resetWarnings() {
        lock.lock()
        warned = []
        lock.unlock()
    }

    private static func warnOnce(_ message: String) {
        lock.lock()
        let first = warned.insert(message).inserted
        lock.unlock()
        if first { warn(message) }
    }

    // Whether anything may be sent to serverUrl. An empty URL never is. In release builds https is always allowed and
    // plain http only for private hosts (isPrivateHost); debug builds allow anything. Otherwise it warns once.
    public static func allowed(_ serverUrl: String, release: Bool = Cloud.release) -> Bool {
        guard !serverUrl.isEmpty else {
            warnOnce("no server URL: nothing is sent")
            return false
        }
        if !release { return true }
        let parts = URLComponents(string: serverUrl)
        let scheme = parts?.scheme?.lowercased()
        if scheme == "https" { return true }
        let host = (parts?.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if scheme == "http", isPrivateHost(host) { return true }
        warnOnce("plain http to \(host.isEmpty ? "this server" : host) is not allowed in release builds: nothing is sent")
        return false
    }

    // Loopback, *.local, 10/8, 172.16/12, 192.168/16, 169.254/16 and fc00::/7.
    public static func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h == "::1" || h.hasSuffix(".local") { return true }
        if h.contains(":") {
            guard let first = h.split(separator: ":", omittingEmptySubsequences: false).first, let v = Int(first, radix: 16) else { return false }
            return v & 0xfe00 == 0xfc00
        }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        let n = parts.compactMap { Int($0) }
        guard parts.count == 4, n.count == 4, n.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (n[0], n[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }

    // Retry-After as milliseconds: delta-seconds or an HTTP date, capped at one hour, nil when absent, unreadable or not
    // in the future.
    public static func retryAfterMs(_ value: String?, now: Date = Date()) -> Int? {
        guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        if v.allSatisfy({ $0.isASCII && $0.isNumber }) {
            guard let s = Int(v), s <= maxRetryAfterMs / 1000 else { return maxRetryAfterMs }
            return s > 0 ? s * 1000 : nil
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = f.date(from: v) else { return nil }
        let ms = Int(date.timeIntervalSince(now) * 1000)
        return ms > 0 ? min(maxRetryAfterMs, ms) : nil
    }
}
