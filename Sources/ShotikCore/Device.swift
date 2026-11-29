// Device context: platform, OS version, hardware model, app version and build, locale, time zone, window size. Read on
// the SDK queue; the window size is written by the UI layer on main when it sees a window.

import Foundation

public struct ShotikDevice: Sendable, Equatable {
    public var platform: String
    public var osVersion: String
    public var model: String
    public var appVersion: String?
    public var build: String?
    public var locale: String
    public var timezone: String
    public var width: Int?
    public var height: Int?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var window: (Int, Int)?
    nonisolated(unsafe) private static var cached: ShotikDevice?

    public static func setWindowSize(width: Double, height: Double) {
        lock.lock()
        window = (Int(width.rounded()), Int(height.rounded()))
        lock.unlock()
    }

    public static var current: ShotikDevice {
        lock.lock()
        defer { lock.unlock() }
        var d = cached ?? read()
        cached = d
        d.width = window?.0
        d.height = window?.1
        return d
    }

    private static func read() -> ShotikDevice {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
        let info = Bundle.main.infoDictionary
        #if os(iOS)
        let platform = "ios"
        #elseif os(macOS)
        let platform = "macos"
        #else
        let platform = "ios"
        #endif
        return ShotikDevice(platform: platform, osVersion: os, model: model(), appVersion: info?["CFBundleShortVersionString"] as? String,
                            build: info?["CFBundleVersion"] as? String, locale: localeTag(), timezone: TimeZone.current.identifier)
    }

    // BCP 47 tag of the user's first preferred language with the region, e.g. ru-RU.
    public static func localeTag() -> String {
        var id = Locale.preferredLanguages.first ?? Locale.current.identifier
        if let at = id.firstIndex(of: "@") { id = String(id[..<at]) }
        id = id.replacingOccurrences(of: "_", with: "-")
        if !id.contains("-"), let region = Locale.current.regionCode { id += "-" + region }
        return id
    }

    private static func model() -> String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &buf, &size, nil, 0)
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
