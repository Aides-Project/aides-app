import CryptoKit
import Foundation

/// Opaque encoded helper commands and results only. Framing never changes
/// the file, plan or review budgets and cannot issue a permit.
package struct RemoteEditFragment: Codable, Sendable, Equatable {
    package let job: UUID
    package let offset: Int
    package let total: Int
    package let digest: Data
    package let bytes: Data

    package enum Failure: Error { case invalidTransfer }

    // Even if every Base64 slash is JSON-escaped, leave room in a 2 MB
    // envelope for the binding, transport keys and digest.
    package static let size = 672 << 10
    // The helper accepts 40 MiB framed JSON. Allow for encoding the
    // existing 4 MiB plan as escaped text plus command metadata.
    package static let limit = 27 << 20

    package struct Source: Sendable {
        private let job: UUID
        private let data: Data
        private let digest: Data

        package init(job: UUID, data: Data) throws {
            guard data.count > size, data.count <= limit else { throw Failure.invalidTransfer }
            self.job = job
            self.data = data
            self.digest = Data(SHA256.hash(data: data))
        }

        package func fragment(at offset: Int) throws -> RemoteEditFragment {
            guard offset >= 0, offset < data.count, offset.isMultiple(of: size) else {
                throw Failure.invalidTransfer
            }
            let base = data.startIndex + offset
            return .init(job: job, offset: offset, total: data.count, digest: digest,
                         bytes: data.subdata(in: base..<min(base + size, data.endIndex)))
        }
    }

    package struct Receiver: Sendable {
        package let job: UUID
        package let total: Int
        private let digest: Data
        private var data = Data()
        package var offset: Int { data.count }

        package init(_ first: RemoteEditFragment, job: UUID) throws {
            guard first.total > size, first.total <= limit, first.digest.count == 32 else {
                throw Failure.invalidTransfer
            }
            self.job = job
            self.total = first.total
            self.digest = first.digest
            _ = try append(first)
        }

        /// A failed or incomplete transfer never exposes partial bytes.
        package mutating func append(_ part: RemoteEditFragment) throws -> Data? {
            guard offset < total, part.job == job, part.offset == offset,
                  part.total == total, part.digest == digest,
                  part.bytes.count == min(size, total - offset) else { throw Failure.invalidTransfer }
            data.append(part.bytes)
            guard offset == total else { return nil }
            guard Data(SHA256.hash(data: data)) == digest else { throw Failure.invalidTransfer }
            return data
        }
    }
}
