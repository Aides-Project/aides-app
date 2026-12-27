import AidesCore
import Foundation
import Vapor

extension ProjectEditHistoryScope {
    /// Caller holds the execution owner's journal lease. An unknown result
    /// remains quarantined after export. A save-as is never a retry or undo.
    func original(_ request: ProjectEditOriginalRequest, batches: [ProjectEditBatch],
                  grant: ProjectEditGrant, workspace: URL, now: Date = .now) throws -> ProjectEditOriginal {
        let history = batches.filter { contains($0, grant: grant) }
        guard grant.binding.revision == request.binding, grant.grantor == request.target,
              request.revision == history.map(\.revision).max(),
              let batch = history.first(where: { $0.receipts[request.file] != nil }),
              batch.selected?.contains(request.file) == true, batch.expires > now,
              let index = batch.plan.items.firstIndex(where: { $0.id == request.file && $0.status == .unknown }),
              let digest = batch.plan.items[index].beforeDigest,
              let receipt = batch.receipts[request.file] else { throw ProjectIO.changed }
        try grant.validateLocalRoot(workspace: workspace)
        let witness = try ProjectEditWitness(batch: batch, index: index, workspace: workspace)
        let deadline = min(batch.expires, try witness.vault.deadline(item: request.file) ?? batch.expires)
        guard deadline > now else { throw ProjectIO.changed }
        let bytes = try FileSaveDisk.commitLock.withLock { try witness.original(receipt) }
        let result = ProjectEditOriginal(request: request, run: run, expires: deadline, digest: digest, bytes: bytes)
        guard result.matches(request, run: run) else { throw ProjectIO.changed }
        return result
    }
}

extension StateStore where State == ServerState {
    func editOriginal(_ run: UUID, device: UUID, request: ProjectEditOriginalRequest) async throws -> ProjectEditOriginal {
        let state = snapshot()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        let scope = try ProjectEditResultScope(run: run, device: device, state: state, gateway: gateway)
        let grant = scope.grant
        guard grant.binding.revision == request.binding, grant.grantor == request.target else { throw Abort(.conflict) }
        if grant.remoteSelection != nil {
            let job = RemoteDiskHistory(scope: scope.history, members: RemoteDiskHistory.members(state, run: run),
                                        action: .original(request))
            let data = try await gateway.sendRemoteEdit(grant: grant, device: device, store: self,
                payload: AppJSON.encoder().encode(RemoteDiskCommand.history(job))) { live, item, fingerprint in
                try job.validate(live, gateway: gateway, grant: grant, device: device, item: item, fingerprint: fingerprint)
            }
            try job.validate(snapshot(), gateway: gateway, grant: grant, device: device, item: nil, fingerprint: nil)
            let reply = try AppJSON.decoder().decode(ProjectEditOriginal.self, from: data)
            guard reply.matches(request, run: run) else { throw ProjectIO.changed }
            return reply
        }
        let result = try ProjectEditJournal.access(directory: storageDirectory, workspace: grant.workspace,
                                                    create: false) { journal in
            let batches = try journal.batches(project: grant.project).filter { $0.grant == grant }
            guard batches.allSatisfy({ $0.plan.run != run || scope.contains($0) }) else { throw ProjectIO.changed }
            return try scope.history.original(request, batches: batches, grant: grant, workspace: storageDirectory)
        }
        guard let result else { throw Abort(.notFound) }
        return result
    }
}
