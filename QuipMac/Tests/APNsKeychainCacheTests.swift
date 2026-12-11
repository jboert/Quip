import XCTest
@testable import Quip

/// Q-97: the 5 s permission probe asked the Keychain five questions every
/// tick. The metadata values, the Key ID label and "Quip can read a key" are
/// answered from a 60 s in-process cache; the .p8 bytes are never cached.
/// Everything here runs on the in-memory test backings, never the real
/// Keychain; the counters count reads that reached a backing.
final class APNsKeychainCacheTests: XCTestCase {

    private var clock = Date(timeIntervalSince1970: 2_000_000)

    override func setUp() {
        super.setUp()
        XCTAssertTrue(SingleInstanceGuard.isRunningTests)
        APNsMetadataStore.wipeForTests()
        APNsKeyStore.wipeForTests()
        APNsKeychainCache.now = { [unowned self] in self.clock }
    }

    override func tearDown() {
        APNsMetadataStore.wipeForTests()   // also resets the clock
        APNsKeyStore.wipeForTests()
        super.tearDown()
    }

    private var totalReads: Int { APNsMetadataStore.backingReadCount + APNsKeyStore.backingReadCount }
    private func resetCounts() {
        APNsMetadataStore.resetBackingReadCounts()
        APNsKeyStore.resetBackingReadCounts()
    }

    func test_repeatedProbeInputs_hitBackingAtMostOncePerValue() {
        APNsMetadataStore.keyId = "KID1234567"
        APNsMetadataStore.teamId = "TEAM123456"
        APNsMetadataStore.bundleId = "com.example.app"
        APNsKeyStore.set(Data("pem".utf8), keyId: "KID1234567")
        resetCounts()

        for _ in 0..<50 { XCTAssertEqual(PushNotificationService.currentMissingAPNsSetup(), []) }

        // 3 metadata accounts + 1 label + 1 hasKey, each once.
        XCTAssertLessThanOrEqual(APNsMetadataStore.backingReadCount, 3)
        XCTAssertLessThanOrEqual(APNsKeyStore.backingReadCount, 2)
    }

    func test_absentAnswerIsCached() {
        _ = APNsMetadataStore.bundleId
        XCTAssertFalse(APNsKeyStore.hasKey)
        resetCounts()
        for _ in 0..<20 { _ = APNsMetadataStore.bundleId; XCTAssertFalse(APNsKeyStore.hasKey) }
        XCTAssertEqual(totalReads, 0)
    }

    func test_entriesExpireAfterSixtySeconds() {
        APNsMetadataStore.bundleId = "com.example.one"
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.one")
        resetCounts()
        clock.addTimeInterval(59)
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.one")
        XCTAssertEqual(APNsMetadataStore.backingReadCount, 0)
        clock.addTimeInterval(2)
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.one")
        XCTAssertEqual(APNsMetadataStore.backingReadCount, 1, "past the TTL the Keychain is asked again")

        XCTAssertFalse(APNsKeyStore.hasKey)
        resetCounts()
        clock.addTimeInterval(61)
        XCTAssertFalse(APNsKeyStore.hasKey)
        XCTAssertEqual(APNsKeyStore.backingReadCount, 1)
    }

    func test_indefiniteReadErrorIsNotCached_metadata() {
        APNsMetadataStore.bundleId = "com.example.real"
        _ = APNsMetadataStore.bundleId   // let the one-time migration run first
        APNsKeychainCache.invalidateAll()
        APNsMetadataStore.testFailNextReads = 1
        // The failed read answers the default, but must not stick.
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.quip.QuipiOS")
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.real")
    }

    func test_indefiniteReadErrorIsNotCached_hasKeyAndLabel() {
        APNsKeyStore.set(Data("pem".utf8), keyId: "KIDAAAAAAA")
        APNsKeychainCache.invalidateAll()
        APNsKeyStore.testFailNextReads = 1
        XCTAssertFalse(APNsKeyStore.hasKey, "locked keychain: false for this call")
        XCTAssertTrue(APNsKeyStore.hasKey, "...but the failure was not cached")

        APNsKeyStore.testFailNextReads = 1
        XCTAssertNil(APNsKeyStore.keyIdLabel())
        XCTAssertEqual(APNsKeyStore.keyIdLabel(), "KIDAAAAAAA")
    }

    func test_metadataWriteInvalidates_nextReadReturnsNewValue() {
        APNsMetadataStore.bundleId = "com.example.one"
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.one")
        APNsMetadataStore.bundleId = "com.example.two"
        resetCounts()
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.two")
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.two")
        XCTAssertEqual(APNsMetadataStore.backingReadCount, 1)
    }

    func test_keyStoreWritesDropTheMetadataCacheToo() {
        // keyId resolves from the key item's label when the stored one is empty.
        APNsKeyStore.set(Data("pem".utf8), keyId: "KIDAAAAAAA")
        XCTAssertEqual(APNsMetadataStore.keyId, "KIDAAAAAAA")

        APNsKeyStore.setKeyIdLabel("KIDBBBBBBB")
        XCTAssertEqual(APNsMetadataStore.keyId, "KIDBBBBBBB", "setKeyIdLabel drops the metadata cache")

        APNsKeyStore.set(Data("pem2".utf8), keyId: "KIDCCCCCCC")
        XCTAssertEqual(APNsMetadataStore.keyId, "KIDCCCCCCC", "set drops the metadata cache")

        APNsKeyStore.clear()
        XCTAssertEqual(APNsMetadataStore.keyId, "", "clear drops the metadata cache")
        XCTAssertFalse(APNsKeyStore.hasKey)
    }

