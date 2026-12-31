import Foundation

/// JSONDecoder can resolve repeated members before a Decodable value sees them.
/// Check decoded keys first, including escape aliases and Unicode normalization.
/// The decoder remains responsible for parsing values and validating the grammar.
package enum ComponentJSONDocument {
    package static func decode(_ data: Data, path: String, maxDepth: Int = 36,
                               unsignedIntegersOnly: Bool = false, unsignedNumberKeys: Set<String> = []) throws -> ComponentJSON {
        let bytes = Array(data)
        let invalid = StorageError("json: " + path)
        var scopes = [Set<String>]()
        var i = 0
        let decoder = JSONDecoder()

        func next(_ position: Int) -> Int {
            var cursor = position
            while cursor < bytes.count {
                switch bytes[cursor] {
                case 9, 10, 13, 32: cursor += 1
                default: return cursor
                }
            }
            return cursor
        }
        while i < bytes.count {
            switch bytes[i] {
            case 123, 91:
                guard scopes.count < maxDepth else { throw StorageError("size: " + path) }
                scopes.append([])
            case 125, 93:
                guard scopes.popLast() != nil else { throw invalid }
            case 44:
                let after = next(i+1)
                guard after < bytes.count, bytes[after] != 125, bytes[after] != 93 else { throw invalid }
            case 34:
                let start = i
                i += 1
                while i < bytes.count && bytes[i] != 34 {
                    i += bytes[i] == 92 ? 2 : 1
                }
                guard i < bytes.count else { throw invalid }
                let after = next(i+1)
                if after < bytes.count, bytes[after] == 58 {
                    guard !scopes.isEmpty, let key = try? decoder.decode(String.self, from: Data(bytes[start...i])) else {
                        throw invalid
                    }
                    guard scopes[scopes.count-1].insert(key).inserted else {
                        throw StorageError("duplicate: " + path)
                    }
                    // Check numeric tokens before the Double conversion rounds
                    // fractional values to integers. Other types are validated
                    // by the caller, including optional nulls in nested rows.
                    if unsignedNumberKeys.contains(key) {
                        let value = next(after + 1)
                        guard value < bytes.count, bytes[value] != 45 else { throw invalid }
                        if (48...57).contains(bytes[value]) {
                            var end = value + 1
                            while end < bytes.count && (48...57).contains(bytes[end]) { end += 1 }
                            end = next(end)
                            guard end < bytes.count, bytes[end] == 44 || bytes[end] == 125 else { throw invalid }
                        }
                    }
                }
            case 116 where bytes[i...].starts(with: "true".utf8):
                i += 3
            case 102 where bytes[i...].starts(with: "false".utf8):
                i += 4
            case 45, 46, 43, 69, 101:
                // Skip boolean literals above so their final e is not mistaken
                // for an exponent. JSONDecoder still validates the grammar.
                // Signed catalogs only contain nonnegative decimal integers.
                // JSONDecoder would also accept exponents and rounded fractions.
                if unsignedIntegersOnly { throw invalid }
            case 0: throw invalid // No auto-detection of UTF-16/32 inside a UTF-8 package.
            default: break
            }
            i += 1
        }
        guard scopes.isEmpty, let value = try? decoder.decode(ComponentJSON.self, from: data) else { throw invalid }
        guard value.objectValue != nil else { throw StorageError("object: " + path) }
        return value
    }
}
