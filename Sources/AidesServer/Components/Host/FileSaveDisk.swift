import AidesCore
import CryptoKit
import Darwin
import Foundation

/// All names besides the internal, random scratch/recovery leaf come from
/// validated pins or from a validated single leaf (never a path).
enum FileSaveDisk {
    private static let commitLock = NSLock()

    static func folded(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    static func vacant(_ name: String, in parent: Int32) throws {
        try ComponentFilePin.validate(name)
        // Even on a case-sensitive volume, a case-only collision, including a
        // link or directory not visible in file.list, invalidates the proposal.
        let fd = openat(parent, ".", O_DIRECTORY | O_CLOEXEC | O_RDONLY)
        guard fd >= 0 else { throw ComponentAdapterError.failed }
        guard let stream = fdopendir(fd) else { close(fd); throw ComponentAdapterError.failed }
        defer { closedir(stream) }
        let key = folded(name)
        for _ in 0...10_000 {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw ComponentAdapterError.failed }
                return
            }
            let bytes = withUnsafeBytes(of: item.pointee.d_name) { Array($0.prefix { $0 != 0 }) }
            guard let existing = String(bytes: bytes, encoding: .utf8), folded(existing) != key else {
                throw ComponentAdapterError.conflict
            }
        }
        throw ComponentAdapterError.limit
    }

    static func checked<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as ComponentAdapterError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw ComponentAdapterError.conflict }
    }

    static func info(_ parent: Int32, _ name: String) throws -> stat {
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_nlink == 1 else { throw ComponentAdapterError.conflict }
        return value
    }

    static func stamp(_ s: stat) -> String {
        "\(s.st_dev):\(s.st_ino):\(s.st_gen):\(s.st_size):\(s.st_mtimespec.tv_sec):\(s.st_mtimespec.tv_nsec)"
    }

    private static func pinnedInfo(_ parent: Int32, _ pin: ComponentFilePin) throws -> stat {
        guard let name = pin.name else { throw ComponentAdapterError.denied }
        let entry = try info(parent, name)
        guard pin.version == stamp(entry) + ":\(entry.st_ctimespec.tv_sec):\(entry.st_ctimespec.tv_nsec)" else {
            throw ComponentAdapterError.conflict
        }
        return entry
    }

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

    /// Same-volume, mode 0600 and unlistable by components. Only clean up a
    /// scratch leaf still naming our descriptor, never a swapped-out user file.
    final class Draft: Sendable {
        let leaf = ".aides-save-" + UUID().uuidString
        let file: FileHandle
        let directory: FileHandle

        init(parent: Int32) throws {
            let copy = fcntl(parent, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw ComponentAdapterError.failed }
            directory = FileHandle(fileDescriptor: copy, closeOnDealloc: true)
            let fd = openat(copy, leaf, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
            guard fd >= 0 else { throw ComponentAdapterError.failed }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        func discard() {
            let parent = directory.fileDescriptor
            if (try? owns(parent, leaf)) == true { _ = unlinkat(parent, leaf, 0) }
        }

        private func owns(_ parent: Int32, _ name: String) throws -> Bool {
            var s = stat()
            let entry = try info(parent, name)
            return fstat(file.fileDescriptor, &s) == 0 && entry.st_dev == s.st_dev && entry.st_ino == s.st_ino
        }

        func write(_ data: Data) throws {
            do { try file.write(contentsOf: data) } catch { throw ComponentAdapterError.failed }
        }

        /// Reads back the actual temporary file after fsync. The stamp binds
        /// the verified bytes to the inode installed by rename.
        func verify(size: Int, digest: String) throws -> String {
            let fd = file.fileDescriptor
            var before = stat(), after = stat()
            guard fsync(fd) == 0, fstat(fd, &before) == 0, before.st_size == size,
                  before.st_nlink == 1 else { throw ComponentAdapterError.failed }
            var offset = 0, hash = SHA256()
            while offset < size {
                try Task.checkCancellation()
                var block = Data(count: min(256 << 10, size - offset))
                let count = block.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) }
                guard count == block.count else { throw ComponentAdapterError.failed }
                hash.update(data: block)
                offset += count
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest,
                  fstat(fd, &after) == 0, stamp(before) == stamp(after) else { throw ComponentAdapterError.conflict }
            return stamp(after)
        }

        func install(parent: Int32, name: String, verified: String, replacing pin: ComponentFilePin?) throws {
            try commitLock.withLock {
                if let pin {
                    guard pin.name == name, try ComponentFilePin.directoryID(parent) == pin.identity else {
                        throw ComponentAdapterError.denied
                    }
                } else { try vacant(name, in: parent) }
                guard try owns(parent, leaf), try stamp(info(parent, leaf)) == verified else {
                    throw ComponentAdapterError.conflict
                }
                let original: stat?
                if let pin {
                    original = try checked { try pin.withParent { try pinnedInfo($0, pin) } }
                } else { original = nil }
                try Task.checkCancellation()
                let flags = UInt32(original == nil ? RENAME_EXCL : RENAME_SWAP)
                guard renameatx_np(parent, leaf, parent, name, flags) == 0 else {
                    throw ComponentAdapterError.conflict
                }
                let newOK = (try? owns(parent, name)) == true && (try? stamp(info(parent, name))) == verified
                let oldOK = original.map { (try? stamp(info(parent, leaf))) == stamp($0) } ?? true
                guard newOK && oldOK && fsync(parent) == 0 else {
                    // A racing replacement must survive. Swap it back only if
                    // our inode is still installed. Never unlink a foreign leaf.
                    if original != nil, (try? owns(parent, name)) == true,
                       renameatx_np(parent, leaf, parent, name, UInt32(RENAME_SWAP)) == 0 {
                        throw ComponentAdapterError.conflict
                    }
                    throw ComponentAdapterError.unknown
                }
                if let original {
                    guard (try? stamp(info(parent, leaf))) == stamp(original),
                          unlinkat(parent, leaf, 0) == 0 else { throw ComponentAdapterError.unknown }
                }
            }
        }
    }
}
