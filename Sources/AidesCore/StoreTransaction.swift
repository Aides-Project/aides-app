import Foundation
import SQLite3

/// Only the store can create a transaction. The connection is invalidated
/// before control returns to an actor caller, including on rollback.
package protocol WorkspaceLedger {
    func persist(after previous: (any WorkspaceLedger)?, in tx: StoreTransaction) throws
}

package final class StoreTransaction {
    package enum Parameter {
        case number(Int64), text(String), blob(Data)
        package static func id(_ value: UUID) -> Self { .text(value.uuidString) }
    }

    private var handle: OpaquePointer?
    private(set) var writtenBytes = 0

    package let upgradingWorkspace: Bool

    init(_ db: OpaquePointer, upgradingWorkspace: Bool = false) {
        handle = db
        self.upgradingWorkspace = upgradingWorkspace
    }
    func close() { handle = nil }

    package func write(_ sql: String, _ arguments: [Parameter] = []) throws {
        try run(sql, arguments, writing: true) { _ in throw StorageError("Unexpected result row") }
    }

    package func rows(_ sql: String, _ arguments: [Parameter] = []) throws -> [Data] {
        var result: [Data] = []
        try run(sql, arguments, writing: false) { stmt in
            guard let bytes = sqlite3_column_blob(stmt, 0) else { throw StorageError("Missing row payload") }
            result.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
        }
        return result
    }

    package func number(_ sql: String, _ arguments: [Parameter] = []) throws -> Int64? {
        var result: Int64?
        try run(sql, arguments, writing: false) { stmt in
            if sqlite3_column_type(stmt, 0) != SQLITE_NULL { result = sqlite3_column_int64(stmt, 0) }
        }
        return result
    }

    private func run(_ sql: String, _ arguments: [Parameter], writing: Bool,
                     row: (OpaquePointer) throws -> Void) throws {
        guard let db = handle else { throw StorageError("Expired transaction") }
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else {
            throw StorageError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(query) }
        guard sqlite3_bind_parameter_count(query) == arguments.count,
              writing || sqlite3_stmt_readonly(query) != 0 else { throw StorageError("Invalid transaction operation") }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, argument) in arguments.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch argument {
            case .number(let value): code = sqlite3_bind_int64(query, index, value)
            case .text(let value): code = sqlite3_bind_text(query, index, value, -1, copy)
            case .blob(let data):
                if writing { writtenBytes += data.count }
                code = data.withUnsafeBytes { sqlite3_bind_blob(query, index, $0.baseAddress, Int32($0.count), copy) }
            }
            guard code == SQLITE_OK else { throw StorageError("Unable to bind storage value") }
        }
        while true {
            switch sqlite3_step(query) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try row(query)
            default: throw StorageError(String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
