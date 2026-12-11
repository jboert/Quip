import XCTest
import CryptoKit
@testable import Quip

/// The request `APNsClient.send` actually puts on the wire. The pure
/// `topic(for:configured:)` is tested elsewhere (APNsRejectionTests), but only
/// this file would notice the `apns-topic` header being set from the Mac's
/// configured bundle id again, or the wrong host for an environment.
///
/// No network leaves the machine: the session's configuration carries a stub
/// `URLProtocol` (on THIS session only, never registered globally) that answers
/// every request itself and never calls a real loader. The stub's static state
/// is lock-guarded and reset in setUp/tearDown.
final class APNsRequestTests: XCTestCase {

    // MARK: - Stub

    final class StubProtocol: URLProtocol, @unchecked Sendable {
        struct Reply { let status: Int; let body: Data }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var reply = Reply(status: 200, body: Data())
        nonisolated(unsafe) private static var captured: [URLRequest] = []

        static func reset(reply: Reply = Reply(status: 200, body: Data())) {
            lock.withLock { self.reply = reply; captured = [] }
        }
        static var requests: [URLRequest] { lock.withLock { captured } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let r: Reply = Self.lock.withLock { Self.captured.append(request); return Self.reply }
            let response = HTTPURLResponse(url: request.url!, statusCode: r.status,
                                           httpVersion: "HTTP/2", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: r.body)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    // MARK: - Setup

    private let configured = "com.example.configured"
    private let own = "com.example.fork"

    override func setUp() {
        super.setUp()
        StubProtocol.reset()
    }

    override func tearDown() {
        StubProtocol.reset()
        super.tearDown()
    }

    private func makeClient() throws -> APNsClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let pem = P256.Signing.PrivateKey().pemRepresentation.data(using: .utf8)!
        return try APNsClient(keyId: "KEYID00000", teamId: "TEAMID0000", bundleId: configured,
                              session: URLSession(configuration: config), keyPEM: pem)
    }

    private func device(token: String = "abc123", environment: String = "development",
                        bundleId: String? = nil) -> RegisteredPushDevice {
        RegisteredPushDevice(token: token, environment: environment, registeredAt: Date(), bundleId: bundleId)
    }

    private func send(to device: RegisteredPushDevice) async throws -> URLRequest {
        let client = try makeClient()
        try await client.send(payloadData: Data("{}".utf8), toDevice: device)
        return try XCTUnwrap(StubProtocol.requests.last, "stub saw no request")
    }

    // MARK: - Header, host, path

    func test_topicHeader_isTheDevicesOwnBundleId_notTheConfiguredOne() async throws {
        let req = try await send(to: device(bundleId: own))
        XCTAssertEqual(req.value(forHTTPHeaderField: "apns-topic"), own)
    }

    func test_topicHeader_fallsBackToConfiguredWhenDeviceSentNone() async throws {
        let req = try await send(to: device(bundleId: nil))
        XCTAssertEqual(req.value(forHTTPHeaderField: "apns-topic"), configured)
    }

    func test_developmentEnvironment_usesTheSandboxHost() async throws {
        let req = try await send(to: device(token: "tok-dev", environment: "development"))
        XCTAssertEqual(req.url?.host, "api.sandbox.push.apple.com")
        XCTAssertEqual(req.url?.path, "/3/device/tok-dev")
    }

    func test_productionEnvironment_usesTheProductionHost() async throws {
        let req = try await send(to: device(token: "tok-prod", environment: "production"))
        XCTAssertEqual(req.url?.host, "api.push.apple.com")
        XCTAssertEqual(req.url?.path, "/3/device/tok-prod")
    }

    func test_request_isAnAlertPostWithBearerAuth() async throws {
        let req = try await send(to: device())
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "apns-push-type"), "alert")
        XCTAssertTrue(req.value(forHTTPHeaderField: "authorization")?.hasPrefix("bearer ") ?? false)
    }

    // MARK: - Replies

    func test_200_returns() async throws {
        StubProtocol.reset(reply: .init(status: 200, body: Data()))
        _ = try await send(to: device(bundleId: own))
    }

    func test_400_deviceTokenNotForTopic_carriesTheTopicThatWasSent() async throws {
        StubProtocol.reset(reply: .init(status: 400, body: Data(#"{"reason":"DeviceTokenNotForTopic"}"#.utf8)))
        do {
            _ = try await send(to: device(bundleId: own))
            XCTFail("expected a throw")
        } catch let error as APNsError {
            XCTAssertEqual(error, .deviceTokenNotForTopic(topic: own),
                           "must carry the device's own id that was sent, not the configured one")
        }
    }

    func test_410_isUnregistered() async throws {
        StubProtocol.reset(reply: .init(status: 410, body: Data(#"{"reason":"Unregistered"}"#.utf8)))
        do {
            _ = try await send(to: device())
            XCTFail("expected a throw")
        } catch let error as APNsError {
            XCTAssertEqual(error, .unregistered(status: 410, reason: "Unregistered"))
        }
    }
}
