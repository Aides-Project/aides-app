import AidesCore
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import os

/// The workspace keeps the PKCE verifier in both modes. Only legacy host
/// clients need a server-side loopback listener. A paired client supplies a
/// port and returns the raw HTTP target over its authenticated connection.
struct OAuthCallback: Sendable {
    enum Response: Equatable { case code(String), denied, entra(EntraRefusal) }

    private struct Slot: Sendable {
        var listener: Channel?
        var response: Response?
        var xeroScopes: Set<String>?
        var consumed = false
        var closed = false
    }

    private let slot: OSAllocatedUnfairLock<Slot>
    private let listener: Channel?
    private let path: String
    private let registration: OAuthProvider
    var onClient: Bool { listener == nil }
    let redirect: String
    let expiry: ContinuousClock.Instant
    let verifier = Self.random()
    let state: String

    private static func random() -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<64).map { _ in String("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_".randomElement(using:&rng)!) }.joined()
    }

    init(provider: OAuthProvider, port: Int, expiry: ContinuousClock.Instant) throws {
        guard provider.id != "xero", provider.standard?.callbackType != "appLink",
              (1024...65535).contains(port), (provider.standard?.fixedCallbackPort ?? port) == port
        else { throw ComponentAdapterError.invalid }
        path = provider.callbackPath
        registration = provider
        self.expiry = expiry
        slot = OSAllocatedUnfairLock(initialState:Slot())
        state = Self.random()
        listener = nil
        redirect = "http://127.0.0.1:\(port)" + path
    }

    /// A verified HTTPS return must not fall back to a port or local server.
    /// Keep the absolute URI as the parsing prefix, including the exact host.
    init(provider: OAuthProvider, appLink: Bool, expiry: ContinuousClock.Instant) throws {
        guard appLink else { throw ComponentAdapterError.denied }
        if provider.id == "xero" {
            guard provider.ecosystem?.family == .xero, provider.ecosystem?.current == true,
                  let client = XeroAppLink.clientID, provider.registeredClientID == client
            else { throw ComponentAdapterError.denied }
            path = XeroAppLink.redirect
        } else {
            guard let profile = provider.standard, profile.native, profile.id == "trakt",
                  profile.callbackType == "appLink", provider.registeredClientID == profile.clientID
            else { throw ComponentAdapterError.denied }
            try profile.validateNativeRegistration()
            path = TraktAppLink.redirect
        }
        registration = provider
        self.expiry = expiry
        slot = OSAllocatedUnfairLock(initialState:Slot())
        state = Self.random()
        listener = nil
        redirect = path
    }

    init(provider: OAuthProvider, expiry: ContinuousClock.Instant) async throws {
        guard provider.id != "xero", provider.standard?.callbackType != "appLink" else { throw ComponentAdapterError.denied }
        let slot = OSAllocatedUnfairLock(initialState:Slot())
        let state = Self.random()
        let path = provider.callbackPath
        self.path = path
        self.registration = provider
        let copy = await BrowserCallbackCopy.installed.value
        let server = ServerBootstrap(group:MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.backlog,value:8)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance:false)
                    let handler = CallbackHandler(copy: copy) { head in
                        guard let port = channel.localAddress?.port,
                              let reply = Self.response(head,authority:"127.0.0.1:\(port)",path:path,state:state,issuer:provider.issuer)
                        else { return false }
                        return slot.withLock { value in
                            guard let current = value.listener, !value.closed, ContinuousClock.now < expiry else { return false }
                            value.response = reply
                            value.listener = nil
                            current.close(promise:nil)
                            return true
                        }
                    }
                    try channel.pipeline.syncOperations.addHandler(handler)
                    channel.eventLoop.scheduleTask(in:.seconds(4)) { channel.close(promise:nil) }
                }
            }
        let listener = try await server.bind(host:"127.0.0.1",port:provider.standard?.fixedCallbackPort ?? 0).get()
        guard let port = listener.localAddress?.port else {
            listener.close(promise:nil)
            throw ComponentAdapterError.unavailable
        }
        self.slot = slot
        self.state = state
        self.listener = listener
        self.expiry = expiry
        redirect = "http://127.0.0.1:\(port)" + path
        slot.withLock { $0.listener = listener }
    }

    func close() {
        slot.withLock {
            $0.closed = true
            $0.response = nil
            $0.listener = nil
        }
        listener?.close(promise:nil)
    }

    /// A one-shot delivery can still be cancelled while the host is awaiting
    /// the token endpoint or entering its account publication transaction.
    func checkActive() throws {
        guard slot.withLock({ !$0.closed }), ContinuousClock.now < expiry else { throw ComponentAdapterError.denied }
    }

    func requireProvider(_ provider: OAuthProvider) throws {
        try checkActive()
        guard registration.sameAuthorization(as:provider) else { throw ComponentAdapterError.denied }
    }

    func pinXeroScopes(_ scopes: Set<String>) throws {
        try slot.withLock { value in
            guard registration.id == "xero", value.xeroScopes == nil, !value.closed, !value.consumed
            else { throw ComponentAdapterError.denied }
            value.xeroScopes = scopes
        }
    }

    func consume(_ target: String? = nil) throws -> Response? {
        try slot.withLock { value in
            guard !value.closed, !value.consumed, ContinuousClock.now < expiry else { throw ComponentAdapterError.denied }
            if let target {
                guard onClient, let reply = Self.parse(target,path:path,state:state,issuer:registration.issuer,
                                                       xeroScopes:value.xeroScopes) else {
                    throw ComponentAdapterError.denied
                }
                value.response = reply
            }
            guard let response = value.response else { return nil }
            value.consumed = true
            value.response = nil
            return response
        }
    }

    static func response(_ head: HTTPRequestHead, authority: String, path: String, state: String, issuer: String?) -> Response? {
        guard head.method == .GET, head.headers["host"] == [authority],
              head.headers["transfer-encoding"].isEmpty, head.headers["content-length"].isEmpty else { return nil }
        return parse(head.uri,path:path,state:state,issuer:issuer)
    }

    private static func parse(_ target: String, path: String, state: String, issuer: String?,
                              xeroScopes: Set<String>? = nil) -> Response? {
        guard target.utf8.count <= 12_288, target.utf8.starts(with:(path + "?").utf8), !target.contains("#"),
              let parts = URLComponents(string:target.replacingOccurrences(of:"+",with:"%20"), encodingInvalidCharacters:false),
              let pairs = parts.queryItems else { return nil }
        var input = [String:String]()
        for pair in pairs {
            guard input[pair.name] == nil, let value = pair.value else { return nil }
            input[pair.name] = value
        }
        if path == XeroAppLink.redirect {
            guard let xeroScopes else { return nil }
            if input["error"] != nil {
                guard input.count == 2, input["error"] == "access_denied" else { return nil }
            } else {
                guard Set(input.keys).isSubset(of:["state","code","scope","session_state"]) else { return nil }
                if let session = input["session_state"] {
                    guard (1...512).contains(session.utf8.count),
                          session.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
                }
                if let scope = input["scope"] {
                    let values = scope.components(separatedBy:" ")
                    guard values.count == xeroScopes.count, Set(values) == xeroScopes else { return nil }
                }
            }
        }
        if path == TraktAppLink.redirect {
            guard input.count == 2, input["code"] != nil || input["error"] == "access_denied" else { return nil }
        }
        // These are protocol identifiers, not human-readable text. Swift's
        // canonical Unicode equality must not turn another nonce into ours.
        guard input["state"]?.utf8.elementsEqual(state.utf8) == true,
              issuer.map({ input["iss"]?.utf8.elementsEqual($0.utf8) == true }) ?? (input["iss"] == nil),
              input["access_token"] == nil,
              input["id_token"] == nil, input["refresh_token"] == nil, input["picked_file_ids"] == nil else {
            return nil
        }
        if input["error"] != nil {
            guard input["code"] == nil else { return nil }
            if let refusal = EntraRefusal.callback(path:path,fields:input) { return .entra(refusal) }
            return .denied
        }
        guard let code = input["code"], (1...8192).contains(code.utf8.count), code.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return nil
        }
        return .code(code)
    }
}

extension OAuthProvider {
    var callbackPath: String { "/oauth/" + id }
}

private final class CallbackHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let receive: (HTTPRequestHead) -> Bool
    private var answered = false

    private let copy: BrowserCallbackCopy

    init(copy: BrowserCallbackCopy, receive: @escaping (HTTPRequestHead) -> Bool) {
        self.copy = copy
        self.receive = receive
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !answered, case .head(let head) = unwrapInboundIn(data) else { return }
        answered = true
        let accepted = receive(head)
        let text = copy.text(accepted ? .accepted : .invalid, acceptLanguage: head.headers.first(name: "Accept-Language"))
        let headers = HTTPHeaders([
            ("Connection","close"),("Cache-Control","no-store"),("Content-Security-Policy","default-src 'none'; frame-ancestors 'none'"),
            ("Referrer-Policy","no-referrer"),("Content-Type","text/plain; charset=utf-8"),("Content-Length",String(text.utf8.count))
        ])
        let response = HTTPResponseHead(version:.http1_1,status:accepted ? .ok : .badRequest,headers:headers)
        context.write(wrapOutboundOut(.head(response)),promise:nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string:text)))),promise:nil)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise:nil) }
    }
}
