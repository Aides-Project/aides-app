import Foundation
import zlib

/// Parse a bounded flat archive in memory. Never extract an untrusted name.
/// Validate central/local headers, offsets and actual payload CRCs. ZIP64,
/// encrypted entries, links and executable members are not supported.
package struct OfficeArchive {
    package let members: [String: Data]

    package init(_ bytes: Data, decodedLimit: Int = 192 << 20) throws {
        let bad = AppleFailure.invalid
        guard bytes.startIndex == 0, (22...(128 << 20)).contains(bytes.count) else { throw bad }
        func word(_ index: Int) -> Int { Int(bytes[index]) | (Int(bytes[index + 1]) << 8) }
        func long(_ index: Int) -> Int { word(index) | (word(index + 2) << 16) }
        let end = bytes.count - 22
        let count = word(end + 10), boundary = long(end + 16)
        guard long(end) == 0x06054b50, long(end + 4) == 0, word(end + 8) == count,
              (1...4096).contains(count), boundary + long(end + 12) == end, word(end + 20) == 0 else { throw bad }
        var cursor = boundary, total = 0, offsets: [Int: Int] = [:]
        var names = Set<String>(), result: [String: Data] = [:]
        for _ in 0..<count {
            try Task.checkCancellation()
            guard cursor + 46 <= end, long(cursor) == 0x02014b50 else { throw bad }
            let local = long(cursor + 42), flags = word(cursor + 8), method = word(cursor + 10)
            let nameLength = word(cursor + 28), size = long(cursor + 24), compressed = long(cursor + 20)
            let crc = long(cursor + 16)
            let kind = word(cursor + 40) & 0o170000
            guard local + 30 <= boundary, long(local) == 0x04034b50, offsets[local] == nil,
                  word(cursor + 34) == 0, [0, 0o040000, 0o100000].contains(kind),
                  flags & ~0x80e == 0, flags == word(local + 6),
                  [0, 8].contains(method), method == word(local + 8),
                  (1...1024).contains(nameLength), word(local + 26) == nameLength else { throw bad }
            let start = local + 30 + nameLength + word(local + 28)
            let stop = start + compressed
            let next = cursor + 46 + nameLength + word(cursor + 30) + word(cursor + 32)
            guard stop <= boundary, next <= end else { throw bad }
            let path = bytes[(cursor + 46)..<(cursor + 46 + nameLength)]
            guard path.elementsEqual(bytes[(local + 30)..<(local + 30 + nameLength)]),
                  let name = String(bytes: path, encoding: .utf8),
                  names.insert(name.lowercased()).inserted, !name.hasPrefix("/"),
                  !name.contains("\\"), !name.contains(":"),
                  !name.unicodeScalars.contains(where: { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }),
                  name.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }),
                  !name.contains("//"), !name.lowercased().hasSuffix("vbaproject.bin") else { throw bad }
            if flags & 8 != 0 {
                guard stop + 12 <= boundary else { throw bad }
                let descriptor = stop + (long(stop) == 0x08074b50 ? 4 : 0)
                guard descriptor + 12 <= boundary, long(descriptor) == crc,
                      long(descriptor + 4) == compressed, long(descriptor + 8) == size else { throw bad }
                offsets[local] = descriptor + 12
            } else {
                guard long(local + 14) == crc, long(local + 18) == compressed, long(local + 22) == size else { throw bad }
                offsets[local] = stop
            }
            total += size
            guard total <= min(decodedLimit,192 << 20), size <= 96 << 20 else { throw AppleFailure.tooLarge }
            let raw = bytes.subdata(in: start..<stop)
            let data = try method == 0 ? raw : Self.inflate(raw, size: size)
            guard data.count == size, Int(Self.checksum(data)) == crc else { throw bad }
            if name.hasSuffix("/") {
                guard data.isEmpty else { throw bad }
            } else {
                guard kind != 0o040000 else { throw bad }
                result[name] = data
            }
            cursor = next
        }
        var position = 0
        for offset in offsets.keys.sorted() {
            guard offset == position, let next = offsets[offset] else { throw bad }
            position = next
        }
        guard cursor == end, position == boundary else { throw bad }
        members = result
    }

    private static func inflate(_ bytes: Data, size: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw AppleFailure.invalid
        }
        defer { inflateEnd(&stream) }
        var output = Data(count: size + 1)
        let state = output.withUnsafeMutableBytes { destination in
            bytes.withUnsafeBytes { source in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        guard state == Z_STREAM_END, stream.total_out == size, stream.total_in == bytes.count else {
            throw AppleFailure.invalid
        }
        output.removeLast()
        return output
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
    }

    /// A validated image sequence or table set is published in one exclusive
    /// write, so a failure cannot leave an ambiguous subset in the destination.
    package static func store(_ entries: [(String, Data)]) throws -> Data {
        guard (1...512).contains(entries.count) else { throw AppleFailure.tooLarge }
        var result = Data(), catalog = Data()
        func word(_ value: Int) -> Data { withUnsafeBytes(of: UInt16(value).littleEndian) { Data($0) } }
        func long(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
        for (name, data) in entries {
            guard name.utf8.count <= 1024, result.count + data.count <= 128 << 20 else { throw AppleFailure.tooLarge }
            let key = Data(name.utf8)
            var fields = word(20) + word(0x800) + word(0) + word(0) + word(33)
            fields += long(Int(checksum(data))) + long(data.count) + long(data.count)
            fields += word(key.count) + word(0)
            catalog += long(0x02014b50) + word(20) + fields + Data(count: 10) + long(result.count) + key
            result += long(0x04034b50) + fields + key
            result += data
        }
        let offset = result.count
        result += catalog
        result += long(0x06054b50) + long(0) + word(entries.count) + word(entries.count)
        result += long(catalog.count) + long(offset) + word(0)
        return result
    }
}
