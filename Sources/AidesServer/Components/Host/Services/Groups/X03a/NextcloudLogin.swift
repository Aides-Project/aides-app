import AidesCore
import Foundation

/// Single-use Login Flow v2. The request owner must also cancel the in-flight
/// task, so a cancelled prompt tears down the transport immediately.
actor NextcloudLogin {
    struct Challenge: Sendable {
        let login: URL
        let poll: URL
        let body: Data

        init(_ response: ServiceResponse, site: ServiceInstance) throws {
            guard response.status == 200,
                  let json = try? JSONDecoder().decode(CJ.self, from: response.body),
                  let token = json["poll"]?["token"]?.stringValue,
                  token.wholeMatch(of: /[a-zA-Z0-9._~-]{16,512}/) != nil,
                  let destination = json["poll"]?["endpoint"]?.stringValue,
                  let address = json["login"]?.stringValue,
                  let grant = address.split(separator: "/").last.map(String.init),
                  grant.wholeMatch(of: /[a-zA-Z0-9._~-]{16,512}/) != nil, grant != token,
                  !address.contains(token) else { throw ComponentAdapterError.denied }
            func validate(_ value: String, suffix: [String]) throws -> URL {
                guard value.hasPrefix("https://") else { throw ComponentAdapterError.denied }
                let path = ["login", "v2"] + suffix
                if let result = try? site.match(value, path: path) { return result }
                return try site.match(value, path: ["index.php"] + path)
            }
            login = try validate(address, suffix: ["flow", grant])
            poll = try validate(destination, suffix: ["poll"])
            body = Data(("token=" + token).utf8)
        }
    }

    private enum Phase {
        case ready, busy, waiting(Challenge), ended
    }
    private let site: ServiceInstance
    private let transport: ServiceTransport
    private let check: @Sendable () async throws -> Void
    private let deadline = ContinuousClock.now.advanced(by: .seconds(1200))
    private var nextPoll = ContinuousClock.now
    private var phase: Phase = .ready

    init(bound: String, privateNetwork: Bool, transport: ServiceTransport = .init(),
         check: @escaping @Sendable () async throws -> Void) throws {
        site = try ServiceInstance(bound: bound, privateNetwork: privateNetwork)
        self.transport = transport
        self.check = check
    }

    func cancel() { phase = .ended }

    private func requireLive() async throws {
        try Task.checkCancellation()
        try await check()
        guard case .busy = phase, ContinuousClock.now < deadline else { throw ComponentAdapterError.denied }
    }

    private func exchange(_ url: URL, body: Data? = nil, authorization: String? = nil) async throws -> ServiceResponse {
        try await requireLive()
        var headers = ["Accept":"application/json"]
        if let authorization {
            headers["OCS-APIRequest"] = "true"
            headers["Authorization"] = authorization
        } else {
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        }
        let seconds = Int(ContinuousClock.now.duration(to: deadline).components.seconds)
        guard seconds > 0 else { throw ComponentAdapterError.denied }
        let result = try await transport.send(site.endpoint, url: url, method: authorization == nil ? "POST" : "GET",
            headers: headers, body: body, limit: 65536, timeout: min(seconds, 15),
            beforeWrite: { try await self.requireLive() })
        try await requireLive()
        return result
    }

    func begin() async throws -> URL {
        guard case .ready = phase else { throw ComponentAdapterError.denied }
        phase = .busy
        do {
            let url = try site.endpoint.url(segments: ["index.php", "login", "v2"])
            let challenge = try await Challenge(exchange(url, body: Data()), site: site)
            phase = .waiting(challenge)
            return challenge.login
        } catch {
            phase = .ended
            throw error
        }
    }

    func poll() async throws -> NextcloudCredential? {
        guard case .waiting(let challenge) = phase else { throw ComponentAdapterError.denied }
        phase = .busy
        defer { if case .busy = phase { phase = .ended } }
        try await Task.sleep(until: nextPoll, clock: .continuous)
        let result = try await exchange(challenge.poll, body: challenge.body)
        if result.status == 404 {
            nextPoll = .now.advanced(by: .seconds(1))
            phase = .waiting(challenge)
            return nil
        }
        guard result.status == 200, let value = try? JSONDecoder().decode(CJ.self, from: result.body),
              let server = value["server"]?.stringValue, let login = value["loginName"]?.stringValue,
              let password = value["appPassword"]?.stringValue else { throw ComponentAdapterError.denied }
        try site.requireBase(server)
        let auth = try NextcloudCredential.basic(login: login, password: password)
        let url = try site.endpoint.url(segments: ["ocs", "v1.php", "cloud", "user"])
        let response = try await exchange(url, authorization: auth)
        let ocs = try NextcloudCredential.ocs(response, code: 100)
        guard let uid = ocs["data"]?["id"]?.stringValue else { throw ComponentAdapterError.denied }
        return try NextcloudCredential(uid: uid, login: login, password: password)
    }
}
