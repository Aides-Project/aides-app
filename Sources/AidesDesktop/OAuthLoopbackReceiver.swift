import AidesCore
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import os

/// One browser handoff on the initiating Mac. No verifier or tokens live here.
/// The workspace must recheck the callback before exchanging the code.
final class OAuthLoopbackReceiver: Sendable {
    enum Kind: Equatable {
        case component, airtable, chatGPT, googleDrivePicker, googleDriveAgentPicker
        case officePicker(GoogleOfficeFile)
        var isPicker: Bool {
            switch self {
            case .googleDrivePicker, .googleDriveAgentPicker, .officePicker: true
            default: false
            }
        }

        /// Only a reviewed native registration can reserve a fixed listener.
        /// An MCP connection is a separate provider with its own entry ID.
        static func service(_ profile: ComponentJSON?, entry: String?) throws -> Self? {
            if entry == "xero" || profile?.fieldID == "xero" || profile?.text("origin") == XeroAppLink.origin {
                guard entry == "xero", let profile, profile.fieldID == entry,
                      ReviewedAccountConsent(profile) != nil else { throw Failure.invalidRequest }
                return nil
            }
            if entry == "trakt" || profile?.fieldID == "trakt" || profile?["appLink"] != nil {
                guard entry == "trakt", let profile, profile.fieldID == entry,
                      ReviewedAccountConsent(profile) != nil else { throw Failure.invalidRequest }
                return nil
            }
            let native = ["airtable", "zoom"]
            if native.contains(entry ?? "") || native.contains(profile?.fieldID ?? "") {
                guard let profile, profile.fieldID == entry, profile.flag("standard"),
                      profile.flag("native"), ReviewedAccountConsent(profile) != nil
                else { throw Failure.invalidRequest }
                return entry == "airtable" ? .airtable : .component
            }
            return profile == nil ? nil : .component
        }
    }
    enum Failure: Error { case unavailable, airtablePortUnavailable, invalidRequest, timedOut }

    struct Response: Sendable {
        let rawTarget: String
        let state: String
        let code: String?
        let issuedClient: String?
        let issuer: String?
        let denied: Bool
    }

    let port: Int
    private let kind: Kind
    private let session: Session
    private let timer: Task<Void, Never>

