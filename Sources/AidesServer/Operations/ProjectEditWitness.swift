import AidesCore
import Darwin
import Foundation

/// All file identities, including the candidate inode, are durable before
/// commit. Neither a matching pathname nor matching text proves a write.
struct ProjectEditWitness {
    let grant: ProjectEditGrant
    let item: ProjectEditItem
    let source: ProjectEditTarget
    let destination: ProjectEditTarget?
    let predecessor: UUID?
    let incoming: ComponentFilePin?
    let vault: ProjectEditRecovery
    let workspace: URL

    init(batch: ProjectEditBatch, index: Int, workspace: URL) throws {
        let entry = batch.plan.items[index]
        guard let target = batch.targets[entry.id] else { throw ProjectIO.changed }
        grant = batch.grant
        item = entry
        source = target
        destination = batch.destinations[entry.id]
        predecessor = batch.predecessors[entry.id]
        incoming = batch.incoming[entry.id]
        self.workspace = workspace
        vault = ProjectEditRecovery(directory: workspace, workspace: grant.workspace)
    }

    func preflight() throws {
        try source.validate(grant: grant)
        try destination?.validate(grant: grant)
        if let pin = source.pin {
            try source.withParent(grant: grant) { parent, name in
                guard try FileSaveDisk.pinnedInfo(parent, pin).st_uid == geteuid(),
                      faccessat(parent, name, W_OK, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw ComponentAdapterError.conflict
                }
            }
        }
        if let predecessor {
            guard let deadline = try vault.deadline(item: predecessor), deadline > .now,
                  try vault.saved(item: predecessor) == incoming else { throw ProjectIO.changed }
        }
    }

    var slot: String { incoming?.name ?? item.id.uuidString + ".txt" }

    func prepare(operation: UUID, order: Int) throws -> ProjectEditReceipt {
        try preflight()
        let reserved = try vault.reserve(operation: operation, item: item.id, root: grant.root,
                                         bytes: item.beforeBytes + item.afterBytes,
                                         dependencies: predecessor.map { [$0] } ?? [])
        do {
            if item.directoryPaths != nil {
                return try stageDirectories(in: reserved, order: order)
            }
            if let incoming {
                try check(incoming, text: item.after)
                guard let id = UUID(uuidString: incoming.root.lastPathComponent),
                      let folder = try ComponentFilePin.withRecoveryFolder(
                        workspace: workspace, workspaceID: grant.workspace, operation: id,
                        create: false, { folder, _, _ in folder }),
                      folder.root == incoming.root, folder.identity == incoming.identity
                else { throw ProjectIO.changed }
                return ProjectEditReceipt(order: order, storage: folder, staged: incoming)
            }
            let pin = try reserved.withParent(recovery: true) { fd -> ComponentFilePin? in
                guard item.kind == .create || item.kind == .modify else { return nil }
                guard let text = item.after, let digest = item.afterDigest else { throw ProjectIO.changed }
                let draft = try FileSaveDisk.Draft(parent: fd)
                defer { draft.discard() }
                try draft.write(Data(text.utf8))
                if let pin = source.pin { try draft.preserveMetadata(of: pin) }
                let stamp = try draft.verify(size: item.afterBytes, digest: digest)
                try draft.install(parent: fd, name: slot, verified: stamp, replacing: nil)
                let staged = try reserved.child(slot, at: fd)
                guard try FileSaveDisk.stamp(FileSaveDisk.pinnedInfo(fd, staged)) == stamp else {
                    throw ProjectIO.changed
                }
                try check(staged, text: text)
                try vault.stage(item: item.id, pin: staged)
                return staged
            }
            return ProjectEditReceipt(order: order, storage: reserved, staged: pin)
        } catch {
            try? vault.abandon(item: item.id)
            throw error
        }
    }

    func abandon(_ receipt: ProjectEditReceipt? = nil) {
        if item.directoryPaths != nil, item.kind == .create, let receipt {
            try? receipt.storage.withParent(recovery: true) { fd in
                try directoryStage(receipt).removeEmpty(in: fd, check: {})
            }
        }
        // The recovery index verifies ownership, detaches the candidate
        // exclusively, then rechecks its identity before removal.
        try? vault.abandon(item: item.id)
    }

    /// Pin.chunk has its own smaller limit. Never truncate the comparison for
    /// a manually reviewed large file. Verify the empty-file identity as well.
    private func check(_ pin: ComponentFilePin, text: String?) throws {
        guard let text, pin.size == text.utf8.count, pin.name == slot else { throw ProjectIO.changed }
        let data = Data(text.utf8)
        for start in stride(from: 0, to: data.count, by: 256 << 10) {
            let range = start..<min(data.count, start + (256 << 10))
            guard try pin.chunk(range, recovery: true) == data[range] else { throw ProjectIO.changed }
        }
        try pin.withParent(recovery: true) { _ in }
    }

