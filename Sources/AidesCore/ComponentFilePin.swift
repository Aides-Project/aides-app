import Darwin
import Foundation

/// Captured by the native picker, then verified on the workspace host. Never
/// decoded from an operation input or exposed as a component resource selector.
package struct ComponentFilePin: Codable, Equatable, Sendable {
    package let root: URL
    package let identity: String
    package let name: String?
    package let version: String?
    package let size: Int

    package static func choose(_ url: URL, directory: Bool) throws -> Self {
        guard url.isFileURL, !url.pathComponents.contains("..") else { throw ChatAttachmentFileError.invalidPath }
        let parent = directory ? url : url.deletingLastPathComponent()
        return try ChatAttachmentFiles.withDirectory(in: parent) { fd in
            let folder = Self(root: parent, identity: try directoryID(fd), name: nil, version: nil, size: 0)
            return directory ? folder : try folder.child(url.lastPathComponent, at: fd)
        }
    }

    package static func directoryID(_ fd: Int32) throws -> String {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw ChatAttachmentFileError.invalidPath }
        return "\(info.st_dev):\(info.st_ino):\(info.st_gen)"
    }

    package static func validate(_ name: String) throws {
        try ChatAttachmentFiles.validate(name: name)
        guard FileAction.leaf(name) else { throw ChatAttachmentFileError.invalidPath }
    }

    private static func openLeaf(_ name: String, at fd: Int32) throws -> Int32 {
        try validate(name)
        var entry = stat()
        guard fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1 else { throw ChatAttachmentFileError.invalidPath }
        let leaf = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard leaf >= 0 else { throw ChatAttachmentFileError.invalidPath }
        var actual = stat()
        guard fstat(leaf, &actual) == 0, actual.st_mode & S_IFMT == S_IFREG, actual.st_nlink == 1,
              actual.st_dev == entry.st_dev, actual.st_ino == entry.st_ino else {
            close(leaf)
            throw ChatAttachmentFileError.invalidPath
        }
        return leaf
    }

    private static func inspect(_ fd: Int32) throws -> (stamp: String, size: Int) {
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1, s.st_size >= 0 else {
            throw ChatAttachmentFileError.invalidPath
        }
        let version = "\(s.st_dev):\(s.st_ino):\(s.st_gen):\(s.st_size):\(s.st_mtimespec.tv_sec):\(s.st_mtimespec.tv_nsec):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec)"
        return (version, Int(s.st_size))
    }

    package func child(_ name: String, at fd: Int32) throws -> Self {
        guard self.name == nil, try Self.directoryID(fd) == identity else { throw ChatAttachmentFileError.invalidPath }
        let leaf = try Self.openLeaf(name, at: fd)
        defer { close(leaf) }
        let current = try Self.inspect(leaf)
        return Self(root: root, identity: identity, name: name, version: current.stamp, size: current.size)
    }

    package func withParent<T>(recovery: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        func checked(_ parent: Int32) throws -> T {
            guard try Self.directoryID(parent) == identity else { throw ChatAttachmentFileError.invalidPath }
            if let name {
                let fd = try Self.openLeaf(name, at: parent)
                defer { close(fd) }
                guard try Self.inspect(fd).stamp == version else { throw ChatAttachmentFileError.invalidPath }
            }
            return try body(parent)
        }
        if !recovery { return try ChatAttachmentFiles.withDirectory(in: root, operation: checked) }
        // A generic pin, even if decoded from disk, cannot opt itself into
        // private storage. Only the host's recovery code enables this branch.
        let parts = root.pathComponents
        guard parts.count > 4, let workspaceID = UUID(uuidString: parts[parts.count - 2]),
              let operation = UUID(uuidString: parts[parts.count - 1]) else {
            throw ChatAttachmentFileError.invalidPath
        }
        let workspace = (0..<4).reduce(root) { url, _ in url.deletingLastPathComponent() }
        guard let value = try Self.withRecoveryFolder(workspace: workspace, workspaceID: workspaceID,
                                                       operation: operation, create: false, { folder, _, fd in
            guard folder.root.path == root.path else { throw ChatAttachmentFileError.invalidPath }
            return try checked(fd)
        }) else { throw ChatAttachmentFileError.invalidPath }
        return value
    }

    package func chunk(_ range: Range<Int>, recovery: Bool = false) throws -> Data {
        guard let name, range.lowerBound >= 0, range.upperBound <= size, range.count <= 256 << 10 else {
            throw ChatAttachmentFileError.invalidPath
        }
        return try withParent(recovery: recovery) { parent in
            let leaf = try Self.openLeaf(name, at: parent)
            defer { close(leaf) }
            guard try Self.inspect(leaf).stamp == version else { throw ChatAttachmentFileError.invalidPath }
            var bytes = Data(count: range.count)
            let n = bytes.withUnsafeMutableBytes { pread(leaf, $0.baseAddress, $0.count, off_t(range.lowerBound)) }
            guard n == range.count, try Self.inspect(leaf).stamp == version else { throw ChatAttachmentFileError.io }
            return bytes
        }
    }
}

