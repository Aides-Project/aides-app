import AidesCore
import Darwin
import Foundation

extension OperationGateway {
    /// Called synchronously by the store only after persisting dispatch. A
    /// permit is minted for one item, never for the entire approved batch.
    func applyEdit(_ permit: ProjectEditPermit, state: ServerState) throws -> ProjectEditResult {
        do {
            try permit.validate(in: state)
            let record = permit.record
            let recovery = try editRecoveryRoot(record)
            guard recovery.identity != record.root.identity else { throw ComponentAdapterError.denied }
            return try record.root.withParent { project in
                try recovery.withParent(recovery: true) { storage in
                    let disk = ProjectEditDisk(permit: permit, recovery: recovery, project: project, storage: storage)
                    return try disk.apply(in: state)
                }
            }
        } catch ComponentAdapterError.unknown {
            return .init(status: .unknown, reason: "unknown")
        } catch ComponentAdapterError.failed {
            return .init(status: .failed, reason: "disk")
        } catch is CancellationError {
            return .init(status: .failed, reason: "cancelled")
        } catch {
            return .init(status: .conflict, reason: "conflict")
        }
    }
}

/// One project-visible rename per item. On replacement the original inode
/// (including metadata) lands directly in the private recovery slot. Undo
/// uses that same inode, not a reconstruction from the diff or the client.
private struct ProjectEditDisk {
    let permit: ProjectEditPermit
    let recovery: ComponentFilePin
    let project: Int32
    let storage: Int32
    private var item: ProjectEditItem { permit.item }
    private var root: ComponentFilePin { permit.record.root }
    private var slot: String { item.id.uuidString + ".txt" }

    func apply(in state: ServerState) throws -> ProjectEditResult {
        let before = try bytes(item.before, size: item.beforeBytes, digest: item.beforeDigest)
        let after = try bytes(item.after, size: item.afterBytes, digest: item.afterDigest)
        let original = permit.record.pins[item.id]
        guard (original == nil) == (item.kind == .create),
              (before == nil) == (item.kind == .create), (after == nil) == (item.kind == .delete),
              (item.destination != nil) == (item.kind == .move),
              item.kind != .move || before == after else { throw ComponentAdapterError.denied }

        let incoming: ComponentFilePin?
        if item.kind == .create || item.kind == .modify {
            if permit.record.plan.undoOf != nil {
                guard let prior = permit.record.results[item.id], prior.status == .verified,
                      let saved = prior.recovery else { throw ComponentAdapterError.conflict }
                incoming = saved
            } else {
                guard let after, let digest = item.afterDigest else { throw ComponentAdapterError.denied }
                incoming = try stage(after, digest: digest)
            }
        } else { incoming = nil }

        var attempted = false
        defer {
            // Only discard our own uncommitted staged bytes, never an
            // exchanged original, a previous recovery or an uncertain result.
            if !attempted, permit.record.plan.undoOf == nil, let incoming,
               (try? FileSaveDisk.pinnedInfo(storage, incoming)) != nil {
                _ = unlinkat(storage, slot, 0)
            }
        }
        return try FileSaveDisk.commitLock.withLock {
            try recovery.withParent(recovery: true) { _ in }
            if item.kind == .delete { try FileSaveDisk.vacant(slot, in: storage) }
            // Includes the case-folded vacancy check for moves and creates.
            try permit.validate(in: state)
            let staged = try incoming.map { try check($0, recovery, storage, slot, after) }
            // POSIX rename checks the parent, so a writable directory alone
            // must not turn a read-only source into an editable document.
            if original != nil, faccessat(project, item.name, W_OK, AT_SYMLINK_NOFOLLOW) != 0 {
                throw ComponentAdapterError.conflict
            }
            let source = try original.map { try check($0, root, project, item.name, before) }
            try Task.checkCancellation()
            let output = item.destination ?? item.name
            let swap = item.kind == .modify
            let from = incoming == nil ? project : storage
            let old = incoming == nil ? item.name : slot
            let to = item.kind == .delete ? storage : project
            let new = item.kind == .delete ? slot : output
            attempted = true
            guard renameatx_np(from, old, to, new, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
                let error = errno
                if error == EIO || error == EINTR { throw ComponentAdapterError.unknown }
                attempted = false
                if [EEXIST, ENOENT, ENOTDIR, EISDIR, ELOOP].contains(error) { throw ComponentAdapterError.conflict }
                throw ComponentAdapterError.failed
            }
            // No throwing path below this point may report 'not applied'.
            // Keep both sides on any ambiguity; the ledger blocks a retry.
            do {
                guard fsync(from) == 0, from == to || fsync(to) == 0 else { throw ComponentAdapterError.unknown }
                try root.withParent { _ in }
                try recovery.withParent(recovery: true) { _ in }
                if !swap {
                    var missing = stat()
                    guard fstatat(from, old, &missing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                        throw ComponentAdapterError.unknown
                    }
                }
                let pin = try after.map { try readBack(root, project, output, $0, staged ?? source) }
                let saved = try (swap || item.kind == .delete)
                    ? readBack(recovery, storage, slot, before, source) : nil
                return .init(status: .verified, pin: pin, recovery: saved)
            } catch {
                throw ComponentAdapterError.unknown
            }
        }
    }

    private func bytes(_ text: String?, size: Int, digest: String?) throws -> Data? {
        guard let text else {
            guard size == 0, digest == nil else { throw ComponentAdapterError.denied }
            return nil
        }
        let data = Data(text.utf8)
        guard data.count == size, size <= ProjectEditChoice.fileLimit, !data.contains(0),
              LocalImport.digest(data) == digest else { throw ComponentAdapterError.denied }
        return data
    }

    private func stage(_ data: Data, digest: String) throws -> ComponentFilePin {
        let draft = try FileSaveDisk.Draft(parent: storage)
        defer { draft.discard() }
        try draft.write(data)
        let stamp = try draft.verify(size: data.count, digest: digest)
        try draft.install(parent: storage, name: slot, verified: stamp, replacing: nil)
        return try readBack(recovery, storage, slot, data, stamp)
    }

    private func check(_ pin: ComponentFilePin, _ dir: ComponentFilePin, _ fd: Int32,
                       _ name: String, _ data: Data?) throws -> String {
        guard let data, pin.name == name, pin.root.path == dir.root.path, pin.identity == dir.identity,
              pin.size == data.count, try pin.chunk(0..<pin.size, recovery: dir.identity == recovery.identity) == data else {
            throw ComponentAdapterError.conflict
        }
        return try FileSaveDisk.stamp(FileSaveDisk.pinnedInfo(fd, pin))
    }

    private func readBack(_ dir: ComponentFilePin, _ fd: Int32, _ name: String,
                          _ data: Data?, _ stamp: String?) throws -> ComponentFilePin {
        let pin = try dir.child(name, at: fd)
        guard try check(pin, dir, fd, name, data) == stamp else { throw ComponentAdapterError.conflict }
        return pin
    }
}
