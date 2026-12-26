import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket

/// Retain the host's single DNS selection and verified TLS socket through
/// upgrade. No automatic redirect, proxy, extension negotiation or replay.
private struct DiscordUpgrade: ByteToMessageDecoder {
    typealias InboundOut = WebSocketFrame
    let key: String
    private let frames = WebSocketFrameDecoder(maxFrameSize: 1 << 20)
    private var open = false

    init(key: String) { self.key = key }

    mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        if open { return try frames.decode(context: context, buffer: &buffer) }
        let bytes = Data(buffer.readableBytesView.prefix(16384))
        guard let delimiter = bytes.range(of: Data("\r\n\r\n".utf8)) else {
            guard bytes.count < 16384 else { throw ServiceTransportError.limit }
            return .needMoreData
        }
        guard let status = String(data: bytes[..<delimiter.lowerBound], encoding: .ascii) else {
            throw ServiceTransportError.response
        }
        var lines = status.components(separatedBy: "\r\n")
        let first = lines.removeFirst()
        guard first.hasPrefix("HTTP/1.1 101 "), lines.count <= 128 else { throw ServiceTransportError.response }
        var headers = HTTPHeaders()
        for line in lines {
            guard let index = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else {
                throw ServiceTransportError.response
            }
            let name = String(line[..<index])
            let value = String(line[line.index(after: index)...]).trimmingCharacters(in: .whitespaces)
            headers.add(name: name, value: value)
        }
        let upgrader = NIOWebSocketClientUpgrader(requestKey: key) { channel, _ in
            channel.eventLoop.makeFailedFuture(ServiceTransportError.request)
        }
        guard headers["upgrade"].map({ $0.lowercased() }) == ["websocket"],
              headers["connection"].map({ $0.lowercased() }) == ["upgrade"],
              !headers.contains(name: "sec-websocket-extensions"),
              !headers.contains(name: "sec-websocket-protocol"),
              upgrader.shouldAllowUpgrade(upgradeResponse: .init(version: .http1_1, status: .switchingProtocols,
                                                                  headers: headers))
        else { throw ServiceTransportError.response }
        buffer.moveReaderIndex(forwardBy: delimiter.upperBound)
        open = true
        return .continue
    }
}

struct DiscordSocket: Sendable {
    let output: NIOAsyncChannelOutboundWriter<ByteBuffer>
    let check: DiscordAPI.Check

    /// Only final, masked frames. Identify, Resume and Heartbeat are small
    /// JSON envelopes. A pong can only echo an incoming control frame.
    func write(_ bytes: Data, pong: Bool = false) async throws {
        guard bytes.count <= (pong ? 125 : 4096) else { throw ServiceTransportError.limit }
        var frame = ByteBuffer()
        let key = WebSocketMaskingKey.random()
        frame.writeInteger(UInt8(pong ? 0x8a : 0x81))
        if bytes.count < 126 { frame.writeInteger(0x80 | UInt8(bytes.count)) }
        else {
            frame.writeInteger(UInt8(0xfe))
            frame.writeInteger(UInt16(bytes.count))
        }
        frame.writeBytes(key)
        var payload = ByteBuffer(bytes: bytes)
        payload.webSocketMask(key)
        frame.writeBuffer(&payload)
        try await check()
        try Task.checkCancellation()
        try await output.write(frame)
    }

    static func run(api: DiscordAPI, host: String, gateway: DiscordGateway) async throws {
        let endpoint = try ServiceEndpoint(official: "https://" + host)
        let key = NIOWebSocketClientUpgrader.randomRequestKey()
        try await api.check()
        try await api.transport.connect(endpoint, timeout: 12, discordGateway: true, configure: { pipeline in
            try pipeline.addHandler(ByteToMessageHandler(DiscordUpgrade(key: key)))
        }) { (input: NIOAsyncChannelInboundStream<WebSocketFrame>, output: NIOAsyncChannelOutboundWriter<ByteBuffer>) in
            let socket = DiscordSocket(output: output, check: api.check)
            let upgrade = "GET /?v=10&encoding=json HTTP/1.1\r\nHost: \(host)\r\n" +
                "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\n" +
                "Sec-WebSocket-Version: 13\r\nUser-Agent: \(GroupHTTP.discordAgent)\r\n\r\n"
            try await api.check()
            try await output.write(ByteBuffer(string: upgrade))
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer { group.cancelAll() }
                group.addTask { try await gateway.monitor(socket) }
                group.addTask { try await socket.receive(input, api: api, gateway: gateway) }
                _ = try await group.next()
            }
        }
    }

    private func receive(_ input: NIOAsyncChannelInboundStream<WebSocketFrame>, api: DiscordAPI,
                         gateway: DiscordGateway) async throws {
        var fragments = 0
        var data = Data()
        for try await frame in input {
            try await check()
            guard frame.maskKey == nil, !frame.rsv1, !frame.rsv2, !frame.rsv3 else {
                throw ServiceTransportError.response
            }
            switch frame.opcode {
            case .ping: try await write(Data(frame.data.readableBytesView), pong: true)
            case .pong: continue
            case .connectionClose:
                let code = frame.data.getInteger(at: frame.data.readerIndex, as: UInt16.self)
                try await gateway.closed(code)
            case .text, .continuation:
                guard (frame.opcode == .text) == (fragments == 0),
                      fragments < 256, data.count + frame.data.readableBytes <= 1 << 20
                else { throw ServiceTransportError.limit }
                data.append(contentsOf: frame.data.readableBytesView)
                fragments += 1
                if frame.fin {
                    try await gateway.accept(api.decode(data), socket: self)
                    fragments = 0
                    data = Data()
                }
            default: throw ServiceTransportError.response
            }
        }
        throw ServiceTransportError.connection
    }
}
