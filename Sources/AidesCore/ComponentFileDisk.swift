import CryptoKit
import Darwin
import Foundation

// Keep both the App Server and the receiving Mac on the same no-clobber,
// descriptor-based commit path, with each mapping failures to its own errors.
package protocol ComponentDiskFailure: Error {
    static var failed: Self { get }
    static var limit: Self { get }
    static var conflict: Self { get }
    static var denied: Self { get }
    static var unknown: Self { get }
}

/// A dedicated *new destination* for a vetted, native Keynote archive.
/// There is no general .key read, overwrite or file-picker exception.
package struct KeynoteDestination: Sendable {
    package let name: String

    package init(_ name: String) throws {
        guard FileAction.leaf(name), name.lowercased().hasSuffix(".key") else {
            throw ChatAttachmentFileError.invalidPath
        }
        try ComponentFilePin.validate(String(name.dropLast(4)))
        self.name = name
    }
}

private let fileCommitLock = NSLock()

/// All names besides the internal, random scratch/recovery leaf come from
/// validated pins or from a validated single leaf (never a path).
package enum ComponentFileDisk<Failure: ComponentDiskFailure> {
    package static var commitLock: NSLock { fileCommitLock }

    package static func folded(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    package static func vacant(_ name: String, in parent: Int32) throws {
        try ComponentFilePin.validate(name)
        try vacantLeaf(name, in: parent)
    }

    package static func vacant(_ output: KeynoteDestination, in parent: Int32) throws {
        try vacantLeaf(output.name, in: parent)
    }

    private static func vacantLeaf(_ name: String, in parent: Int32) throws {
        // Even on a case-sensitive volume, a case-only collision, including a
        // link or directory not visible in file.list, invalidates the proposal.
        let fd = openat(parent, ".", O_DIRECTORY | O_CLOEXEC | O_RDONLY)
        guard fd >= 0 else { throw Failure.failed }
        guard let stream = fdopendir(fd) else { close(fd); throw Failure.failed }
        defer { closedir(stream) }
        let key = folded(name)
        for _ in 0...10_000 {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw Failure.failed }
                return
            }
            let bytes = withUnsafeBytes(of: item.pointee.d_name) { Array($0.prefix { $0 != 0 }) }
            guard let existing = String(bytes: bytes, encoding: .utf8), folded(existing) != key else {
                throw Failure.conflict
            }
        }
        throw Failure.limit
    }

    package static func checked<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as Failure { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw Failure.conflict }
    }

    package static func info(_ parent: Int32, _ name: String) throws -> stat {
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_nlink == 1 else { throw Failure.conflict }
        return value
    }

    package static func stamp(_ s: stat) -> String {
        "\(s.st_dev):\(s.st_ino):\(s.st_gen):\(s.st_size):\(s.st_mtimespec.tv_sec):\(s.st_mtimespec.tv_nsec)"
    }

    package static func pinnedInfo(_ parent: Int32, _ pin: ComponentFilePin) throws -> stat {
        guard let name = pin.name else { throw Failure.denied }
        let entry = try info(parent, name)
        guard pin.version == stamp(entry) + ":\(entry.st_ctimespec.tv_sec):\(entry.st_ctimespec.tv_nsec)" else {
            throw Failure.conflict
        }
        return entry
    }

    /// Same-volume, mode 0600 and unlistable by components. Only clean up a
    /// scratch leaf still naming our descriptor, never a swapped-out user file.
    package final class Draft: Sendable {
        let leaf = ".aides-save-" + UUID().uuidString
        private let file: FileHandle
        private let directory: FileHandle

        package init(parent: Int32) throws {
            let copy = fcntl(parent, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw Failure.failed }
            directory = FileHandle(fileDescriptor: copy, closeOnDealloc: true)
            let fd = openat(copy, leaf, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
            guard fd >= 0 else { throw Failure.failed }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        package func discard() {
            let parent = directory.fileDescriptor
            if (try? owns(parent, leaf)) == true { _ = unlinkat(parent, leaf, 0) }
        }

        private func owns(_ parent: Int32, _ name: String) throws -> Bool {
            var s = stat()
            let entry = try info(parent, name)
            return fstat(file.fileDescriptor, &s) == 0 && entry.st_dev == s.st_dev && entry.st_ino == s.st_ino
        }

        package func write(_ data: Data) throws {
            do { try file.write(contentsOf: data) } catch { throw Failure.failed }
        }

        /// Copy metadata between opened regular files on the approved volume.
        package func preserveMetadata(of pin: ComponentFilePin) throws {
            try pin.withParent { folder in
                guard let name = pin.name else { throw Failure.denied }
                let original = try pinnedInfo(folder, pin)
                let source = openat(folder, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard source >= 0 else { throw Failure.conflict }
                defer { close(source) }
                let target = file.fileDescriptor
                var input = stat(), output = stat()
                guard fstat(source, &input) == 0, input.st_dev == original.st_dev, input.st_ino == original.st_ino,
                      input.st_uid == geteuid(), input.st_mode & 0o7000 == 0,
                      input.st_flags & ~UInt32(UF_TRACKED | UF_HIDDEN | UF_NODUMP) == 0,
                      fstat(target, &output) == 0, output.st_uid == geteuid(), output.st_nlink == 1,
                      output.st_mode & S_IFMT == S_IFREG, output.st_dev == input.st_dev,
                      fgetxattr(source, "com.apple.ResourceFork", nil, 0, 0, 0) == -1, errno == ENOATTR,
                      output.st_gid == input.st_gid || fchown(target, geteuid(), input.st_gid) == 0,
                      fcopyfile(source, target, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0,
                      fchmod(target, input.st_mode & 0o777) == 0,
                      input.st_flags == 0 || fchflags(target, input.st_flags) == 0,
                      fstat(target, &output) == 0, output.st_mode == input.st_mode,
                      output.st_gid == input.st_gid, output.st_uid == input.st_uid,
                      output.st_flags == input.st_flags else { throw Failure.conflict }
                _ = try pinnedInfo(folder, pin)
            }
        }

        /// Reads back the actual temporary file after fsync. The stamp binds
        /// the verified bytes to the inode installed by rename.
        package func verify(size: Int, digest: String) throws -> String {
            let fd = file.fileDescriptor
            var before = stat(), after = stat()
            guard fsync(fd) == 0, fstat(fd, &before) == 0, before.st_size == size,
                  before.st_nlink == 1 else { throw Failure.failed }
            var offset = 0, hash = SHA256()
            while offset < size {
                try Task.checkCancellation()
                var block = Data(count: min(256 << 10, size - offset))
                let count = block.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) }
                guard count == block.count else { throw Failure.failed }
                hash.update(data: block)
                offset += count
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest,
                  fstat(fd, &after) == 0, stamp(before) == stamp(after) else { throw Failure.conflict }
            return stamp(after)
        }

        package func install(parent: Int32, name: String, verified: String, replacing pin: ComponentFilePin?) throws {
            try install(parent: parent, name: name, verified: verified, replacing: pin, keynote: nil)
        }

        package func install(parent: Int32, keynote: KeynoteDestination, verified: String) throws {
            try install(parent: parent, name: keynote.name, verified: verified, replacing: nil, keynote: keynote)
        }

        private func install(parent: Int32, name: String, verified: String,
                             replacing pin: ComponentFilePin?, keynote: KeynoteDestination?) throws {
            try commitLock.withLock {
                if let pin {
                    guard pin.name == name, try ComponentFilePin.directoryID(parent) == pin.identity else {
                        throw Failure.denied
                    }
                } else if let keynote { try vacant(keynote, in: parent) }
                else { try vacant(name, in: parent) }
                guard try owns(parent, leaf), try stamp(info(parent, leaf)) == verified else {
                    throw Failure.conflict
                }
                let original: stat?
                if let pin {
                    original = try checked { try pin.withParent { try pinnedInfo($0, pin) } }
                } else { original = nil }
                try Task.checkCancellation()
                let flags = UInt32(original == nil ? RENAME_EXCL : RENAME_SWAP)
                guard renameatx_np(parent, leaf, parent, name, flags) == 0 else {
                    throw Failure.conflict
                }
                let newOK = (try? owns(parent, name)) == true && (try? stamp(info(parent, name))) == verified
                let oldOK = original.map { (try? stamp(info(parent, leaf))) == stamp($0) } ?? true
                guard newOK && oldOK && fsync(parent) == 0 else {
                    // A racing replacement must survive. Swap it back only if
                    // our inode is still installed. Never unlink a foreign leaf.
                    if original != nil, (try? owns(parent, name)) == true,
                       renameatx_np(parent, leaf, parent, name, UInt32(RENAME_SWAP)) == 0 {
                        throw Failure.conflict
                    }
                    throw Failure.unknown
                }
                if let original {
                    guard (try? stamp(info(parent, leaf))) == stamp(original),
                          unlinkat(parent, leaf, 0) == 0 else { throw Failure.unknown }
                }
            }
        }
    }
}
