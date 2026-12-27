import AidesCore
import Darwin
import Foundation

/// A single reviewed path reserves a suffix of missing directories. Build
/// those empty objects privately so their physical identities can be saved
/// before the first (and only) rename into the project.
struct ProjectEditDirectory {
    let names: [String]
    let identities: [String]

    init(_ names: [String], _ identities: [String]) throws {
        guard !names.isEmpty, names.count <= 32, identities.count == names.count,
              Set(identities).count == identities.count else { throw ProjectIO.changed }
        for name in names { try ComponentFilePin.validate(name) }
        self.names = names
        self.identities = identities
    }

    static func stage(_ names: [String], in base: Int32) throws -> Self {
        guard !names.isEmpty else { throw ProjectIO.changed }
        var opened = [Int32]()
        defer { for fd in opened { close(fd) } }
        var ids = [String]()
        do {
            for name in names {
                let parent = opened.last ?? base
                try FileSaveDisk.vacant(name, in: parent)
                guard mkdirat(parent, name, 0o700) == 0 else { throw ComponentAdapterError.failed }
                let fd = try openChild(name, in: parent)
                opened.append(fd)
                ids.append(try identity(fd))
                guard fsync(fd) == 0, fsync(parent) == 0 else { throw ComponentAdapterError.failed }
            }
            let result = try Self(names, ids)
            try result.validate(in: base)
            return result
        } catch {
            if let staged = try? Self(Array(names.prefix(ids.count)), ids) {
                try? staged.removeEmpty(in: base, check: {})
            }
            throw error
        }
    }

    /// Include birth time in addition to the volume, inode and generation.
    /// Changing the contents of a directory does not change its identity.
    private static func identity(_ fd: Int32) throws -> String {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            throw ComponentAdapterError.conflict
        }
        return try ComponentFilePin.directoryID(fd) + ":\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    private static func openChild(_ name: String, in parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ComponentAdapterError.conflict }
        var root = stat(), actual = stat(), named = stat()
        guard fstat(parent, &root) == 0, fstat(fd, &actual) == 0, actual.st_dev == root.st_dev,
              fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_mode & S_IFMT == S_IFDIR,
              named.st_dev == actual.st_dev, named.st_ino == actual.st_ino, named.st_gen == actual.st_gen else {
            close(fd)
            throw ComponentAdapterError.conflict
        }
        return fd
    }

    /// Never descend into unexpected children, including hidden files. At
    /// every level the sole permitted child is the next owned directory.
    func validate(in base: Int32) throws {
        var opened = [Int32]()
        defer { for fd in opened { close(fd) } }
        try ProjectEditTarget.requireUnique(names[0], in: base)
        for index in names.indices {
            let fd = try Self.openChild(names[index], in: opened.last ?? base)
            opened.append(fd)
            guard try Self.identity(fd) == identities[index] else { throw ComponentAdapterError.conflict }
            let children = try ProjectEditTarget.entries(in: fd)
            if index == names.count - 1 {
                guard children.isEmpty else { throw ComponentAdapterError.conflict }
            } else {
                guard children.count == 1, children[0].utf8.elementsEqual(names[index + 1].utf8)
                else { throw ComponentAdapterError.conflict }
            }
        }
    }

    /// Remove only the enumerated empty directories, deepest first. Reopen
    /// every remaining edge from the pinned anchor before each rmdir. The OS
    /// refuses a new child even if it arrived after the emptiness check.
    func removeEmpty(in base: Int32, check: () throws -> Void) throws {
        var modified = false
        do {
            for index in names.indices.reversed() {
                let remaining = try Self(Array(names.prefix(index + 1)), Array(identities.prefix(index + 1)))
                try remaining.validate(in: base)
                var opened = [Int32]()
                defer { for fd in opened { close(fd) } }
                try check()
                for offset in 0...index {
                    let child = try Self.openChild(names[offset], in: opened.last ?? base)
                    opened.append(child)
                    guard try Self.identity(child) == identities[offset] else { throw ComponentAdapterError.conflict }
                }
                let parent = index == 0 ? base : opened[index - 1]
                guard unlinkat(parent, names[index], AT_REMOVEDIR) == 0 else {
                    if errno == EINTR || errno == EIO { throw ComponentAdapterError.unknown }
                    throw ComponentAdapterError.conflict
                }
                modified = true
                guard fsync(parent) == 0 else { throw ComponentAdapterError.unknown }
            }
        } catch {
            if modified { throw ComponentAdapterError.unknown }
            throw error
        }
    }
}

