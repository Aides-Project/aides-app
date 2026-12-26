import AidesCore
import Foundation

/// There is no default session, credential cache, redirect follow or ambient
/// cookie jar. Every network adapter, including MCP discovery, uses this path.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum ComponentNetwork {
    private static let weather = WeatherQuota(.openMeteo)

    static func deliver(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await metered(request, quota: weather, transport: exchange)
    }

    /// Charge every network attempt, including retries, conditional reads and
    /// scheduled jobs. No location, account or binding is a quota key.
    static func metered(_ request: URLRequest, quota: WeatherQuota,
                        transport: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))
        async throws -> (Data, HTTPURLResponse) {
        guard request.url?.host?.lowercased() == "api.open-meteo.com" else { return try await transport(request) }
        try Task.checkCancellation()
        guard quota.reserve() else { throw ComponentAdapterError.limit }
        let result = try await transport(request)
        let response = result.1
        if response.statusCode == 429 {
            let header = response.value(forHTTPHeaderField: "Retry-After") ?? ""
            let wait = ServiceResponse(status: 429, headers: ["retry-after": header], body: Data()).retryAfter
            quota.throttle(seconds: wait)
        }
        return result
    }

    private static func exchange(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 12
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              response.expectedContentLength <= 1 << 20 else { throw ComponentAdapterError.invalid }
        var data = Data()
        let mcpEvents = http.mimeType == "text/event-stream" && request.httpMethod == "POST" &&
            request.value(forHTTPHeaderField:"Accept") == "application/json, text/event-stream"
        var parser = mcpEvents ? try RemoteMCPResponse(mime:http.mimeType) : nil
        var offset = 0
        for try await byte in bytes {
            guard data.count < 1 << 20 else { throw ComponentAdapterError.limit }
            data.append(byte)
            if parser != nil, byte == 10 || data.count - offset >= 8192 {
                try parser?.feed(data[offset...])
                offset = data.count
            }
        }
        if offset < data.count { try parser?.feed(data[offset...]) }
        return (data, http)
    }
}

/// A restricted, non-scripting document navigator. Session cookies are scoped to
/// one binding generation and one origin. No DOM code or subresource loads.
private actor BrowserSessions {
    static let shared = BrowserSessions()
    private struct Cookie {
        let value: String
        let expires: Date
    }
    private var jars: [String:[String:Cookie]] = [:]

    func header(_ key: String) -> String? {
        jars[key] = jars[key]?.filter { $0.value.expires > .now }
        guard let pairs = jars[key], !pairs.isEmpty else { return nil }
        return pairs.map { $0.key + "=" + $0.value.value }.sorted().joined(separator: "; ")
    }

    func remember(_ response: HTTPURLResponse, key: String) {
        guard let raw = response.value(forHTTPHeaderField: "Set-Cookie"), raw.utf8.count < 4096,
              let url = response.url else { return }
        if jars.count >= 64 { jars.removeAll() }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie":raw], for:url)
        where cookie.domain == url.host && cookie.path == "/" && cookie.isSecure {
            let expires = min(cookie.expiresDate ?? .distantFuture, Date.now.addingTimeInterval(1800))
            if expires <= .now { jars[key]?[cookie.name] = nil; continue }
            guard (jars[key]?.count ?? 0) < 16 || jars[key]?[cookie.name] != nil else { continue }
            jars[key,default: [:]][cookie.name] = Cookie(value:cookie.value, expires:expires)
        }
    }

    func clear(_ key: String) { jars[key] = nil }
}

extension ComponentAdapterHost {
    private func field(_ name: String, _ input: ComponentJSON) -> ComponentJSON? {
        resource[name] ?? input[name]
    }

    private func scalar(_ key: String, _ input: ComponentJSON) throws -> String {
        switch field(key, input) {
        case .string(let s): return s
        case .number(let n): return Int(exactly: n).map(String.init) ?? String(n)
        case .bool(let b): return b ? "true" : "false"
        default: throw ComponentAdapterError.invalid
        }
    }

