import Foundation
import NIOCore
import NIOHTTP1

struct ServiceResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    var retryAfter: Int? { retryAfter(at: .now) }

    private func retryAfter(at now: Date) -> Int? {
        guard let value = headers["retry-after"] else { return nil }
        if !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) {
            return Int(value) ?? Int.max
        }
        guard value.utf8.count == 29 else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = format.date(from: value), format.string(from: date) == value else { return nil }
        return max(0, Int(date.timeIntervalSince(now).rounded(.up)))
    }

    /// A successful final request still exhausts the shared quota. Convert
    /// absolute reset times to a delay once, then wait on the monotonic clock.
    func aniListDelay(now: Date = .now) -> Int? {
        let remaining = headers["x-ratelimit-remaining"] ?? ""
        let exhausted = !remaining.isEmpty && remaining.utf8.allSatisfy { $0 == 48 }
        guard exhausted || status == 429 || status == 503 else { return nil }
        var delay = retryAfter(at: now) ?? 0
        if let raw = headers["x-ratelimit-reset"], !raw.isEmpty,
           raw.utf8.allSatisfy({ (48...57).contains($0) }), let epoch = Int(raw), epoch <= 253_402_300_799 {
            let reset = Date(timeIntervalSince1970: Double(epoch))
            delay = max(delay, Int(reset.timeIntervalSince(now).rounded(.up)))
        }
        return delay > 0 ? min(253_402_300_799, max(5, delay)) : 60
    }

    fileprivate var redirected: Bool { (300...399).contains(status) && status != 304 }
}

extension ServiceTransport {
    func send(_ endpoint: ServiceEndpoint, url: URL, method: String, headers: [String: String] = [:],
              body: Data? = nil, limit: Int = 2_097_152, timeout: Int = 30,
              drivePermit: WorkspaceMCPClient.DrivePermit? = nil,
              beforeWrite: (@Sendable () async throws -> Void)? = nil) async throws -> ServiceResponse {
        let result: ServiceResponse
        if let pool = ServiceReadBudget.Pool(host: endpoint.host, path: url.path(percentEncoded: true)) {
            result = try await ServiceReadBudget.shared.perform(pool) {
                try await exchange(endpoint, url, method, headers, body, limit, timeout, beforeWrite, drivePermit: drivePermit)
            }
        } else {
            result = try await exchange(endpoint, url, method, headers, body, limit, timeout, beforeWrite, drivePermit: drivePermit)
        }
        guard !result.redirected else { throw ServiceTransportError.redirect }
        return result
    }

    /// A verified Met JPEG sometimes redirects once to its exact mirror.
    /// Construct the second target from the reviewed object, never Location.
    func metJPEG(_ preview: MetRights.Preview,
                 check: @Sendable @escaping () async throws -> Void) async throws -> ServiceResponse {
        let origin = try ServiceEndpoint(official: "https://images.metmuseum.org/CRDImages")
        let url = try origin.validate(preview.url.absoluteString)
        try await check()
        let result = try await ServiceReadBudget.shared.perform(.met) {
            try await exchange(origin, url, "GET", MetImageFetch.headers, nil, MetImageFetch.limit, 12, check)
        }
        guard result.redirected else { return result }
        let mirror = try ServiceEndpoint(official: "https://images2.metmuseum.org/CRDImages")
        let expected = "https://images2.metmuseum.org" + url.path(percentEncoded: true)
        guard result.status == 302, result.headers["location"]?.utf8.elementsEqual(expected.utf8) == true
        else { throw ServiceTransportError.redirect }
        try await check()
        return try await send(mirror, url: mirror.validate(expected), method: "GET", headers: MetImageFetch.headers,
                              limit: MetImageFetch.limit, timeout: 12, beforeWrite: check)
    }

    /// Return the raw well-known result to the DAV verifier only. Do not
    /// follow Location or inherit the connection's credentials.
    func davLookup(_ origin: ServiceEndpoint, service: String,
                   beforeWrite: @Sendable @escaping () async throws -> Void) async throws -> ServiceResponse {
        guard origin.scheme == "https", ["", "/"].contains(try origin.url().path(percentEncoded: true)),
              ["caldav", "carddav"].contains(service) else { throw ServiceTransportError.request }
        let url = try origin.url(segments: [".well-known", service])
        return try await exchange(origin, url, "GET", [:], nil, 32 << 10, 15, beforeWrite)
    }

