import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// One anonymous, origin-form HTTPS GET. The caller approves the target before DNS and
/// decides whether to authorize another hop. No component transport credentials,
/// proxy, cookie jar, redirect policy or connection pool are consulted here.
enum PublicWebHTTP {
    static func get(_ url: URL, limit: Int, deadline: ContinuousClock.Instant,
                    beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> ServiceResponse {
        try await Hop(url).get(limit: limit, deadline: deadline, beforeWrite: beforeWrite)
    }

    struct Hop: Sendable {
        let endpoint: ServiceEndpoint
        let request: HTTPRequestHead
        private var transport = ServiceTransport()

        #if DEBUG
        mutating func routeToFixture(port: Int, anchor: Data) throws {
            guard !anchor.isEmpty, (1...65535).contains(port) else { throw ServiceTransportError.request }
            transport = ServiceTransport(loopbackTestAnchor: anchor, port: port)
        }
        #endif

        init(_ url: URL) throws {
            let raw = url.absoluteString
            guard raw.utf8.count <= 16_384, url.baseURL == nil, !raw.contains("\\"),
                  let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
                  let scheme = parts.scheme, scheme.lowercased() == "https",
                  let host = parts.host, host.utf8.allSatisfy({ $0 < 128 }), !host.contains("%"),
                  parts.user == nil, parts.password == nil, (parts.port ?? 443) == 443,
                  parts.fragment == nil else { throw ServiceTransportError.endpoint }
            let authority = host + (parts.port.map { ":\($0)" } ?? "")
            let path = parts.percentEncodedPath
            let query = parts.percentEncodedQuery.map { "?" + $0 } ?? ""
            guard raw == scheme + "://" + authority + path + query,
                  path.isEmpty || path.first == "/",
                  raw.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ServiceTransportError.endpoint }
            // The transport validates only the origin. Retain the URL's
            // encoded target exactly, including reserved escapes and '+'.
            endpoint = try ServiceEndpoint(official: "https://\(authority)")
            guard !endpoint.host.hasSuffix(".local"), !endpoint.host.hasSuffix(".home.arpa"),
                  !endpoint.host.hasSuffix(".internal"), !WorkspaceMCPClient.excludesGenericTransport(host: endpoint.host)
            else { throw ServiceTransportError.endpoint }
            let accept = endpoint.host == PublicWebURL.searchHost ? "application/json" :
                "text/html, application/xhtml+xml, text/plain, */*;q=0.5"
            let fields: HTTPHeaders = [
                "Host": authority, "User-Agent": "Aides/Research", "Accept-Encoding": "identity",
                "Accept": accept, "Connection": "close"
            ]
            request = HTTPRequestHead(version: .http1_1, method: .GET,
                                      uri: (path.isEmpty ? "/" : path) + query, headers: fields)
        }

        /// getaddrinfo and an in-flight TCP connect cannot always be interrupted.
        /// Bound the caller's wait separately and cancel the worker. Neither a
        /// late DNS result nor a late approval can initiate an HTTP write.
        func get(limit: Int, deadline: ContinuousClock.Instant,
                 beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> ServiceResponse {
            try Self.check(deadline)
            guard (0...ServiceTransport.maximum).contains(limit) else { throw ServiceTransportError.limit }
            let result = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: ServiceResponse.self)
            let work = Task {
                do {
                    let response = try await run(limit: limit, deadline: deadline, beforeWrite: beforeWrite)
                    try Self.check(deadline)
                    result.succeed(response)
                } catch let rejection as Rejection {
                    result.fail(rejection.reason)
                } catch is CancellationError {
                    result.fail(CancellationError())
                } catch {
                    result.fail(error as? ServiceTransportError ?? .connection)
                }
            }
            let timer = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                work.cancel()
                result.fail(ServiceTransportError.timeout)
            }
            defer { timer.cancel() }
            return try await withTaskCancellationHandler {
                do {
                    let response = try await result.futureResult.get()
                    try Self.check(deadline)
                    return response
                } catch {
                    try Self.check(deadline)
                    throw error
                }
            } onCancel: {
                work.cancel()
                result.fail(CancellationError())
            }
        }

