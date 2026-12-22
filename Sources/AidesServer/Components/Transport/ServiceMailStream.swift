import Foundation
import NIOCore

extension ServiceTransport {
    func mail<T: Sendable>(_ endpoint: ServiceEndpoint, timeout: Int = 30,
                           _ body: @escaping @Sendable (ServiceMailStream) async throws -> T) async throws -> T {
        guard ["imaps", "smtps", "smtp+starttls"].contains(endpoint.scheme) else { throw ServiceTransportError.endpoint }
        let budget = SyncBudget.current
        guard budget == nil || endpoint.scheme == "imaps" else { throw ComponentAdapterError.denied }
        let grant = try await budget?.reserve(sending: 0, timeout: timeout)
        let result = try await connect(endpoint, timeout: grant?.seconds ?? timeout, configure: { _ in }) { input, output in
            try await body(ServiceMailStream(input: input, output: output))
        }
        try await budget?.release()
        return result
    }
}

/// Single-reader, scoped to the trusted host's IMAP/SMTP session.
final class ServiceMailStream {
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    private let output: NIOAsyncChannelOutboundWriter<ByteBuffer>
    private var pending = Data()
    private var remaining = ServiceTransport.maximum

    fileprivate init(input: NIOAsyncChannelInboundStream<ByteBuffer>, output: NIOAsyncChannelOutboundWriter<ByteBuffer>) {
        iterator = input.makeAsyncIterator()
        self.output = output
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        guard data.count <= remaining else { throw ServiceTransportError.limit }
        try await SyncBudget.current?.check()
        try await SyncBudget.current?.account(data.count)
        remaining -= data.count
        do { try await output.write(ByteBuffer(bytes: data)) }
        catch { throw ServiceTransportError.connection }
    }

    private func fill() async throws {
        try Task.checkCancellation()
        let buffer: ByteBuffer
        do {
            guard let next = try await iterator.next() else { throw ServiceTransportError.connection }
            buffer = next
        } catch { throw ServiceTransportError.connection }
        guard buffer.readableBytes <= remaining else { throw ServiceTransportError.limit }
        try await SyncBudget.current?.account(buffer.readableBytes)
        remaining -= buffer.readableBytes
        pending.append(contentsOf: buffer.readableBytesView)
    }

    func readLine(limit: Int = 8192) async throws -> Data {
        guard (1...1_048_576).contains(limit) else { throw ServiceTransportError.limit }
        var scanned = pending.startIndex
        while true {
            if let newline = pending[scanned...].firstIndex(of: 10) {
                guard newline > pending.startIndex, pending[newline - 1] == 13 else { throw ServiceTransportError.response }
                guard newline - 1 - pending.startIndex <= limit else { throw ServiceTransportError.limit }
                defer { pending.removeFirst(newline + 1 - pending.startIndex) }
                let line = pending[..<(newline - 1)]
                guard !line.contains(13) else { throw ServiceTransportError.response }
                return Data(line)
            }
            guard pending.count <= limit + 1 else { throw ServiceTransportError.limit }
            scanned = pending.endIndex
            try await fill()
        }
    }

    func read(count: Int) async throws -> Data {
        guard (0...(remaining + pending.count)).contains(count) else { throw ServiceTransportError.limit }
        while pending.count < count { try await fill() }
        defer { pending.removeFirst(count) }
        return Data(pending.prefix(count))
    }
}
