import AidesCore
import Foundation
import Synchronization

/// Large record sets live in context_v1 in the snapshot transaction. Old builds
/// reject the unknown row type, rather than treating the dataset as empty.
/// Ordinary Codable round-trips and exported datasets still include all records.
@propertyWrapper
struct DatasetRecords: Sendable, Codable {
    struct Row: Codable {
        let id: UUID
        let revision: Int
        let records: [String:[CJ]]
    }
    private final class Cache: Sendable {
        let bytes = Mutex<(UUID,Int,Data)?>(nil)
    }
    private var cache = Cache()
    var wrappedValue: [String:[CJ]] { didSet { cache = Cache() } }
    init(wrappedValue:[String:[CJ]]) { self.wrappedValue = wrappedValue }
    init(from decoder:Decoder) throws { wrappedValue = try [String:[CJ]](from:decoder) }
    func encode(to encoder:Encoder) throws { try wrappedValue.encode(to:encoder) }

    func row(id:UUID,revision:Int) throws -> Data? {
        guard wrappedValue.values.reduce(0, { $0 + $1.count }) > 4000 else { return nil }
        return try cache.bytes.withLock { cached in
            if let cached, cached.0 == id, cached.1 == revision { return cached.2 }
            let encoder = AppJSON.encoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(Row(id:id,revision:revision,records:wrappedValue))
            cached = (id,revision,data)
            return data
        }
    }
}
