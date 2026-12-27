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
    private static let indexName = "retention-v1.json"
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

    private struct Entry: Codable, Equatable {
        let operation: UUID
        let projectIdentity: String
        let folderIdentity: String
        let bytes: Int
        let dependencies: [UUID]
        let reserved: Date
        var verified: Date?
        var slot: Slot?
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
            let current = try bytes.map { try JSONDecoder().decode(Index.self, from: $0) } ?? Index(workspace: workspace)
            guard current.format == 1, current.workspace == workspace, current.entries.count <= Self.itemLimit,
                  current.entries.values.allSatisfy({
                      (0...ProjectEditBudget.hardTotalBytes).contains($0.bytes) &&
                      $0.dependencies.count <= ProjectEditBudget.hardItems
                  }) else { throw Self.invalid }
            var updated = current
            let result = try body(&updated)
            if current != updated {
                try journal.saveData(JSONEncoder().encode(updated), name: Self.indexName,
                                     inserting: bytes == nil, limit: 8 << 20)
            }
            return result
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
            let charges = index.entries.values.reduce(max(4096, bytes)) { $0 + $1.charge }
            guard index.entries.count < Self.itemLimit, charges <= quota else { throw Self.full }
            for id in dependencies {
                guard let previous = index.entries[id], previous.projectIdentity == root.identity,
                      let deadline = previous.deadline, deadline > now, !previous.transferred,
                      !index.entries.values.contains(where: { $0.dependencies.contains(id) })
                else { throw Self.invalid }
                if let slot = previous.slot { try check(slot) }
            }
            let pending = index.entries.values.filter { $0.verified == nil }.reduce(max(4096, bytes)) { $0 + $1.charge }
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
                guard saved.size <= entry.bytes, saved.size <= ProjectEditBudget.hardFileBytes else { throw Self.invalid }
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
            }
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
            try requireEmpty(entry, item: item)
            for dependency in entry.dependencies {
                if let slot = index.entries[dependency]?.slot { try check(slot) }
            }
            index.entries[item] = nil
        }
    }

    private static func name(_ item: UUID) -> String { item.uuidString + ".txt" }

    private func requireEmpty(_ entry: Entry, item: UUID) throws {
        guard try ComponentFilePin.withRecoveryFolder(
            workspace: directory, workspaceID: workspace, operation: entry.operation, create: false,
            { folder, _, fd in
                guard folder.identity == entry.folderIdentity else { throw Self.invalid }
                try FileSaveDisk.vacant(Self.name(item), in: fd)
                return true
            }
        ) == true else { throw Self.invalid }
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
