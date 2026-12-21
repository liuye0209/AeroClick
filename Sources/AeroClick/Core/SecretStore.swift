import Foundation
import Security

public enum SecretStoreError: Error, Sendable, Equatable {
    case emptyAccount
    case emptyValue
    case keychainFailure(status: Int32)
}

/// Thread-safe abstraction over secret persistence (production Keychain vs test in-memory store).
public protocol SecretStore: Sendable {
    func read(account: String) -> String?
    func write(_ value: String, account: String) throws
    func delete(account: String) throws
}

/// Production macOS Keychain generic-password store scoped to `com.local.aeroclick`.
public struct KeychainSecretStore: SecretStore, Sendable {
    public static let defaultService = "com.local.aeroclick"

    public let service: String

    public init(service: String = defaultService) {
        self.service = service
    }

    public func read(account: String) -> String? {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { return nil }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: trimmedAccount,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let raw = String(data: data, encoding: .utf8)
        else {
            return nil
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func write(_ value: String, account: String) throws {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else {
            throw SecretStoreError.emptyAccount
        }
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else {
            throw SecretStoreError.emptyValue
        }
        let data = Data(trimmedValue.utf8)

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: trimmedAccount,
        ]
        let attributesToUpdate: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlocked,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlocked
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SecretStoreError.keychainFailure(status: addStatus)
            }
            return
        }
        throw SecretStoreError.keychainFailure(status: updateStatus)
    }

    public func delete(account: String) throws {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else {
            throw SecretStoreError.emptyAccount
        }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: trimmedAccount,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychainFailure(status: status)
        }
    }
}

/// Deterministic in-memory SecretStore for unit tests (never touches macOS Keychain).
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]

    public init(_ initialValues: [String: String] = [:]) {
        var normalized: [String: String] = [:]
        for (key, value) in initialValues {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                normalized[trimmedKey] = value
            }
        }
        self.storage = normalized
    }

    public func read(account: String) -> String? {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { return nil }
        lock.lock()
        let raw = storage[trimmedAccount]
        lock.unlock()
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public func write(_ value: String, account: String) throws {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else {
            throw SecretStoreError.emptyAccount
        }
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else {
            throw SecretStoreError.emptyValue
        }
        lock.lock()
        storage[trimmedAccount] = trimmedValue
        lock.unlock()
    }

    public func delete(account: String) throws {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else {
            throw SecretStoreError.emptyAccount
        }
        lock.lock()
        storage.removeValue(forKey: trimmedAccount)
        lock.unlock()
    }
}

final class CachedSecretStore: SecretStore, @unchecked Sendable {
    private let base: any SecretStore
    private let file: URL?
    private let lock = NSLock()
    private var cache: [String: ResolvedSecret] = [:]

    init(base: any SecretStore, file: URL? = nil) {
        self.base = base
        self.file = file
    }

    func resolve(_ account: String) -> ResolvedSecret {
        let key = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return ResolvedSecret(value: nil, source: .missing) }
        return lock.withLock {
            if let hit = cache[key] {
                if TurnLatency.batchStart != nil { TurnLatency.current?.set("secretCacheHit", "true") }
                return hit
            }
            let hit: ResolvedSecret
            if let file, key == SecretFileStore.defaultAccount, let value = SecretFileStore.read(account: key, from: file) {
                hit = ResolvedSecret(value: value, source: .file)
            } else if let value = base.read(account: key), !value.isEmpty {
                hit = ResolvedSecret(value: value, source: .keychain)
            } else {
                return ResolvedSecret(value: nil, source: .missing)
            }
            cache[key] = hit
            return hit
        }
    }

    func invalidate(account: String) {
        let key = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        lock.withLock {
            _ = cache.removeValue(forKey: key)
        }
    }

    func invalidateAll() {
        lock.withLock {
            cache.removeAll()
        }
    }

    func read(account: String) -> String? { resolve(account).value }

    func write(_ value: String, account: String) throws {
        try lock.withLock {
            try base.write(value, account: account)
            cache.removeValue(forKey: account.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func delete(account: String) throws {
        try lock.withLock {
            try base.delete(account: account)
            cache.removeValue(forKey: account.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
