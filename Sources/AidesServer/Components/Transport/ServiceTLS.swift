import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Security

struct ServiceTransport: Sendable {
    /// Even public, anonymous and specialized adapters cannot initiate a
    /// connection while projecting a widget. Check before DNS or TLS.
    @TaskLocal static var projectionOnly = false
    static let maximum = 64 * 1024 * 1024
    private let anchor: Data?

    init() { anchor = nil }

    #if DEBUG
    /// Test-only routing, restricted to loopback and a caller-provided isolated CA.
    private var loopbackPort: Int?
    var isLoopbackTest: Bool { loopbackPort != nil && anchor != nil }
    init(loopbackTestAnchor: Data, port: Int) {
        anchor = loopbackTestAnchor
        loopbackPort = port
    }
    #endif

    private static let workers: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    private func resolve(_ endpoint: ServiceEndpoint, deadline: NIODeadline) async throws -> SocketAddress {
        #if DEBUG
        if let loopbackPort {
            return try SocketAddress(ipAddress: "127.0.0.1", port: loopbackPort)
        }
        #endif
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let result = loop.makePromise(of: SocketAddress.self)
        let timer = loop.scheduleTask(deadline: deadline) { result.fail(ServiceTransportError.timeout) }
        defer { timer.cancel() }
        Self.workers.addOperation {
            guard NIODeadline.now() < deadline else { return }
            result.completeWith(Result { try ServiceAddress.resolve(endpoint) })
        }
        return try await result.futureResult.get()
    }

    /// A Discord resume URL may select a gateway within the same approved
    /// service. Only the specialized adapter controls its WebSocket upgrade,
    /// frame and heartbeat deadlines after the normal TLS deadline.
    static func requireDiscordGateway(_ endpoint: ServiceEndpoint) throws {
        guard endpoint.scheme == "https", endpoint.port == 443, !endpoint.privateNetwork,
              endpoint.host.wholeMatch(of: /gateway(?:-[a-z0-9-]{1,48})?\.discord\.gg/) != nil,
              ["", "/"].contains(try endpoint.url().path(percentEncoded: true))
        else { throw ServiceTransportError.endpoint }
    }

    /// No system HTTP stack, proxy, automatic redirects, implicit retries or second lookup.
    func connect<Input: Sendable, Output: Sendable, Value: Sendable>(
        _ endpoint: ServiceEndpoint, timeout: Int, discordGateway: Bool = false,
        configure: @escaping @Sendable (ChannelPipeline.SynchronousOperations) throws -> Void,
        perform: @escaping @Sendable (NIOAsyncChannelInboundStream<Input>, NIOAsyncChannelOutboundWriter<Output>) async throws -> Value
    ) async throws -> Value {
        guard !Self.projectionOnly else { throw ComponentAdapterError.unavailable }
        guard (1...120).contains(timeout) else { throw ServiceTransportError.limit }
        if discordGateway { try Self.requireDiscordGateway(endpoint) }
        let deadline = NIODeadline.now() + .seconds(Int64(timeout))
        let address = try await resolve(endpoint, deadline: deadline)
        try Task.checkCancellation()
        guard deadline > .now() else { throw ServiceTransportError.timeout }
        let connection: (NIOAsyncChannel<Input, Output>, EventLoopFuture<Void>)
        do {
            connection = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(deadline - .now()).connect(to: address) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        let ready = channel.eventLoop.makePromise(of: Void.self)
                        let gate = try ServiceTLS(endpoint, address: address, anchor: anchor, ready: ready)
                        try pipeline.addHandler(gate)
                        try configure(pipeline)
                        return (try NIOAsyncChannel<Input, Output>(wrappingChannelSynchronously: channel), ready.futureResult)
                    }
                }
        } catch {
            throw deadline <= .now() ? ServiceTransportError.timeout : .connection
        }
        let (stream, ready) = connection
        let channel = stream.channel
        let timer = channel.eventLoop.scheduleTask(deadline: deadline) { channel.close(promise: nil) }
        defer { timer.cancel() }
        var establishedGateway = false
        do {
            return try await withTaskCancellationHandler {
                try await stream.executeThenClose { input, output in
                    do { try await ready.get() } catch { throw ServiceTransportError.connection }
                    try Task.checkCancellation()
                    guard deadline > .now() else { throw ServiceTransportError.timeout }
                    if discordGateway {
                        timer.cancel()
                        establishedGateway = true
                    }
                    let value = try await perform(input, output)
                    try Task.checkCancellation()
                    guard discordGateway || deadline > .now() else { throw ServiceTransportError.timeout }
                    return value
                }
            } onCancel: {
                channel.close(promise: nil)
            }
        } catch {
            try Task.checkCancellation()
            if !establishedGateway, deadline <= .now() { throw ServiceTransportError.timeout }
            throw error
        }
    }
}