    init(_ kind: Kind, timeout: Duration = .seconds(600)) async throws {
        try Task.checkCancellation()
        guard timeout > .zero, timeout <= .seconds(600) else { throw Failure.invalidRequest }
        let session = Session(expiry: .now + timeout)
        // Freeze the initiating app’s display language before handing off to NIO.
        // Neither response interpolates anything from the request.
        let language = DesktopLocalization.shared.language.resolved
        let success = L10n.text("Return to Aides to continue.", id: "oauth.loopback.continue", language: language)
        let invalid = L10n.text("Invalid callback.", id: "oauth.loopback.invalid", language: language)
        let server = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.backlog, value: 8)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance: false)
                    try channel.pipeline.syncOperations.addHandler(LoopbackHandler(success: success, invalid: invalid) { head in
                        session.accept(head, on: channel)
                    })
                    session.track(channel)
                }
            }
        let requested = kind == .airtable ? AirtableOAuth.callbackPort : 0
        if kind == .airtable {
            // A just-closed browser callback may still be in TIME_WAIT.
            // Reuse that address, never share an active listener with SO_REUSEPORT.
            _ = server.serverChannelOption(.socketOption(.so_reuseaddr),value:1)
        }
        let unavailable: Failure = kind == .airtable ? .airtablePortUnavailable : .unavailable
        let listener: Channel
        do {
            listener = try await server.bind(to: SocketAddress(ipAddress:"127.0.0.1",port:requested)).get()
        } catch { throw unavailable }
        guard let port = listener.localAddress?.port, (1024...65535).contains(port),
              requested == 0 || port == requested else {
            listener.close(promise:nil)
            throw unavailable
        }
        self.session = session
        self.kind = kind
        self.port = port
        session.slot.withLock { $0.listener = listener }
        timer = Task {
            do { try await Task.sleep(until: session.expiry, clock: .continuous) } catch { return }
            session.end(Failure.timedOut)
        }
        if Task.isCancelled { close(); throw CancellationError() }
    }

    deinit { close() }

    /// Verify the authenticated host's challenge before opening the system browser.
    func arm(authorizationURL: URL, callbackPath: String? = nil, issuer: String? = nil,
             reviewedMCP: String? = nil) throws {
        let challenge = try Challenge(kind: kind, port: port, url: authorizationURL, path: callbackPath, issuer: issuer, reviewedMCP: reviewedMCP)
        try session.slot.withLock { slot in
            if let error = slot.error { throw error }
            guard ContinuousClock.now < session.expiry else { throw Failure.timedOut }
            guard slot.listener != nil, slot.challenge == nil else { throw Failure.invalidRequest }
            slot.challenge = challenge
        }
    }

    func receive() async throws -> Response {
        try await withTaskCancellationHandler {
            let response = try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Response, Error>) in
                session.slot.withLock { slot in
                    if let error = slot.error { waiter.resume(throwing: error) }
                    else if ContinuousClock.now >= session.expiry { waiter.resume(throwing: Failure.timedOut) }
                    else if let response = slot.buffered {
                        slot.buffered = nil
                        waiter.resume(returning: response)
                    } else if slot.challenge != nil, slot.waiter == nil {
                        slot.waiter = waiter
                    } else { waiter.resume(throwing: Failure.invalidRequest) }
                }
            }
            try Task.checkCancellation()
            return response
        } onCancel: { self.close() }
    }

    func close() {
        timer.cancel()
        session.end(CancellationError())
    }

    private struct Slot {
        var listener: Channel?
        var clients = [ObjectIdentifier: Channel]()
        var challenge: Challenge?
        var waiter: CheckedContinuation<Response, Error>?
        var buffered: Response?
        var error: Error?

        // Closing NIO channels can synchronously run completion handlers.
        // Take ownership here and close them only after releasing the lock.
        mutating func detach() -> [Channel] {
            var channels = Array(clients.values)
            if let listener { channels.append(listener) }
            listener = nil
            challenge = nil
            clients.removeAll()
            return channels
        }
    }

    private final class Session: Sendable {
        let expiry: ContinuousClock.Instant
        let slot = OSAllocatedUnfairLock(initialState: Slot())

        init(expiry: ContinuousClock.Instant) { self.expiry = expiry }

        func track(_ channel: Channel) {
            let key = ObjectIdentifier(channel)
            let allowed = slot.withLock { value in
                guard value.listener != nil, value.clients.count < 12 else { return false }
                value.clients[key] = channel
                return true
            }
            guard allowed else { channel.close(promise: nil); return }
            let timer = channel.eventLoop.scheduleTask(in: .seconds(4)) { channel.close(promise: nil) }
            channel.closeFuture.whenComplete { [weak self] _ in
                timer.cancel()
                self?.slot.withLock { value in value.clients[key] = nil }
            }
        }

        func accept(_ head: HTTPRequestHead, on channel: Channel) -> Bool {
            let channels: [Channel]? = slot.withLock { value in
                guard let response = value.challenge?.response(head), ContinuousClock.now < expiry else { return nil }
                // Leave only this connection open long enough for its static reply.
                value.clients[ObjectIdentifier(channel)] = nil
                if let waiter = value.waiter {
                    value.waiter = nil
                    waiter.resume(returning: response)
                } else {
                    value.buffered = response
                }
                return value.detach()
            }
            guard let channels else { return false }
            channels.forEach { $0.close(promise: nil) }
            return true
        }

        func end(_ error: Error) {
            let channels: [Channel] = slot.withLock { value in
                guard value.error == nil else { return [] }
                value.error = error
                value.buffered = nil
                value.waiter?.resume(throwing: error)
                value.waiter = nil
                return value.detach()
            }
            channels.forEach { $0.close(promise: nil) }
        }
    }
}

private extension OAuthLoopbackReceiver {
    struct Challenge {
        let kind: Kind
        let authority: String
        let path: String
        let state: String
        let issuer: String?

