import AidesCore
import Foundation

/// The v1 distribution profile is a strict subset of ZIP. Validate both
/// directories, their offsets and the CRC before writing a single byte.
enum ComponentArchive {
    static func unpack(_ input: Data) throws -> LocalImport {
        let bad = StorageError("zip: invalid component archive")
        guard (22...5_242_880).contains(input.count) else { throw bad }
        let bytes = Array(input)
        func word(_ i: Int) -> Int { Int(bytes[i]) | (Int(bytes[i+1]) << 8) }
        func long(_ i: Int) -> Int { word(i) | (word(i+2) << 16) }
        let end = bytes.count - 22
        let count = word(end+10)
        var cursor = long(end+16)
        guard long(end) == 0x06054b50, long(end+4) == 0, word(end+8) == count,
              (1...128).contains(count), word(end+20) == 0, cursor + long(end+12) == end else { throw bad }
        let start = cursor
        var local = 0, total = 0
        var files = [String:Data]()
        var names = Set<String>()
        var previous = ""
        for _ in 0..<count {
            guard cursor+46 <= end, local+30 <= start, long(cursor) == 0x02014b50,
                  long(local) == 0x04034b50, long(cursor+42) == local,
                  word(cursor+4) == 0x0314, word(cursor+6) == 20, word(cursor+38) == 0,
                  word(cursor+12) == 0, word(cursor+14) == 33, word(cursor+8) == 0x800, word(cursor+10) == 0,
                  word(cursor+30) == 0, long(cursor+32) == 0, word(cursor+40) == 0o100644,
                  bytes[(cursor+6)..<(cursor+32)].elementsEqual(bytes[(local+4)..<(local+30)]) else { throw bad }
            let n = word(local+26), size = long(local+18)
            total += size
            let offset = local+30+n
            guard size == long(local+22), size <= 524_288, total <= 4_194_304,
                  offset+size <= start, cursor+46+n <= end, n <= 240,
                  bytes[(local+30)..<offset].elementsEqual(bytes[(cursor+46)..<(cursor+46+n)]),
                  let name = String(bytes: bytes[(local+30)..<offset], encoding: .ascii),
                  name > previous, valid(name), names.insert(name.lowercased()).inserted else { throw bad }
            let data = Data(bytes[offset..<(offset+size)])
            var crc = UInt32.max
            for byte in data { crc = (crc >> 8) ^ table[Int((crc ^ UInt32(byte)) & 255)] }
            guard Int(~crc) == long(local+14) else { throw bad }
            files[name] = data
            previous = name
            cursor += 46+n
            local = offset+size
        }
        guard cursor == end, local == start else { throw bad }
        return LocalImport(source: LocalImport.digest(input), files: files)
    }

    static func valid(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.utf8.count <= 240 && parts.count <= 7 && parts.allSatisfy {
            !$0.hasSuffix(".") && $0.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil
        }
    }

    private static let table = (0...255).map { index -> UInt32 in
        var n = UInt32(index)
        for _ in 0..<8 { n = (n >> 1) ^ (n & 1 == 1 ? 0xedb88320 : 0) }
        return n
    }
}
