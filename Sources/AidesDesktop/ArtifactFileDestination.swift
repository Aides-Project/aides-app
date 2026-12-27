import AidesCore
import Darwin
import Foundation

/// Pin the parent selected by a local native panel before asynchronous
/// rendering and authorization. Callers must check the source and purpose.
struct ArtifactFileDestination: Sendable {
    enum Failure: Error { case restricted, invalid, destination }

    private let parent: String
    private let name: String
    private let device: dev_t
    private let inode: ino_t
    private let format: ArtifactFormat

    init(_ url: URL, format: ArtifactFormat) throws {
        let folder = url.deletingLastPathComponent().path
        let leaf = url.lastPathComponent
        guard url.isFileURL, Self.matches(url.pathExtension.lowercased(), format),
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

    private static func matches(_ ext: String, _ format: ArtifactFormat) -> Bool {
        switch format {
        case .canvas: ext == "aidescanvas"
        case .markdown: ext == "md" || ext == "markdown"
        case .text: ext == "txt"
        case .jpeg: ext == "jpeg" || ext == "jpg"
        case .chart: ext == "json"
        case .csv, .json, .png, .pdf: ext == format.rawValue
        }
    }

    /// Same-directory private staging, exclusive publication and byte
    /// readback. A cancelled or expired operation cannot publish a file.
    func write(_ bytes: Data, expiresAt: Date?) throws {
        guard format.accepts(bytes) else { throw Failure.invalid }
        try publish(bytes, expiresAt: expiresAt)
    }

    /// A verified empty project file is a valid original. It is not a
    /// displayable artifact. Keep the two validators separate.
    func writeOriginal(_ original: ProjectEditOriginal, request: ProjectEditOriginalRequest, run: UUID) throws {
        guard format == .text, original.matches(request, run: run) else { throw Failure.invalid }
        try ChatAttachmentFiles.validate(name: name)
        try ChatAttachmentFiles.withDirectory(in: URL(filePath: parent)) { fd in
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
                throw Failure.destination
            }
        }
        try publish(original.bytes, expiresAt: original.expires)
    }

    private func publish(_ bytes: Data, expiresAt: Date?) throws {
        func authorized() -> Bool { !Task.isCancelled && (expiresAt.map { $0 > .now } ?? true) }
        guard authorized() else { throw Failure.restricted }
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
