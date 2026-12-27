import AidesCore
import Darwin
import Foundation

/// Pin the parent selected by a local native panel before asynchronous
/// rendering and authorization. Callers must check the source and purpose.
struct ArtifactFileDestination: Sendable {
    enum Failure: Error { case restricted, invalid, destination }

    private let target: LocalExportDestination
    private let format: ArtifactFormat

    init(_ url: URL, format: ArtifactFormat) throws {
        guard Self.matches(url.pathExtension.lowercased(), format), !url.lastPathComponent.hasPrefix(".")
        else { throw Failure.destination }
        target = try LocalExportDestination(url)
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
        try target.publish(bytes, expiresAt: expiresAt)
    }

    /// A verified empty project file is a valid original. It is not a
    /// displayable artifact. Keep the two validators separate.
    func writeOriginal(_ original: ProjectEditOriginal, request: ProjectEditOriginalRequest, run: UUID) throws {
        guard format == .text, original.matches(request, run: run) else { throw Failure.invalid }
        try target.publish(original.bytes, expiresAt: original.expires)
    }
}

/// Native exports share the same protected-path and no-replacement rules.
/// The caller validates the format (a code snippet need not be an artifact).
struct LocalExportDestination: Sendable {
    private typealias Failure = ArtifactFileDestination.Failure
    private let parent: URL
    private let name: String
    private let device: dev_t
    private let inode: ino_t

    init(_ url: URL) throws {
        let folder = url.deletingLastPathComponent()
        let leaf = url.lastPathComponent
        guard url.isFileURL, !url.hasDirectoryPath, !folder.path.utf8.contains(0),
              (try? ChatAttachmentFiles.validate(name: leaf)) != nil,
              let info = try? ChatAttachmentFiles.withDirectory(in: folder, operation: { dir in
                  var info = stat(), existing = stat()
                  guard fstat(dir, &info) == 0, fstatat(dir, leaf, &existing, AT_SYMLINK_NOFOLLOW) != 0,
                        errno == ENOENT else { throw Failure.destination }
                  return info
              }) else { throw Failure.destination }
        parent = folder
        name = leaf
        device = info.st_dev
        inode = info.st_ino
    }

    private func matches(_ directory: Int32) -> Bool {
        var info = stat()
        return fstat(directory, &info) == 0 && info.st_dev == device && info.st_ino == inode
    }

    func publish(_ bytes: Data, expiresAt: Date?) throws {
        guard !Task.isCancelled, expiresAt.map({ $0 > .now }) ?? true else { throw Failure.restricted }
        do {
            try ChatAttachmentFiles.withDirectory(in: parent) { dir in
                guard matches(dir) else { throw Failure.destination }
                try stage(bytes, in: dir, expiresAt: expiresAt)
            }
        } catch let failure as Failure { throw failure }
        catch { throw Failure.destination }
    }

    private func stage(_ bytes: Data, in dir: Int32, expiresAt: Date?) throws {
        var st = stat()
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
              try ChatAttachmentFiles.withDirectory(in: parent, operation: matches),
              !Task.isCancelled, expiresAt.map({ $0 > .now }) ?? true,
              renameatx_np(dir, staging, dir, name, UInt32(RENAME_EXCL)) == 0, owns(name)
        else { throw Failure.destination }
    }
}
