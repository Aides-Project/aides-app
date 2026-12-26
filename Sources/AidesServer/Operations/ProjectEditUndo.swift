import AidesCore
import Darwin
import Foundation

extension OperationGateway {
    /// A preview never consumes the original decision or mutates a project.
    /// Only host receipts, never client-supplied paths or bytes, can seed it.
    func prepareEditUndo(_ record: ProjectEditRecord, device: UUID, state: ServerState,
                         excluding: Set<UUID> = []) throws -> ProjectEditRecord {
        let original = try reviewEdits(record, device: device, state: state)
        guard original.undoOf == nil, original.recoveryExpires > .now,
              let decision = record.decision, decision.id == original.id,
              !original.items.contains(where: { $0.status == .dispatched || $0.status == .pending }) else {
            throw ProjectIO.unavailable
        }
        var items = [ProjectEditItem](), pins = [UUID: ComponentFilePin]()
        let vault = EditRecovery(workspace: registry.workspace, record: record)
        for item in original.items.reversed() where item.status == .verified {
            try Task.checkCancellation()
            guard decision.selected.contains(item.id), let result = record.results[item.id],
                  result.status == .verified else { throw ProjectIO.changed }
            var inverse = try item.inverse()
            do {
                guard !excluding.contains(item.id) else { throw ProjectIO.changed }
                try record.root.withParent { parent in
                    if let vacant = inverse.kind == .create ? inverse.name : inverse.destination {
                        try FileSaveDisk.vacant(vacant, in: parent)
                    }
                    if inverse.kind != .create {
                        try verifyEditObject(result.pin, in: record.root, name: inverse.name,
                                             size: inverse.beforeBytes, digest: inverse.beforeDigest)
                    } else if result.pin != nil { throw ProjectIO.changed }
                }
                if inverse.kind == .create || inverse.kind == .modify {
                    guard let root = try? vault.root(create: false),
                          (try? verifyEditObject(result.recovery, in: root, name: item.id.uuidString + ".txt",
                                                 size: inverse.afterBytes, digest: inverse.afterDigest)) != nil else {
                        throw ProjectIO.missing
                    }
                }
                pins[item.id] = result.pin
            } catch {
                inverse.status = .unavailable
                inverse.reason = (error as? ProjectIO) == .missing ? "unreadable" : "conflict"
            }
            items.append(inverse)
        }
        guard !items.isEmpty else { throw ProjectIO.unavailable }
        return try reverseEdits(record, device: device, state: state, items: items, pins: pins)
    }

    /// The writer calls this only after validating a dispatched permit.
    func editRecoveryRoot(_ record: ProjectEditRecord) throws -> ComponentFilePin {
        guard record.plan.recoveryExpires > .now else { throw ProjectIO.unavailable }
        let vault = EditRecovery(workspace: registry.workspace, record: record)
        return try record.root.withParent { project in
            let root = try vault.root(create: true)
            try root.withParent { folder in
                var a = stat(), b = stat()
                guard fstat(project, &a) == 0, fstat(folder, &b) == 0,
                      a.st_dev == b.st_dev, a.st_ino != b.st_ino else { throw ProjectIO.unavailable }
            }
            return root
        }
    }

    /// Original and inverse receipts expire independently. Never recursively
    /// remove the folder: a crash may have left an unacknowledged original.
    func purgeEditRecovery(_ record: ProjectEditRecord) throws {
        guard record.plan.recoveryExpires <= .now else { return }
        try FileSaveDisk.commitLock.withLock {
            do {
                try EditRecovery(workspace: registry.workspace, record: record).purge(record)
            } catch ProjectIO.missing { return }
        }
    }
}

private extension ProjectEditItem {
    func inverse() throws -> ProjectEditItem {
        let operation: ProjectEditKind = switch kind {
        case .create: .delete
        case .delete: .create
        case .modify: .modify
        case .move: .move
        }
        guard (kind == .move) == (destination != nil) else { throw ProjectIO.changed }
        return ProjectEditItem(id: id, kind: operation, name: destination ?? name,
                               destination: kind == .move ? name : nil,
                               before: after, after: before, beforeDigest: afterDigest, afterDigest: beforeDigest,
                               beforeBytes: afterBytes, afterBytes: beforeBytes, status: .pending)
    }
}

