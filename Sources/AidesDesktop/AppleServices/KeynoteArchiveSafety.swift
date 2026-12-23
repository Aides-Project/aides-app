import AidesCore
import Foundation

/// Keynote may start playing before the first Apple Event read. Only admit
/// flat, nonincremental decks with one resolvable, manual KN.ShowArchive.
/// No files are extracted. This is a rejection filter, never a document editor.
enum KeynoteArchiveSafety {
    private static let refused = AppleFailure.unsupported

    static func validate(_ members: [String: Data]) throws {
        var documentShow: UInt64?, showID: UInt64?
        var budget = 64 << 20
        var seen = Set<UInt64>()
        for (name, data) in members {
            guard !name.lowercased().hasSuffix(".zip") else { throw refused }
            guard name.lowercased().hasSuffix(".iwa") else { continue }
            guard !data.isEmpty, name.hasPrefix("Index/"), name.hasSuffix(".iwa") else { throw refused }
            var stream = Cursor(try decompress(data, budget: &budget))
            while !stream.bytes.isEmpty {
                try Task.checkCancellation()
                let info = try Cursor(stream.block()).fields(keeping: [1, 2, 3])
                // Reject patches, ambiguous identities, and multi-message objects.
                guard let id = info[1]?.integer, id > 0, seen.count < 100_000,
                      seen.insert(id).inserted, info[3] == nil || info[3]?.integer == 0,
                      let descriptor = info[2]?.block else { throw refused }
                let fields = try Cursor(descriptor).fields(keeping: [1, 3, 7, 8, 9, 10, 11])
                guard fields.count == 2, let type = fields[1]?.integer, type > 0,
                      type <= UInt32.max, let length = fields[3]?.integer else { throw refused }
                let message = try stream.take(length)
                switch type {
                case 1: // KN.DocumentArchive
                    guard name == "Index/Document.iwa", documentShow == nil,
                          let reference = try Cursor(message).fields(keeping: [2])[2]?.block,
                          let ref = try Cursor(reference).fields(keeping: [1])[1]?.integer else { throw refused }
                    documentShow = ref
                case 2: // KN.ShowArchive
                    guard name == "Index/Document.iwa", showID == nil else { throw refused }
                    let show = try Cursor(message).fields(keeping: Set(1...11).union(15...19), closed: true)
                    // Required theme, tree, canvas, stylesheet. The absent
                    // protobuf defaults are normal mode and all flags false.
                    guard [2, 3, 4, 5].allSatisfy({ show[$0]?.block != nil }),
                          show[7] == nil, show[17] == nil,
                          [8, 9, 15, 18].allSatisfy({ show[$0] == nil || show[$0]?.integer == 0 })
                    else { throw refused }
                    showID = id
                case 16, 17, 18, 21, 3007:
                    // Recording, tracks, soundtrack, movie (includes linked
                    // audio and live video, even with no embedded data).
                    throw refused
                default: break
                }
            }
        }
        guard showID != nil, showID == documentShow else { throw refused }
    }

    private struct Field {
        var integer: UInt64?
        var block: Data?
    }

    private struct Cursor {
        var bytes: Data

        init(_ data: Data) { bytes = data }

        mutating func take(_ length: UInt64) throws -> Data {
            guard length <= bytes.count else { throw refused }
            defer { bytes = bytes.dropFirst(Int(length)) }
            return bytes.prefix(Int(length))
        }

        mutating func block() throws -> Data {
            try take(varint())
        }

        mutating func byte() throws -> UInt64 {
            guard let first = bytes.popFirst() else { throw refused }
            return UInt64(first)
        }

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                let next = try byte()
                guard shift < 63 || next < 2 else { throw refused }
                value |= (next & 127) << shift
                if next < 128 { return value }
            }
            throw refused
        }

        func fields(keeping: Set<UInt64>, closed: Bool = false) throws -> [UInt64: Field] {
            var reader = self
            var result = [UInt64: Field]()
            var count = 0
            while !reader.bytes.isEmpty {
                count += 1
                let key = try reader.varint(), field = key >> 3
                guard count <= 16_384, field > 0, key <= UInt32.max else { throw refused }
                let item: Field
                switch key & 7 {
                case 0: item = try Field(integer: reader.varint())
                case 1: _ = try reader.take(8); item = Field()
                case 2: item = try Field(block: reader.block())
                case 5: _ = try reader.take(4); item = Field()
                default: throw refused
                }
                if keeping.contains(field) {
                    guard result.updateValue(item, forKey: field) == nil else { throw refused }
                } else if closed { throw refused }
            }
            return result
        }

        mutating func little(_ count: Int) throws -> Int {
            var result = 0
            for i in 0..<count { result |= try Int(byte()) << (i * 8) }
            return result
        }
    }

    /// IWA uses raw Snappy blocks with a 24-bit compressed length. Back
    /// references may overlap, but cannot cross a block boundary.
    private static func decompress(_ bytes: Data, budget: inout Int) throws -> Data {
        var file = Cursor(bytes)
        var result = Data()
        while !file.bytes.isEmpty {
            try Task.checkCancellation()
            guard try file.byte() == 0 else { throw refused }
            var block = try Cursor(file.take(UInt64(file.little(3))))
            let length = try block.varint()
            guard length > 0, length <= 65_536, length <= budget else { throw AppleFailure.tooLarge }
            budget -= Int(length)
            var output = [UInt8]()
            output.reserveCapacity(Int(length))
            while !block.bytes.isEmpty {
                let tag = try Int(block.byte()), code = tag & 3
                if code == 0 {
                    let n = tag >> 2
                    let size = try (n < 60 ? n : block.little(n - 59)) + 1
                    guard size + output.count <= length else { throw refused }
                    output += try block.take(UInt64(size))
                } else {
                    let size = code == 1 ? 4 + (tag >> 2 & 7) : 1 + (tag >> 2)
                    let offset = try code == 1 ? (tag & 224) << 3 | block.little(1) : block.little(code == 2 ? 2 : 4)
                    guard offset > 0, offset <= output.count, size + output.count <= length else { throw refused }
                    for _ in 0..<size { output.append(output[output.count - offset]) }
                }
            }
            guard output.count == length else { throw refused }
            result.append(contentsOf: output)
        }
        return result
    }
}
