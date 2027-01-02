import AidesCore
import CryptoKit
import Foundation
import Security

struct ServerEndpoint: Sendable {
    static let localAddress = "http://127.0.0.1:8317"

    let url: URL
    var isLoopback: Bool {
        Self.loopbackHosts.contains(url.host?.lowercased() ?? "")
    }

    private static let loopbackHosts = ["localhost", "127.0.0.1", "::1", "[::1]"]

    init(_ address: String) throws {
        guard var components = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/"
        else { throw ServerError.invalidAddress }

        let loopback = Self.loopbackHosts.contains(host)
        guard components.scheme == "https" || (components.scheme == "http" && loopback) else {
            throw ServerError.insecureAddress
        }
        components.path = ""
        guard let url = components.url else { throw ServerError.invalidAddress }
        self.url = url
    }
}

enum ServerError: LocalizedError {
    case invalidAddress
    case insecureAddress
    case invalidResponse
    case response(status: Int, message: String)
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            "Enter a server address with its scheme and port, such as \(ServerEndpoint.localAddress)."
        case .insecureAddress:
            "Remote server addresses require HTTPS."
        case .invalidResponse:
            "The server returned an unreadable response. Check that your client and server versions match."
        case let .response(_, message):
            message
        case let .keychain(status):
            "The device credential could not be saved or read in Keychain (\(status))."
        }
    }

    var isUnauthorized: Bool {
        if case .response(401, _) = self { return true }
        return false
    }
}

struct AccountCredential: Codable, Sendable {
    let token: String
    let deviceID: UUID
}

private struct ErrorResponse: Decodable, Sendable {
    private enum Field: String, CodingKey { case error, reason }

    let message: String?

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Field.self)
        message = (try? values.decode(String.self, forKey: .reason)) ??
            (try? values.decode(String.self, forKey: .error))
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// A fresh lease for each pairing, even when reconnecting to the same URL.
/// Cancelling transport alone isn't sufficient: a late successful POST or 401
/// must be discarded before any caller can apply it to the next workspace.
@MainActor
final class ConnectionRequests {
    private var pending: [UUID: () -> Void] = [:]
    private var drains: [CheckedContinuation<Void, Never>] = []
    private var revoked: (() -> Void)?

    init(revoked: @escaping () -> Void) { self.revoked = revoked }

    func invalidate() {
        guard revoked != nil else { return }
        revoked = nil
        for cancel in pending.values { cancel() }
    }

    /// A cancelled operation may still be entering URLSession. Owners of a
    /// short-lived transport must wait for those calls before destroying it.
    func drain() async {
        guard !pending.isEmpty else { return }
        await withCheckedContinuation { drains.append($0) }
    }

    func run<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard revoked != nil else { throw CancellationError() }
        try Task.checkCancellation()
        let id = UUID()
        let work = Task {
            try Task.checkCancellation()
            return try await operation()
        }
        pending[id] = { work.cancel() }
        defer {
            pending[id] = nil
            if pending.isEmpty {
                for waiter in drains { waiter.resume() }
                drains.removeAll()
            }
        }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        guard let revoked, !Task.isCancelled else { throw CancellationError() }
        if case .failure(let error) = result, (error as? ServerError)?.isUnauthorized == true {
            invalidate()
            revoked()
            throw CancellationError()
        }
        return try result.get()
    }
}

/// Keep every field off the legacy root. A host can change after the
/// capability check, and an older decoder would ignore a version field.
/// Only the HTTP body is wrapped, never the draft or receipt identity.
struct ExplicitInput<Body: Encodable & Sendable>: Encodable, Sendable {
    let explicitInput: Body
    init(_ body: Body) { explicitInput = body }
}

struct ServerClient: Sendable {
    #if DEBUG
    // An isolated integration test can trust its ephemeral CA for a scoped task.
    @TaskLocal static var testSession: URLSession?

    // SwiftUI creates independent tasks for open windows. Only reuse their
    // test transport on a loopback client built inside the scoped fixture.
    private let fixtureSession = ServerClient.testSession
    #endif

    private static let defaultSession = makeSession(waitingForApple: false)
    private static let appleSession = makeSession(waitingForApple: true)
    private static let homeQuestionSession = makeSession(waitingForApple: false, homeQuestion: true)

    static func session(waitingForApple: Bool = false) -> URLSession {
        #if DEBUG
        if let testSession { return testSession }
        #endif
        return waitingForApple ? appleSession : defaultSession
    }

    /// Byte streams run in SwiftUI tasks which need not inherit task locals.
    /// Honor the same loopback-only fixture scope as the JSON transport.
    var streamSession: URLSession {
        #if DEBUG
        if endpoint.isLoopback, let fixtureSession { return fixtureSession }
        #endif
        return Self.session()
    }

