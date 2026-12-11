import Foundation
import Security

/// Q-97: the 5 s permission probe re-read the APNs Keychain items every tick,
/// forever (5 reads per 5 s, measured). One lock-guarded, time-limited cache
/// serves both APNs stores, because `keyId` resolves from the .p8 item's label
/// too, so a write to either store must drop entries of both.
///
/// Rules: only a successful read or a definite "not found" is cached (any
/// other status, such as the login keychain still locked at startup, is not,
/// so it cannot stick as "APNs not configured"); every entry expires after
/// `ttl`, so a change made outside Quip (Keychain Access) is seen within a
/// minute and `APNsKeychainLog.noteRead` keeps seeing changes; the .p8 key
/// bytes are never stored here, only existence and the Key ID label.
enum APNsKeychainCache {
    static let ttl: TimeInterval = 60

    /// Injectable for tests.
    nonisolated(unsafe) static var now: () -> Date = { Date() }

    private struct Entry<T> { let value: T; let at: Date }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var metadata: [String: Entry<String?>] = [:]
    nonisolated(unsafe) private static var label: Entry<String?>?
    nonisolated(unsafe) private static var hasKey: Entry<Bool>?
    /// Bumped by every invalidation. A reader notes it before it asks the
    /// Keychain and hands it back when it stores: if a write landed in
    /// between, the answer it read may predate that write, and storing it
    /// would bring the old value back for a full `ttl`. (The probe reads on a
    /// background thread every 5 s; Settings writes on the main thread.)
    nonisolated(unsafe) private static var generation = 0

    static func currentGeneration() -> Int { lock.withLock { generation } }

    private static func fresh<T>(_ e: Entry<T>?) -> T? {
        guard let e, now().timeIntervalSince(e.at) < ttl else { return nil }
        return e.value
    }

    /// Outer nil = miss; inner nil = cached "absent".
    static func metadata(_ account: String) -> String?? {
        lock.withLock { fresh(metadata[account]) }
    }
    static func storeMetadata(_ account: String, _ value: String?, readAt gen: Int) {
        lock.withLock { if gen == generation { metadata[account] = Entry(value: value, at: now()) } }
    }
    static func keyIdLabel() -> String?? { lock.withLock { fresh(label) } }
    static func storeKeyIdLabel(_ value: String?, readAt gen: Int) {
        lock.withLock { if gen == generation { label = Entry(value: value, at: now()) } }
    }
    static func hasKeyValue() -> Bool? { lock.withLock { fresh(hasKey) } }
    static func storeHasKey(_ value: Bool, readAt gen: Int) {
        lock.withLock { if gen == generation { hasKey = Entry(value: value, at: now()) } }
    }

    /// Every write path in either store calls this.
    static func invalidateAll() {
        lock.withLock { metadata.removeAll(); label = nil; hasKey = nil; generation += 1 }
    }
}

/// Wraps Keychain reads/writes for the APNs metadata triple
/// (keyId / teamId / bundleId). These aren't password-equivalent the way
/// the .p8 itself is — keyId is a 10-char public-ish identifier, teamId
/// is the developer-team ID printed on every signed binary, bundleId is
/// just an app identifier. But they're useful enough to an attacker
/// (combined with the .p8 from a separate compromise they form the
/// complete APNs send credential), so we keep them in the same trust
/// envelope as the .p8 instead of UserDefaults. (GH #22.)
///
/// Migration: first call to `keyId` / `teamId` / `bundleId` reads
/// Keychain. If empty AND the legacy `apnsKeyId` / `apnsTeamId` /
/// `apnsBundleId` UserDefaults keys hold values, those values get
/// migrated to Keychain in one shot, the UserDefaults entries are
/// removed, and a one-line log marks the migration. Idempotent — second
/// run finds the Keychain populated and skips.
///
/// Service key: `com.quip.mac.apns-metadata`
/// Account keys: `keyId`, `teamId`, `bundleId`
///
/// Under XCTest every read, write and delete goes to an in-memory backing and
/// the migration uses a throwaway UserDefaults suite (see "Test backing").
enum APNsMetadataStore {
    private static let service = "com.quip.mac.apns-metadata"

    private static let keyIdAccount = "keyId"
    private static let teamIdAccount = "teamId"
    private static let bundleIdAccount = "bundleId"

    private static let legacyKeyIdDefault = "apnsKeyId"
    private static let legacyTeamIdDefault = "apnsTeamId"
    private static let legacyBundleIdDefault = "apnsBundleId"

    private static let defaultBundleId = "com.quip.QuipiOS"

    /// Has the one-time migration from UserDefaults to Keychain run?
    /// Tracked in UserDefaults itself so a fresh install with a blank
    /// Keychain doesn't keep retrying the migration on every read.
    private static let migrationDoneKey = "apnsMetadataMigrationV1Done"

