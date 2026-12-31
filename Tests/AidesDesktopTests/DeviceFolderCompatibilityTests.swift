#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// The per-request synthetic bearer selects a reply. No global interceptor or live server.
private final class FolderProtocolPeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1", request.httpMethod == "POST",
              url.path == "/api/v1/device-files" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var status = 200
        let body: String
        switch request.value(forHTTPHeaderField: "Authorization") {
        case "Bearer legacy":
            body = """
                {"board":{"profiles":[{"id":"B5CF1FA7-B166-42EC-8FEE-0C6F0F89B25D",
                "alias":"Peer","version":1,"enabled":false,"lastSeen":"2026-01-01T00:00:00Z"}],
                "turns":[],"tickets":[]}}
                """
        case "Bearer future":
            body = #"{"folderProtocol":2,"board":{"profiles":[],"turns":[],"tickets":[]}}"#
        case "Bearer current":
            body = #"{"folderProtocol":1,"board":{"profiles":[],"turns":[],"tickets":[]}}"#
        case "Bearer upgrade":
            status = 426
            body = "{}"
        case "Bearer revoked":
            status = 401
            body = "{}"
        case "Bearer wrongType":
            body = #"{"folderProtocol":"1","board":{"profiles":[],"turns":[],"tickets":[]}}"#
        case "Bearer damagedLegacy":
            body = #"{"board":{"profiles":[{}],"turns":[],"tickets":[]}}"#
        case "Bearer damagedCurrent":
            body = #"{"folderProtocol":1,"board":{}}"#
        case "Bearer unrelated":
            body = #"{"status":"ok"}"#
        case "Bearer truncated":
            body = "{"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct DeviceFolderCompatibilityTests {
    private let workspace = UUID()
    private let device = UUID()

    private func call(_ fixture: String, action: DeviceCall.Action = .poll,
                      lease: ConnectionRequests? = nil) async throws -> DeviceReply {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FolderProtocolPeer.self]
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try await ServerClient.$testSession.withValue(session) {
            let client = try ServerClient(endpoint: ServerEndpoint("http://127.0.0.1:53233"),
                                          credential: .init(token: fixture, deviceID: device), requests: lease)
            var request = DeviceCall(action, workspace: workspace)
            if action == .register { request.profile = DeviceProfile(device, alias: "") }
            return try await client.post(["device-files"], body: request)
        }
    }

    @Test(arguments: ["legacy", "future", "upgrade"])
    func incompatibleHostRejectsBoardAndCanRecoverAfterUpgrade(_ fixture: String) async {
        let registration = DeviceRegistration()
        let result = await registration.refresh(device: device, local: false) {
            try await call(fixture)
        } register: { _ in
            Issue.record("An incompatible poll must not issue a registration")
            return DeviceBoard()
        }
        #expect(result == nil && registration.issue == .incompatible)
        #expect(registration.readFailed && registration.successfulReads == 0)
        registration.retry()
        let recovered = await registration.refresh(device: device, local: false) {
            try await call("current")
        } register: { _ in
            var board = DeviceBoard()
            board.profiles = [DeviceProfile(device, alias: "")]
            return board
        }
        #expect(recovered != nil && registration.issue == nil && registration.successfulReads == 1)
    }

    @Test(arguments: ["legacy", "upgrade"])
    func incompatibleRegistrationDoesNotFallbackToAnOrdinaryHeartbeat(_ fixture: String) async {
        let registration = DeviceRegistration()
        var proofs: [Bool] = []
        let result = await registration.refresh(device: device, local: true) {
            try await call("current")
        } register: { prove in
            proofs.append(prove)
            return try await call(fixture, action: .register).board
        }
        #expect(result == nil && registration.issue == .incompatible)
        #expect(proofs == [true])
    }

    @Test(arguments: ["wrongType", "damagedLegacy", "damagedCurrent", "unrelated", "truncated", "offline"])
    func malformedResponseAndTransportErrorsAreNotVersionSignals(_ fixture: String) async {
        let registration = DeviceRegistration()
        let result = await registration.refresh(device: device, local: false) {
            do {
                return try await call(fixture)
            } catch {
                if fixture == "offline" {
                    #expect((error as? URLError)?.code == .notConnectedToInternet)
                } else if case ServerError.invalidResponse = error {
                    // A malformed packet must never be treated as a host version.
                } else {
                    Issue.record("Unexpected failure for a malformed packet")
                }
                throw error
            }
        } register: { _ in
            Issue.record("An unreadable poll must not issue a registration")
            return DeviceBoard()
        }
        #expect(result == nil && registration.issue == .poll)
    }

    @Test func unauthorizedResponseStillRevokesTheLease() async {
        let registration = DeviceRegistration()
        var revoked = false
        let lease = ConnectionRequests { revoked = true }
        let result = await registration.refresh(device: device, local: false) {
            try await call("revoked", lease: lease)
        } register: { _ in
            Issue.record("Revoked lease must not register")
            return DeviceBoard()
        }
        #expect(revoked && result == nil && registration.issue == nil)
        #expect(registration.successfulReads == 0)
    }
}
#endif
