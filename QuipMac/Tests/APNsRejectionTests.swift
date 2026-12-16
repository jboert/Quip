import XCTest
@testable import Quip

/// Q-95: APNs status + reason survive to the caller, and only the reasons
/// that mean "this token is dead" remove a device. Pure functions, no network.
final class APNsRejectionTests: XCTestCase {

    func test_mapping_deadTokenReasonsKeepStatusAndReason() {
        XCTAssertEqual(APNsClient.mapFailure(status: 410, reason: "Unregistered", topic: "t"),
                       .unregistered(status: 410, reason: "Unregistered"))
        XCTAssertEqual(APNsClient.mapFailure(status: 410, reason: "", topic: "t"),
                       .unregistered(status: 410, reason: "Unregistered"))
        XCTAssertEqual(APNsClient.mapFailure(status: 400, reason: "BadDeviceToken", topic: "t"),
                       .unregistered(status: 400, reason: "BadDeviceToken"))
        XCTAssertEqual(APNsClient.mapFailure(status: 400, reason: "Unregistered", topic: "t"),
                       .unregistered(status: 400, reason: "Unregistered"))
    }

    func test_mapping_topicMismatchIsItsOwnResultAndNamesTheTopic() {
        XCTAssertEqual(APNsClient.mapFailure(status: 400, reason: "DeviceTokenNotForTopic", topic: "com.example.app"),
                       .deviceTokenNotForTopic(topic: "com.example.app"))
    }

    func test_mapping_otherStatuses() {
        XCTAssertEqual(APNsClient.mapFailure(status: 400, reason: "PayloadEmpty", topic: "t"), .badRequest("PayloadEmpty"))
        XCTAssertEqual(APNsClient.mapFailure(status: 403, reason: "InvalidProviderToken", topic: "t"), .invalidKey("InvalidProviderToken"))
        XCTAssertEqual(APNsClient.mapFailure(status: 429, reason: "", topic: "t"), .throttled)
        XCTAssertEqual(APNsClient.mapFailure(status: 503, reason: "", topic: "t"), .throttled)
        XCTAssertEqual(APNsClient.mapFailure(status: 500, reason: "", topic: "t"), .serverError(500))
        XCTAssertEqual(APNsClient.mapFailure(status: 404, reason: "BadPath", topic: "t"), .unknown(404, "BadPath"))
    }

    func test_decision_onlyDeadTokensRemoveTheDevice() {
        XCTAssertTrue(APNsError.unregistered(status: 410, reason: "Unregistered").removesDevice)
        XCTAssertTrue(APNsError.unregistered(status: 400, reason: "BadDeviceToken").removesDevice)
        XCTAssertFalse(APNsError.deviceTokenNotForTopic(topic: "t").removesDevice)
        XCTAssertFalse(APNsError.invalidKey("x").removesDevice)
        XCTAssertFalse(APNsError.throttled.removesDevice)
        XCTAssertFalse(APNsError.badRequest("x").removesDevice)
    }

    /// `handleSendFailure` switches on this and nothing else, so this pins what
    /// a failed send does to the registration: status + reason, through the
    /// mapping, to remove / keep / log.
    func test_sendFailureAction_fromStatusAndReason() {
        typealias Action = PushNotificationService.SendFailureAction
        func action(_ status: Int, _ reason: String) -> Action {
            PushNotificationService.sendFailureAction(
                for: APNsClient.mapFailure(status: status, reason: reason, topic: "the.topic"))
        }
        XCTAssertEqual(action(410, "Unregistered"), .removeDevice(reason: "Unregistered", status: 410))
        XCTAssertEqual(action(400, "BadDeviceToken"), .removeDevice(reason: "BadDeviceToken", status: 400))
        XCTAssertEqual(action(400, "DeviceTokenNotForTopic"), .keepDeviceTopicMismatch(topic: "the.topic"))
        XCTAssertEqual(action(400, "PayloadTooLarge"), .logOnly)
        XCTAssertEqual(action(403, "InvalidProviderToken"), .logOnly)
        XCTAssertEqual(action(429, ""), .logOnly)
        XCTAssertEqual(action(500, ""), .logOnly)
        struct NotAPNs: Error {}
        XCTAssertEqual(PushNotificationService.sendFailureAction(for: NotAPNs()), .logOnly)
    }

    // MARK: - The topic is the device's own bundle id