    private static func makeSession(waitingForApple: Bool, homeQuestion: Bool = false) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // The server may send no bytes until the target Mac finishes. Allow
        // time for gateway validation and transit outside the broker's lease.
        configuration.timeoutIntervalForRequest = waitingForApple ? AppleInvocation.executionTimeout + 15 : 35
        configuration.timeoutIntervalForResource = waitingForApple ? AppleInvocation.executionTimeout + 30 : 45
        if homeQuestion {
            // A first local answer may also have to load the selected weights.
            configuration.timeoutIntervalForRequest = 180
            configuration.timeoutIntervalForResource = 195
        }
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    let endpoint: ServerEndpoint
    var credential: AccountCredential? = nil
    var requests: ConnectionRequests?

    @MainActor func get<Response: Decodable & Sendable>(
        _ route: [String], query: [URLQueryItem] = []
    ) async throws -> Response {
        try await request("GET", route: route, query: query)
    }

    @MainActor func post<Body: Encodable & Sendable, Response: Decodable & Sendable>(
        _ route: [String], body: Body, query: [URLQueryItem] = [], waitingForApple: Bool = false
    ) async throws -> Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try await request("POST", route: route, query: query, body: encoder.encode(body),
                                 session: Self.session(waitingForApple: waitingForApple))
    }

    @MainActor func homeAction(_ action: HomeAgentAction) async throws -> HomeAgentSnapshot {
        // Only the two typed, host-offered queries still use this envelope.
        // Free-form messages belong to the selected chat and its model route.
        guard action.question == nil else { throw CancellationError() }
        guard action.action == .ask else {
            guard action.scopeQuery == nil, action.scopeEdit == nil else { throw CancellationError() }
            return try await post(["home", "action"], body: action)
        }
        guard (action.scopeQuery != nil) != (action.scopeEdit != nil) else { throw CancellationError() }
        #if DEBUG
        let session = Self.testSession ?? Self.homeQuestionSession
        #else
        let session = Self.homeQuestionSession
        #endif
        return try await request("POST", route: ["home", "action"], body: AppJSON.encoder().encode(ExplicitInput(action)),
                                 session: session)
    }

    @MainActor func delete<Response: Decodable & Sendable>(_ route: [String], query: [URLQueryItem] = []) async throws -> Response {
        try await request("DELETE", route: route, query: query)
    }

    @MainActor private func request<Response: Decodable & Sendable>(
        _ method: String, route: [String], query: [URLQueryItem] = [], body: Data? = nil,
        session: URLSession = Self.session()
    ) async throws -> Response {
        #if DEBUG
        let session = endpoint.isLoopback ? fixtureSession ?? session : session
        #endif
        if let requests {
            return try await requests.run {
                try await send(method, route: route, query: query, body: body, session: session)
            }
        }
        return try await send(method, route: route, query: query, body: body, session: session)
    }

    private func send<Response: Decodable & Sendable>(
        _ method: String, route: [String], query: [URLQueryItem], body: Data?, session: URLSession
    ) async throws -> Response {
        guard ChatPresentationMode.allows(route) else { throw CancellationError() }
        let url = (["api", "v1"] + route).reduce(endpoint.url) {
            $0.appendingPathComponent($1)
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ServerError.invalidAddress
        }
        if !query.isEmpty { components.queryItems = query }
        guard let address = components.url else { throw ServerError.invalidAddress }
        var request = URLRequest(url: address, timeoutInterval: session.configuration.timeoutIntervalForRequest)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let offersPresentation = credential != nil && ChatPresentationMode.enabled
        if offersPresentation {
            request.setValue(ChatPresentationProtocol.version, forHTTPHeaderField: ChatPresentationProtocol.header)
            request.setValue(ChatPresentationProtocol.turnVersion, forHTTPHeaderField: ChatPresentationProtocol.turnHeader)
        }
        let standaloneEdit = ProjectEditProtocol.standalone(route)
        if let credential {
            if offersPresentation || standaloneEdit {
                request.setValue(ProjectEditProtocol.version, forHTTPHeaderField: ProjectEditProtocol.header)
            }
            request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        }

        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ServerError.invalidResponse }
        let decoder = JSONDecoder()
        if !offersPresentation || http.value(forHTTPHeaderField: ChatPresentationProtocol.header) != ChatPresentationProtocol.version {
            decoder.userInfo[.legacyChatProjection] = true
        } else if http.value(forHTTPHeaderField: ChatPresentationProtocol.turnHeader) == ChatPresentationProtocol.turnVersion {
            decoder.userInfo[.negotiatedChatTurn] = true
        }
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: text) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO 8601 date")
        }
        guard (200..<300).contains(http.statusCode) else {
            let error = try? decoder.decode(ErrorResponse.self, from: data)
            throw ServerError.response(
                status: http.statusCode,
                message: error?.message ?? "The server returned status \(http.statusCode)."
            )
        }
        // Resource choices also carry unrelated, pre-edit requests.
        if standaloneEdit, route != ["resource-choices"],
           http.value(forHTTPHeaderField: ProjectEditProtocol.header) != ProjectEditProtocol.version {
            throw ServerError.response(status: 426, message: "Update Aides on the workspace host.")
        }
        do {
            return try decoder.decode(Response.self, from: data)
        } catch DecodingError.dataCorrupted(let context)
                    where route == ["device-files"] && context.underlyingError is DeviceReply.UnsupportedFolderProtocol {
            throw ServerError.response(status: 426, message: "Update Aides on the workspace host.")
        } catch {
            throw ServerError.invalidResponse
        }
    }
}