    func endpoint(_ execution: ComponentJSON, _ input: ComponentJSON) throws -> URL {
        guard let origin = resource["origin"]?.stringValue, origin.count < 256,
              let template = execution["url"]?.stringValue, template.hasPrefix(origin + "/"),
              let base = URLComponents(string: origin), base.scheme == "https", let host = base.host,
              !WorkspaceMCPClient.excludesGenericTransport(host:host),
              !GoogleDriveContract.reserves(origin), origin == "https://" + host, host.contains("."), !host.hasSuffix(".local"),
              !host.hasSuffix(".localhost"), !host.hasSuffix(".internal"),
              host.range(of: #"^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$"#, options: .regularExpression) != nil else {
            throw ComponentAdapterError.denied
        }
        let parts = template.dropFirst(origin.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        let path = try parts.map { part -> String in
            let value: String
            if part.hasPrefix("{"), part.hasSuffix("}") {
                value = try scalar(String(part.dropFirst().dropLast()), input)
            } else { value = String(part) }
            guard value != ".", value != "..", value.utf8.count <= 256, !value.isEmpty || parts.count == 1,
                  value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || [45,46,95,126].contains($0) }) else { throw ComponentAdapterError.denied }
            return value
        }
        var url = base
        url.path = "/" + path.joined(separator: "/")
        let query = try execution.adapterStrings("query").compactMap { key -> URLQueryItem? in
            guard field(key, input) != nil else { return nil }
            return URLQueryItem(name: key, value: try scalar(key, input))
        }
        if !query.isEmpty {
            url.queryItems = query
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let result = url.url, result.absoluteString.utf8.count <= 4096 else { throw ComponentAdapterError.invalid }
        return result
    }

    func fields(_ names: [String], _ input: ComponentJSON) -> [String:ComponentJSON] {
        var result = [String:ComponentJSON]()
        for name in names { result[name] = field(name, input) }
        return result
    }

