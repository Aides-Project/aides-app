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
        configuration.timeoutIntervalForResource = env["AIDES_PAIR_WINDOWS"] == "1" ? 45 : 12
        let session = URLSession(configuration: configuration, delegate: PeerTrust(anchor), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let peer = try Peer(port: port)
        try await ServerClient.$testSession.withValue(session) {
            defer { peer.closeWindows() }
            var data = Data()
            while true {
                // The long polls and any open windows must keep receiving changes
                // while this process waits for the next command.
                let chunk = await Task.detached { pipe.availableData }.value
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

final class PeerTrust: NSObject, URLSessionTaskDelegate {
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
    private let apple = PairedApplePeer()
    private var windows: PairedCenterWindows?
    private lazy var components = ComponentClient(area: nil) { [unowned self] fields in
        try await self.server.post(["components", "manage"], body: fields)
    }

    init(port: Int) throws {
        server = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:\(port)"))
    }

    func closeWindows() {
        windows?.close()
        windows = nil
    }

    func run(_ message: ComponentJSON) async throws -> ComponentJSON {
        let body = message["body"]?.objectValue ?? [:]
        switch message["action"]?.stringValue {
        case "pair":
            let credential: AccountCredential = try await server.post(["pair"], body: body)
            server.credential = credential
            return .object(["id": .string(credential.deviceID.uuidString), "pid": .number(Double(getpid()))])
        case "openWindows":
            guard ProcessInfo.processInfo.environment["AIDES_PAIR_WINDOWS"] == "1", windows == nil,
                  let area = UUID(uuidString: message.text("area")) else { throw ServerError.invalidAddress }
            let initial: SyncBootstrap = try await server.get(["sync", "bootstrap"])
            windows = try PairedCenterWindows(server: server, initial: initial, area: area, local: message.flag("local"))
            return .bool(true)
        case "windows":
            guard let windows else { throw ServerError.invalidAddress }
            return try windows.observe(message)
        case "apple":
            guard let workspace = UUID(uuidString: message.text("workspace")) else { throw ServerError.invalidResponse }
            return try await apple.run(server, workspace: workspace)
        case "stopApple":
            try await apple.stop()
            return .bool(true)
        case "device":
            return try await server.post(["device-files"], body: body)
        case "area":
            return try await server.post(["areas"], body: body)
        case "sync":
            return try await server.get(["sync", "bootstrap"])
        case "snapshot":
            let access = try JSONDecoder().decode(ArtifactAccess.self, from: JSONEncoder().encode(body))
            var transport = server
            transport.requests = ConnectionRequests(revoked: {})
            let download = try await transport.artifact(access)
            return .string(LocalImport.digest(download.data))
        case "workspace":
            // Keep pairing and credentials inside this process. Only allow
            // workspace operations exercised by the parity fixture.
            let route = message.text("path").split(separator: "/").map(String.init)
            guard let group = route.first,
                  ["settings", "models", "local-models", "areas", "projects", "chats", "threads",
                   "context", "tasks", "state", "events", "sync", "reply-preview"].contains(group),
                  route.allSatisfy({ !$0.contains(".") && !$0.contains("%") }),
                  group != "models" || route.count == 1 else { throw ServerError.invalidAddress }
            var query = message["after"]?.stringValue.map { [URLQueryItem(name: "after", value: $0)] } ?? []
            if let mode = message["inspection"]?.stringValue {
                guard group == "tasks", route.last == "operations", ["pending", "review"].contains(mode) else {
                    throw ServerError.invalidAddress
                }
                query.append(URLQueryItem(name: mode, value: "1"))
            }
            if message["body"] != nil { return try await server.post(route, body: body, query: query) }
            return try await server.get(route, query: query)
        case "revoke":
            return try await server.delete(["devices", message.text("id")])
        case "manage":
            return try await components.request(message.text("operation"), body)
        case "refresh":
            await components.refresh()
            guard let catalog = components.catalog else { throw ServerError.invalidResponse }
            return catalog
        case "signIn":
            let browser = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Fixtures/Transport/standard_oauth.py")
            guard let folder = ProcessInfo.processInfo.environment["AIDES_PEER_CA"],
                  let port = message["port"]?.intValue else { throw ServerError.invalidResponse }
            let issuer = URL(filePath: folder).deletingLastPathComponent().appending(path: "issuer")
            return try await signIn(browser: browser, issuer: issuer, port: port)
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

    private func signIn(browser: URL, issuer: URL, port: Int) async throws -> ComponentJSON {
        await components.refresh()
        guard let revision = components.revision, let workspace = components.catalog?["workspaceID"],
              let installation = components.installations.first, installation.flag("official"),
              let connector = installation["connectors"]?["demo"],
              ComponentAccountAccess.requiresStandardProfile(connector),
              let choice = connector.items("connections").first else { throw ServerError.invalidResponse }
        let access = try await ComponentAccountAccess.discover(client: components, installation: installation.fieldID,
            entry: "demo", workspace: workspace, local: false, standard: true)
        guard let profile = access.profile(entry: "demo", choice: choice, standard: true) else {
            throw ServerError.invalidResponse
        }
        let fields: ComponentClient.Payload = ["workspaceID": workspace, "installation": .string(installation.fieldID),
            "entry": .string("demo"), "name": .string("Native sign-in"), "method": .string("oauth"),
            "subject": .string("oauth"), "declaration": .string(profile.text("declaration")),
            "origin": .string(profile.text("origin")), "scopes": .array([.string("read")])]
        var attempts = 0
        let connected = try await components.signIn(fields, at: revision, profile: profile, exchanging: { attempts += 1 }) { url in
            let process = Process(), input = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/python3")
            process.arguments = ["-I", browser.path, "browse", String(port)]
            process.currentDirectoryURL = issuer
            process.standardInput = input
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                try input.fileHandleForWriting.write(contentsOf: Data(url.absoluteString.utf8))
                try input.fileHandleForWriting.close()
                process.waitUntilExit()
                return process.terminationStatus == 0
            } catch { return false }
        }
        guard connected, attempts == 1, components.connections.count == 1,
              let account = components.connections.first?["id"] else { throw ServerError.invalidResponse }
        return account
    }
}
#endif
