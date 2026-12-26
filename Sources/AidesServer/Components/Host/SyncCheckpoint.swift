import AidesCore
import Foundation

enum SyncMode: String, Codable, Sendable {
    case snapshot, delta
}

struct ServiceSyncCursor: Equatable, Sendable {
    let baseline: String?
    let next: String?
}

enum SyncChange: Sendable {
    case upsert(String, CJ)
    case delete(String)
    /// Monotonic provider revision per ID. Nil is a tombstone. Opaque
    /// cursors and ETags are never ordered as numbers or strings.
    case versioned(String, CJ?, revision: Int)
}

enum ServiceSyncPage: Sendable {
    case page([SyncChange], next: String?, baseline: String?)
    case unchanged
    case expired
}

enum SyncFailure: Error, Equatable {
    case rateLimited(seconds: Int)
}

struct SyncSnapshot: Sendable {
    let result: CJ
    let lastRefresh: Int
    let stale: Bool
}

/// The committed projection and cursor always describe the same round.
/// The working set is private until the entire gateway invocation succeeds.
struct SyncCheckpoint: Codable, Sendable {
    struct RecordSet: Codable, Sendable {
        var rows: [String:CJ] = [:]
        var token: String?
        // Optional for pre-upgrade snapshots and cursor-only providers.
        // Deleted rows keep just the version until the next full scan.
        var revisions: [String:Int]?

        mutating func apply(_ change: SyncChange) throws {
            let id: String, value: CJ?, revision: Int?
            switch change {
            case let .upsert(key, row): (id, value, revision) = (key, row, nil)
            case let .delete(key): (id, value, revision) = (key, nil, nil)
            case let .versioned(key, row, version): (id, value, revision) = (key, row, version)
            }
            guard SyncCheckpoint.validID(id), revision.map({ $0 >= 0 }) != false else {
                throw ComponentAdapterError.invalid
            }
            // Canonically equivalent Swift strings can be different provider IDs.
            if let index = rows.index(forKey: id), !rows[index].key.utf8.elementsEqual(id.utf8) {
                throw ComponentAdapterError.conflict
            }
            if let index = revisions?.index(forKey: id), let previous = revisions?[index] {
                guard previous.key.utf8.elementsEqual(id.utf8), let revision else {
                    throw ComponentAdapterError.conflict
                }
                if revision < previous.value { return }
                if revision == previous.value {
                    guard rows[id] == value else { throw ComponentAdapterError.conflict }
                    return
                }
            } else if revision != nil, rows[id] != nil {
                // Changing revision semantics requires a new queryVersion.
                throw ComponentAdapterError.conflict
            }
            if let revision {
                if revisions == nil { revisions = [:] }
                revisions?[id] = revision
            }
            rows[id] = value
            guard rows.count <= 2048 else { throw ComponentAdapterError.limit }
        }
    }
    struct Round: Codable, Sendable {
        var data: RecordSet
        var seen = Set<String>()
        var next: String?
        var pages = 0
        var rebuilding = false
        var complete = false
    }

    let lock: String
    let queryVersion: String
    let mode: SyncMode
    let selector: String?
    var committed: RecordSet?
    var draft: Round?

    var cursor: ServiceSyncCursor {
        ServiceSyncCursor(baseline: draft?.rebuilding == true ? nil : committed?.token, next: draft?.next)
    }

