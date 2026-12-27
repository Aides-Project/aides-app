import AidesCore
import Darwin
import Foundation

/// Private execution evidence. An empty slot also has a versioned grant and a
/// complete parent chain. Never derive a fresh write target from display text.
struct ProjectEditTarget: Codable, Equatable, Sendable {
    let path: ProjectRelativePath
    let parents: [String]
    let pin: ComponentFilePin?
    let digest: String?
    private let revision: UUID
    // nil: file; empty: requested directory vacancy; populated: exact
    // created directories in this request, shallowest first.
    private(set) var directoryIDs: [String]?

    var directoryPaths: [String]? {
        guard directoryIDs != nil, (1...path.components.count).contains(parents.count) else { return nil }
        return (parents.count...path.components.count).map { path.components.prefix($0).joined(separator: "/") }
    }

    /// Locate the first missing directory without modifying the project.
    /// A symlink, an ambiguous spelling, a regular file or an inaccessible
    /// directory is never interpreted as a missing ancestor.
    static func directoryVacancy(grant: ProjectEditGrant, path: String) throws -> Self {
        let name = try authorized(path, grant)
        guard grant.binding.access.recursive, grant.binding.access.allows(.create, path: path)
        else { throw ComponentAdapterError.denied }
        for index in name.components.indices {
            let part = name.components[index]
            let vacancy = try descend(grant, name.components.prefix(index)) { directory -> Self? in
                var info = stat()
                if fstatat(directory.fd, part, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard info.st_mode & S_IFMT == S_IFDIR else { throw ComponentAdapterError.conflict }
                    return nil
                }
                guard errno == ENOENT else { throw ComponentAdapterError.conflict }
                try FileSaveDisk.vacant(part, in: directory.fd)
                return Self(path: name, parents: directory.chain, pin: nil, digest: nil,
                            revision: grant.binding.revision, directoryIDs: [])
            }
            if let vacancy { return vacancy }
        }
        throw ComponentAdapterError.conflict
    }

    static func read(grant: ProjectEditGrant, path: String) throws -> (target: Self, text: String) {
        try snapshot(grant: grant, path: path, expected: nil)
    }

    private static func snapshot(grant: ProjectEditGrant, path: String, expected: Self?) throws -> (target: Self, text: String) {
        let name = try authorized(path, grant)
        return try descend(grant, name.components.dropLast()) { directory in
            if let expected, directory.chain != expected.parents { throw ComponentAdapterError.conflict }
            try requireUnique(name.leaf, in: directory.fd)
            let info = try FileSaveDisk.info(directory.fd, name.leaf)
            guard info.st_dev == directory.device else { throw ComponentAdapterError.denied }
            let parent = try ComponentFilePin.choose(directory.url, directory: true)
            let file = try parent.child(name.leaf, at: directory.fd)
            if let expected, expected.pin != file { throw ComponentAdapterError.conflict }
            let data = try directory.bytes(file)
            // Foundation's Data initializer consumes an initial UTF-8 BOM.
            guard let text = String(validating: data, as: UTF8.self),
                  !data.contains(where: { $0 < 32 && ![9, 10, 12, 13].contains($0) }) else {
                throw ComponentAdapterError.invalid
            }
            let target = Self(path: name, parents: directory.chain, pin: file,
                              digest: LocalImport.digest(data), revision: grant.binding.revision)
            try requireUnique(name.leaf, in: directory.fd)
            _ = try FileSaveDisk.pinnedInfo(directory.fd, file)
            return (target, text)
        }
    }

    static func vacant(grant: ProjectEditGrant, path: String) throws -> Self {
        let name = try authorized(path, grant)
        return try descend(grant, name.components.dropLast()) { directory in
            try FileSaveDisk.vacant(name.leaf, in: directory.fd)
            var entry = stat()
            guard fstatat(directory.fd, name.leaf, &entry, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw ComponentAdapterError.conflict
            }
            return Self(path: name, parents: directory.chain, pin: nil, digest: nil, revision: grant.binding.revision)
        }
    }