    /// The Key ID also rides on the .p8 Keychain item itself (`kSecAttrComment`,
    /// see `APNsKeyStore`), so losing this item (the test suite deleted it
    /// for weeks, 2026-09) no longer loses the kid: the key answers for itself.
    static var keyId: String {
        get {
            performMigrationIfNeeded()
            return resolvedKeyId(stored: read(account: keyIdAccount) ?? "", onKey: APNsKeyStore.keyIdLabel())
        }
        set {
            write(account: keyIdAccount, value: newValue)
            APNsKeyStore.setKeyIdLabel(newValue)
        }
    }

    /// An empty Team ID falls back to the team that signed this app
    /// (`SigningTeam`): the APNs key belongs to the team that ships the iOS
    /// app, which signed this Mac app too. Shown prefilled in Settings.
    static var teamId: String {
        get {
            performMigrationIfNeeded()
            return resolvedTeamId(stored: read(account: teamIdAccount) ?? "",
                                  signingTeam: useTestBacking ? nil : SigningTeam.identifier)
        }
        set { write(account: teamIdAccount, value: newValue) }
    }

    /// Pure: the stored kid wins; an empty one takes the kid the key carries.
    nonisolated static func resolvedKeyId(stored: String, onKey: String?) -> String {
        if !stored.isEmpty { return stored }
        return onKey ?? ""
    }

    /// Pure: the stored team wins; an empty one takes the signing team.
    nonisolated static func resolvedTeamId(stored: String, signingTeam: String?) -> String {
        if !stored.isEmpty { return stored }
        return signingTeam ?? ""
    }

    static var bundleId: String {
        get { performMigrationIfNeeded(); return read(account: bundleIdAccount) ?? defaultBundleId }
        set { write(account: bundleIdAccount, value: newValue) }
    }

    // MARK: - Filename → Key ID

    /// Apple names a downloaded APNs auth key `AuthKey_<KEYID>.p8`, where the
    /// Key ID is exactly 10 uppercase-alphanumeric characters. The Key ID
    /// cannot be derived from the key material itself, so the filename is the
    /// only in-band link between a .p8 and its JWT `kid`. The import flow uses
    /// this to keep the Key ID field in sync with the key actually being
    /// stored — preventing the (key, kid) desync that APNs rejects at send
    /// time with `InvalidProviderToken` (keychain holds key A while the Key ID
    /// field names key B).
    ///
    /// Returns the embedded Key ID, or nil if `filename` doesn't match the
    /// `AuthKey_XXXXXXXXXX(.p8)` shape — callers then leave the field untouched
    /// (e.g. the user renamed the file).
    static func keyId(fromFilename filename: String) -> String? {
        // `.p8`/`.P8` strip only — deliberately NOT deletingPathExtension,
        // which would also accept files with any other trailing extension.
        let stem = filename.lowercased().hasSuffix(".p8") ? String(filename.dropLast(3)) : filename
        guard stem.hasPrefix("AuthKey_") else { return nil }
        let id = String(stem.dropFirst("AuthKey_".count))
        guard id.count == 10,
              id.allSatisfy({ ("A"..."Z").contains($0) || ("0"..."9").contains($0) }) else { return nil }
        return id
    }

    // MARK: - Migration

    /// Read once: on the first call, if Keychain is empty AND legacy
    /// UserDefaults keys hold non-empty values, copy them across and
    /// purge the originals. Subsequent calls short-circuit on the
    /// `migrationDoneKey` flag so steady-state reads don't re-probe.
    private static func performMigrationIfNeeded() {
        let d = migrationDefaults
        guard !d.bool(forKey: migrationDoneKey) else { return }

        let legacyKeyId = d.string(forKey: legacyKeyIdDefault) ?? ""
        let legacyTeamId = d.string(forKey: legacyTeamIdDefault) ?? ""
        let legacyBundleId = d.string(forKey: legacyBundleIdDefault) ?? ""

        let kcKeyId = read(account: keyIdAccount)
        let kcTeamId = read(account: teamIdAccount)
        let kcBundleId = read(account: bundleIdAccount)

        // Only migrate the fields that are NOT already in Keychain — gives
        // a partial-migration retry path if the previous run only managed
        // some of the writes before being killed.
        if kcKeyId == nil, !legacyKeyId.isEmpty { write(account: keyIdAccount, value: legacyKeyId) }
        if kcTeamId == nil, !legacyTeamId.isEmpty { write(account: teamIdAccount, value: legacyTeamId) }
        if kcBundleId == nil, !legacyBundleId.isEmpty { write(account: bundleIdAccount, value: legacyBundleId) }

        let migratedAny = (kcKeyId == nil && !legacyKeyId.isEmpty)
            || (kcTeamId == nil && !legacyTeamId.isEmpty)
            || (kcBundleId == nil && !legacyBundleId.isEmpty)
        if migratedAny {
            quipPushLog("APNs metadata migrated from UserDefaults to Keychain")
        }

        d.removeObject(forKey: legacyKeyIdDefault)
        d.removeObject(forKey: legacyTeamIdDefault)
        d.removeObject(forKey: legacyBundleIdDefault)
        d.set(true, forKey: migrationDoneKey)
    }

