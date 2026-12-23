import AidesCore
import Darwin
import Foundation

extension ComponentAdapterError: ComponentDiskFailure {}
typealias FileSaveDisk = ComponentFileDisk<ComponentAdapterError>

// Move and mkdir remain exclusive to server-side authorized plans.
extension ComponentFileDisk where Failure == ComponentAdapterError {
    static func mkdir(_ parent: Int32, name: String) throws {
        try commitLock.withLock {
            try vacant(name, in: parent)
            try Task.checkCancellation()
            guard mkdirat(parent, name, 0o700) == 0 else { throw ComponentAdapterError.conflict }
            var value = stat()
            guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0, value.st_mode & S_IFMT == S_IFDIR,
                  fsync(parent) == 0 else { throw ComponentAdapterError.unknown }
        }
    }

    static func move(_ source: ComponentFilePin, to parent: Int32, name: String, recovery: Bool = false) throws {
        try commitLock.withLock {
            guard let old = source.name else { throw ComponentAdapterError.denied }
            if recovery {
                guard name.hasPrefix(".aides-recovery-"), UUID(uuidString: String(name.dropFirst(".aides-recovery-".count))) != nil,
                      try ComponentFilePin.directoryID(parent) == source.identity else { throw ComponentAdapterError.denied }
            } else { try vacant(name, in: parent) }
            try checked {
                try source.withParent { from in
                    let original = try pinnedInfo(from, source)
                    try Task.checkCancellation()
                    guard renameatx_np(from, old, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                        throw ComponentAdapterError.conflict
                    }
                    guard let moved = try? info(parent, name), stamp(moved) == stamp(original),
                          fsync(from) == 0, fsync(parent) == 0 else { throw ComponentAdapterError.unknown }
                }
            }
        }
    }
}
