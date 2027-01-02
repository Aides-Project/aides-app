import Foundation
import SQLite3

/// Rows share the snapshot's SQLite transaction. They are never part of the client snapshot.
public protocol WorkspaceRows {
    mutating func restoreRows(_ rows: [String: Data]) throws
    /// Some older formats bind private rows to data retired from the
    /// snapshot. Reconcile those rows before the normal atomic upgrade.
    mutating func restoreRows(_ rows: [String: Data], snapshot: Data) throws -> Bool
    func workspaceRows() throws -> [String: Data]
    func workspaceSnapshot() throws -> Data
    var needsRowMigration: Bool { get }
}

public extension WorkspaceRows {
    mutating func restoreRows(_ rows: [String: Data], snapshot: Data) throws -> Bool {
        try restoreRows(rows)
        return false
    }
}

public extension WorkspaceRows where Self: Encodable {
    func workspaceSnapshot() throws -> Data { try AppJSON.encoder().encode(self) }
    var needsRowMigration: Bool { false }
}

/// Optional snapshot comparison. Each side may omit only the same,
/// unchanged rows. Initial writes, migration and export always use all rows.
package protocol WorkspaceRowDelta: WorkspaceRows {
    func workspaceRows(excludingUnchangedIn other: any WorkspaceRowDelta) throws -> [String: Data]
}

/// A format conversion is only committed after the complete workspace has
/// decoded and validated, using the same transaction as private rows and sync.
package protocol WorkspaceMigration {
    static func migrate(_ payload: Data, rows: [String: Data]) throws -> Data?
}

/// Revalidate host-only state from the database actually opened by SQLite.
/// The read-only inspection path must not create or replace persisted proof.
package protocol WorkspaceDirectoryState {
    mutating func verifyWorkspaceDirectory(_ directory: URL)
}

extension StateStore {
    static func restore(_ payload: Data, on db: OpaquePointer, readOnly: Bool = false) throws -> (state: State, migrated: Bool) {
        let rows = State.self is any WorkspaceRows.Type ? try readRows(on: db, readOnly: readOnly) : [:]
        let upgraded = try (State.self as? any WorkspaceMigration.Type)?.migrate(payload, rows: rows)
        let snapshot = try AppJSON.decoder().decode(State.self, from: upgraded ?? payload)
        guard var extended = snapshot as? any WorkspaceRows else { return (snapshot, upgraded != nil) }
        let split = extended.needsRowMigration
        let converted = try extended.restoreRows(rows, snapshot: upgraded ?? payload)
        guard var restored = extended as? State else { throw StorageError("Invalid workspace context") }
        if var scoped = restored as? any WorkspaceDirectoryState,
           let filename = sqlite3_db_filename(db, "main"), filename.pointee != 0 {
            let url = URL(fileURLWithFileSystemRepresentation:filename, isDirectory:false, relativeTo:nil)
            scoped.verifyWorkspaceDirectory(url.deletingLastPathComponent())
            guard let checked = scoped as? State else { throw StorageError("Invalid workspace directory") }
            restored = checked
        }
        return (restored, upgraded != nil || split || converted)
    }

    private static func readRows(on db: OpaquePointer, readOnly: Bool) throws -> [String: Data] {
        if readOnly {
            let hasRows = try statement(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='context_v1'", on: db
            ) { sqlite3_step($0) == SQLITE_ROW }
            if !hasRows { return [:] }
        }
        var rows: [String: Data] = [:]
        try statement("SELECT key, payload FROM context_v1", on: db) { query in
            while true {
                switch sqlite3_step(query) {
                case SQLITE_DONE: return
                case SQLITE_ROW:
                    guard let key = sqlite3_column_text(query, 0), let bytes = sqlite3_column_blob(query, 1) else {
                        throw StorageError("Unreadable workspace context")
                    }
                    rows[String(cString: key)] = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 1)))
                default: throw failure(db)
                }
            }
        }
        return rows
    }

    static func writeRows(
        _ current: State, previous: State?, on db: OpaquePointer, traffic: inout StoreWriteTraffic?
    ) throws {
        guard let extended = current as? any WorkspaceRows else { return }
        let old, rows: [String: Data]
        if let before = previous as? any WorkspaceRowDelta, let after = current as? any WorkspaceRowDelta {
            old = try before.workspaceRows(excludingUnchangedIn: after)
            rows = try after.workspaceRows(excludingUnchangedIn: before)
        } else {
            old = try (previous as? any WorkspaceRows)?.workspaceRows() ?? [:]
            rows = try extended.workspaceRows()
        }
        if traffic != nil {
            traffic?.previousPrivateBytesEncoded += old.values.reduce(0) { $0 + $1.count }
            traffic?.nextPrivateBytesEncoded += rows.values.reduce(0) { $0 + $1.count }
        }
        try statement("DELETE FROM context_v1 WHERE key=?", on: db) { query in
            for key in old.keys where rows[key] == nil {
                guard sqlite3_bind_text(query, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE else { throw failure(db) }
                sqlite3_reset(query)
                traffic?.privateRowsChanged += 1
            }
        }
        try statement("INSERT OR REPLACE INTO context_v1 VALUES (?,?)", on: db) { query in
            for (key, data) in rows where old[key] != data {
                try data.withUnsafeBytes { bytes in
                    guard sqlite3_bind_text(query, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
                          sqlite3_bind_blob(query, 2, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK,
                          sqlite3_step(query) == SQLITE_DONE else { throw failure(db) }
                    sqlite3_reset(query)
                    sqlite3_clear_bindings(query)
                }
                traffic?.privateRowsChanged += 1
                traffic?.privateBytesWritten += data.count
            }
        }
    }

    static func transaction<T>(_ db: OpaquePointer, body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE", on: db)
        do {
            let value = try body()
            try execute("COMMIT", on: db)
            return value
        } catch {
            try? execute("ROLLBACK", on: db)
            throw error
        }
    }
}