    func download(_ endpoint: ServiceEndpoint, url: URL, headers: [String: String] = [:],
                  ticketHosts: Set<String>, limit: Int) async throws -> ServiceResponse {
        var response = try await exchange(endpoint, url, "GET", headers, nil, limit, 30)
        var seen: Set<String> = [url.absoluteString]
        while response.redirected {
            guard [301, 302, 303, 307, 308].contains(response.status), let location = response.headers["location"],
                  seen.count <= 3, seen.insert(location).inserted else { throw ServiceTransportError.redirect }
            let (target, ticket) = try Self.ticketURL(location, hosts: ticketHosts)
            // No inheritance of caller headers (even on same-origin redirects).
            response = try await exchange(target, ticket, "GET", [:], nil, limit, 30)
        }
        return response
    }

    func ticket(_ absolute: String, hosts: Set<String>, method: String = "GET", headers: [String: String] = [:],
                body: Data? = nil, limit: Int,
                beforeWrite: (@Sendable () async throws -> Void)? = nil) async throws -> ServiceResponse {
        let (endpoint, url) = try Self.ticketURL(absolute, hosts: hosts)
        guard ["GET", "PUT"].contains(method), headers.keys.allSatisfy({
            ["range", "content-range", "content-type"].contains($0.lowercased())
        }) else { throw ServiceTransportError.request }
        return try await send(endpoint, url: url, method: method, headers: headers, body: body, limit: limit,
                              beforeWrite: beforeWrite)
    }

    private static func ticketURL(_ absolute: String, hosts: Set<String>) throws -> (ServiceEndpoint, URL) {
        guard let host = URLComponents(string: absolute, encodingInvalidCharacters: false)?.host?.lowercased(),
              hosts.contains(host) else { throw ServiceTransportError.redirect }
        let endpoint = try ServiceEndpoint(official: "https://" + host)
        return (endpoint, try endpoint.validate(absolute))
    }

