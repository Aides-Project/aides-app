import AidesCore
import Foundation

extension ServerState {
    // Validate read-only inspections as well as live commits. In particular,
    // an import or retry cannot remove the migration stamp or write an old
    // restriction into the new format after startup.
    func validateComponentStorage(after previous: ServerState?) throws {
        if let previous, previous.schemaVersion >= Self.componentSchema,
           schemaVersion < previous.schemaVersion || schemaVersion > Self.componentEditSchema {
            throw StorageError("The workspace permissions format cannot be downgraded or replaced.")
        }
        if schemaVersion == Self.componentSchema || schemaVersion == Self.componentEditSchema {
            let editing = schemaVersion == Self.componentEditSchema
            guard components.pauseMigrationVersion == 1,
                  components.pausedAreas == nil, components.memberPauses == nil,
                  editing ? editRevisions?.isEmpty == false : editRevisions == nil && editFolders == nil else {
                throw StorageError("Inconsistent component permissions. The workspace was preserved.")
            }
        } else if components.pauseMigrationVersion != nil {
            throw StorageError("Unexpected component migration in an older workspace.")
        }
    }
}

extension StateStore where State == ServerState {
    func bootstrapComponentMembership(registry: ComponentRegistry) async throws {
        let original = snapshot()
        try original.validateComponentStorage(after: nil)
        if original.schemaVersion == ServerState.componentSchema ||
            original.schemaVersion == ServerState.componentEditSchema {
            if original.components.areaMembers != nil || original.bindings?.isEmpty == false {
                try update { $0.migrateComponentMembership() }
            }
            return
        }
        // Synchronous on this store's actor. The state row, private rows,
        // revision and paired-client invalidation commit together. update()
        // publishes neither a snapshot nor an observer wakeup on rollback.
        do {
            let revoked = try update { state -> Set<UUID> in
                try Task.checkCancellation()
                var operations = Set<UUID>()
                guard state.schemaVersion == ServerState.currentSchema || state.schemaVersion == ServerState.editSchema,
                      state.app.revision < Int.max, (state.contextRevision ?? 0) < Int.max - 1,
                      try state.migratePausedComponents(registry: registry, revoke: { operations = $0 }) else {
                    throw StorageError("Incomplete component permissions migration.")
                }
                state.schemaVersion = state.schemaVersion == ServerState.editSchema
                    ? ServerState.componentEditSchema : ServerState.componentSchema
                state.contextRevision = (state.contextRevision ?? 0) + 1
                state.context.replyRevision = nil
                state.revise()
                try Task.checkCancellation()
                return operations
            }
            if !revoked.isEmpty {
                await ServiceApprovals.shared.invalidate(self, operations: revoked)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StorageError("Component permissions could not be upgraded. The previous restrictions were preserved. Check workspace storage and restart Aides to retry.")
        }
    }
}
