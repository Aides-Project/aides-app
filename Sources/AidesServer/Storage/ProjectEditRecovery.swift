import AidesCore
import CryptoKit
import Darwin
import Foundation

/// Private to the executing device. The caller owns the edit journal lease
/// across dispatch, the actual rename, read-back and receipt publication.
/// No path, pin or recovery byte is supplied by a client.
struct ProjectEditRecovery {
    private let directory: URL
    private let workspace: UUID
    private let quota: Int
    private let headroom: UInt64
    private static let lifetime: TimeInterval = 24 * 60 * 60
    private static let itemLimit = 2_048
    private static let indexName = "retention-v1.index"
    private static let invalid = StorageError("Project edit recovery cannot be verified.")
    private static let full = StorageError("Not enough space to retain the project edit.")

    init(directory: URL, workspace: UUID, quota: Int = 256 << 20, headroom: UInt64 = 32 << 20) {
        self.directory = directory
        self.workspace = workspace
        self.quota = quota
        self.headroom = headroom
    }

    private struct Slot: Codable, Equatable {
        let operation: UUID
        let item: UUID
        let pin: ComponentFilePin
        let digest: Data
    }

    private struct DirectoryCandidate: Codable, Equatable {
        let names: [String]
        let identities: [String]
    }

    private struct Entry: Codable, Equatable {
        let operation: UUID
        let projectIdentity: String
        let folderIdentity: String
        let bytes: Int
        let dependencies: [UUID]
        let reserved: Date
        var verified: Date?
        var slot: Slot?
        var candidate: Slot?
        var directoryCandidate: DirectoryCandidate?
        var transferred = false

        var deadline: Date? { verified?.addingTimeInterval(ProjectEditRecovery.lifetime) }
        var charge: Int { max(4096, bytes) }
    }

    private struct Index: Codable, Equatable {
        let workspace: UUID
        var format = 1
        var entries: [UUID: Entry] = [:]
    }

    private func transaction<T>(create: Bool = false, _ body: (inout Index) throws -> T) throws -> T? {
        try ProjectEditJournal.access(directory: directory, workspace: workspace, create: create,
                                      section: .recovery) { journal in
            let bytes = try journal.readData(Self.indexName, limit: 8 << 20)
            let current: Index
            if let bytes {
                let payload = bytes.dropLast(SHA256.Digest.byteCount)
                guard bytes.suffix(SHA256.Digest.byteCount).elementsEqual(SHA256.hash(data: payload)) else {
                    throw Self.invalid
                }
                current = try JSONDecoder().decode(Index.self, from: payload)
            } else {
                current = Index(workspace: workspace)
            }
            guard current.format == 1, current.workspace == workspace, current.entries.count <= Self.itemLimit,
                  current.entries.values.allSatisfy({
                      (0...ProjectEditBudget.hardTotalBytes).contains($0.bytes) &&
                      $0.dependencies.count <= ProjectEditBudget.hardItems
                  }) else { throw Self.invalid }
            var updated = current
            let result = try body(&updated)
            if current != updated {
                var payload = try JSONEncoder().encode(updated)
                payload.append(contentsOf: SHA256.hash(data: payload))
                try journal.saveData(payload, name: Self.indexName, inserting: bytes == nil, limit: 8 << 20)
            }
            return result
        }
    }

    /// Check the entire selection under the outer journal lease before
    /// committing the first file. Each reservation also checks actual free
    /// space again, since unrelated applications can consume the volume.
    func preflight(root: ComponentFilePin, sizes: [Int]) throws {
        guard !sizes.isEmpty else { return }
        _ = try transaction(create: true) { index in try checkCapacity(index, root: root, sizes: sizes) }
    }

    private func checkCapacity(_ index: Index, root: ComponentFilePin, sizes: [Int]) throws {
        guard root.name == nil, sizes.count <= ProjectEditBudget.hardItems,
              sizes.allSatisfy({ (0...ProjectEditBudget.hardTotalBytes).contains($0) })
        else { throw Self.invalid }
        let required = sizes.reduce(0) { $0 + max(4096, $1) }
        let charges = index.entries.values.reduce(required) { $0 + $1.charge }
        guard index.entries.count + sizes.count <= Self.itemLimit, charges <= quota else { throw Self.full }
        let pending = index.entries.values.filter { $0.verified == nil }.reduce(required) { $0 + $1.charge }
        try root.withParent { project in
            try ChatAttachmentFiles.withDirectory(in: directory) { base in
                var a = stat(), b = stat(), capacity = statfs()
                guard fstat(project, &a) == 0, fstat(base, &b) == 0,
                      a.st_dev == b.st_dev, a.st_ino != b.st_ino,
                      fstatfs(base, &capacity) == 0 else { throw Self.invalid }
                let available = capacity.f_bavail.multipliedReportingOverflow(by: UInt64(capacity.f_bsize))
                guard !available.overflow, available.partialValue >= headroom,
                      available.partialValue - headroom >= UInt64(pending) else { throw Self.full }
            }
        }
    }

