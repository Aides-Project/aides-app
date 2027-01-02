import Darwin
import Foundation
import SQLite3

public enum AppJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let format = ISO8601DateFormatter()
            if let date = format.date(from: value) { return date }
            format.formatOptions.insert(.withFractionalSeconds)
            guard let date = format.date(from: value) else {
                throw StorageError("Invalid ISO 8601 date")
            }
            return date
        }
        return decoder
    }
}

/// Opt-in test instrumentation. Counts logical JSON payload bytes submitted to
/// SQLite, excluding keys, indexes, pages and journal overhead.
struct StoreWriteTraffic: Sendable, Equatable {
    var commits = 0
    var auxiliaryBytes = 0
    var snapshotBytes = 0
    var previousPrivateBytesEncoded = 0
    var nextPrivateBytesEncoded = 0
    var privateBytesWritten = 0
    var privateRowsChanged = 0
}

/// Complete derived workspace indexes on the value that will be persisted.
/// Called after the mutation closure, before publishing either memory or disk.
package protocol WorkspaceCommit {
    mutating func prepareWorkspaceCommit()
}

public actor StateStore<State: Codable & Sendable> {
    public typealias Validate = @Sendable (inout State) throws -> Void

    private let url: URL
    private var state: State
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    // Local event sources belong to the store, not an open request. Their
    // retention checks see committed state only and must not perform I/O.
    private var retainedObservations: [UUID: @Sendable (State) -> Bool] = [:]
    private(set) var measuredWrites: StoreWriteTraffic?

    func beginMeasuringWrites() { measuredWrites = StoreWriteTraffic() }

    private static func prepare(_ state: inout State) throws {
        guard var workspace = state as? any WorkspaceCommit else { return }
        workspace.prepareWorkspaceCommit()
        guard let updated = workspace as? State else { throw StorageError("Invalid workspace commit.") }
        state = updated
    }

    public init(directory: URL, defaultState: @autoclosure () -> State) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let url = directory.appending(path: "aides.sqlite3")
        self.url = url
        state = try Self.withDatabase(at: url) { database in
            try Self.execute("PRAGMA journal_mode=WAL", on: database)
            try Self.execute("PRAGMA synchronous=FULL", on: database)
            try Self.execute(
                "CREATE TABLE IF NOT EXISTS state (id INTEGER PRIMARY KEY CHECK (id = 1), payload BLOB NOT NULL)",
                on: database
            )
            return try Self.transaction(database) {
                try Self.execute("CREATE TABLE IF NOT EXISTS context_v1 (key TEXT PRIMARY KEY, payload BLOB NOT NULL)", on: database)
                if let payload = try Self.readPayload(on: database) {
                    let (existing, migrated) = try Self.restore(payload, on: database)
                    let tx = StoreTransaction(database, upgradingWorkspace: migrated)
                    defer { tx.close() }
                    if migrated {
                        // Rotate the one snapshot atomically. A previous upgrade's
                        // backup cannot recover this migration, and extra copies
                        // would escape account-retirement cleanup.
                        try Self.execute("CREATE TABLE IF NOT EXISTS migration_backup AS SELECT * FROM state WHERE 0", on: database)
                        try Self.execute("DELETE FROM migration_backup", on: database)
                        try Self.execute("INSERT INTO migration_backup (id, payload) SELECT id, payload FROM state", on: database)
                        _ = try Self.save(existing, on: database)
                        var ignored: StoreWriteTraffic?
                        try Self.writeRows(existing, previous: nil, on: database, traffic: &ignored)
                    }
                    try (existing as? any WorkspaceLedger)?.persist(after: nil, in: tx)
                    return existing
                }
                let tx = StoreTransaction(database)
                defer { tx.close() }
                var initial = defaultState()
                try Self.prepare(&initial)
                _ = try Self.save(initial, on: database)
                var ignored: StoreWriteTraffic?
                try Self.writeRows(initial, previous: nil, on: database, traffic: &ignored)
                try (initial as? any WorkspaceLedger)?.persist(after: nil, in: tx)
                return initial
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func snapshot() -> State { state }

    package var storageDirectory: URL { url.deletingLastPathComponent() }

    /// Inspects an existing database without creating or migrating the workspace.
    public static func readExisting(directory: URL) throws -> State? {
        // SQLite's no-follow flag rejects symbolic links in all path components.
        // Use the system's physical directory path and leave the database filename unresolved.
        guard let resolved = realpath(directory.path, nil) else {
            if errno == ENOENT { return nil }
            throw StorageError("Could not resolve the local workspace directory")
        }
        defer { free(resolved) }
        let physical = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let url = physical.appending(path: "aides.sqlite3")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try withDatabase(at: url, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW) { database in
            guard let payload = try readPayload(on: database) else { return nil }
            return try restore(payload, on: database, readOnly: true).state
        }
    }

    @discardableResult
    public func update<Result: Sendable>(_ change: @Sendable (inout State) throws -> Result) throws -> Result {
        try checkedUpdate(check: { _, _ in }, change)
    }

    package func checkedUpdate<Result: Sendable>(
        check: @Sendable (State, StoreTransaction) throws -> Void,
        _ change: @Sendable (inout State) throws -> Result
    ) throws -> Result {
        var updated = state
        let result = try change(&updated)
        try Self.prepare(&updated)
        var traffic = measuredWrites
        try Self.withDatabase(at: url) { database in
            try Self.execute("PRAGMA synchronous=FULL", on: database)
            try Self.transaction(database) {
                let tx = StoreTransaction(database)
                defer { tx.close() }
                try check(state, tx)
                let bytes = try Self.save(updated, on: database)
                traffic?.snapshotBytes += bytes
                try Self.writeRows(updated, previous: state, on: database, traffic: &traffic)
                try (updated as? any WorkspaceLedger)?.persist(after: state as? any WorkspaceLedger, in: tx)
                traffic?.auxiliaryBytes += tx.writtenBytes
            }
        }
        traffic?.commits += 1
        measuredWrites = traffic
        state = updated
        notifyObservers()
        return result
    }

    package func inspect<Result: Sendable>(
        _ body: @Sendable (State, StoreTransaction) throws -> Result
    ) throws -> Result {
        try Self.withDatabase(at: url, flags: SQLITE_OPEN_READONLY) { db in
            try Self.execute("BEGIN", on: db)
            let tx = StoreTransaction(db)
            defer { tx.close() }
            let value = try body(state, tx)
            try Self.execute("COMMIT", on: db)
            return value
        }
    }

    /// A side-table commit cannot mutate the cached workspace or encode its rows.
    package func auxiliary<Result: Sendable>(
        _ body: @Sendable (State, StoreTransaction) throws -> Result
    ) throws -> Result {
        var bytes = 0
        let result = try Self.withDatabase(at: url) { db in
            try Self.execute("PRAGMA synchronous=FULL", on: db)
            return try Self.transaction(db) {
                let tx = StoreTransaction(db)
                defer { tx.close() }
                let value = try body(state, tx)
                bytes = tx.writtenBytes
                return value
            }
        }
        measuredWrites?.commits += 1
        measuredWrites?.auxiliaryBytes += bytes
        if bytes > 0 { notifyObservers() }
        return result
    }

    /// Register before reading the durable cursor. Wakeups may coalesce.
    package func observingWrites<Result: Sendable>(
        _ body: @Sendable (AsyncStream<Void>) async throws -> Result
    ) async rethrows -> Result {
        let key = UUID()
        let (stream, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[key] = sink
        defer {
            observers[key] = nil
            sink.finish()
        }
        return try await body(stream)
    }

    var observerCount: Int { observers.count }

    /// Replace a subscription only if the authority that opened it still
    /// exists. This neither mutates the workspace nor creates a write event.
    package func retainObservation(_ key: UUID, while valid: @escaping @Sendable (State) -> Bool) -> Bool {
        guard valid(state) else { return false }
        retainedObservations[key] = valid
        return true
    }

    private func notifyObservers() {
        for (key, valid) in retainedObservations where !valid(state) {
            retainedObservations[key] = nil
        }
        for sink in observers.values { sink.yield(()) }
    }

    private static func save(_ state: State, on database: OpaquePointer) throws -> Int {
        let payload = try (state as? any WorkspaceRows)?.workspaceSnapshot() ?? AppJSON.encoder().encode(state)
        try statement(
            "INSERT INTO state VALUES (1, ?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload", on: database
        ) { query in
            try payload.withUnsafeBytes { buffer in
                guard sqlite3_bind_blob(query, 1, buffer.baseAddress, Int32(buffer.count), nil) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE else { throw failure(database) }
                sqlite3_reset(query)
                sqlite3_clear_bindings(query)
            }
        }
        return payload.count
    }

    private static func readPayload(on database: OpaquePointer) throws -> Data? {
        try statement("SELECT payload FROM state WHERE id = 1", on: database) { query in
            switch sqlite3_step(query) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(query, 0) else {
                    throw StorageError("Persistent state is empty")
                }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
            default: throw failure(database)
            }
        }
    }

    private static func withDatabase<Result>(
        at url: URL, flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        _ body: (OpaquePointer) throws -> Result
    ) throws -> Result {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard let handle, result == SQLITE_OK else { throw StorageError("Could not open local database") }
        sqlite3_busy_timeout(handle, 3_000)
        return try body(handle)
    }

    static func execute(_ sql: String, on database: OpaquePointer) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure(database) }
    }

    static func statement<Result>(
        _ sql: String, on database: OpaquePointer, _ body: (OpaquePointer) throws -> Result
    ) throws -> Result {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &query, nil) == SQLITE_OK, let query else {
            throw failure(database)
        }
        defer { sqlite3_finalize(query) }
        return try body(query)
    }

    static func failure(_ database: OpaquePointer) -> StorageError {
        StorageError(String(cString: sqlite3_errmsg(database)))
    }
}
