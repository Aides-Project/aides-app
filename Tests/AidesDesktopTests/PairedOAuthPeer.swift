#if DEBUG
import AidesCore
import Foundation
import Security
import XCTest
@testable import AidesDesktop

/// Child process used by scripts/test-paired-oauth.py. The private pipe is
/// separate from test output. Neither challenges nor codes belong in logs.
final class PairedOAuthPeer: XCTestCase {
    @MainActor func testPeer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fd = env["AIDES_PEER_PIPE"].flatMap(Int32.init),
              let port = env["AIDES_PEER_PORT"].flatMap(Int.init),
              let ca = env["AIDES_PEER_CA"] else { throw XCTSkip("integration peer") }
        let pipe = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let anchor = try Data(contentsOf: URL(fileURLWithPath: ca))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 12
        let session = URLSession(configuration: configuration, delegate: PeerTrust(anchor), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let peer = try Peer(port: port)
        try await ServerClient.$testSession.withValue(session) {
            var data = Data()
            while true {
                let chunk = pipe.availableData
                if chunk.isEmpty { break }
                data.append(chunk)
                while let end = data.firstIndex(of: 10) {
                    let message = try JSONDecoder().decode(ComponentJSON.self, from: data[..<end])
                    data.removeSubrange(...end)
                    let result: ComponentJSON
                    do { result = .object(["ok": try await peer.run(message)]) }
                    catch ServerError.response(let status, _) { result = .object(["http": .number(Double(status))]) }
                    catch let error as URLError { result = .object(["network": .number(Double(error.errorCode))]) }
                    catch { result = .object(["failure": .string(String(describing: type(of: error)))]) }
                    try pipe.write(contentsOf: JSONEncoder().encode(result) + Data([10]))
                }
            }
        }
    }
}

private final class PeerTrust: NSObject, URLSessionTaskDelegate {
    let anchor: Data
    init(_ anchor: Data) { self.anchor = anchor }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let ca = SecCertificateCreateWithData(nil, anchor as CFData),
              SecTrustSetAnchorCertificates(trust, [ca] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor private final class Peer {
    private var server: ServerClient
    private var listener: OAuthLoopbackReceiver?
    private lazy var components = ComponentClient(area: nil) { [unowned self] fields in
        try await self.server.post(["components", "manage"], body: fields)
    }

    init(port: Int) throws {
        server = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:\(port)"))
    }

    func run(_ message: ComponentJSON) async throws -> ComponentJSON {
        let body = message["body"]?.objectValue ?? [:]
        switch message["action"]?.stringValue {
        case "pair":
            let credential: AccountCredential = try await server.post(["pair"], body: body)
            server.credential = credential
            return .object(["id": .string(credential.deviceID.uuidString), "pid": .number(Double(getpid()))])
        case "sync":
            return try await server.get(["sync", "bootstrap"])
        case "revoke":
            return try await server.delete(["devices", message.text("id")])
        case "manage":
            return try await components.request(message.text("operation"), body)
        case "refresh":
            await components.refresh()
            guard let catalog = components.catalog else { throw ServerError.invalidResponse }
            return catalog
        case "listen":
            listener?.close()
            listener = try await OAuthLoopbackReceiver(.component, timeout: .seconds(60))
            return .number(Double(try XCTUnwrap(listener?.port)))
        case "arm":
            guard let listener, let url = URL(string: message.text("authorization")) else { throw ServerError.invalidResponse }
            try listener.arm(authorizationURL: url, callbackPath: message.text("callbackPath"),
                             issuer: message["issuer"]?.stringValue)
            return .bool(true)
        case "receive":
            guard let listener else { throw ServerError.invalidResponse }
            defer { listener.close(); self.listener = nil }
            return .string(try await listener.receive().rawTarget)
        default: throw ServerError.invalidResponse
        }
    }
}
#endif
