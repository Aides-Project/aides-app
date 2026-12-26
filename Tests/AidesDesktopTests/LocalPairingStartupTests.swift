#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private final class UnpairedTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1", url.port == 63127,
              let client, request.httpMethod == "GET" else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress)
            return
        }
        let healthy = url.path == "/api/v1/health"
        if !healthy {
            #expect(url.path == "/api/v1/sync/bootstrap")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer revoked")
        }
        let response = HTTPURLResponse(url: url, statusCode: healthy ? 200 : 401, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data((healthy ? #"{"status":"ok"}"# : #"{"reason":"Revoked"}"#).utf8))
        client.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct LocalPairingStartupTests {
    @Test(arguments: ["missing", "revoked", "legacy"])
    func restoreRetryAndRestartCannotRecreateAnIdentity(_ scenario: String) async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appending(path: "aides-owner-startup-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceConnectionStore(directory: root)
        let device = UUID()
        let target = WorkspaceIdentity(id: UUID(), path: root.path, volume: 1, directory: 2, database: 3)
        let item = SavedWorkspace(identity: target, name: "Fixture", owner: "Test", lastUsed: .now,
                                  account: UUID(), pairedID: device)
        let record = scenario == "legacy" ? WorkspaceConnection(mode: .local) :
            WorkspaceConnection(mode: .local, workspaceID: target.id, account: item.account, active: item)
        try store.save(record)
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [UnpairedTransport.self]
        let session = URLSession(configuration: sessionConfiguration)
        defer { session.invalidateAndCancel() }
        var commands = [String]()
        let fixture = LocalPairingFixture(store: store, credential: scenario == "revoked"
            ? .init(token: "revoked", deviceID: device) : nil) { command, arguments in
            commands.append(command)
            switch command {
            case "address": return "http://127.0.0.1:63127"
            case "workspace-location": return target.path
            case "start", "initialize-local": return ""
            case "workspace-identity": return String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
            case "invite-local":
                #expect(arguments == [target.path, target.proof])
                throw CancellationError() // Stop before enrollment, still under the isolated transport.
            default: throw ServerError.invalidResponse
            }
        }
        try await LocalPairingFixture.$current.withValue(fixture) {
            try await ServerClient.$testSession.withValue(session) {
                let first = Workspace()
                await first.restore()
                let stale = try #require(first.localRecovery)
                #expect(stale.identity == target)
                await first.retryConnection()
                await first.recoverLocalPairing(stale)
                #expect(!first.isConnected && first.deviceID == nil)
                let restarted = Workspace()
                await restarted.restore()
                await restarted.retryConnection()
                let reviewed = try #require(restarted.localRecovery)
                #expect(commands.filter { $0 == "start" }.count == 4)
                #expect(!commands.contains("invite") && !commands.contains("invite-local"))
                #expect(try store.load() == record)
                await restarted.recoverLocalPairing(reviewed)
                await restarted.recoverLocalPairing(reviewed)
                #expect(commands.filter { $0 == "invite-local" }.count == 1)
                #expect(!restarted.isConnected && restarted.deviceID == nil)
                #expect(try store.load() == record)
            }
        }
    }
}
#endif