    // MARK: - Test backing

    /// In-memory stand-in for the Keychain under XCTest, as PINStore has.
    ///
    /// The Mac suite is app-hosted and signed, so the test host reaches the
    /// owner's REAL login Keychain. The old tests deleted these three items in
    /// every setUp and tearDown (59 deletes per suite run, so every
    /// tools/check.sh and pre-commit run), which is why push.log said
    /// "APNs not configured" from at least 2026-09-12 on. Only the SecItem
    /// primitives are swapped: the migration logic still runs for real, against
    /// `migrationDefaults`.
    nonisolated(unsafe) private static var testBacking: [String: String] = [:]
    private static var useTestBacking: Bool { SingleInstanceGuard.isRunningTests }

    /// The defaults the legacy migration reads and clears: `.standard` in the
    /// app, a throwaway suite under XCTest, so tests never touch the owner's
    /// com.quip.mac domain. Internal so tests can seed legacy values.
    static var migrationDefaults: UserDefaults { TestSafeDefaults.store("apns-metadata") }

    /// Clean slate for tests: empties the in-memory backing and removes the
    /// legacy keys and the migration flag from the test suite. Does nothing
    /// outside XCTest, so it can never reach the real Keychain or defaults.
    static func wipeForTests() {
        guard useTestBacking else { return }
        testBacking.removeAll()
        APNsKeychainCache.invalidateAll()
        APNsKeychainCache.now = { Date() }
        resetBackingReadCounts()
        testFailNextReads = 0
        testDuringNextRead = nil
        let d = migrationDefaults
        for key in [legacyKeyIdDefault, legacyTeamIdDefault, legacyBundleIdDefault, migrationDoneKey] {
            d.removeObject(forKey: key)
        }
    }

    // MARK: - Keychain primitives

    /// Reads that reached the backing (Keychain or test backing). Tests only.
    private static let countLock = NSLock()
    nonisolated(unsafe) private static var backingReads = 0
    /// Tests only: the next N backing reads fail with an indefinite error.
    nonisolated(unsafe) static var testFailNextReads = 0
    /// Tests only: runs once in the middle of the next backing read, after the
    /// value is read and before it is returned (a write landing mid-read).
    nonisolated(unsafe) static var testDuringNextRead: (() -> Void)?
    static var backingReadCount: Int { countLock.withLock { backingReads } }
    static func resetBackingReadCounts() { countLock.withLock { backingReads = 0 } }

    private static func read(account: String) -> String? {
        if let hit = APNsKeychainCache.metadata(account) { return hit }
        let gen = APNsKeychainCache.currentGeneration()
        let (value, definite) = readBacking(account: account)
        if definite { APNsKeychainCache.storeMetadata(account, value, readAt: gen) }
        return value
    }

    /// `definite` is false for any status other than success / not found.
    private static func readBacking(account: String) -> (value: String?, definite: Bool) {
        countLock.withLock { backingReads += 1 }
        if useTestBacking {
            if testFailNextReads > 0 { testFailNextReads -= 1; return (nil, false) }
            let snapshot = testBacking[account]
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
        // Logged on change only: absent (-25300) means never stored or
        // deleted; anything else is the Keychain refusing the read.
        APNsKeychainLog.noteRead(item: account, status: status)
        if status == errSecSuccess, let data = result as? Data {
            return (String(data: data, encoding: .utf8), true)
        }
        return (nil, status == errSecItemNotFound)
    }

    @discardableResult
    private static func write(account: String, value: String) -> Bool {
        // Dropped on every outcome (a failed add leaves the item in an unknown
        // state), so the next read asks the Keychain once. All entries go: the
        // resolved Key ID also depends on the key item's label.
        defer { APNsKeychainCache.invalidateAll() }
        if useTestBacking { testBacking[account] = value; return true }
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let deleteStatus = SecItemDelete(deleteQuery as CFDictionary)
        if deleteStatus != errSecSuccess, deleteStatus != errSecItemNotFound {
            APNsKeychainLog.noteFailure("SecItemDelete", item: account, status: deleteStatus)
        }

        // Empty string is a valid clear-out — store it so the field round-trips
        // (UI bind to AppStorage-equivalent should still see "" not nil).
        guard let data = value.data(using: .utf8) else { return false }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status != errSecSuccess {
            APNsKeychainLog.noteFailure("SecItemAdd", item: account, status: status)
            return false
        }
        return true
    }
}