    func unchanged(_ receipt: ProjectEditReceipt) throws {
        try receipt.storage.withParent(recovery: true) { fd in
            if item.directoryPaths != nil {
                if item.kind == .create { try directoryStage(receipt).validate(in: fd) }
                else { try FileSaveDisk.vacant(directorySlot, in: fd) }
            } else if let staged = receipt.staged {
                guard staged.identity == receipt.storage.identity, staged.root == receipt.storage.root else {
                    throw ProjectIO.changed
                }
                try check(staged, text: item.after)
            } else {
                try FileSaveDisk.vacant(slot, in: fd)
            }
        }
        try preflight()
    }

    // A rename changes ctime. Bind the resulting object to the full input
    // stamp except ctime, then compare all bytes against the immutable plan.
    private func confirm(_ pin: ComponentFilePin, prior: ComponentFilePin?, recovery: Bool) throws {
        try pin.withParent(recovery: recovery) { fd in
            let actual = try FileSaveDisk.stamp(FileSaveDisk.pinnedInfo(fd, pin))
            guard prior?.version?.hasPrefix(actual + ":") == true, fsync(fd) == 0 else { throw ProjectIO.changed }
        }
    }

    /// Read-only proof for an ambiguous dispatch. The new target may now
    /// belong to someone else. Check only the original inode and all bytes,
    /// without finalizing the receipt or consuming the recovery reservation.
    func original(_ receipt: ProjectEditReceipt) throws -> Data {
        guard item.status == .unknown, receipt.status == .unknown,
              let prior = source.pin, let text = item.before,
              text.utf8.count == item.beforeBytes, item.beforeBytes <= ProjectEditBudget.hardFileBytes,
              LocalImport.digest(Data(text.utf8)) == item.beforeDigest,
              item.beforeDigest == source.digest else { throw ProjectIO.changed }
        if item.kind == .move, let destination {
            let (moved, current) = try ProjectEditTarget.read(grant: grant, path: destination.path.value)
            guard moved.parents == destination.parents, let pin = moved.pin,
                  current.utf8.elementsEqual(text.utf8) else { throw ProjectIO.changed }
            try confirm(pin, prior: prior, recovery: false)
        } else {
            guard item.kind == .modify || item.kind == .delete,
                  let operation = UUID(uuidString: receipt.storage.root.lastPathComponent),
                  try ComponentFilePin.withRecoveryFolder(workspace: workspace, workspaceID: grant.workspace,
                      operation: operation, create: false, { folder, _, fd in
                          guard folder == receipt.storage else { throw ProjectIO.changed }
                          let original = try folder.child(slot, at: fd)
                          try check(original, text: text)
                          try confirm(original, prior: prior, recovery: true)
                          return true
                      }) == true else { throw ProjectIO.changed }
        }
        return Data(text.utf8)
    }

    func verified(_ receipt: ProjectEditReceipt, committed: Bool = false) throws -> ProjectEditReceipt {
        if item.directoryPaths != nil { return try verifiedDirectories(receipt, committed: committed) }
        var result = receipt
        if item.kind == .delete || item.kind == .move {
            let empty = try ProjectEditTarget.vacant(grant: grant, path: item.name)
            guard empty.parents == source.parents else { throw ProjectIO.changed }
            try empty.withParent(grant: grant) { fd, _ in
                guard fsync(fd) == 0 else { throw ProjectIO.changed }
            }
        }
        if let after = item.after {
            let (target, text) = try ProjectEditTarget.read(grant: grant, path: item.destination ?? item.name)
            guard target.parents == (destination ?? source).parents, let pin = target.pin,
                  target.digest == item.afterDigest, text.utf8.elementsEqual(after.utf8) else { throw ProjectIO.changed }
            try confirm(pin, prior: receipt.staged ?? source.pin, recovery: false)
            result.pin = pin
        }
        try receipt.storage.withParent(recovery: true) { fd in
            if item.kind == .modify || item.kind == .delete {
                let saved = try receipt.storage.child(slot, at: fd)
                try check(saved, text: item.before)
                try confirm(saved, prior: source.pin, recovery: true)
                result.recovery = saved
            } else {
                try FileSaveDisk.vacant(slot, in: fd)
                guard fsync(fd) == 0 else { throw ProjectIO.changed }
            }
        }
        let deadline = try vault.verify(item: item.id, saved: result.recovery, at: .now)
        result.verifiedAt = deadline.addingTimeInterval(-86_400)
        result.expires = deadline
        result.status = .verified
        return result
    }
}