        private static func check(_ deadline: ContinuousClock.Instant) throws {
            try Task.checkCancellation()
            guard .now < deadline else { throw ServiceTransportError.timeout }
        }

        private struct Rejection: Error { let reason: any Error }

        private static func configure(_ pipeline: ChannelPipeline.SynchronousOperations) throws {
            var limits = NIOHTTPDecoderLimitConfiguration()
            limits.maxHeaderFieldCount = 128
            limits.maxHeaderListSize = 65_536
            try pipeline.addHTTPClientHandlers(decoderLimitConfiguration: limits)
        }

        private func run(limit: Int, deadline: ContinuousClock.Instant,
                         beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> ServiceResponse {
            try Self.check(deadline)
            // The transport takes whole seconds. The outer timer enforces
            // the exact remaining fraction, including authorization time.
            let remaining = min(deadline - .now, .seconds(120)).components
            let timeout = max(1, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
            return try await transport.connect(endpoint, timeout: timeout, configure: Self.configure) {
                (input: NIOAsyncChannelInboundStream<HTTPClientResponsePart>,
                 output: NIOAsyncChannelOutboundWriter<HTTPClientRequestPart>) in
                try Self.check(deadline)
                do { try await beforeWrite() } catch { throw Rejection(reason: error) }
                try Self.check(deadline)
                try await ServiceTransport.writeRequest(request, body: nil) { try await output.write(contentsOf: $0) }
                return try await Self.receive(input, limit: limit, deadline: deadline)
            }
        }

        private static func receive(_ input: NIOAsyncChannelInboundStream<HTTPClientResponsePart>, limit: Int,
                                    deadline: ContinuousClock.Instant) async throws -> ServiceResponse {
            var status: Int?
            var fields = [String: String]()
            var expected: Int?
            var body = Data()
            for try await part in input {
                try check(deadline)
                switch part {
                case .head(let head):
                    let code = Int(head.status.code)
                    guard status == nil, (200...599).contains(code) else { throw ServiceTransportError.response }
                    status = code
                    // A challenge may use a successful status. Stop before consuming
                    // the body or handing a redirect to the caller.
                    if head.headers["cf-mitigated"].contains(where: {
                        $0.trimmingCharacters(in: .whitespaces).lowercased() == "challenge"
                    }) { throw Rejection(reason: WebAccessError.blocked) }
                    // Error bodies are never consumed. Refusal and rate limits
                    // remain distinct even when the origin compresses them.
                    if code >= 400 { return ServiceResponse(status: code, headers: [:], body: Data()) }
                    for (name, value) in head.headers {
                        let key = name.lowercased()
                        // Only single-valued metadata is exposed. In particular
                        // Set-Cookie and authentication challenges are discarded.
                        guard ["location", "content-type", "content-language", "content-length", "content-range",
                               "last-modified", "etag", "retry-after", "content-encoding", "transfer-encoding"].contains(key)
                        else { continue }
                        guard fields.updateValue(value, forKey: key) == nil else { throw ServiceTransportError.response }
                    }
                    if code >= 300 { return ServiceResponse(status: code, headers: fields, body: Data()) }
                    guard fields["content-encoding"]?.lowercased() ?? "identity" == "identity",
                          fields["transfer-encoding"]?.lowercased() ?? "chunked" == "chunked",
                          fields["transfer-encoding"] == nil || fields["content-length"] == nil
                    else { throw ServiceTransportError.response }
                    if let length = fields["content-length"] {
                        guard length.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int(length)
                        else { throw ServiceTransportError.response }
                        expected = count
                    }
                    guard expected ?? 0 <= limit else { throw ServiceTransportError.limit }
                case .body(let chunk):
                    guard status != nil else { throw ServiceTransportError.response }
                    guard chunk.readableBytes <= limit - body.count else { throw ServiceTransportError.limit }
                    body.append(contentsOf: chunk.readableBytesView)
                case .end(let trailers):
                    guard let status, trailers?.isEmpty != false, expected == nil || expected == body.count
                    else { throw ServiceTransportError.response }
                    return ServiceResponse(status: status, headers: fields, body: body)
                }
            }
            throw ServiceTransportError.connection
        }
    }
}