        init(kind: Kind, port: Int, url: URL, path: String?, issuer: String?, reviewedMCP: String? = nil) throws {
            let authority = "127.0.0.1:\(port)"
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil, parts.fragment == nil, parts.port == nil || (kind == .component && reviewedMCP != nil),
                  let fields = Self.fields(parts), fields["response_type"] == "code",
                  fields["client_id"]?.isEmpty == false, fields["response_mode"] ?? "query" == "query",
                  fields["code"] == nil, fields["access_token"] == nil, fields["id_token"] == nil,
                  fields["refresh_token"] == nil,
                  fields["code_challenge_method"] == "S256",
                  fields["code_challenge"]?.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
                  fields["code_verifier"] == nil, fields["client_secret"] == nil,
                  let state = fields["state"], state.wholeMatch(of: /[A-Za-z0-9_-]{32,256}/) != nil
            else { throw Failure.invalidRequest }
            self.kind = kind
            self.state = state
            self.authority = authority
            switch kind {
            case .chatGPT:
                guard path == nil, issuer == nil,
                      url.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?")
                else { throw Failure.invalidRequest }
                self.path = "/auth/callback"
                self.issuer = "https://auth.openai.com"
            case .googleDrivePicker, .googleDriveAgentPicker, .officePicker:
                var fixed = ["scope":"https://www.googleapis.com/auth/drive.file",
                             "prompt":"consent","trigger_onepick":"true",
                             "allow_folder_selection":kind == .googleDrivePicker ? "true" : "false"]
                if case .officePicker(let product) = kind { fixed["mimetypes"] = product.mime }
                let limits = ["access_type":"online","include_granted_scopes":"false","allow_multiple":"false"]
                let keys: Set<String> = ["response_type","client_id","state","code_challenge","code_challenge_method","redirect_uri"]
                guard path == nil, issuer == nil,
                      url.absoluteString.hasPrefix("https://accounts.google.com/o/oauth2/v2/auth?"),
                      fields["client_id"]?.wholeMatch(of:/[1-9][0-9]*-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil,
                      fixed.allSatisfy({ fields[$0.key] == $0.value }),
                      limits.allSatisfy({ fields[$0.key] == $0.value }),
                      Set(fields.keys).isSubset(of:keys.union(fixed.keys).union(limits.keys))
                else { throw Failure.invalidRequest }
                if case .officePicker(let product) = kind {
                    self.path = product.callback
                } else {
                    self.path = kind == .googleDriveAgentPicker ? "/oauth/googledriveagent-picker" : "/oauth/googledrive-picker"
                }
                self.issuer = "https://accounts.google.com"
            case .airtable:
                guard port == AirtableOAuth.callbackPort, path == "/oauth/airtable",
                      issuer == nil, reviewedMCP == nil,
                      url.absoluteString.hasPrefix("https://airtable.com/oauth2/v1/authorize?")
                else { throw Failure.invalidRequest }
                self.path = "/oauth/airtable"
                self.issuer = nil
            case .component:
                guard let path, path.hasPrefix("/oauth/"), path != "/oauth/airtable", path != TraktAppLink.path,
                      path != XeroAppLink.path,
                      !GoogleOfficeFile.allCases.contains(where:{ $0.callback == path }),
                      !["/oauth/googledrive-picker","/oauth/googledriveagent-picker"].contains(path),
                      path.dropFirst(7).wholeMatch(of: /[a-z][a-z0-9-]{0,62}/) != nil,
                      issuer == nil || issuer == "https://\(host)" || reviewedMCP != nil ||
                        ReviewedRelay.Product(rawValue: String(path.dropFirst(7))) != nil
                else { throw Failure.invalidRequest }
                if let product = ReviewedRelay.Product(rawValue: String(path.dropFirst(7))) {
                    // The relay issuer includes a product and review revision.
                    // Allow that exact path only for a current local registration.
                    guard reviewedMCP == nil,
                          let relay = ReviewedRelay.installed.first(where: { $0.product == product }),
                          relay.current(), issuer == relay.issuer, fields["client_id"] == relay.clientID,
                          url.absoluteString.hasPrefix(relay.issuer + "/authorize?") else {
                        throw Failure.invalidRequest
                    }
                }
                // A reviewed MCP instance can include a port and tenant path.
                // Bind both its audience and the issuer used for callback checks.
                if let reviewedMCP {
                    guard let issuer, ReviewedAccountConsent.https(issuer),
                          fields["resource"] == reviewedMCP else { throw Failure.invalidRequest }
                    if path == "/oauth/homeassistant" {
                        guard reviewedMCP == issuer + "/api/mcp/assist",
                              url.absoluteString.hasPrefix(issuer + "/auth/authorize?") else { throw Failure.invalidRequest }
                    }
                }
                self.path = path
                self.issuer = issuer
            }
            guard fields["redirect_uri"] == "http://\(authority)\(self.path)" else { throw Failure.invalidRequest }
        }

        private static func fields(_ parts: URLComponents) -> [String: String]? {
            guard let items = parts.queryItems, items.count <= 64 else { return nil }
            var result = [String: String]()
            for item in items {
                guard !item.name.isEmpty, result[item.name] == nil, let value = item.value else { return nil }
                result[item.name] = value
            }
            return result
        }

        func response(_ head: HTTPRequestHead) -> Response? {
            guard head.method == .GET, head.version == .http1_1,
                  head.headers["host"] == [authority], head.headers["content-length"].isEmpty,
                  head.headers["transfer-encoding"].isEmpty, head.headers["upgrade"].isEmpty,
                  head.uri.utf8.count <= 12_288, head.uri.hasPrefix(path + "?"), !head.uri.contains("#"),
                  let parts = URLComponents(string: head.uri.replacingOccurrences(of: "+", with: "%20"),
                                            encodingInvalidCharacters: false),
                  let fields = Self.fields(parts), fields["state"] == state,
                  fields["iss"] == issuer || ((kind == .chatGPT || kind.isPicker) && fields["iss"] == nil),
                  fields["access_token"] == nil, fields["id_token"] == nil, fields["refresh_token"] == nil,
                  fields["client_secret"] == nil, fields["code_verifier"] == nil
            else { return nil }
            func valid(_ value: String, limit: Int) -> Bool {
                (1...limit).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
            }
            if kind.isPicker {
                if fields["error"] != nil {
                    guard fields["error"] == "access_denied",
                          Set(fields.keys).isSubset(of:["state","iss","error","error_description","error_uri"]) else { return nil }
                } else {
                    guard Set(fields.keys).isSubset(of:["state","iss","code","scope","picked_file_ids","authuser","prompt","hd"]),
                          fields["scope"] == "https://www.googleapis.com/auth/drive.file",
                          let id = fields["picked_file_ids"], id.lowercased() != "root",
                          id.wholeMatch(of:/[A-Za-z0-9_-]{1,200}/) != nil else { return nil }
                }
            }
            if !kind.isPicker, fields["picked_file_ids"] != nil { return nil }
            if let client = fields["client_id"], !valid(client, limit: 256) { return nil }
            if let error = fields["error"] {
                guard fields["code"] == nil, valid(error, limit: 256) else { return nil }
            } else {
                guard let code = fields["code"], valid(code, limit: kind == .chatGPT ? 4096 : 8192) else { return nil }
            }
            return Response(rawTarget: head.uri, state: state, code: fields["code"],
                            issuedClient: fields["client_id"], issuer: fields["iss"], denied: fields["error"] != nil)
        }
    }
}

private final class LoopbackHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let receive: (HTTPRequestHead) -> Bool
    private var answered = false

    private let success, invalid: String

    init(success: String, invalid: String, receive: @escaping (HTTPRequestHead) -> Bool) {
        self.success = success
        self.invalid = invalid
        self.receive = receive
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !answered, case .head(let head) = unwrapInboundIn(data) else { return }
        answered = true
        let accepted = receive(head)
        let text = accepted ? success : invalid
        let headers = HTTPHeaders([
            ("Connection", "close"), ("Cache-Control", "no-store"), ("Referrer-Policy", "no-referrer"),
            ("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'"),
            ("Content-Type", "text/plain; charset=utf-8"), ("Content-Length", String(text.utf8.count))
        ])
        let response = HTTPResponseHead(version: .http1_1, status: accepted ? .ok : .badRequest, headers: headers)
        context.write(wrapOutboundOut(.head(response)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: text)))), promise: nil)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
    }
}