    /// Charge the complete before/after pair, including space for pending
    /// writes by other items. Physical candidate allocation and fsync precede
    /// the writer's atomic exchange. Never evict live material to make room.
    func reserve(operation: UUID, item: UUID, root: ComponentFilePin, bytes: Int,
                 dependencies: [UUID] = [], now: Date = .now) throws -> ComponentFilePin {
        guard root.name == nil, (0...ProjectEditBudget.hardTotalBytes).contains(bytes),
              dependencies.count <= ProjectEditBudget.hardItems, Set(dependencies).count == dependencies.count
        else { throw Self.invalid }
        guard let result = try transaction(create: true, { index in
            guard index.entries[item] == nil else { throw Self.invalid }
            try checkCapacity(index, root: root, sizes: [bytes])
            for id in dependencies {
                guard let previous = index.entries[id], previous.projectIdentity == root.identity,
                      let deadline = previous.deadline, deadline > now, !previous.transferred,
                      !index.entries.values.contains(where: { $0.dependencies.contains(id) })
                else { throw Self.invalid }
                if let slot = previous.slot { try check(slot) }
            }
            guard let pin = try ComponentFilePin.withRecoveryFolder(
                workspace: directory, workspaceID: workspace, operation: operation, create: true,
                { folder, _, fd in
                    try FileSaveDisk.vacant(Self.name(item), in: fd)
                    return folder
                }
            ) else { throw Self.invalid }
            index.entries[item] = Entry(operation: operation, projectIdentity: root.identity,
                                        folderIdentity: pin.identity, bytes: bytes, dependencies: dependencies,
                                        reserved: now)
            return pin
        }) else { throw Self.invalid }
        return result
    }

    /// Register only a fresh, exact candidate inode before dispatch. Never
    /// register an inverse's incoming original as disposable staged content.
    func stage(item: UUID, pin: ComponentFilePin) throws {
        guard try transaction({ index in
            guard let entry = index.entries[item], entry.verified == nil, entry.dependencies.isEmpty,
                  entry.directoryCandidate == nil, entry.candidate == nil, entry.folderIdentity == pin.identity, pin.size <= entry.bytes
            else { throw Self.invalid }
            index.entries[item]?.candidate = try capture(pin, operation: entry.operation, item: item)
            return true
        }) == true else { throw Self.invalid }
    }

    /// A crash between directory staging and dispatch can leave private
    /// empty folders. A reservation alone does not prove their ownership.
    func stageDirectory(item: UUID, staged: ProjectEditDirectory) throws {
        guard try transaction({ index in
            guard let entry = index.entries[item], entry.verified == nil, entry.candidate == nil,
                  entry.directoryCandidate == nil, staged.names.first == item.uuidString + ".dirs",
                  try ComponentFilePin.withRecoveryFolder(
                    workspace: directory, workspaceID: workspace, operation: entry.operation, create: false,
                    { folder, _, fd in
                        guard folder.identity == entry.folderIdentity else { throw Self.invalid }
                        try staged.validate(in: fd)
                        return true
                    }) == true else { throw Self.invalid }
            index.entries[item]?.directoryCandidate = .init(names: staged.names, identities: staged.identities)
            return true
        }) == true else { throw Self.invalid }
    }

    private func discardDirectory(_ entry: Entry, item: UUID) throws {
        guard let stage = entry.directoryCandidate else { return }
        let candidate = try ProjectEditDirectory(stage.names, stage.identities)
        guard candidate.names.first == item.uuidString + ".dirs" else { throw Self.invalid }
        _ = try ComponentFilePin.withRecoveryFolder(
            workspace: directory, workspaceID: workspace, operation: entry.operation, create: false
        ) { folder, _, fd in
            guard folder.identity == entry.folderIdentity else { throw Self.invalid }
            var info = stat()
            if fstatat(fd, candidate.names[0], &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return }
            try candidate.removeEmpty(in: fd, check: {})
        }
    }