    func validate(grant: ProjectEditGrant) throws {
        guard revision == grant.binding.revision else { throw ComponentAdapterError.denied }
        if let directoryIDs {
            if directoryIDs.isEmpty {
                guard try Self.directoryVacancy(grant: grant, path: path.value) == self
                else { throw ComponentAdapterError.conflict }
            } else {
                try withDirectoryAnchor(grant: grant) { fd, names in
                    try ProjectEditDirectory(names, directoryIDs).validate(in: fd)
                }
            }
            return
        }
        let current = try pin == nil ? Self.vacant(grant: grant, path: path.value)
                                     : Self.snapshot(grant: grant, path: path.value, expected: self).target
        guard self == current else { throw ComponentAdapterError.conflict }
    }

    var directoryNames: [String]? {
        guard directoryPaths != nil else { return nil }
        return Array(path.components.dropFirst(parents.count - 1))
    }

    func withDirectoryAnchor<T>(grant: ProjectEditGrant, _ body: (Int32, [String]) throws -> T) throws -> T {
        guard revision == grant.binding.revision, grant.binding.access.recursive,
              grant.binding.access.includes(path.value), let names = directoryNames, pin == nil, digest == nil
        else { throw ComponentAdapterError.denied }
        return try Self.descend(grant, path.components.prefix(parents.count - 1), readOnly: false) { directory in
            guard directory.chain == parents else { throw ComponentAdapterError.conflict }
            return try body(directory.fd, names)
        }
    }

    func directoryOutput(_ receipt: ProjectEditReceipt) throws -> Self {
        guard let input = directoryIDs, let ids = receipt.directoryIDs, let names = directoryNames,
              input.isEmpty || input == ids else { throw ProjectIO.changed }
        _ = try ProjectEditDirectory(names, ids)
        var output = self
        output.directoryIDs = input.isEmpty ? ids : []
        return output
    }

    /// Only borrows the verified parent. The executor checks the leaf immediately
    /// before rename and reopens the chain after rename for the actual receipt.
    func withParent<T>(grant: ProjectEditGrant, _ body: (Int32, String) throws -> T) throws -> T {
        guard directoryIDs == nil, revision == grant.binding.revision, grant.binding.access.includes(path.value) else {
            throw ComponentAdapterError.denied
        }
        return try Self.descend(grant, path.components.dropLast(), readOnly: false) { directory in
            guard directory.chain == parents else { throw ComponentAdapterError.conflict }
            return try body(directory.fd, path.leaf)
        }
    }

