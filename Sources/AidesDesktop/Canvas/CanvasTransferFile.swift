import AidesCore
import Darwin
import Foundation

/// Only native-panel selections on this Mac reach this boundary. Neither the
/// work nor a paired host supplies the filename, directory or destination.
enum CanvasTransferFile {
    typealias Failure = CanvasTransferData.Failure
    enum Format: String {
        case package = "aidescanvas", csv, png
    }

    static func read(_ url: URL) throws -> CanvasDocument {
        guard url.isFileURL, url.pathExtension.lowercased() == Format.package.rawValue else { throw Failure.invalid }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalid }
        defer { close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              (1...Int64(CanvasLimits.documentBytes)).contains(before.st_size) else { throw Failure.invalid }
        var bytes = Data(count: Int(before.st_size))
        guard bytes.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, $0.count, 0) }) == before.st_size,
              fstat(fd, &after) == 0, after.st_size == before.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw Failure.invalid }
        return try CanvasTransferData.unpack(bytes)
    }

    struct Destination {
        private let parent: String
        private let name: String
        private let device: dev_t
        private let inode: ino_t
        private let format: Format

        init(_ url: URL, format: Format) throws {
            let folder = url.deletingLastPathComponent().path
            let leaf = url.lastPathComponent
            guard url.isFileURL, url.pathExtension.lowercased() == format.rawValue,
                  !leaf.hasPrefix("."), !leaf.contains("/"), !leaf.utf8.contains(0),
                  !folder.utf8.contains(0) else { throw Failure.destination }
            let dir = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard dir >= 0 else { throw Failure.destination }
            defer { close(dir) }
            var st = stat(), existing = stat()
            guard fstat(dir, &st) == 0, fstatat(dir, leaf, &existing, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { throw Failure.destination }
            parent = folder
            name = leaf
            device = st.st_dev
            inode = st.st_ino
            self.format = format
        }

        /// Same-directory private staging, exclusive publication and byte
        /// readback. A cancelled or expired operation cannot publish a file.
        func write(_ bytes: Data, expiresAt: Date?) throws {
            func authorized() -> Bool { !Task.isCancelled && (expiresAt.map { $0 > .now } ?? true) }
            guard authorized() else { throw Failure.restricted }
            switch format {
            case .png: guard ArtifactFormat.png.accepts(bytes) else { throw Failure.invalid }
            case .csv: guard ArtifactFormat.csv.accepts(bytes) else { throw Failure.invalid }
            case .package: _ = try CanvasTransferData.unpack(bytes)
            }
            let dir = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard dir >= 0 else { throw Failure.destination }
            defer { close(dir) }
            var st = stat()
            guard fstat(dir, &st) == 0, st.st_dev == device, st.st_ino == inode, authorized() else {
                throw Failure.destination
            }
            let staging = ".aides-" + UUID().uuidString
            let fd = openat(dir, staging, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.destination }
            func owns(_ entry: String) -> Bool {
                var source = stat(), path = stat()
                return fstat(fd, &source) == 0 && source.st_nlink == 1 &&
                    fstatat(dir, entry, &path, AT_SYMLINK_NOFOLLOW) == 0 &&
                    path.st_dev == source.st_dev && path.st_ino == source.st_ino
            }
            defer {
                if owns(staging) { unlinkat(dir, staging, 0) }
                close(fd)
            }
            var copy = Data(count: bytes.count)
            guard bytes.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == bytes.count,
                  fsync(fd) == 0,
                  copy.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, $0.count, 0) }) == bytes.count,
                  copy == bytes, owns(staging), fstat(fd, &st) == 0, st.st_size == bytes.count,
                  authorized(),
                  renameatx_np(dir, staging, dir, name, UInt32(RENAME_EXCL)) == 0, owns(name)
            else { throw Failure.destination }
        }
    }
}