/// The handoff file stays on the host. The wire request carries only its
/// random one-use identifier, never an absolute path or editable permission.
package struct ComponentFileGrant: Codable, Sendable {
    package let pin: ComponentFilePin
    package let actions: Set<String>
    package let resource: String
    package let installation: String
    package let area: UUID
    package let entry: String
    package let binding: UUID?
    package let issued: Date
    package let metric: ComponentCellMetric?
    package let target: UUID?

    package init(pin: ComponentFilePin, actions: Set<String>, resource: String, installation: String,
                 area: UUID, entry: String, binding: UUID?, issued: Date = .now,
                 metric: ComponentCellMetric? = nil, target: UUID? = nil) {
        self.pin = pin
        self.actions = actions
        self.resource = resource
        self.installation = installation
        self.area = area
        self.entry = entry
        self.binding = binding
        self.issued = issued
        self.metric = metric
        self.target = target
    }
}

extension ComponentFilePin {
    /// The .aides- prefix blocks attachment, import and component paths.
    /// Open a fixed chain, never a supplied relative path. Return nil only
    /// for an absent recovery directory when opening without creation.
    package static func withRecoveryFolder<T>(
        workspace: URL, workspaceID: UUID, operation: UUID, create: Bool,
        _ body: (Self, Int32, Int32) throws -> T
    ) throws -> T? {
        try ChatAttachmentFiles.withDirectory(in: workspace) { directory in
            var root = stat()
            guard fstat(directory, &root) == 0, root.st_uid == geteuid(),
                  root.st_mode & 0o022 == 0 else { throw ChatAttachmentFileError.invalidPath }
            var descriptors = [Int32]()
            defer { for fd in descriptors { close(fd) } }
            var url = workspace
            for part in ["Projects", ".aides-edit-recovery", workspaceID.uuidString, operation.uuidString] {
                let parent = descriptors.last ?? directory
                if create {
                    if mkdirat(parent, part, 0o700) == 0 {
                        guard fsync(parent) == 0 else { throw ChatAttachmentFileError.io }
                    } else if errno != EEXIST { throw ChatAttachmentFileError.io }
                }
                let fd = openat(parent, part, O_CLOEXEC | O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if fd < 0 && errno == ENOENT && !create { return nil }
                guard fd >= 0 else { throw ChatAttachmentFileError.invalidPath }
                descriptors.append(fd)
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == root.st_uid, info.st_dev == root.st_dev,
                      info.st_mode & 0o777 == 0o700 else { throw ChatAttachmentFileError.invalidPath }
                url.append(path: part, directoryHint: .isDirectory)
            }
            guard let folder = descriptors.last, let parent = descriptors.dropLast().last else {
                throw ChatAttachmentFileError.invalidPath
            }
            let pin = Self(root: url, identity: try directoryID(folder), name: nil, version: nil, size: 0)
            return try body(pin, parent, folder)
        }
    }
}

extension ComponentFilePin {
    /// Opaque dispatch identity on a workspace whose folder is on another
    /// Mac. A non-file URL cannot pass withDirectory or own a recovery slot.
    /// The actual pinned root never leaves the resource device.
    package static func remoteSelection(_ id: UUID) -> Self {
        let key = "aides-project-selection:" + id.uuidString
        return Self(root: URL(string: key)!, identity: key, name: nil, version: nil, size: 0)
    }
}
