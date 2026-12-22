import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import os

/// A separate ephemeral HTTP listener, never mounted on the paired API. It
/// records a single response. Only the authenticated initiating device can
/// redeem it through the management route. No URI or response is logged.
struct OAuthCallback: Sendable {
    enum Response: Equatable { case code(String), denied }

    private struct Slot: Sendable {
        var listener: Channel?
        var response: Response?
        var closed = false
    }

    private let slot: OSAllocatedUnfairLock<Slot>
    private let listener: Channel
    let redirect: String
    let expiry: ContinuousClock.Instant
    let verifier = Self.random()
    let state: String

    private static func random() -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<64).map { _ in String("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_".randomElement(using:&rng)!) }.joined()
    }

    init(provider: OAuthProvider, expiry: ContinuousClock.Instant) async throws {
        let slot = OSAllocatedUnfairLock(initialState:Slot())
        let state = Self.random()
        let path = "/oauth/" + provider.id
        let server = ServerBootstrap(group:MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.backlog,value:8)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance:false)
                    let handler = CallbackHandler { head in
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
        let listener = try await server.bind(host:"127.0.0.1",port:0).get()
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
        listener.close(promise:nil)
    }

    func consume() throws -> Response? {
        try slot.withLock { value in
            guard !value.closed, ContinuousClock.now < expiry else { throw ComponentAdapterError.denied }
            guard let response = value.response else { return nil }
            value.closed = true
            value.response = nil
            return response
        }
    }

    static func response(_ head: HTTPRequestHead, authority: String, path: String, state: String, issuer: String?) -> Response? {
        guard head.method == .GET, head.headers["host"] == [authority], head.uri.utf8.count <= 12_288,
              head.headers["transfer-encoding"].isEmpty, head.headers["content-length"].isEmpty,
              head.uri.hasPrefix(path + "?"), !head.uri.contains("#"),
              let parts = URLComponents(string:head.uri.replacingOccurrences(of:"+",with:"%20"), encodingInvalidCharacters:false),
              let pairs = parts.queryItems else { return nil }
        var input = [String:String]()
        for pair in pairs {
            guard input[pair.name] == nil, let value = pair.value else { return nil }
            input[pair.name] = value
        }
        guard input["state"] == state, input["iss"] == issuer, input["access_token"] == nil, input["id_token"] == nil else {
            return nil
        }
        if input["error"] != nil { return input["code"] == nil ? .denied : nil }
        guard let code = input["code"], (1...8192).contains(code.utf8.count), code.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return nil
        }
        return .code(code)
    }
}

private final class CallbackHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let receive: (HTTPRequestHead) -> Bool
    private var answered = false

    init(receive: @escaping (HTTPRequestHead) -> Bool) { self.receive = receive }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !answered, case .head(let head) = unwrapInboundIn(data) else { return }
        answered = true
        let accepted = receive(head)
        let text = accepted ? "Return to Aides to continue. / 请返回 Aides 继续。" : "Invalid callback. / 回调无效。"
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
