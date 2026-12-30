import Foundation

/// A value-semantic table for large private histories. Snapshots share
/// immutable entries. Even a nested write replaces its entry, so there
/// is no dirty list to reset on commit, restore or rollback.
struct ContextTable<Row: Encodable & Sendable>: Sendable, Encodable, Sequence, ExpressibleByDictionaryLiteral {
    private final class Entry: Sendable, Equatable {
        static func == (lhs: Entry, rhs: Entry) -> Bool { lhs === rhs }
        let row: Row
        init(_ row: Row) { self.row = row }
    }

    typealias Element = (key: UUID, value: Row)
    private var entries = [UUID: Entry]()

    init(dictionaryLiteral elements: (UUID, Row)...) {
        for (key, value) in elements { self[key] = value }
    }

    subscript(_ key: UUID) -> Row? {
        get { entries[key]?.row }
        set { entries[key] = newValue.map(Entry.init) }
    }

    var keys: some Collection<UUID> { entries.keys }
    var values: some Collection<Row> { entries.values.lazy.map(\.row) }
    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    var first: Element? { entries.first.map { ($0.key, $0.value.row) } }

    func makeIterator() -> some IteratorProtocol<Element> {
        entries.lazy.map { (key: $0.key, value: $0.value.row) }.makeIterator()
    }

    func filter(_ predicate: (Element) throws -> Bool) rethrows -> Self {
        var result: Self = [:]
        result.entries = try entries.filter { try predicate(($0.key, $0.value.row)) }
        return result
    }

    @discardableResult
    mutating func removeValue(forKey id: UUID) -> Row? { entries.removeValue(forKey: id)?.row }
    mutating func removeAll() { entries.removeAll() }

    func encode(to encoder: Encoder) throws {
        try entries.mapValues(\.row).encode(to: encoder)
    }

    // A nested update installs a new immutable Entry, even if the
    // serialized value or the enclosing workspace revision is unchanged.
    func sharesRows(with other: Self) -> Bool { entries == other.entries }

    func changed(from other: Self?) -> [UUID: Row] {
        var result = [UUID: Row]()
        for (id, entry) in entries where entry !== other?.entries[id] { result[id] = entry.row }
        return result
    }
}
