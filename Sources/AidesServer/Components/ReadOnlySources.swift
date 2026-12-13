import AidesCore
import Foundation

/// Handles are opaque and assigned by the caller. The readers only use
/// authorized package entries and immutable document identities.
struct BoundSkill: Sendable {
    let binding: ComponentBinding
    let package: InstalledComponent
    let entry: ComponentEntry
    let handle: String
}

struct BoundDocument: Sendable {
    let binding: ComponentBinding
    let document: LibraryDocument
    let handle: String
}

/// The only document operations available to a turn. No model-provided path is accepted.
protocol DocumentReading: Sendable {
    func passages(_ doc: LibraryDocument) throws -> [Passage]
    func verified(_ doc: LibraryDocument) throws -> Data
    func indexURL(_ doc: LibraryDocument) -> URL
}

extension ComponentRegistry: DocumentReading {}

extension BoundDocument {
    var supportsRecords: Bool { document.name.lowercased().hasSuffix(".csv") }

    func query(_ filter: RecordFilter, using reader: any DocumentReading) throws -> Passage {
        guard supportsRecords else { throw StorageError("This source does not support record queries.") }
        let record = String(decoding: try reader.verified(document), as: UTF8.self)
        let value = try filter.apply(to: record)
        guard value.utf8.count <= 8192 else { throw StorageError("Narrow the table query.") }
        // A trace identifies the calculation without storing raw queries or result text.
        let key = try filter.location(in: record)
        return Passage(location: .init(document.id, version: document.version, position: key),
                       name: document.name, text: value)
    }
}

private extension RecordFilter {
    // After validation, store only the column and the first matching row in
    // this immutable version. The raw query is absent from the public trace.
    func location(in record: String) throws -> String {
        let rows = record.split(whereSeparator: \.isNewline)
        guard let column = rows.first?.split(separator: ",", omittingEmptySubsequences: false)
            .firstIndex(of: Substring(field)) else { throw StorageError("Invalid record column.") }
        let match: String
        if let equals {
            let row = rows.indices.dropFirst().first { index in
                rows[index].split(separator: ",", omittingEmptySubsequences: false)[column] == equals
            }
            match = row.map(String.init) ?? "none"
        } else { match = "all" }
        return "records:\(operation.rawValue):\(column):\(match)"
    }
}

extension BoundDocument {
    func evidence(at location: SourceLocation, using reader: any DocumentReading) throws -> String {
        let invalid = StorageError("The requested evidence is no longer available.")
        guard document.id == location.id, document.version == location.version else { throw invalid }
        if !location.position.hasPrefix("records:") {
            guard let hit = try reader.passages(document).first(where: { $0.location == location }) else { throw invalid }
            return hit.text
        }
        let keys = location.position.split(separator: ":")
        guard supportsRecords, keys.count == 4, let operation = RecordFilter.Operation(rawValue: String(keys[1])),
              let column = Int(keys[2]) else { throw invalid }
        let record = String(decoding: try reader.verified(document), as: UTF8.self)
        let rows = record.split(whereSeparator: \.isNewline)
        guard let header = rows.first?.split(separator: ",", omittingEmptySubsequences: false),
              header.indices.contains(column) else { throw invalid }
        let equals: String?
        switch keys[3] {
        case "all": equals = nil
        case "none": return operation == .count ? "0" : operation == .sum ? "0.0" : ""
        default:
            guard let row = Int(keys[3]), row > 0, rows.indices.contains(row) else { throw invalid }
            let fields = rows[row].split(separator: ",", omittingEmptySubsequences: false)
            guard fields.indices.contains(column) else { throw invalid }
            equals = String(fields[column])
        }
        return try RecordFilter(operation: operation, field: String(header[column]), equals: equals).apply(to: record)
    }
}

/// Cache parsing and page slicing only. Each reuse requires current metadata and matching original bytes.
struct DocumentSource: Sendable {
    let reader: any DocumentReading
    private var cache = [UUID: [Passage]]()
    private var consulted = Set<UUID>()

    init(reader: any DocumentReading) { self.reader = reader }

    mutating func parts(_ resource: BoundDocument, required: Bool) throws -> [Passage]? {
        let doc = resource.document
        try Task.checkCancellation()
        if let cached = cache[doc.id] {
            _ = try reader.verified(doc)
            return cached
        }
        do {
            let parts = try reader.passages(doc)
            consulted.insert(doc.id)
            cache[doc.id] = parts
            return parts
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Only a broken, optional first read can be isolated. Access checks happen outside this catch.
            guard !required, !consulted.contains(doc.id) else {
                throw StorageError("The selected document is unreadable or changed. Import it again.")
            }
            return nil
        }
    }

    mutating func search(_ query: String, in resource: BoundDocument, limit: Int = 8) throws -> LibrarySearch? {
        guard let corpus = try parts(resource, required: false) else { return nil }
        return LibrarySearch(query, in: corpus, limit: limit, index: reader.indexURL(resource.document))
    }

    mutating func records(_ filter: RecordFilter, in resource: BoundDocument) throws -> Passage {
        let hit = try resource.query(filter, using: reader)
        consulted.insert(resource.document.id)
        return hit
    }
}

extension BoundSkill {
    private var supplements: [(name: String, path: String)] {
        let prefix = "skills/" + entry.id + "/references/"
        return Array(package.hashes.keys.sorted().compactMap { path -> (String, String)? in
            guard path.hasPrefix(prefix), path.hasSuffix(".md"), !path.contains("\\") else { return nil }
            let name = String(path.dropFirst(prefix.count))
            guard name.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { return nil }
            return (name, path)
        }.prefix(6))
    }

    var supplementNames: [String] { supplements.map(\.name) }

    /// A cloud selection grants access to the main entry only.
    func read(using registry: ComponentRegistry, supplement: String? = nil, local: Bool) throws -> String {
        let path: String
        if let supplement {
            guard local, let file = supplements.first(where: { $0.name == supplement }) else {
                throw StorageError("The selected supplement is unavailable.")
            }
            path = file.path
        } else {
            path = entry.entry
        }
        try Task.checkCancellation()
        _ = try registry.read(package, path: "component.json")
        let data = try registry.read(package, path: path)
        guard data.count <= (supplement == nil ? 32_768 : 16_384) else {
            throw StorageError("Skill exceeds the reading limit.")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