extension ProjectEditWitness {
    var directorySlot: String { item.id.uuidString + ".dirs" }

    func stageDirectories(in storage: ComponentFilePin, order: Int) throws -> ProjectEditReceipt {
        guard let ids = source.directoryIDs, let names = source.directoryNames else { throw ProjectIO.changed }
        var receipt = ProjectEditReceipt(order: order, storage: storage, staged: nil)
        if ids.isEmpty {
            let staged = try storage.withParent(recovery: true) {
                try ProjectEditDirectory.stage([directorySlot] + names.dropFirst(), in: $0)
            }
            do {
                try vault.stageDirectory(item: item.id, staged: staged)
            } catch {
                try? storage.withParent(recovery: true) { try staged.removeEmpty(in: $0, check: {}) }
                throw error
            }
            receipt.directoryIDs = staged.identities
        } else {
            receipt.directoryIDs = ids
        }
        return receipt
    }

    func directoryStage(_ receipt: ProjectEditReceipt) throws -> ProjectEditDirectory {
        guard let names = source.directoryNames, let ids = receipt.directoryIDs else { throw ProjectIO.changed }
        return try ProjectEditDirectory([directorySlot] + names.dropFirst(), ids)
    }

    func commitDirectories(_ receipt: ProjectEditReceipt, until: ContinuousClock.Instant,
                           validate: () throws -> Void) throws {
        try unchanged(receipt)
        try source.withDirectoryAnchor(grant: grant) { parent, names in
            func check() throws {
                try validate()
                try source.withDirectoryAnchor(grant: grant) { _, _ in }
                guard ContinuousClock.now < until else { throw CancellationError() }
            }
            if item.kind == .create {
                try receipt.storage.withParent(recovery: true) { base in
                    try directoryStage(receipt).validate(in: base)
                    try FileSaveDisk.vacant(names[0], in: parent)
                    try check()
                    try ProjectEditExchange.commit(from: base, old: directorySlot, to: parent, new: names[0], swap: false)
                }
            } else {
                guard item.kind == .delete, let ids = source.directoryIDs, ids == receipt.directoryIDs else {
                    throw ProjectIO.changed
                }
                try ProjectEditDirectory(names, ids).removeEmpty(in: parent, check: check)
            }
        }
    }

    func verifiedDirectories(_ receipt: ProjectEditReceipt, committed: Bool) throws -> ProjectEditReceipt {
        let resultTarget = try source.directoryOutput(receipt)
        try resultTarget.validate(grant: grant)
        try resultTarget.withDirectoryAnchor(grant: grant) { fd, _ in
            guard fsync(fd) == 0 else { throw ProjectIO.changed }
        }
        try receipt.storage.withParent(recovery: true) { try FileSaveDisk.vacant(directorySlot, in: $0) }
        // Absence alone cannot tell who removed a directory during a crash.
        if item.kind == .delete && !committed {
            guard try vault.deadline(item: item.id) != nil else { throw ProjectIO.uncertain }
        }
        let deadline = try vault.verify(item: item.id, saved: nil, at: .now)
        var result = receipt
        result.verifiedAt = deadline.addingTimeInterval(-86_400)
        result.expires = deadline
        result.status = .verified
        return result
    }
}