    /// Seen live 2026-12-08T21:22:38Z on the first build that logged reasons:
    /// `push rejected … reason=DeviceTokenNotForTopic topic=<the Mac's
    /// default>` for the phone's current token. A token is valid only under
    /// the bundle id of the app that asked for it.
    func test_topic_isTheDevicesOwnBundleIdWhenItSentOne() {
        let own = RegisteredPushDevice(token: "A", environment: "development", registeredAt: Date(),
                                       bundleId: "com.example.fork")
        XCTAssertEqual(APNsClient.topic(for: own, configured: "com.example.default"), "com.example.fork")
        let legacy = RegisteredPushDevice(token: "B", environment: "development", registeredAt: Date())
        XCTAssertEqual(APNsClient.topic(for: legacy, configured: "com.example.default"), "com.example.default")
    }

    /// The value becomes an HTTP header.
    func test_bundleIdFromTheWire_isValidatedBeforeItIsStored() {
        XCTAssertEqual(RegisteredPushDevice.validBundleId("com.example.My-App2"), "com.example.My-App2")
        XCTAssertNil(RegisteredPushDevice.validBundleId(nil))
        XCTAssertNil(RegisteredPushDevice.validBundleId(""))
        XCTAssertNil(RegisteredPushDevice.validBundleId("com.example.app\r\nx-evil: 1"))
        XCTAssertNil(RegisteredPushDevice.validBundleId("com.example app"))
        XCTAssertNil(RegisteredPushDevice.validBundleId(String(repeating: "a", count: 156)))
    }

    /// Rows saved before the field existed must still load.
    func test_deviceRowSavedBeforeTheFieldStillDecodes() throws {
        let old = Data(#"[{"token":"ABCD","environment":"development","registeredAt":0}]"#.utf8)
        let rows = try JSONDecoder().decode([RegisteredPushDevice].self, from: old)
        XCTAssertEqual(rows.first?.token, "ABCD")
        XCTAssertNil(rows.first?.bundleId)
    }

    func test_removalLine_keepsOldPrefixAndAppendsFields() {
        let line = PushNotificationService.removedDeviceLine(prefix: "4294A09D", reason: "BadDeviceToken", status: 400)
        XCTAssertEqual(line, "removed device (prefix=4294A09D) reason=BadDeviceToken status=400")
        XCTAssertEqual(PushNotificationService.removedDeviceLine(prefix: "4294A09D", reason: "manual", status: nil),
                       "removed device (prefix=4294A09D) reason=manual")
    }

    func test_pinned_statusAndReasonToRemoveOrKeep() {
        func removes(_ status: Int, _ reason: String) -> Bool {
            APNsClient.mapFailure(status: status, reason: reason, topic: "t").removesDevice
        }
        XCTAssertTrue(removes(410, "Unregistered"))
        XCTAssertTrue(removes(400, "BadDeviceToken"))
        XCTAssertFalse(removes(400, "DeviceTokenNotForTopic"))
        XCTAssertFalse(removes(400, "SomethingNew"))
        XCTAssertFalse(removes(403, "InvalidProviderToken"))
    }

    func test_topicRejectionThrottle_firstThenOnePerWindowWithCount() {
        var t = TopicRejectionThrottle(interval: 1800)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(t.note(prefix: "A", reason: "R", at: t0), 1)
        XCTAssertNil(t.note(prefix: "A", reason: "R", at: t0.addingTimeInterval(10)))
        XCTAssertNil(t.note(prefix: "A", reason: "R", at: t0.addingTimeInterval(1799)))
        XCTAssertEqual(t.note(prefix: "A", reason: "R", at: t0.addingTimeInterval(1800)), 4, "count is total rejections so far")
        XCTAssertNil(t.note(prefix: "A", reason: "R", at: t0.addingTimeInterval(1801)))
        // Another device, or another reason, has its own window.
        XCTAssertEqual(t.note(prefix: "B", reason: "R", at: t0.addingTimeInterval(20)), 1)
        XCTAssertEqual(t.note(prefix: "A", reason: "Other", at: t0.addingTimeInterval(20)), 1)
    }

    func test_topicRejectionLine() {
        let line = PushNotificationService.topicRejectedLine(prefix: "4294A09D", topic: "com.example.app", count: 1)
        XCTAssertEqual(line, "push rejected (prefix=4294A09D) reason=DeviceTokenNotForTopic topic=com.example.app action=kept-device count=1")
    }
}