    static func list(grant: ProjectEditGrant, directory: String = "") throws -> [String] {
        let access = grant.binding.access
        guard directory.isEmpty || access.recursive else { throw ComponentAdapterError.denied }
        let parts = try directory.isEmpty ? [] : authorized(directory, grant).components
        return try descend(grant, parts[...]) { parent in
            let entries = try entries(in: parent.fd)
            let grouped = Dictionary(grouping: entries, by: FileSaveDisk.folded)
            let names = entries.compactMap { leaf -> String? in
                let path = directory.isEmpty ? leaf : directory + "/" + leaf
                guard grouped[FileSaveDisk.folded(leaf)]?.count == 1, access.includes(path),
                      ProjectEditRiskPolicy.target(path) != .blocked else { return nil }
                var entry = stat()
                guard fstatat(parent.fd, leaf, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                      entry.st_dev == parent.device else { return nil }
                switch entry.st_mode & S_IFMT {
                case S_IFREG where entry.st_nlink == 1: return path
                case S_IFDIR where access.recursive: return path + "/"
                default: return nil
                }
            }
            return names.sorted()
        }
    }

    private static func authorized(_ value: String, _ grant: ProjectEditGrant) throws -> ProjectRelativePath {
        guard grant.binding.access.includes(value), ProjectEditRiskPolicy.target(value) != .blocked
        else { throw ComponentAdapterError.denied }
        return try ProjectRelativePath(value)
    }

    private struct Directory {
        let fd: Int32
        let device: dev_t
        let chain: [String]
        let url: URL

        func bytes(_ pin: ComponentFilePin) throws -> Data {
            guard let leaf = pin.name, pin.size <= ProjectEditBudget.hardFileBytes else {
                throw ComponentAdapterError.limit
            }
            let entry = try FileSaveDisk.pinnedInfo(fd, pin)
            let file = openat(fd, leaf, O_CLOEXEC | O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard file >= 0 else { throw ComponentAdapterError.conflict }
            defer { close(file) }
            func verify() throws {
                var info = stat()
                guard fstat(file, &info) == 0, info.st_dev == device, info.st_mode & S_IFMT == S_IFREG,
                      info.st_nlink == 1, FileSaveDisk.stamp(info) == FileSaveDisk.stamp(entry),
                      info.st_ctimespec.tv_sec == entry.st_ctimespec.tv_sec,
                      info.st_ctimespec.tv_nsec == entry.st_ctimespec.tv_nsec else {
                    throw ComponentAdapterError.conflict
                }
            }
            try verify()
            var bytes = Data(count: pin.size)
            try bytes.withUnsafeMutableBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = pread(file, buffer.baseAddress?.advanced(by: offset), buffer.count - offset, off_t(offset))
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw ComponentAdapterError.conflict }
                    offset += count
                }
            }
            try verify()
            return bytes
        }
    }

    private static func descend<T>(_ grant: ProjectEditGrant, _ parts: ArraySlice<String>, readOnly: Bool = true,
                                   _ body: (Directory) throws -> T) throws -> T {
        guard grant.root.name == nil, grant.binding.version == ProjectEditBinding.currentVersion,
              grant.binding.target == grant.grantor else { throw ComponentAdapterError.denied }
        try grant.binding.access.validate()
        return try grant.root.withParent { root in
            var info = stat()
            guard fstat(root, &info) == 0 else { throw ComponentAdapterError.conflict }
            var directory = Directory(fd: root, device: info.st_dev, chain: [grant.root.identity], url: grant.root.root)
            var opened = [Int32]()
            defer { for fd in opened { close(fd) } }
            for part in parts {
                try requireUnique(part, in: directory.fd)
                let fd = openat(directory.fd, part, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw ComponentAdapterError.conflict }
                opened.append(fd)
                let id = try ComponentFilePin.directoryID(fd)
                guard fstat(fd, &info) == 0, info.st_dev == directory.device, !directory.chain.contains(id) else {
                    throw ComponentAdapterError.denied
                }
                directory = Directory(fd: fd, device: directory.device, chain: directory.chain + [id],
                                      url: directory.url.appending(component: part, directoryHint: .isDirectory))
            }
            // An fd stays usable after its directory has been moved outside
            // the project. Recheck every name-to-object edge after enumeration.
            func confirmAncestry() throws {
                try grant.root.withParent { current in
                    var parent = current
                    for (part, child) in zip(parts, opened) {
                        var named = stat(), actual = stat()
                        guard fstatat(parent, part, &named, AT_SYMLINK_NOFOLLOW) == 0,
                              named.st_mode & S_IFMT == S_IFDIR, fstat(child, &actual) == 0,
                              named.st_dev == actual.st_dev, named.st_ino == actual.st_ino,
                              named.st_gen == actual.st_gen else { throw ComponentAdapterError.conflict }
                        parent = child
                    }
                }
            }
            try confirmAncestry()
            let result = try body(directory)
            // A mutating lease must never throw a pre-commit error after a
            // successful rename. Its executor performs the post-commit check.
            if readOnly { try confirmAncestry() }
            return result
        }
    }

    static func requireUnique(_ name: String, in fd: Int32) throws {
        let key = FileSaveDisk.folded(name)
        let matches = try entries(in: fd).filter { FileSaveDisk.folded($0) == key }
        guard matches.count == 1, matches[0].utf8.elementsEqual(name.utf8) else {
            throw ComponentAdapterError.conflict
        }
    }

    /// Include hidden entries, links and special files when checking ambiguity.
    static func entries(in parent: Int32) throws -> [String] {
        let fd = openat(parent, ".", O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ComponentAdapterError.failed }
        guard let stream = fdopendir(fd) else { close(fd); throw ComponentAdapterError.failed }
        defer { closedir(stream) }
        var names = [String]()
        for _ in 0...10_000 {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw ComponentAdapterError.failed }
                return names
            }
            let bytes = withUnsafeBytes(of: item.pointee.d_name) { Array($0.prefix { $0 != 0 }) }
            guard let name = String(validating: bytes, as: UTF8.self) else { throw ComponentAdapterError.conflict }
            if name != "." && name != ".." { names.append(name) }
        }
        throw ComponentAdapterError.limit
    }
}
