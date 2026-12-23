import AidesCore
import Foundation
import Synchronization

/// Keep the validated descriptors out of unrelated chat writes. This is the
/// same transaction as the snapshot. All mutations (including nested changes)
/// invalidate the cache, while normal Codable exports remain self contained.
@propertyWrapper
struct InstalledCatalog: Sendable, Codable {
    typealias Value = [String:InstalledComponent]
    struct Split: Sendable {
        let bytes: Data
        let digest: String
    }
    private final class Cache: Sendable {
        enum Storage: Sendable {
            case unmeasured, inline, external(Split)
        }
        let row = Mutex(Storage.unmeasured)
    }
    private var cache = Cache()
    var wrappedValue: Value? { didSet { cache = Cache() } }
    init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try Value(from: decoder) }
    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }

    // A single rich component can outweigh many tiny connectors. Use the
    // same decision for legacy inline migration and subsequent snapshots.
    var large: Bool { (try? split()) != nil }
    var projectedValue: InstalledCatalog { self }
    // Call only immediately after assigning a decoded and verified private
    // row. Assignment creates a fresh cache and detaches older snapshots.
    func rememberVerifiedRow(_ bytes: Data, digest: String) {
        cache.row.withLock { $0 = .external(Split(bytes: bytes, digest: digest)) }
    }
    func split() throws -> Split? {
        guard let wrappedValue, !wrappedValue.isEmpty else { return nil }
        return try cache.row.withLock { row in
            switch row {
            case .inline: return nil
            case .external(let value): return value
            case .unmeasured: break
            }
            let encoder = AppJSON.encoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(wrappedValue)
            guard wrappedValue.count >= 24 || data.count >= 64 * 1024 else {
                row = .inline
                return nil
            }
            let value = Split(bytes: data, digest: LocalImport.digest(data))
            row = .external(value)
            return value
        }
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: InstalledCatalog.Type, forKey key: Key) throws -> InstalledCatalog {
        InstalledCatalog(wrappedValue: try decodeIfPresent(InstalledCatalog.Value.self, forKey: key))
    }
}

extension KeyedEncodingContainer {
    mutating func encode(_ value: InstalledCatalog, forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue, forKey: key)
    }
}