/// First handler until the peer has been checked. No application bytes are
/// delivered or accepted before a verified TLS handshake.
private final class ServiceTLS: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let address: SocketAddress
    private let handler: NIOSSLClientHandler
    private let ready: EventLoopPromise<Void>
    private var active = false
    private var startTLS: SMTPUpgrade?

    init(_ endpoint: ServiceEndpoint, address: SocketAddress, anchor: Data?, ready: EventLoopPromise<Void>) throws {
        self.address = address
        if endpoint.scheme == "smtp+starttls" { startTLS = SMTPUpgrade() }
        self.ready = ready
        var config = TLSConfiguration.makeClientConfiguration()
        config.minimumTLSVersion = .tlsv12
        // Once the request deadline expires, do not wait for a peer close_notify.
        config.shutdownTimeout = .seconds(0)
        config.certificateVerification = .fullVerification
        let context = try NIOSSLContext(configuration: config)
        let host = endpoint.host
        let literal = try? SocketAddress(ipAddress: host, port: endpoint.port)
        handler = try NIOSSLClientHandler(context: context, serverHostname: literal == nil ? host : nil) { chain, promise in
            // Prevent unsolicited network requests to certificate-supplied URLs.
            DispatchQueue.global().async {
                let valid = Self.verify(chain, for: host, anchor: anchor)
                promise.succeed(valid ? .certificateVerified : .failed)
            }
        }
    }

    private static func verify(_ chain: [NIOSSLCertificate], for host: String, anchor: Data?) -> Bool {
        let certificates = chain.compactMap { item -> SecCertificate? in
            guard let bytes = try? item.toDERBytes() else { return nil }
            return SecCertificateCreateWithData(nil, Data(bytes) as CFData)
        }
        var result: SecTrust?
        let policy = SecPolicyCreateSSL(true, host as CFString)
        guard !chain.isEmpty, certificates.count == chain.count,
              SecTrustCreateWithCertificates(certificates as CFArray, policy, &result) == errSecSuccess,
              let trust = result, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        #if DEBUG
        if let anchor {
            guard let ca = SecCertificateCreateWithData(nil, anchor as CFData),
                  SecTrustSetAnchorCertificates(trust, [ca] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
        }
        #endif
        return SecTrustEvaluateWithError(trust, nil)
    }

    func channelActive(context: ChannelHandlerContext) {
        guard context.channel.remoteAddress == address else { return reject(context) }
        context.fireChannelActive()
        if startTLS == nil { beginTLS(context) }
    }

    private func beginTLS(_ context: ChannelHandlerContext) {
        do {
            try context.pipeline.syncOperations.addHandler(handler, position: .first)
        } catch { reject(context) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if startTLS != nil {
            do {
                switch try startTLS?.receive(unwrapInboundIn(data)) {
                case .command(let command):
                    context.writeAndFlush(NIOAny(ByteBuffer(string: command)), promise: nil)
                case .secure:
                    startTLS = nil
                    beginTLS(context)
                case nil: break
                }
            } catch { reject(context) }
            return
        }
        guard active else { return reject(context) }
        context.fireChannelRead(data)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let tls = event as? TLSUserEvent, case .handshakeCompleted = tls {
            active = true
            ready.succeed()
        }
        context.fireUserInboundEventTriggered(event)
    }

    private func reject(_ context: ChannelHandlerContext) {
        ready.fail(ServiceTransportError.connection)
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { reject(context) }

    func channelInactive(context: ChannelHandlerContext) {
        ready.fail(ServiceTransportError.connection)
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) { ready.fail(ServiceTransportError.connection) }
}

/// The only plaintext client messages permitted are fixed EHLO and STARTTLS.
/// Consume one complete server reply before each transition. Never forward any
/// plaintext capability or buffered reply into the authenticated session.
private struct SMTPUpgrade {
    enum Step { case command(String), secure }
    private enum State { case greeting, capabilities, upgrading }
    private var state = State.greeting
    private var offered = false
    private var bytes = Data()
    private var budget = 8192

    mutating func receive(_ buffer: ByteBuffer) throws -> Step? {
        guard buffer.readableBytes <= budget else { throw ServiceTransportError.limit }
        budget -= buffer.readableBytes
        bytes.append(contentsOf: buffer.readableBytesView)
        while let newline = bytes.firstIndex(of: 10) {
            let line = bytes[..<newline]
            let code = state == .capabilities ? "250" : "220"
            guard (5...511).contains(line.count), line.last == 13, line.prefix(3).elementsEqual(code.utf8),
                  !line.dropLast().contains(13) else { throw ServiceTransportError.response }
            let separator = line[line.startIndex + 3]
            if state == .capabilities && String(decoding: line.dropFirst(4).dropLast(), as: UTF8.self).uppercased() == "STARTTLS" {
                offered = true
            }
            bytes.removeFirst(line.count + 1)
            if separator == 45 { continue }
            guard separator == 32, bytes.isEmpty else { throw ServiceTransportError.response }
            switch state {
            case .greeting:
                state = .capabilities
                return .command("EHLO [127.0.0.1]\r\n")
            case .capabilities:
                guard offered else { throw ServiceTransportError.connection }
                state = .upgrading
                return .command("STARTTLS\r\n")
            case .upgrading:
                return .secure
            }
        }
        return nil
    }
}
