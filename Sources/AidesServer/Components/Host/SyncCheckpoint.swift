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

    mutating func accept(_ page: ServiceSyncPage) throws {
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
                guard baseline == nil, Self.validToken(next),
                      round.seen.insert(LocalImport.digest(Data(next.utf8))).inserted else {
                    throw ComponentAdapterError.conflict
                }
                guard round.pages < 31 else { throw ComponentAdapterError.limit }
            } else {
                guard (mode == .snapshot || baseline != nil), baseline.map(Self.validToken) != false else {
                    throw ComponentAdapterError.invalid
                }
                round.data.token = baseline
                round.complete = true
            }
            round.next = next
            for change in changes {
                let id: String, value: CJ?
                switch change {
                case let .upsert(key, row): id = key; value = row
                case let .delete(key): id = key; value = nil
                }
                guard (1...512).contains(id.utf8.count), !id.contains(where: { $0.isNewline || $0 == "\0" }) else {
                    throw ComponentAdapterError.invalid
                }
                // Swift keys compare canonically equivalent Unicode strings as equal.
                // Never silently conflate two byte-distinct remote identifiers.
                if let index = round.data.rows.index(forKey: id),
                   !round.data.rows[index].key.utf8.elementsEqual(id.utf8) { throw ComponentAdapterError.conflict }
                round.data.rows[id] = value
                guard round.data.rows.count <= 2048 else { throw ComponentAdapterError.limit }
            }
        }
        round.pages += 1
        draft = round
    }

    mutating func publish() throws {
        guard let draft, draft.complete else { throw ComponentAdapterError.invalid }
        committed = draft.data
        self.draft = nil
    }

    private static func validToken(_ token: String) -> Bool {
        (1...4096).contains(token.utf8.count) && !token.contains("://") &&
            !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

extension ComponentWorkspace {
    func checkpoint(_ id: UUID) throws -> SyncCheckpoint? {
        guard let data = sync?[id] else { return nil }
        return try JSONDecoder().decode(SyncCheckpoint.self, from: data)
    }

    mutating func saveCheckpoint(_ checkpoint: SyncCheckpoint, for id: UUID) throws {
        let bytes = try JSONEncoder().encode(checkpoint)
        guard bytes.count <= 512 << 10,
              (sync ?? [:]).reduce(bytes.count, { $0 + ($1.key == id ? 0 : $1.value.count) }) <= 8 << 20 else {
            throw ComponentAdapterError.limit
        }
        if sync == nil { sync = [:] }
        sync?[id] = bytes
    }
}
