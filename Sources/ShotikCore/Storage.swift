// Key-value persistence. Everything goes to the UserDefaults suite ai.shotik.sdk except the support session, which goes
// to the Keychain (kSecAttrAccessibleAfterFirstUnlock). Called only on the SDK queue, never on main.

import Foundation
import Security

public protocol ShotikStorage: AnyObject, Sendable {
    func get(_ key: String) -> String?
    func set(_ key: String, _ value: String)
    func remove(_ key: String)
}

public final class MemoryStorage: ShotikStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    public init(_ values: [String: String] = [:]) { self.values = values }

    public func get(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    public func set(_ key: String, _ value: String) {
        lock.lock()
        values[key] = value
        lock.unlock()
    }

    public func remove(_ key: String) {
        lock.lock()
        values[key] = nil
        lock.unlock()
    }

    public var snapshot: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

public final class SystemStorage: ShotikStorage, @unchecked Sendable {
    private let service = "ai.shotik.sdk"
    private lazy var defaults = UserDefaults(suiteName: "ai.shotik.sdk") ?? .standard

    public init() {}

    public func get(_ key: String) -> String? {
        StorageKey.secure.contains(key) ? keychainGet(key) : defaults.string(forKey: key)
    }

    public func set(_ key: String, _ value: String) {
        if StorageKey.secure.contains(key) { keychainSet(key, value) } else { defaults.set(value, forKey: key) }
    }

    public func remove(_ key: String) {
        if StorageKey.secure.contains(key) { keychainRemove(key) } else { defaults.removeObject(forKey: key) }
    }

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    private func keychainGet(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private func keychainSet(_ key: String, _ value: String) {
        let data = Data(value.utf8)
        let attrs: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        if SecItemUpdate(query(key) as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            var q = query(key)
            q.merge(attrs) { $1 }
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    private func keychainRemove(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