    /// Called only after the writer checked both sides of the rename. A
    /// recovered dispatch may repeat this call, never extend the first lease.
    func verify(item: UUID, saved: ComponentFilePin?, at: Date) throws -> Date {
        guard let deadline = try transaction({ index in
            guard var entry = index.entries[item] else { throw Self.invalid }
            if let deadline = entry.deadline {
                guard entry.slot?.pin == saved else { throw Self.invalid }
                return deadline
            }
            guard at >= entry.reserved else { throw Self.invalid }
            if let saved {
                guard saved != entry.candidate?.pin, saved.size <= entry.bytes,
                      saved.size <= ProjectEditBudget.hardFileBytes else { throw Self.invalid }
                var operation = entry.operation, leaf = item
                if saved.identity != entry.folderIdentity || saved.name != Self.name(item) {
                    // An inverse swap uses the actual predecessor's inode in
                    // place. Transfer its slot, never adopt an arbitrary pin.
                    guard let id = entry.dependencies.first(where: {
                        guard let prior = index.entries[$0]?.slot?.pin else { return false }
                        return prior.identity == saved.identity && prior.name == saved.name && prior.root == saved.root
                    }), let prior = index.entries[id]?.slot, prior.pin != saved else { throw Self.invalid }
                    try requireEmpty(entry, item: item)
                    operation = prior.operation
                    leaf = prior.item
                    index.entries[id]?.transferred = true
                }
                entry.slot = try capture(saved, operation: operation, item: leaf)
            } else {
                try requireEmpty(entry, item: item)
                // Undoing a deletion installs the old inode exclusively. No
                // replacement takes its place in the predecessor's slot.
                for id in entry.dependencies {
                    guard let prior = index.entries[id]?.slot else { continue }
                    if try restored(prior) { index.entries[id]?.transferred = true }
                    else { try check(prior) }
                }
            }
            entry.candidate = nil
            entry.directoryCandidate = nil
            entry.verified = at
            index.entries[item] = entry
            return at.addingTimeInterval(Self.lifetime)
        }) else { throw Self.invalid }
        return deadline
    }

    func deadline(item: UUID) throws -> Date? {
        try transaction { $0.entries[item]?.deadline } ?? nil
    }

    func saved(item: UUID, now: Date = .now) throws -> ComponentFilePin? {
        try transaction { index -> ComponentFilePin? in
            guard let entry = index.entries[item], !entry.transferred,
                  let deadline = entry.deadline, deadline > now, let slot = entry.slot else { return nil }
            try check(slot)
            return slot.pin
        } ?? nil
    }

    /// Only for a proven pre-commit failure. Never remove a file on the
    /// authority of a reservation or a receipt with an uncertain result.
    func abandon(item: UUID) throws {
        _ = try transaction { index in
            guard let entry = index.entries[item] else { return }
            guard entry.verified == nil else { throw Self.invalid }
            if let candidate = entry.candidate { try discard(candidate) }
            try discardDirectory(entry, item: item)
            try requireEmpty(entry, item: item)
            for dependency in entry.dependencies {
                if let slot = index.entries[dependency]?.slot { try check(slot) }
            }
            index.entries[item] = nil
            if !index.entries.values.contains(where: { $0.operation == entry.operation }) {
                try? removeEmptyDirectory(operation: entry.operation, identity: entry.folderIdentity)
            }
        }
    }

    private static func name(_ item: UUID) -> String { item.uuidString + ".txt" }

    private func requireEmpty(_ entry: Entry, item: UUID) throws {
        guard try ComponentFilePin.withRecoveryFolder(
            workspace: directory, workspaceID: workspace, operation: entry.operation, create: false,
            { folder, _, fd in
                guard folder.identity == entry.folderIdentity else { throw Self.invalid }
                try FileSaveDisk.vacant(Self.name(item), in: fd)
                try FileSaveDisk.vacant(item.uuidString + ".dirs", in: fd)
                return true
            }
        ) == true else { throw Self.invalid }
    }

    private func restored(_ slot: Slot) throws -> Bool {
        guard let empty = try ComponentFilePin.withRecoveryFolder(
            workspace: directory, workspaceID: workspace, operation: slot.operation, create: false,
            { folder, _, fd in
                let name = Self.name(slot.item)
                guard folder.identity == slot.pin.identity, folder.root == slot.pin.root,
                      slot.pin.name == name else { throw Self.invalid }
                var info = stat()
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return false }
                guard errno == ENOENT else { throw Self.invalid }
                try FileSaveDisk.vacant(name, in: fd)
                return true
            }
        ) else { throw Self.invalid }
        return empty
    }

    private func capture(_ pin: ComponentFilePin, operation: UUID, item: UUID) throws -> Slot {
        guard pin.name == Self.name(item), (0...ProjectEditBudget.hardFileBytes).contains(pin.size),
              let digest = try ComponentFilePin.withRecoveryFolder(
                workspace: directory, workspaceID: workspace, operation: operation, create: false,
                { folder, _, fd in
                    guard folder.root == pin.root, folder.identity == pin.identity,
                          try FileSaveDisk.pinnedInfo(fd, pin).st_uid == geteuid() else { throw Self.invalid }
                    var hash = SHA256()
                    for start in stride(from: 0, to: pin.size, by: 256 << 10) {
                        let end = min(pin.size, start + (256 << 10))
                        hash.update(data: try pin.chunk(start..<end, recovery: true))
                    }
                    _ = try FileSaveDisk.pinnedInfo(fd, pin)
                    return Data(hash.finalize())
                }
              ) else { throw Self.invalid }
        return Slot(operation: operation, item: item, pin: pin, digest: digest)
    }

    private func check(_ slot: Slot) throws {
        guard try capture(slot.pin, operation: slot.operation, item: slot.item) == slot else { throw Self.invalid }
    }
}