    mutating func accept(_ page: ServiceSyncPage, profile: String? = nil) throws {
        try Task.checkCancellation()
        let dav = profile == "caldav" || profile == "carddav" || profile == "nextcloud"
        var round = draft ?? Round(data: mode == .delta ? committed ?? RecordSet() : RecordSet())
        guard !round.complete, round.pages < 32 else { throw ComponentAdapterError.limit }
        switch page {
        case .expired:
            guard !round.rebuilding, cursor.baseline != nil || cursor.next != nil else {
                throw ComponentAdapterError.conflict
            }
            round = Round(data: RecordSet(), pages: round.pages, rebuilding: true)
        case .unchanged:
            guard round.next == nil, cursor.baseline != nil, let committed else {
                throw ComponentAdapterError.conflict
            }
            round.data = committed
            round.complete = true
        case let .page(changes, next, baseline):
            guard changes.count <= 2048 else { throw ComponentAdapterError.limit }
            if let next {
                guard baseline == nil, Self.validToken(next, dav: dav),
                      !dav || !Self.sameSelector(cursor.baseline, next),
                      round.seen.insert(LocalImport.digest(Data(next.utf8))).inserted else {
                    throw ComponentAdapterError.conflict
                }
                guard round.pages < 31 else { throw ComponentAdapterError.limit }
            } else {
                guard (mode == .snapshot || baseline != nil), baseline.map({ Self.validToken($0, dav: dav) }) != false else {
                    throw ComponentAdapterError.invalid
                }
                // DAV uses the same token namespace between pages and
                // between rounds. A final page may confirm the last token
                // without changes, but must never rewind to a prior page.
                if dav, mode == .delta, let baseline {
                    let repeated = Self.sameSelector(cursor.baseline, baseline) ||
                        round.seen.contains(LocalImport.digest(Data(baseline.utf8)))
                    if repeated, !changes.isEmpty || !Self.sameSelector(cursor.next ?? cursor.baseline, baseline) {
                        throw ComponentAdapterError.conflict
                    }
                }
                round.data.token = baseline
                round.complete = true
            }
            round.next = next
            for change in changes { try round.data.apply(change) }
            // A small, frequently edited library can accumulate more deleted
            // IDs than live records. Compact only via a complete fresh scan,
            // never by dropping individual fences from an active delta.
            if (round.data.revisions?.count ?? 0) > 4096 {
                guard mode == .delta, cursor.baseline != nil, !round.rebuilding, round.pages < 31 else {
                    throw ComponentAdapterError.limit
                }
                round = Round(data: RecordSet(), pages: round.pages, rebuilding: true)
            }
        }
        try Task.checkCancellation()
        round.pages += 1
        draft = round
    }

    mutating func publish() throws {
        guard let draft, draft.complete else { throw ComponentAdapterError.invalid }
        committed = draft.data
        self.draft = nil
    }

    /// Use the same byte-exact input binding as AutomationRule. Swift string
    /// equality alone collapses distinct provider IDs and opaque filters.
    static func sameInput(_ lhs: CJ, _ rhs: CJ) throws -> Bool {
        guard lhs == rhs else { return false }
        return try TaskBasis.fingerprint(lhs) == TaskBasis.fingerprint(rhs)
    }

    /// A reader pins its query and selector as well as rows and cursor.
    /// Concurrent pagination can replace the private draft independently.
    func publicationDigest() throws -> String {
        guard committed != nil else { throw ComponentAdapterError.denied }
        var published = self
        published.draft = nil
        return try TaskBasis.fingerprint(published)
    }

    static func sameSelector(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func validID(_ id: String) -> Bool {
        (1...512).contains(id.utf8.count) && !id.contains(where: { $0.isNewline || $0 == "\0" })
    }

    private static func validToken(_ token: String, dav: Bool) -> Bool {
        guard (1...4096).contains(token.utf8.count),
              !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        guard token.contains("://") else { return true }
        // DAV providers issue URI-valued sync tokens. Keep the original
        // bytes visible to checkProjection. Only used as XML character data.
        guard dav, let parts = URLComponents(string: token, encodingInvalidCharacters: false),
              ["http", "https"].contains(parts.scheme?.lowercased()), parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return false }
        return true
    }
}

/// Check and store the same bounded bytes. An existing checkpoint can also
/// be retained verbatim for rollback without accepting arbitrary frame data.
struct EncodedSyncCheckpoint: Sendable {
    let bytes: Data

    init(_ checkpoint: SyncCheckpoint) throws {
        bytes = try JSONEncoder().encode(checkpoint)
        guard bytes.count <= 512 << 10 else { throw ComponentAdapterError.limit }
    }

    init?(storedIn workspace: ComponentWorkspace, for id: UUID) {
        guard let stored = workspace.sync?[id], stored.count <= 512 << 10 else { return nil }
        bytes = stored
    }
}

extension ComponentWorkspace {
    func checkpoint(_ id: UUID) throws -> SyncCheckpoint? {
        guard let data = sync?[id] else { return nil }
        return try JSONDecoder().decode(SyncCheckpoint.self, from: data)
    }

    mutating func saveCheckpoint(_ checkpoint: SyncCheckpoint, for id: UUID) throws {
        try saveCheckpoint(EncodedSyncCheckpoint(checkpoint), for: id)
    }

    mutating func saveCheckpoint(_ encoded: EncodedSyncCheckpoint, for id: UUID) throws {
        let bytes = encoded.bytes
        guard (sync ?? [:]).reduce(bytes.count, { $0 + ($1.key == id ? 0 : $1.value.count) }) <= 8 << 20 else {
            throw ComponentAdapterError.limit
        }
        if sync == nil { sync = [:] }
        sync?[id] = bytes
    }
}
