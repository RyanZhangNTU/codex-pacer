import Foundation
import Security
import PacerCore

/// Each instance addresses one Pacer-owned login-keychain item.
public struct MacCredentialStore: PlatformCredentialStore {
    package struct Keychain: Sendable {
        package var copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { SecItemCopyMatching($0, $1) }
        package var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
        package var add: @Sendable (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
        package var delete: @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }
        package init() {}
    }

    // UserDefaults is thread-safe. Pair each marker change with its Keychain
    // operation, including when the noninteractive Keychain scope fails to open.
    private final class PendingRemoval: @unchecked Sendable {
        static let lock = NSLock()
        let defaults: UserDefaults
        let key: String

        init(defaults: UserDefaults, service: String, account: String) {
            self.defaults = defaults
            self.key = "keychainPendingRemoval.\(service).\(account)"
        }

        var exists: Bool { defaults.bool(forKey: key) }
        func record() { defaults.set(true, forKey: key) }
        func clear() { defaults.removeObject(forKey: key) }
    }

    private let service: String
    private let account: String
    private let label: String
    private let allowsInteraction: Bool
    private let pendingRemoval: PendingRemoval?
    private let keychain: Keychain

    public init(service: String, account: String, label: String, allowsInteraction: Bool = true) {
        self.init(service: service, account: account, label: label, allowsInteraction: allowsInteraction,
                  pendingRemovalDefaults: nil, keychain: .init())
    }
    private init(service: String, account: String, label: String, allowsInteraction: Bool,
                 pendingRemovalDefaults: UserDefaults?, keychain: Keychain) {
        self.service = service; self.account = account; self.label = label
        self.allowsInteraction = allowsInteraction
        self.pendingRemoval = pendingRemovalDefaults.map { PendingRemoval(defaults: $0, service: service, account: account) }
        self.keychain = keychain
    }
    public static func nativeAccount(provider: AgentProvider, site: String) -> Self {
        nativeAccount(provider: provider, site: site, defaults: .standard)
    }
    package static func nativeAccount(provider: AgentProvider, site: String, defaults: UserDefaults,
                                      keychain: Keychain = .init()) -> Self {
        Self(service: "Codex Pacer Web Account", account: provider.rawValue + "." + site,
            label: "Codex Pacer account connection", allowsInteraction: false,
            pendingRemovalDefaults: defaults, keychain: keychain)
    }
    private func withRemovalLock<T>(_ operation: () -> T) -> T {
        guard pendingRemoval != nil else { return operation() }
        return PendingRemoval.lock.withLock(operation)
    }
    private func access<T>(default fallback: T, _ operation: () -> T) -> T {
        if allowsInteraction { return operation() }
        return (try? ClaudeKeychainAccess.perform(allowInteraction: false, operation)) ?? fallback
    }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    private func deleteItem() -> Bool {
        let status = access(default: errSecInteractionNotAllowed) { keychain.delete(query as CFDictionary) }
        return status == errSecSuccess || status == errSecItemNotFound
    }
    private func withReadableItem<T>(default fallback: T, _ operation: () -> T) -> T {
        withRemovalLock {
            if let pendingRemoval, pendingRemoval.exists {
                guard deleteItem() else { return fallback }
                pendingRemoval.clear()
                return fallback // The item was just removed or already missing.
            }
            return access(default: fallback, operation)
        }
    }
    public func read() -> Data? {
        withReadableItem(default: nil) {
            var request = query
            request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard keychain.copyMatching(request as CFDictionary, &result) == errSecSuccess else { return nil }
            return result as? Data
        }
    }
    public var exists: Bool {
        withReadableItem(default: false) {
            var request = query; request[kSecReturnAttributes as String] = true
            return keychain.copyMatching(request as CFDictionary, nil) == errSecSuccess
        }
    }
    public func save(_ data: Data) -> Bool {
        withRemovalLock {
            let saved = access(default: false) {
                let update = keychain.update(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                if update == errSecSuccess { return true }
                guard update == errSecItemNotFound else { return false }
                var item = query
                item[kSecValueData as String] = data; item[kSecAttrLabel as String] = label
                return keychain.add(item as CFDictionary) == errSecSuccess
            }
            if saved { pendingRemoval?.clear() }
            return saved
        }
    }
    public func remove() {
        withRemovalLock {
            if deleteItem() { pendingRemoval?.clear() }
            else { pendingRemoval?.record() }
        }
    }
}

extension DeepSeekAPIKeyStore {
    private static var applicationStore: Self {
        Self(store: MacCredentialStore(service: "Codex Pacer DeepSeek balance", account: "api-key",
            label: "Codex Pacer DeepSeek balance key"))
    }
    public static func read() -> String? { applicationStore.read() }
    public static var exists: Bool { applicationStore.hasKey }
    @discardableResult public static func save(_ raw: String) -> Bool { applicationStore.save(raw) }
    public static func remove() { applicationStore.remove() }
}