private func verifyEditObject(_ pin: ComponentFilePin?, in root: ComponentFilePin, name: String,
                              size: Int, digest: String?) throws {
    guard let pin, pin.root.path == root.root.path, pin.identity == root.identity, pin.name == name,
          (0...ProjectEditChoice.fileLimit).contains(size), pin.size == size, let digest,
          try LocalImport.digest(pin.chunk(0..<size)) == digest else { throw ProjectIO.changed }
}

/// Open each directory relative to a verified descriptor. Only the writer
/// creates directories. Reading a missing recovery area must remain read-only.
private struct EditRecovery {
    let workspace: URL
    let path: [String]

    init(workspace: URL, record: ProjectEditRecord) {
        self.workspace = workspace
        path = ["Projects", ".edit-recovery", record.workspace.uuidString,
                (record.plan.undoOf ?? record.plan.id).uuidString]
    }

    func root(create: Bool) throws -> ComponentFilePin {
        try access(create: create) { root, _, _ in root }
    }

    private func access<T>(create: Bool, _ body: (ComponentFilePin, Int32, Int32) throws -> T) throws -> T {
        try ChatAttachmentFiles.withDirectory(in: workspace) { directory in
            var descriptors = [Int32]()
            defer { for fd in descriptors { close(fd) } }
            var url = workspace
            for part in path {
                let parent = descriptors.last ?? directory
                if create, mkdirat(parent, part, 0o700) != 0, errno != EEXIST { throw ProjectIO.unavailable }
                let fd = openat(parent, part, O_CLOEXEC | O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard fd >= 0 else { throw errno == ENOENT ? ProjectIO.missing : ProjectIO.changed }
                descriptors.append(fd)
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
                      info.st_mode & 0o777 == 0o700 else { throw ProjectIO.changed }
                url.append(path: part, directoryHint: .isDirectory)
            }
            let root = try ComponentFilePin.choose(url, directory: true)
            guard let folder = descriptors.last, let parent = descriptors.dropLast().last,
                  try ComponentFilePin.directoryID(folder) == root.identity else { throw ProjectIO.changed }
            return try body(root, parent, folder)
        }
    }

    func purge(_ record: ProjectEditRecord) throws {
        try access(create: false) { root, parent, folder in
            for item in record.plan.items where item.status == .verified {
                let name = item.id.uuidString + ".txt"
                guard let result = record.results[item.id], result.status == .verified,
                      let pin = result.recovery,
                      (try? verifyEditObject(pin, in: root, name: name, size: item.beforeBytes,
                                             digest: item.beforeDigest)) != nil,
                      let info = try? FileSaveDisk.pinnedInfo(folder, pin) else { continue }
                // Quarantine before unlinking so even a last-moment name swap
                // cannot destroy a foreign file. Never clobber on rollback.
                let discard = ".expired-" + UUID().uuidString
                guard renameatx_np(folder, name, folder, discard, UInt32(RENAME_EXCL)) == 0 else {
                    throw ProjectIO.unavailable
                }
                guard let moved = try? FileSaveDisk.info(folder, discard),
                      FileSaveDisk.stamp(moved) == FileSaveDisk.stamp(info),
                      unlinkat(folder, discard, 0) == 0 else {
                    _ = renameatx_np(folder, discard, folder, name, UInt32(RENAME_EXCL))
                    throw ProjectIO.changed
                }
            }
            guard let leaf = path.last else { return }
            var entry = stat(), opened = stat()
            guard fstatat(parent, leaf, &entry, AT_SYMLINK_NOFOLLOW) == 0, fstat(folder, &opened) == 0,
                  entry.st_dev == opened.st_dev, entry.st_ino == opened.st_ino else { throw ProjectIO.changed }
            if unlinkat(parent, leaf, AT_REMOVEDIR) != 0, errno != ENOTEMPTY, errno != ENOENT {
                throw ProjectIO.unavailable
            }
        }
    }
}
