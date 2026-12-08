import Foundation
import Security

/// Wraps Keychain reads/writes for the APNs .p8 auth key. The key is a
/// password-equivalent secret (anyone holding it can send pushes to every
/// device registered to the developer account's bundle ID), so it MUST
/// NOT land in UserDefaults, Info.plist, or any other unencrypted store.
///
/// Service key: `com.quip.mac.apns`
/// Account key: `p8key`
///
/// The stored value is the raw .p8 file contents (PEM-encoded PKCS#8
/// private key with `-----BEGIN PRIVATE KEY-----` headers). Call
/// `APNsClient` layer does the parse via CryptoKit; this layer is
/// storage-only and type-ignorant.
///
/// Under XCTest set/get/clear go to an in-memory backing instead (see
/// "Test backing"), so no test can read, replace or delete the real key.
enum APNsKeyStore {
    private static let service = "com.quip.mac.apns"
    private static let account = "p8key"

    /// Store the PEM contents. Overwrites any existing value.
    /// Returns true on success. Logs + returns false on Keychain errors;
    /// Settings UI shows the error via a status label.
    @discardableResult
    static func set(_ pemData: Data, keyId: String? = nil) -> Bool {
        defer { APNsKeychainCache.invalidateAll() }
        if useTestBacking { testBacking = pemData; testBackingKeyId = keyId; return true }
        // Delete any existing item first — otherwise SecItemAdd returns
        // errSecDuplicateItem. Using SecItemUpdate would also work, but
        // delete-then-add handles the "first write" case without branching.
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let deleteStatus = SecItemDelete(deleteQuery as CFDictionary)
        if deleteStatus != errSecSuccess, deleteStatus != errSecItemNotFound {
            APNsKeychainLog.noteFailure("SecItemDelete", item: account, status: deleteStatus)
        }

        var addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: pemData,
            // Accessible when the Mac is unlocked — APNs sends only fire
            // while the user's session is active anyway.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        // The kid rides on the key item (its comment attribute), so the
        // metadata item can be lost without losing which key this is.
        if let keyId, !keyId.isEmpty { addQuery[kSecAttrComment as String] = keyId }
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status != errSecSuccess {
            APNsKeychainLog.noteFailure("SecItemAdd", item: account, status: status)
            return false
        }
        return true
    }

    /// Retrieve the PEM bytes, or nil if not set or the Keychain read fails.
    ///
    /// Never cached: the secret is read from the Keychain every time it is
    /// asked for (Q-97 caches only existence and the Key ID label).
    static func get() -> Data? { fetch().data }

    /// `definite` is false for any status other than success / not found.
    private static func fetch() -> (data: Data?, definite: Bool) {
        countLock.withLock { backingReads += 1 }
        if useTestBacking {
            if testFailNextReads > 0 { testFailNextReads -= 1; return (nil, false) }
            let snapshot = testBacking
            if let hook = testDuringNextRead { testDuringNextRead = nil; hook() }
            return (snapshot, true)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        // Logged on change only, so "absent (-25300)" (never stored, or
        // deleted) reads differently from the Keychain refusing the read.
        APNsKeychainLog.noteRead(item: account, status: status)
        if status == errSecSuccess { return (result as? Data, true) }
        return (nil, status == errSecItemNotFound)
    }

    /// Clear the stored key. Used by a future "reset APNs" button.
    @discardableResult
    static func clear() -> Bool {
        defer { APNsKeychainCache.invalidateAll() }
        if useTestBacking { testBacking = nil; return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            APNsKeychainLog.noteFailure("SecItemDelete", item: account, status: status)
        }
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Whether Quip can read the key. Cached for `APNsKeychainCache.ttl` (Q-97),
    /// only as a boolean: the bytes are dropped at once. An indefinite status
    /// (keychain locked) answers false for this call but is not cached.
    /// Known trade-off: a key added or removed outside Quip is seen within
    /// the TTL.
    static var hasKey: Bool {
        if let hit = APNsKeychainCache.hasKeyValue() { return hit }
        let gen = APNsKeychainCache.currentGeneration()
        let (data, definite) = fetch()
        let value = data != nil
        if definite { APNsKeychainCache.storeHasKey(value, readAt: gen) }
        return value
    }

    /// Reads that reached the backing. Tests only.
    private static let countLock = NSLock()
    nonisolated(unsafe) private static var backingReads = 0
    /// Tests only: the next N backing reads fail with an indefinite error.
    nonisolated(unsafe) static var testFailNextReads = 0
    /// Tests only: runs once in the middle of the next backing read, after the
    /// value is read and before it is returned (a write landing mid-read).
    nonisolated(unsafe) static var testDuringNextRead: (() -> Void)?
    static var backingReadCount: Int { countLock.withLock { backingReads } }
    static func resetBackingReadCounts() { countLock.withLock { backingReads = 0 } }

    /// The Key ID the stored key carries (its comment attribute), or nil
    /// when there is no key or it was imported before the kid rode along.
    static func keyIdLabel() -> String? {
        if let hit = APNsKeychainCache.keyIdLabel() { return hit }
        let gen = APNsKeychainCache.currentGeneration()
        let (value, definite) = keyIdLabelBacking()
        if definite { APNsKeychainCache.storeKeyIdLabel(value, readAt: gen) }
        return value
    }

    private static func keyIdLabelBacking() -> (value: String?, definite: Bool) {
        countLock.withLock { backingReads += 1 }
        if useTestBacking {
            if testFailNextReads > 0 { testFailNextReads -= 1; return (nil, false) }
            let snapshot = testBacking == nil ? nil : testBackingKeyId
            if let hook = testDuringNextRead { testDuringNextRead = nil; hook() }
            return (snapshot, true)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return (nil, status == errSecItemNotFound) }
        guard let attrs = result as? [String: Any],
              let label = attrs[kSecAttrComment as String] as? String, !label.isEmpty else { return (nil, true) }
        return (label, true)
    }

    /// Record the Key ID on the stored key. No key, nothing to record.
    @discardableResult
    static func setKeyIdLabel(_ keyId: String) -> Bool {
        defer { APNsKeychainCache.invalidateAll() }
        if useTestBacking {
            guard testBacking != nil else { return false }
            testBackingKeyId = keyId.isEmpty ? nil : keyId
            return true
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let update: [String: Any] = [kSecAttrComment as String: keyId]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            APNsKeychainLog.noteFailure("SecItemUpdate", item: account, status: status)
        }
        return status == errSecSuccess
    }

    // MARK: - Test backing

    /// In-memory stand-in for the Keychain under XCTest, as PINStore and
    /// APNsMetadataStore have. The app-hosted, signed test host can reach the
    /// owner's real login Keychain, and this item is the one secret that cannot
    /// be re-derived: losing it means downloading a new key from Apple.
    nonisolated(unsafe) private static var testBacking: Data?
    nonisolated(unsafe) private static var testBackingKeyId: String?
    private static var useTestBacking: Bool { SingleInstanceGuard.isRunningTests }

    /// Empty the in-memory backing. Does nothing outside XCTest.
    static func wipeForTests() {
        guard useTestBacking else { return }
        testBacking = nil
        testBackingKeyId = nil
        APNsKeychainCache.invalidateAll()
        APNsKeychainCache.now = { Date() }
        resetBackingReadCounts()
        testFailNextReads = 0
        testDuringNextRead = nil
    }
}
