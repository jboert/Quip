import XCTest
@testable import Quip

/// US-001 requirement: the device token store must dedupe by token and
/// round-trip through UserDefaults across instances. These tests run the
/// service against an isolated UserDefaults suite so they don't collide
/// with real app state or other tests.
///
/// The suite has to be passed in: the Mac suite is app-hosted with the real
/// bundle id, so `UserDefaults.standard` here is the owner's com.quip.mac
/// domain. These tests used to register and remove ROUNDTRIP…, REMOVEME and
/// DEDUPTOKEN in the owner's live `registeredPushDevices` list.
@MainActor
final class PushRegisteredDeviceStoreTests: XCTestCase {

    // One fixed suite, emptied around every test. A suite per test (a UUID
    // name) left an empty plist in ~/Library/Preferences for each test, every
    // run: removePersistentDomain empties a domain but keeps its file.
    private static let suiteName = "com.quip.mac.tests.push-registry"
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        defaults = TestSafeDefaults.suite("push-registry")
        defaults.removePersistentDomain(forName: Self.suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: Self.suiteName)
        defaults = nil
    }

    func test_defaultStore_isNotTheOwnersDomainUnderTests() {
        XCTAssertTrue(SingleInstanceGuard.isRunningTests)
        XCTAssertFalse(PushNotificationService.defaultStore === UserDefaults.standard,
                       "a service built without an explicit suite must still stay out of com.quip.mac")
    }

    func test_registerDevice_persistsSingleEntry() {
        let svc = PushNotificationService(defaults: defaults)
        XCTAssertTrue(svc.devices.isEmpty, "a fresh suite starts with no devices")

        svc.registerDevice(token: "ABCDEF1234", environment: "development")

        XCTAssertEqual(svc.devices.count, 1)
        XCTAssertEqual(svc.devices.last?.token, "ABCDEF1234")
        XCTAssertEqual(svc.devices.last?.environment, "development")
        XCTAssertNotNil(defaults.data(forKey: "registeredPushDevices"),
                        "the registry persists to the injected suite")
    }

    /// The phone says which app owns its token; the Mac keeps that with the
    /// device, across a reload, and a later registration without it (an older
    /// phone build) or with a bad one does not erase it.
    func test_registerDevice_keepsTheDevicesBundleId() {
        let svc = PushNotificationService(defaults: defaults)
        svc.registerDevice(token: "TOPICTOKEN", environment: "development", bundleId: "com.example.fork")
        XCTAssertEqual(svc.devices.last?.bundleId, "com.example.fork")

        svc.registerDevice(token: "TOPICTOKEN", environment: "development")
        XCTAssertEqual(svc.devices.last?.bundleId, "com.example.fork", "nil must not erase it")
        svc.registerDevice(token: "TOPICTOKEN", environment: "development", bundleId: "bad id\r\n")
        XCTAssertEqual(svc.devices.last?.bundleId, "com.example.fork", "an invalid one must not replace it")

        let reloaded = PushNotificationService(defaults: defaults)
        XCTAssertEqual(reloaded.devices.last?.bundleId, "com.example.fork")

        svc.registerDevice(token: "OLDPHONE", environment: "development")
        XCTAssertNil(svc.devices.last?.bundleId, "no bundle id sent: the Mac's configured one is used")
    }

    func test_registerDevice_dedupesByToken() {
        let svc = PushNotificationService(defaults: defaults)

        svc.registerDevice(token: "DEDUPTOKEN", environment: "development")
        svc.registerDevice(token: "DEDUPTOKEN", environment: "development")
        svc.registerDevice(token: "DEDUPTOKEN", environment: "production")

        XCTAssertEqual(svc.devices.count, 1)
        XCTAssertEqual(svc.devices.last?.environment, "production",
                       "Re-registering with a different environment should update the existing entry")
    }

    func test_registerDevice_normalizesToUppercase() {
        let svc = PushNotificationService(defaults: defaults)
        svc.registerDevice(token: "abc123def", environment: "development")
        XCTAssertTrue(svc.devices.contains(where: { $0.token == "ABC123DEF" }))
    }

    func test_registerDevice_rejectsEmptyToken() {
        let svc = PushNotificationService(defaults: defaults)
        svc.registerDevice(token: "", environment: "development")
        XCTAssertTrue(svc.devices.isEmpty)
    }

    func test_removeDevice_dropsMatchingToken() {
        let svc = PushNotificationService(defaults: defaults)
        svc.registerDevice(token: "REMOVEME", environment: "development")
        XCTAssertTrue(svc.devices.contains(where: { $0.token == "REMOVEME" }))
        svc.removeDevice(token: "REMOVEME")
        XCTAssertFalse(svc.devices.contains(where: { $0.token == "REMOVEME" }))
    }

    func test_persistence_roundTripsAcrossInstances() {
        let token = "ROUNDTRIP\(Int.random(in: 1000...9999))"
        let first = PushNotificationService(defaults: defaults)
        first.registerDevice(token: token, environment: "development")

        let second = PushNotificationService(defaults: defaults)
        XCTAssertTrue(second.devices.contains(where: { $0.token == token }),
                      "Second instance should load persisted devices from UserDefaults")
    }

    // MARK: - Stale registrations (board Q-95 follow-ups)

    private func device(_ token: String, daysAgo: Double, now: Date) -> RegisteredPushDevice {
        RegisteredPushDevice(token: token, environment: "development",
                             registeredAt: now.addingTimeInterval(-daysAgo * 86_400))
    }

    func test_staleDevices_areThoseNotRefreshedForThirtyDays() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let devices = [device("FRESH", daysAgo: 0, now: now),
                       device("MONTH", daysAgo: 29.9, now: now),
                       device("OLD", daysAgo: 35.5, now: now)]
        let stale = PushNotificationService.staleDevices(devices, now: now)
        XCTAssertEqual(stale.map(\.token), ["OLD"])
        XCTAssertEqual(stale.first?.days, 35)
    }

    func test_prune_dropsStaleRowsAndTheirPreferences_andKeepsFreshOnes() throws {
        let now = Date()
        let rows = [device("OLDTOKEN", daysAgo: 40, now: now),
                    device("NEWTOKEN", daysAgo: 1, now: now)]
        defaults.set(try JSONEncoder().encode(rows), forKey: "registeredPushDevices")
        // Loading prunes.
        let svc = PushNotificationService(defaults: defaults)
        XCTAssertEqual(svc.devices.map(\.token), ["NEWTOKEN"])
        // And the drop is persisted.
        let reloaded = PushNotificationService(defaults: defaults)
        XCTAssertEqual(reloaded.devices.map(\.token), ["NEWTOKEN"])
    }

    func test_reRegistering_refreshesTheAge_soAnActivePhoneIsNeverPruned() {
        let svc = PushNotificationService(defaults: defaults)
        svc.registerDevice(token: "ACTIVE", environment: "development")
        svc.pruneStaleDevices(now: Date().addingTimeInterval(29 * 86_400))
        XCTAssertEqual(svc.devices.map(\.token), ["ACTIVE"])
        svc.pruneStaleDevices(now: Date().addingTimeInterval(31 * 86_400))
        XCTAssertTrue(svc.devices.isEmpty)
    }
}