enum CredentialStore {
    private static let store = LocalKeychain(service: "org.typogalaxy.aides.device")

    static func read(for endpoint: ServerEndpoint) throws -> AccountCredential? {
        guard let data = try store.read(account: endpoint.url.absoluteString) else { return nil }
        return try JSONDecoder().decode(AccountCredential.self, from: data)
    }

    static func save(_ credential: AccountCredential, for endpoint: ServerEndpoint) throws {
        try store.save(JSONEncoder().encode(credential), account: endpoint.url.absoluteString)
    }

    static func delete(for endpoint: ServerEndpoint) throws {
        try store.delete(account: endpoint.url.absoluteString)
    }

    static func stage(_ credential: AccountCredential, transitionID: UUID) throws {
        try store.save(JSONEncoder().encode(credential), account: stagingAccount(transitionID))
    }

    static func read(account: UUID?, endpoint: ServerEndpoint) throws -> AccountCredential? {
        guard let account else { return try read(for:endpoint) }
        guard let data = try store.read(account:stagingAccount(account)) else { return nil }
        return try JSONDecoder().decode(AccountCredential.self, from:data)
    }

    static func discard(transitionID: UUID) throws {
        try store.delete(account: stagingAccount(transitionID))
    }

    private static func stagingAccount(_ id: UUID) -> String {
        "pending-switch:\(id.uuidString)"
    }
}

struct LocalKeychain {
    let service: String

    private func item(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func read(account: String) throws -> Data? {
        var query = item(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw ServerError.keychain(status)
        }
        return data
    }

    func save(_ data: Data, account: String) throws {
        let query = item(account: account)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(update) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ServerError.keychain(status) }
    }

    func delete(account: String) throws {
        try delete(matching: item(account: account))
    }

    func deleteAll() throws {
        try delete(matching: [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ])
    }

    private func delete(matching query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ServerError.keychain(status)
        }
    }
}

extension ServerClient {
    /// The sink is temporary. Publish it only after the final digest matches.
    /// Each request belongs to the current connection, including the final block.
    @MainActor func streamComponentFile(_ metadata: ComponentJSON, limit: Int, host: UUID? = nil,
        consume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (Int, Int) async throws -> Void = { _,_ in }) async throws {
        guard let requests, let credential else { throw CancellationError() }
        try await requests.run {
            try await Self.receiveComponentFile(metadata, limit: limit, fetch: { payload, count in
                let url = endpoint.url.appending(path: "api/v1/components/file-range")
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(payload.updating("host",host.map { .string($0.uuidString) }))
                let (bytes, response) = try await Self.session().bytes(for: request)
                guard let http = response as? HTTPURLResponse else { throw ServerError.invalidResponse }
                guard http.statusCode == 200 else {
                    throw ServerError.response(status: http.statusCode, message: "File transfer unavailable.")
                }
                guard http.mimeType == "application/octet-stream", http.expectedContentLength == count,
                      let digest = http.value(forHTTPHeaderField: "X-Aides-SHA256") else { throw ServerError.invalidResponse }
                var data = Data(capacity: count)
                for try await byte in bytes {
                    guard data.count < count else { throw ServerError.invalidResponse }
                    data.append(byte)
                }
                guard LocalImport.digest(data) == digest else { throw ServerError.invalidResponse }
                return data
            }, consume: consume, progress: progress)
        }
    }

    static func receiveComponentFile(_ metadata: ComponentJSON, limit: Int,
        fetch: @Sendable (ComponentJSON, Int) async throws -> Data,
        consume: @Sendable (Data) async throws -> Void,
        progress: @Sendable (Int, Int) async throws -> Void) async throws {
        guard let transfer = metadata["transfer"]?.stringValue, transfer.utf8.count == 64,
              let size = metadata["size"]?.intValue, size >= 0, size <= min(limit, 1 << 30),
              let digest = metadata["digest"]?.stringValue, digest.utf8.count == 64 else {
            throw ServerError.invalidResponse
        }
        var offset = 0, hash = SHA256()
        repeat {
            try Task.checkCancellation()
            let count = min(size - offset, 256 << 10)
            let payload = ComponentJSON.object(["transfer":.string(transfer), "offset":.number(Double(offset)),
                                                "count":.number(Double(count))])
            let data = try await fetch(payload, count)
            try Task.checkCancellation()
            guard data.count == count else { throw ServerError.invalidResponse }
            hash.update(data: data)
            if count > 0 { try await consume(data) }
            offset += count
            try await progress(offset, size)
        } while offset < size
        try Task.checkCancellation()
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw ServerError.invalidResponse
        }
    }
}
