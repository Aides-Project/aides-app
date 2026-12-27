import AidesCore
import Darwin
import Foundation

/// Common final primitive for the legacy and structured editors. Keep both
/// objects on every ambiguous error. A second rename is never a rollback.
enum ProjectEditExchange {
    static func commit(from: Int32, old: String, to: Int32, new: String, swap: Bool) throws {
        try Task.checkCancellation()
        guard renameatx_np(from, old, to, new, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EIO || code == EINTR { throw ComponentAdapterError.unknown }
            if [EEXIST, ENOENT, ENOTDIR, EISDIR, ELOOP].contains(code) { throw ComponentAdapterError.conflict }
            throw ComponentAdapterError.failed
        }
        guard fsync(from) == 0, from == to || fsync(to) == 0 else { throw ComponentAdapterError.unknown }
    }
}
