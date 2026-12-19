import Foundation

/// JSONDecoder can resolve repeated members before a Decodable value sees them.
/// Check decoded keys first, including escape aliases and Unicode normalization.
/// The decoder remains responsible for parsing values and validating the grammar.
package enum ComponentJSONDocument {
    package static func decode(_ data: Data, path: String, maxDepth: Int = 36, unsignedIntegersOnly: Bool = false) throws -> ComponentJSON {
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
                }
            case 45, 46, 43, 69, 101:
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