    func test_metadataWriteDropsKeyStoreCache() {
        APNsKeyStore.set(Data("pem".utf8))
        XCTAssertNil(APNsKeyStore.keyIdLabel())
        APNsMetadataStore.keyId = "KIDDDDDDDD"   // setter also labels the key
        XCTAssertEqual(APNsKeyStore.keyIdLabel(), "KIDDDDDDDD")
    }

    func test_keyWriteAndClearInvalidateHasKeyAndLabel() {
        XCTAssertFalse(APNsKeyStore.hasKey)
        XCTAssertNil(APNsKeyStore.keyIdLabel())
        APNsKeyStore.set(Data("pem".utf8), keyId: "KIDAAAAAAA")
        XCTAssertTrue(APNsKeyStore.hasKey)
        XCTAssertEqual(APNsKeyStore.keyIdLabel(), "KIDAAAAAAA")
        APNsKeyStore.clear()
        XCTAssertFalse(APNsKeyStore.hasKey)
        XCTAssertNil(APNsKeyStore.keyIdLabel())
    }

    func test_getNeverCached_readsBackingEveryTime() {
        APNsKeyStore.set(Data("pem".utf8))
        XCTAssertTrue(APNsKeyStore.hasKey)
        resetCounts()
        for _ in 0..<3 { XCTAssertEqual(APNsKeyStore.get(), Data("pem".utf8)) }
        XCTAssertEqual(APNsKeyStore.backingReadCount, 3)
    }

    /// The probe reads on a background thread; Settings writes on main. A read
    /// that started before a write must not store its answer after it, or the
    /// old value comes back for a minute.
    func test_aReadThatStartedBeforeAWriteDoesNotStoreItsStaleAnswer() {
        let before = APNsKeychainCache.currentGeneration()
        APNsMetadataStore.teamId = "NEWTEAM"            // a write lands mid-read
        APNsKeychainCache.storeMetadata("teamId", nil, readAt: before)
        APNsKeychainCache.storeHasKey(false, readAt: before)
        APNsKeychainCache.storeKeyIdLabel(nil, readAt: before)

        XCTAssertNil(APNsKeychainCache.hasKeyValue(), "stale answer must not be stored")
        XCTAssertNil(APNsKeychainCache.keyIdLabel(), "stale answer must not be stored")
        XCTAssertEqual(APNsMetadataStore.teamId, "NEWTEAM")

        let now = APNsKeychainCache.currentGeneration()
        APNsKeychainCache.storeHasKey(true, readAt: now)
        XCTAssertEqual(APNsKeychainCache.hasKeyValue(), true, "a current answer is stored")
    }

    // MARK: - generation is taken BEFORE the backing read
    //
    // The test above calls store...(readAt:) directly, so it cannot see a reader
    // that takes the generation after its backing read. These drive the real
    // readers with a write landing in the middle of the backing read.

    func test_metadataReaderTakesGenerationBeforeItReads() {
        APNsMetadataStore.bundleId = "com.example.old"
        _ = APNsMetadataStore.bundleId            // one-time migration first
        APNsKeychainCache.invalidateAll()
        APNsMetadataStore.testDuringNextRead = { APNsMetadataStore.bundleId = "com.example.new" }
        _ = APNsMetadataStore.bundleId            // read that the write interrupts
        XCTAssertNil(APNsMetadataStore.testDuringNextRead, "hook must have fired")
        XCTAssertNil(APNsKeychainCache.metadata("bundleId"), "stale answer must not be cached")
        XCTAssertEqual(APNsMetadataStore.bundleId, "com.example.new")
    }

    func test_hasKeyReaderTakesGenerationBeforeItReads() {
        APNsKeyStore.set(Data("pem".utf8), keyId: "KIDAAAAAAA")
        APNsKeychainCache.invalidateAll()
        APNsKeyStore.testDuringNextRead = { APNsKeyStore.clear() }
        _ = APNsKeyStore.hasKey
        XCTAssertNil(APNsKeyStore.testDuringNextRead, "hook must have fired")
        XCTAssertNil(APNsKeychainCache.hasKeyValue(), "stale answer must not be cached")
        XCTAssertFalse(APNsKeyStore.hasKey)
    }

    func test_keyIdLabelReaderTakesGenerationBeforeItReads() {
        APNsKeyStore.set(Data("pem".utf8), keyId: "KIDOLDOLDO")
        APNsKeychainCache.invalidateAll()
        APNsKeyStore.testDuringNextRead = { APNsKeyStore.setKeyIdLabel("KIDNEWNEWN") }
        _ = APNsKeyStore.keyIdLabel()
        XCTAssertNil(APNsKeyStore.testDuringNextRead, "hook must have fired")
        XCTAssertNil(APNsKeychainCache.keyIdLabel(), "stale answer must not be cached")
        XCTAssertEqual(APNsKeyStore.keyIdLabel(), "KIDNEWNEWN")
    }

    func test_wipeForTestsInvalidatesCaches() {
        APNsMetadataStore.bundleId = "com.example.x"
        APNsKeyStore.set(Data("pem".utf8))
        XCTAssertTrue(APNsKeyStore.hasKey)
        APNsMetadataStore.wipeForTests()
        APNsKeyStore.wipeForTests()
        XCTAssertFalse(APNsKeyStore.hasKey)
        XCTAssertNotEqual(APNsMetadataStore.bundleId, "com.example.x")
    }
}
