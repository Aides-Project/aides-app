import AidesCore
import Darwin
import Foundation

enum AppleFileRootKind: String, Codable, Sendable {
    case file, folder, package
}

enum AppleFileLocation: String, Codable, Sendable {
    case local, iCloud, mounted, synced

    static func classify(ubiquitous: Bool, mounted: Bool, syncFolder: Bool) -> Self {
        if ubiquitous { return .iCloud }
        if syncFolder { return .synced }
        return mounted ? .mounted : .local
    }
}

/// A local, private identity. Never use a path, a display name, or the current
/// occupant of a bookmark's old location to replace the user's selection.
struct AppleFileIdentity: Equatable, Codable, Sendable {
    let name: String
    let kind: AppleFileRootKind
    let volume: dev_t
    let volumeID: String?
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int
    let ubiquitous: Bool
    let mounted: Bool

    static func read(_ url: URL, parent: AppleFileIdentity? = nil, keynote: KeynoteDestination? = nil) throws -> Self {
        guard url.isFileURL, url.host(percentEncoded: false)?.isEmpty != false,
              FileAction.leaf(url.lastPathComponent), url.path.hasPrefix("/"),
              !url.path.contains("\0"), !url.pathComponents.contains(".."),
              !url.pathComponents.contains("."), parent?.kind != .package else {
            throw AppleFailure.unauthorized
        }
        // Never read content, follow a link (including ancestor links), activate
        // a FIFO, or implicitly open a cloud-only document to obtain metadata.
        do {
            if let keynote {
                guard parent == nil, keynote.name == url.lastPathComponent else { throw AppleFailure.invalid }
            } else { try ComponentFilePin.validate(url.lastPathComponent) }
            return try DeviceFileSnapshot.withoutHydration {
                try ChatAttachmentFiles.withDirectory(in: url.deletingLastPathComponent()) { fd in
                    try inspect(url, at: fd, parent: parent)
                }
            }
        } catch { throw AppleFailure.unauthorized }
    }

    private static func inspect(_ url: URL, at fd: Int32, parent: AppleFileIdentity?) throws -> Self {
        if let parent {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == parent.volume, info.st_ino == parent.inode,
                  info.st_birthtimespec.tv_sec == parent.birthSeconds,
                  info.st_birthtimespec.tv_nsec == parent.birthNanoseconds else {
                throw AppleFailure.unauthorized
            }
        }
        var item = stat()
        guard fstatat(fd, url.lastPathComponent, &item, AT_SYMLINK_NOFOLLOW) == 0,
              parent == nil || item.st_dev == parent?.volume,
              (item.st_mode & S_IFMT == S_IFREG && item.st_nlink == 1) || item.st_mode & S_IFMT == S_IFDIR else {
            throw AppleFailure.unauthorized
        }
        var clean = url
        clean.removeAllCachedResourceValues()
        let values = try clean.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey, .isPackageKey,
            .isUbiquitousItemKey, .volumeUUIDStringKey, .volumeIsLocalKey, .volumeIsInternalKey, .isReadableKey])
        var after = stat()
        guard values.isAliasFile != true, values.isSymbolicLink != true, values.isReadable != false,
              fstatat(fd, url.lastPathComponent, &after, AT_SYMLINK_NOFOLLOW) == 0,
              after.st_dev == item.st_dev, after.st_ino == item.st_ino,
              after.st_nlink == item.st_nlink else { throw AppleFailure.unauthorized }
        let kind: AppleFileRootKind = item.st_mode & S_IFMT == S_IFREG ? .file :
            (values.isPackage == true ? .package : .folder)
        return Self(name: url.lastPathComponent, kind: kind, volume: item.st_dev,
                    volumeID: values.volumeUUIDString, inode: item.st_ino,
                    birthSeconds: item.st_birthtimespec.tv_sec, birthNanoseconds: item.st_birthtimespec.tv_nsec,
                    ubiquitous: values.isUbiquitousItem == true,
                    mounted: values.volumeIsLocal == false || values.volumeIsInternal == false)
    }
}

/// Descendants must have been issued by browsing one level at a time. A changed
/// ancestor invalidates every previously returned handle under it.
struct AppleFileChain: Sendable, Equatable {
    let root: URL
    let identity: AppleFileIdentity
    let children: [AppleFileIdentity]

    init(root: URL, protected: [String]) throws {
        try Self.authorize(root, protected: protected)
        self.root = root
        identity = try AppleFileIdentity.read(root)
        children = []
    }

    private init(root: URL, identity: AppleFileIdentity, children: [AppleFileIdentity]) {
        self.root = root
        self.identity = identity
        self.children = children
    }

    var item: AppleFileIdentity { children.last ?? identity }
    var url: URL { children.reduce(root) { $0.appending(component: $1.name, directoryHint: .notDirectory) } }

    func child(_ name: String) throws -> Self {
        guard item.kind == .folder, children.count < 32, FileAction.leaf(name) else { throw AppleFailure.invalid }
        let next = try AppleFileIdentity.read(url.appending(component: name, directoryHint: .notDirectory), parent: item)
        return Self(root: root, identity: identity, children: children + [next])
    }

    func restoring(_ descendants: [AppleFileIdentity]) throws -> Self {
        guard children.isEmpty, descendants.count <= 32 else { throw AppleFailure.invalid }
        return Self(root: root, identity: identity, children: descendants)
    }

    func validate(protected: [String]) throws {
        try Self.authorize(root, protected: protected)
        guard try AppleFileIdentity.read(root) == identity else { throw AppleFailure.conflict }
        var cursor = root
        var parent = identity
        for expected in children {
            guard parent.kind == .folder else { throw AppleFailure.unauthorized }
            cursor.append(component: expected.name, directoryHint: .notDirectory)
            guard try AppleFileIdentity.read(cursor, parent: parent) == expected else { throw AppleFailure.conflict }
            parent = expected
        }
    }

    static func authorize(_ root: URL, protected: [String]) throws {
        func canonical(_ url: URL) -> String {
            var path = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
            let data = "/system/volumes/data"
            if path == data { return "/" }
            if path.hasPrefix(data + "/") { path.removeFirst(data.count) }
            return path
        }
        guard root.isFileURL, root.path.hasPrefix("/"), !root.path.contains("\0") else {
            throw AppleFailure.unauthorized
        }
        let actual = canonical(root)
        guard actual != "/", !protected.contains(where: {
            let blocked = canonical(URL(filePath: $0, directoryHint: .notDirectory))
            return actual == blocked || blocked.hasPrefix(actual + "/") || actual.hasPrefix(blocked + "/")
        }) else { throw AppleFailure.unauthorized }
    }
}