extension ProjectEditRecovery {
    /// Keep the ancestry of both live and uncertain dispatches. Expiry alone
    /// never authorizes deletion of an unverified original. Unresolved leases
    /// stay charged against the quota while the executor reconciles them.
    func purgeExpired(now: Date = .now, holding: Set<UUID>? = nil) throws {
        _ = try transaction { index in
            var keep = Set(index.entries.compactMap { key, value in
                if holding?.contains(key) == true { return key }
                if let deadline = value.deadline { return deadline <= now ? nil : key }
                // Only a successful read of the dispatch ledger can prove
                // this reservation had no unresolved operation.
                return holding != nil && now.timeIntervalSince(value.reserved) >= Self.lifetime ? nil : key
            })
            var pending = Array(keep)
            while let item = pending.popLast() {
                for id in index.entries[item]?.dependencies ?? [] where keep.insert(id).inserted {
                    pending.append(id)
                }
            }
            var directories: [UUID: String] = [:]
            for (id, entry) in index.entries where !keep.contains(id) {
                if entry.verified == nil {
                    do {
                        if let candidate = entry.candidate { try discard(candidate) }
                        try discardDirectory(entry, item: id)
                        try requireEmpty(entry, item: id)
                    } catch { continue }
                } else if !entry.transferred, let slot = entry.slot {
                    // A changed file is quarantined. Continue reclaiming
                    // unrelated, independently verified versions.
                    do { try discard(slot) } catch { continue }
                }
                directories[entry.operation] = entry.folderIdentity
                index.entries[id] = nil
            }
            for entry in index.entries.values {
                directories[entry.operation] = nil
                if let slot = entry.slot { directories[slot.operation] = nil }
            }
            for (operation, identity) in directories {
                try? removeEmptyDirectory(operation: operation, identity: identity)
            }
        }
    }

    private func discard(_ slot: Slot) throws {
        let name = Self.name(slot.item)
        _ = try ComponentFilePin.withRecoveryFolder(
            workspace: directory, workspaceID: workspace, operation: slot.operation, create: false
        ) { folder, _, fd in
            guard folder.identity == slot.pin.identity, folder.root == slot.pin.root,
                  slot.pin.name == name else { throw Self.invalid }
            var current = stat()
            // Already taken back on undo or removed before an interrupted
            // index publish. There is no deletion to perform.
            if fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return }
            try check(slot)
            let original = try FileSaveDisk.pinnedInfo(fd, slot.pin)
            let discard = ".expired-" + UUID().uuidString
            guard renameatx_np(fd, name, fd, discard, UInt32(RENAME_EXCL)) == 0 else { throw Self.invalid }
            // A last-moment replacement must never be unlinked by name.
            guard let moved = try? FileSaveDisk.info(fd, discard), moved.st_uid == geteuid(),
                  FileSaveDisk.stamp(moved) == FileSaveDisk.stamp(original),
                  unlinkat(fd, discard, 0) == 0 else {
                _ = renameatx_np(fd, discard, fd, name, UInt32(RENAME_EXCL))
                throw Self.invalid
            }
            guard fsync(fd) == 0 else { throw Self.invalid }
        }
    }

    private func removeEmptyDirectory(operation: UUID, identity: String) throws {
        _ = try ComponentFilePin.withRecoveryFolder(
            workspace: directory, workspaceID: workspace, operation: operation, create: false
        ) { folder, parent, fd in
            let leaf = operation.uuidString
            var opened = stat(), current = stat()
            guard identity == folder.identity, fstat(fd, &opened) == 0,
                  fstatat(parent, leaf, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
                  unlinkat(parent, leaf, AT_REMOVEDIR) == 0, fsync(parent) == 0 else { throw Self.invalid }
        }
    }
}