    /// Build final bytes first. Capturing the actual (non-secret) payload lets the
    /// gateway recheck the target, fields, account and claim after token refresh.
    func deliver(_ request: URLRequest, write: Bool, mcp: Bool = false, errors: [String:CJ] = [:]) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let origin = resource["origin"]?.stringValue,
              url.absoluteString.hasPrefix(origin + "/") else { throw ComponentAdapterError.denied }
        var request = request
        let github = origin == "https://api.github.com"
        if github {
            request.setValue("Aides", forHTTPHeaderField: "User-Agent")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        let actual: ComponentJSON = .object([
            "target": .string(url.absoluteString), "method": .string(request.httpMethod ?? "GET"),
            "payload": .string(String(decoding: request.httpBody ?? Data(), as: UTF8.self)),
            "binding": .string(bindingID.uuidString), "write": .bool(write)
        ])
        try await recheck(actual)
        let token = try await credential()
        if let token {
            guard !token.isEmpty, token.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { throw ComponentAdapterError.denied }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if write { request.setValue(operationID.uuidString, forHTTPHeaderField: "Idempotency-Key") }
        try await recheck(actual)
        do {
            let data: Data, response: HTTPURLResponse
            do { (data, response) = try await transport(request) }
            catch let error as ComponentAdapterError where github && githubInspection && !write &&
                (error == .invalid || error == .limit) {
                throw GitHubReadFailure.failed
            }
            try await recheck(actual)
            guard response.url == request.url, data.count <= 1 << 20 else { throw ComponentAdapterError.failed }
            if mcp {
                // Error payloads never escape the client. For successes check
                // parsed event data as well as raw JSON for escaped echoes.
                if let token, response.statusCode == 200, !data.isEmpty {
                    _ = try RemoteMCPResponse.decode(data,mime:response.mimeType,excluding:[token])
                }
                return (data,response)
            }
            if !write && request.httpMethod == "GET" {
                if github, githubInspection, let failure = GitHubReadFailure.provider(response) {
                    throw failure
                }
                if response.statusCode == 304, let tag = conditional?.tag,
                   request.value(forHTTPHeaderField:"If-None-Match") == tag, data.isEmpty {
                    await conditional?.save(tag)
                    return (data,response)
                }
                switch response.statusCode {
                case 401,403: throw ComponentAdapterError.denied
                case 429: throw ComponentAdapterError.limit
                case 400...599:
                    switch errors[String(response.statusCode)]?.text {
                    case "denied": throw ComponentAdapterError.denied
                    case "limit": throw ComponentAdapterError.limit
                    case "conflict": throw ComponentAdapterError.conflict
                    case "unavailable": throw ComponentAdapterError.unavailable
                    default: throw ComponentAdapterError.failed
                    }
                default: break
                }
            }
            guard
                  (200...299).contains(response.statusCode), response.statusCode != 202,
                  response.value(forHTTPHeaderField: "Content-Disposition") == nil else {
                if response.statusCode == 409 || response.statusCode == 412 { throw ComponentAdapterError.conflict }
                throw ComponentAdapterError.failed
            }
            // A service can reflect a header in JSON with escaped characters.
            // Check the decoded strings too, before offering any field to a caller.
            if let token {
                if data.range(of:Data(token.utf8)) != nil { throw ComponentAdapterError.failed }
                if let decoded = try? JSONDecoder().decode(ComponentJSON.self, from:data),
                   decoded.containsCredential(token) { throw ComponentAdapterError.failed }
            }
            return (data, response)
        } catch let error as URLError where mcp && !write {
            try Task.checkCancellation()
            throw error
        } catch let failure as GitHubReadFailure where github && githubInspection && !write {
            throw failure
        } catch is URLError where github && githubInspection && !write {
            try Task.checkCancellation()
            throw GitHubReadFailure.unavailable
        } catch ComponentAdapterError.conflict { throw ComponentAdapterError.conflict }
        catch {
            if !write, let failure = error as? ComponentAdapterError { throw failure }
            if write { throw ComponentAdapterError.unknown }
            if error is CancellationError { throw error }
            throw ComponentAdapterError.failed
        }
    }

    func remote(_ execution: ComponentJSON, input: ComponentJSON, effects: Set<String>, browser: Bool) async throws -> ComponentJSON {
        let method: String
        if browser {
            switch execution["action"]?.stringValue {
            case "navigate": method = "GET"
            case "submit": method = "POST"
            default: throw ComponentAdapterError.denied
            }
        } else { method = execution["method"]?.stringValue ?? "" }
        switch method {
        case "GET": try Self.require(effects, ["read"])
        case "POST":
            guard effects.contains("create") || effects.contains("update") else { throw ComponentAdapterError.denied }
        case "PUT","PATCH": try Self.require(effects, ["update"])
        case "DELETE": try Self.require(effects, ["delete"])
        default: throw ComponentAdapterError.denied
        }
        let url = try endpoint(execution, input)
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        if let match = execution["ifMatch"]?.stringValue {
            let version = try scalar(match, input)
            guard !version.isEmpty, version != "*", version.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) else {
                throw ComponentAdapterError.invalid
            }
            request.setValue(version, forHTTPHeaderField: "If-Match")
        }
        let body = try execution.adapterStrings("body")
        guard method != "GET" || body.isEmpty else { throw ComponentAdapterError.invalid }
        if !body.isEmpty {
            if browser {
                var form = URLComponents()
                form.queryItems = try body.map { URLQueryItem(name: $0, value: try scalar($0, input)) }
                request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using:.utf8)
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            } else {
                request.httpBody = try JSONEncoder().encode(fields(body, input))
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        let session = bindingID.uuidString + ":" + Self.digest(try JSONEncoder.sortedComponent(resource))
        if browser {
            request.setValue(await BrowserSessions.shared.header(session), forHTTPHeaderField: "Cookie")
        }
        let write = method != "GET"
        let data: Data, response: HTTPURLResponse
        if !write, !browser, let tag = conditional?.tag { request.setValue(tag,forHTTPHeaderField:"If-None-Match") }
        do {
            let retries = write || browser ? 0 : min(2,max(0,execution["retries"]?.intValue ?? 0))
            var attempt = 0
            while true {
                do {
                    (data,response) = try await deliver(request,write:write,errors:execution["errors"]?.objectValue ?? [:])
                    break
                } catch ComponentAdapterError.unavailable where attempt < retries {
                    attempt += 1
                    try await Task.sleep(for:.milliseconds(200 * attempt))
                }
            }
        }
        catch {
            if browser { await BrowserSessions.shared.clear(session) }
            throw error
        }
        if response.statusCode == 304, let previous = conditional?.previous { return previous }
        if !write && !browser { await conditional?.save(response.value(forHTTPHeaderField:"ETag")) }
        let status = ComponentJSON.number(Double(response.statusCode))
        let invalidResponse = write ? ComponentAdapterError.unknown : .failed
        if browser {
            guard ["text/html", "text/plain"].contains(response.mimeType),
                  let text = String(data: data, encoding: .utf8) else { throw invalidResponse }
            await BrowserSessions.shared.remember(response, key:session)
            return .object(["text":.string(text), "status":status])
        }
        var result: ComponentJSON
        if data.isEmpty, response.statusCode == 204 { result = .null }
        else if let parsed = try? JSONDecoder().decode(ComponentJSON.self, from:data) { result = parsed }
        else { throw invalidResponse }
        if let selector = execution["select"]?.stringValue {
            for key in selector.split(separator: ".") {
                guard let next = result[String(key)] else { throw invalidResponse }
                result = next
            }
        }
        if let map = execution["map"]?.objectValue {
            do {
                let response = try BoundService.project(result,map:map,status:status)
                if execution["refresh"] == .bool(true), var fields = response.objectValue {
                    fields["fetchedAt"] = .string(Date().ISO8601Format())
                    fields["cacheState"] = .string("live")
                    return .object(fields)
                }
                return response
            }
            catch { throw invalidResponse }
        }
        let key = execution["resultKey"]?.stringValue ?? "data"
        guard key != "status" else { throw invalidResponse }
        return .object([key:result, "status":status])
    }
}

extension JSONEncoder {
    static func sortedComponent(_ value: ComponentJSON) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

extension ComponentJSON {
    func containsCredential(_ token: String) -> Bool {
        switch self {
        case .object(let members):
            members.contains { $0.key.contains(token) || $0.value.containsCredential(token) }
        case .array(let values): values.contains { $0.containsCredential(token) }
        case .string(let value): value.contains(token)
        default: false
        }
    }
}