    private func exchange(_ endpoint: ServiceEndpoint, _ url: URL, _ method: String, _ headers: [String: String],
                          _ body: Data?, _ limit: Int, _ timeout: Int,
                          _ beforeWrite: (@Sendable () async throws -> Void)? = nil,
                          drivePermit: WorkspaceMCPClient.DrivePermit? = nil) async throws -> ServiceResponse {
        guard (0...Self.maximum).contains(limit), (body?.count ?? 0) <= Self.maximum else {
            throw ServiceTransportError.limit
        }
        guard WorkspaceMCPClient.reserves(host:endpoint.host) == (drivePermit != nil)
        else { throw ServiceTransportError.request }
        let checked = try endpoint.validate(url.absoluteString)
        if PublicCatalog.hosts[endpoint.authority] != nil {
            let plan = ServicePlan(method: method, headers: headers, body: body, mutating: false)
            try PublicCatalog.check(plan, endpoint: endpoint, url: checked, limit: limit)
        }
        let path = checked.path(percentEncoded: true)
        let uri = (path.isEmpty ? "/" : path) + (checked.query(percentEncoded: true).map { "?" + $0 } ?? "")
        let fields = try Self.fields(endpoint, url: checked, method: method, headers: headers, size: body?.count)
        let head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: uri, headers: fields)
        let mcp = drivePermit == nil && fields.first(name:"accept") == "application/json, text/event-stream"
        let budget = SyncBudget.current
        let grant = try await budget?.reserve(sending: body?.count ?? 0, timeout: timeout)
        let response: ServiceResponse
        do {
            response = try await connect(endpoint, timeout: grant?.seconds ?? timeout, configure: { pipeline in
                var limits = NIOHTTPDecoderLimitConfiguration()
                limits.maxHeaderFieldCount = 128
                limits.maxHeaderListSize = 65_536
                try pipeline.addHTTPClientHandlers(decoderLimitConfiguration: limits)
            }) { (input: NIOAsyncChannelInboundStream<HTTPClientResponsePart>,
                  output: NIOAsyncChannelOutboundWriter<HTTPClientRequestPart>) in
                // DNS lookup and TLS verification may outlive the authorization.
                // Revalidate before even the HTTP headers leave this host.
                try await beforeWrite?()
                try Task.checkCancellation()
                try await Self.writeRequest(head, body: body) { try await output.write(contentsOf: $0) }
                return try await Self.receive(input, mcp: mcp, options: method == "OPTIONS",
                                              trakt: endpoint.authority == "api.trakt.tv",
                                              aniList: endpoint.authority == "graphql.anilist.co",
                                              limit: min(limit, grant?.bytes ?? limit))
            }
        } catch let error as ComponentAdapterError { throw error }
        catch let error as ServiceTransportError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw ServiceTransportError.connection }
        try await budget?.account(response.body.count)
        try await budget?.release(response)
        return response
    }

    /// Flush the logical end in the same batch as the last bytes on the wire.
    /// Otherwise a fast response and FIN can close the writer before a separate
    /// .end, losing an already buffered response. Never retry a failed write.
    static func writeRequest(_ head: HTTPRequestHead, body: Data?,
                             flush: ([HTTPClientRequestPart]) async throws -> Void) async throws {
        var parts: [HTTPClientRequestPart] = [.head(head)]
        if let body {
            var position = body.startIndex
            while position < body.endIndex {
                try Task.checkCancellation()
                let end = min(position + 65_536, body.endIndex)
                parts.append(.body(.byteBuffer(ByteBuffer(bytes: body[position..<end]))))
                position = end
                if position < body.endIndex {
                    try await flush(parts)
                    parts.removeAll(keepingCapacity: true)
                }
            }
        }
        parts.append(.end(nil))
        try await flush(parts)
    }

    static func fields(_ endpoint: ServiceEndpoint, url: URL, method: String, headers: [String: String],
                               size: Int?) throws -> HTTPHeaders {
        var methods = ["GET", "HEAD", "OPTIONS", "POST", "PUT", "PATCH", "DELETE", "PROPFIND", "MKCOL", "COPY", "MOVE"]
        let path = url.path(percentEncoded: true)
        if method == "REPORT", endpoint.scheme == "https", url.query() == nil,
           path.contains("/remote.php/dav/"), headers["content-type"] == "application/xml; charset=utf-8",
           ["0", "1"].contains(headers["depth"]), size != nil {
            methods.append("REPORT")
        }
        var allowed: Set<String> = [
            "authorization", "accept", "content-type", "if-none-match", "if-match", "if-modified-since", "if-range",
            "range", "content-range", "prefer", "consistencylevel", "notion-version", "depth", "destination",
            "overwrite", "mcp-protocol-version", "mcp-session-id", "idempotency-key"
        ]
        if endpoint.scheme == "https", url.query() == nil,
           (method == "GET" && path.hasSuffix("/ocs/v1.php/cloud/user")) ||
            (method == "DELETE" && path.hasSuffix("/ocs/v2.php/core/apppassword")),
           headers["OCS-APIRequest"] == "true", headers["Authorization"]?.hasPrefix("Basic ") == true {
            allowed.insert("ocs-apirequest")
        }
        if let profile = PublicCatalog.hosts[endpoint.authority] {
            guard endpoint.scheme == "https", !endpoint.privateNetwork else { throw ServiceTransportError.request }
            if profile == "anilist" {
                guard method == "POST", headers == AniListRead.headers, size != nil else { throw ServiceTransportError.request }
            } else {
                guard method == "GET", headers == PublicCatalog.headers, size == nil else { throw ServiceTransportError.request }
                allowed.insert("user-agent")
            }
        }
        if ["images.metmuseum.org", "images2.metmuseum.org"].contains(endpoint.host) {
            let canonical = "https://images.metmuseum.org" + path
            guard method == "GET", size == nil, !endpoint.privateNetwork, endpoint.scheme == "https",
                  url.absoluteString == "https://" + endpoint.host + path, headers == MetImageFetch.headers,
                  MetRights.approvedURL(canonical, variant: "web-large") != nil ||
                    MetRights.approvedURL(canonical, variant: "original") != nil
            else { throw ServiceTransportError.request }
            allowed.insert("user-agent")
        }
        if GroupHTTP.shop(endpoint), method == "POST", path == GroupHTTP.shopResource, url.query() == nil,
           headers["Authorization"] == nil {
            allowed.insert("x-shopify-access-token")
        }
        if endpoint.authority == "api.xero.com", !endpoint.privateNetwork, method == "GET",
           path.hasPrefix("/api.xro/2.0/"), let tenant = headers["xero-tenant-id"], UUID(uuidString: tenant) != nil {
            allowed.insert("xero-tenant-id")
        }
        if endpoint.authority == "content.dropboxapi.com", method == "POST", !endpoint.privateNetwork,
           ["/2/files/download", "/2/files/upload"].contains(url.path) { allowed.insert("dropbox-api-arg") }
        allowed.insert("x-api-key") // Immich instance or USDA, injected only by the host.
        if endpoint.authority == "aeroapi.flightaware.com" { allowed.insert("x-apikey") }
        if endpoint.authority == "youtube.googleapis.com", endpoint.scheme == "https", !endpoint.privateNetwork,
           method == "GET", headers.count == 1,
           url.absoluteString.hasPrefix("https://youtube.googleapis.com/youtube/v3/search?") {
            allowed.insert("x-goog-api-key")
        }
        if endpoint.authority == "api.zotero.org" {
            allowed.formUnion(["zotero-api-key", "zotero-write-token", "if-unmodified-since-version"])
        }
        if ["data.sec.gov", "www.sec.gov", "openlibrary.org"].contains(endpoint.authority), method == "GET", !endpoint.privateNetwork {
            allowed.insert("user-agent")
        }
        // Workspace MCP is never a generic HTTP resource. Limit both the exact
        // endpoint and mirrored headers, even for callers outside the adapter.
        if WorkspaceMCPClient.reserves(host:endpoint.host) {
            let product = WorkspaceMCPProduct.allCases.first { $0.host == endpoint.host }
            let tools: Set<String>
            if let product { tools = Set(product.tools.keys) }
            else if endpoint.host == "drivemcp.googleapis.com" {
                tools = ["search_files", "get_file_metadata", "read_file_content"]
            } else { tools = GmailAgentReview.tools }
            let urlPin = product?.url ?? "https://" + endpoint.host + "/mcp/v1"
            guard url.absoluteString == urlPin,
                  method == "POST", !endpoint.privateNetwork,
                  headers["MCP-Protocol-Version"] == "2026-07-28",
                  let rpc = headers["Mcp-Method"], ["server/discover","tools/list","tools/call"].contains(rpc),
                  rpc == "tools/call" ? tools.contains(headers["Mcp-Name"] ?? "")
                                      : headers["Mcp-Name"] == nil else { throw ServiceTransportError.request }
            allowed.insert("mcp-method")
            if rpc == "tools/call" { allowed.insert("mcp-name") }
        }
        guard methods.contains(method), size == nil || !["GET", "HEAD"].contains(method),
              headers.values.reduce(0, { $0 + $1.utf8.count }) <= 32_768 else { throw ServiceTransportError.request }
        var fields: HTTPHeaders = ["Host": endpoint.authority, "Accept-Encoding": "identity", "Connection": "close"]
        if endpoint.host == "api.stripe.com" {
            guard endpoint.authority == endpoint.host, endpoint.scheme == "https", !endpoint.privateNetwork,
                  method == "GET", size == nil, GroupHTTP.stripeRead(path),
                  headers.keys.allSatisfy({ ["authorization", "accept"].contains($0.lowercased()) }),
                  let bearer = headers["Authorization"], bearer.hasPrefix("Bearer "),
                  GroupHTTP.stripeKey(String(bearer.dropFirst(7))) else { throw ServiceTransportError.request }
            fields.add(name: "Stripe-Version", value: GroupHTTP.stripeVersion)
        }
        // The two Trakt OAuth POSTs share the reviewed client headers, but
        // never the API's bearer grant or pagination.
        if method == "POST", endpoint.scheme == "https", path.hasSuffix("/index.php/login/v2"),
           url.query() == nil, headers["Authorization"] == nil {
            fields.add(name: "User-Agent", value: "Aides")
        }
        if endpoint.authority == "discord.com", endpoint.scheme == "https", !endpoint.privateNetwork,
           path.hasPrefix("/api/v10/") {
            fields.add(name: "User-Agent", value: GroupHTTP.discordAgent)
        }
        if ["api.trakt.tv", "auth.trakt.tv"].contains(endpoint.authority) {
            guard !endpoint.privateNetwork, endpoint.scheme == "https",
                  TraktHTTP.permits(authority: endpoint.authority, url: url, method: method,
                                    headers: headers, size: size) else { throw ServiceTransportError.request }
            allowed.formUnion(TraktHTTP.required)
            fields.add(name: "User-Agent", value: "Aides")
        } else if endpoint.authority == "api.github.com", !endpoint.privateNetwork {
            fields.add(name: "User-Agent", value: "Aides")
            fields.add(name: "X-GitHub-Api-Version", value: "2026-03-10")
        } else if method == "GET", endpoint.authority == "api.crossref.org", !endpoint.privateNetwork {
            fields.add(name: "User-Agent", value: "Aides/Research")
        } else if endpoint.authority == "api.zotero.org", !endpoint.privateNetwork {
            fields.add(name: "Zotero-API-Version", value: "3")
        } else if method == "POST", !endpoint.privateNetwork,
                  ["https://github.com/login/device/code", "https://github.com/login/oauth/access_token"]
                    .contains(url.absoluteString) {
            fields.add(name: "User-Agent", value: "Aides")
        }
        for (name, value) in headers {
            guard name.utf8.allSatisfy({ $0 < 128 }), allowed.contains(name.lowercased()), !fields.contains(name: name),
                  value.utf8.allSatisfy({ (32...126).contains($0) }) else { throw ServiceTransportError.request }
            if name.lowercased() == "destination" {
                guard ["COPY", "MOVE"].contains(method) else { throw ServiceTransportError.request }
                _ = try endpoint.validate(value)
            }
            fields.add(name: name, value: value)
        }
        if let size { fields.add(name: "Content-Length", value: String(size)) }
        return fields
    }

    private static func receive(_ input: NIOAsyncChannelInboundStream<HTTPClientResponsePart>,
                                mcp: Bool, options: Bool, trakt: Bool, aniList: Bool, limit: Int) async throws -> ServiceResponse {
        var status: Int?
        var fields = [String: String]()
        var bytes = Data()
        var events: RemoteMCPResponse?
        for try await part in input {
            try Task.checkCancellation()
            switch part {
            case .head(let head):
                guard status == nil, head.status.code >= 200 else { throw ServiceTransportError.response }
                status = Int(head.status.code)
                for (name, value) in head.headers {
                    let key = name.lowercased()
                    if (options && (key == "allow" || key == "dav")) || key == "link" {
                        fields[key] = [fields[key], value].compactMap { $0 }.joined(separator: ",")
                    } else if (aniList && key == "x-ratelimit-reset") ||
                        (trakt && TraktHTTP.pagination.contains(key)) ||
                        ["location", "etag", "retry-after", "content-encoding", "content-length", "content-range",
                        "transfer-encoding", "content-type", "mcp-session-id", "www-authenticate"].contains(key) ||
                        ["last-modified-version", "backoff", "total-results", "x-ratelimit-remaining",
                         "x-wp-totalpages", "x-api-version", "x-version", "dropbox-api-result"].contains(key) {
                        guard fields.updateValue(value, forKey: key) == nil else { throw ServiceTransportError.response }
                    }
                }
                guard fields["content-encoding"]?.lowercased() ?? "identity" == "identity",
                      fields["transfer-encoding"]?.lowercased() ?? "chunked" == "chunked"
                else { throw ServiceTransportError.response }
                if mcp, status == 200, let type = fields["content-type"]?.split(separator:";").first,
                   type.trimmingCharacters(in:.whitespaces).lowercased() == "text/event-stream" {
                    events = try RemoteMCPResponse(mime:"text/event-stream")
                }
            case .body(let chunk):
                guard chunk.readableBytes <= limit - bytes.count else { throw ServiceTransportError.limit }
                try events?.feed(Data(chunk.readableBytesView))
                bytes.append(contentsOf: chunk.readableBytesView)
            case .end:
                guard let status else { throw ServiceTransportError.response }
                return ServiceResponse(status: status, headers: fields, body: bytes)
            }
        }
        throw ServiceTransportError.connection
    }
}
