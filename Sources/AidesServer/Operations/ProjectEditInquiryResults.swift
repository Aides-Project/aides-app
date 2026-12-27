import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// The caller supplies the question, never a candidate source, directory
    /// or filename. Recheck both turns even after a question was answered.
    fileprivate func inquiryScope(_ id: UUID, device: UUID, gateway: OperationGateway) throws -> ProjectEditResultScope {
        try requirePairedDevice(device)
        guard let index = runs.firstIndex(where: { $0.id == id }),
              let source = runs[index].projectEditHistory,
              context.traces[id]?.completedAtRevision != nil,
              editInquiryLanguage(runs[index]) != nil, priorEdit(for: index) == source,
              let chat = app.chats.first(where: { $0.id == runs[index].chatID }),
              let scope = try? resolve(chat), context.requests[id]?.accepts(scope) == true,
              chat.messages.contains(where: { $0.id == id && $0.role == .assistant && $0.privateReplyExpiry == nil })
        else { throw Abort(.notFound) }
        let result = try ProjectEditResultScope(run: source, device: device, state: self, gateway: gateway)
        let intent = context.requests[source]?.editIntent ?? result.run.weeklySave?.intent
        guard result.run.chatID == chat.id, result.grant.area == scope.areaID,
              result.grant.project == scope.projectID,
              result.grant.binding.revision == intent?.revision,
              result.grant.grantor == intent?.target else { throw Abort(.forbidden) }
        return result
    }
}

extension StateStore where State == ServerState {
    func editHistory(_ id: UUID, device: UUID) async throws -> ProjectEditResults {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        let scope = try snapshot().inquiryScope(id, device: device, gateway: gateway)
        let history = scope.history
        let grant = scope.grant
        guard grant.remoteSelection != nil else {
            return try history.recalledEdits(grant: grant, directory: storageDirectory)
        }
        let data = try await gateway.sendRemoteEdit(grant: grant, device: device, store: self,
            payload: AppJSON.encoder().encode(RemoteDiskCommand.recall(history))) { live, item, seal in
            guard item == nil, seal == nil else { throw ProjectIO.changed }
            let current = try live.inquiryScope(id, device: device, gateway: gateway)
            guard current.grant == grant, current.history == history else { throw ProjectIO.changed }
        }
        let live = snapshot()
        let current = try live.inquiryScope(id, device: device, gateway: gateway)
        let result = try AppJSON.decoder().decode(ProjectEditResults.self, from: data)
        let probe = RemoteDiskHistory(scope: history, members: RemoteDiskHistory.members(live, run: history.run),
                                      action: .summary)
        try probe.check(.init(summary: result, detail: nil, automatic: false), grant: grant)
        guard current.grant == grant, current.history == history, result.reviews.isEmpty,
              result.files.allSatisfy({
                  $0.status == .verified && $0.action == .apply && !$0.canUndo && !$0.canRedo &&
                      ($0.expires ?? .distantPast) > .now && $0.reason == nil
              }) else { throw ProjectIO.changed }
        return result
    }
}

extension ProjectEditHistoryScope {
    /// Metadata only. In particular, do not probe current file contents to
    /// determine undo availability or invoke recovery for an incomplete run.
    func recalledEdits(grant: ProjectEditGrant, directory: URL, now: Date = .now) throws -> ProjectEditResults {
        let result = try ProjectEditJournal.access(directory: directory, workspace: grant.workspace,
                                                    create: false) { journal -> ProjectEditResults in
            try grant.validateLocalRoot(workspace: directory)
            let batches = try journal.recallBatches(project: grant.project).filter { $0.grant == grant }
            let own = batches.filter { $0.plan.run == run }
            guard let revision = own.map(\.revision).max(), own.allSatisfy({ contains($0, grant: grant) }),
                  own.contains(where: { $0.action == .apply }) else { throw Abort(.notFound) }
            let lineage = try ProjectEditLineage(batches: batches, grant: grant, now: now)
            let files = lineage.history(run: run).compactMap { segment -> ProjectEditFile? in
                let first = segment.first, last = segment.last
                guard let expires = segment.head.receipt.expires, expires > now,
                      first.item.directoryPaths != nil || last.item.destination != nil ||
                        first.item.beforeDigest != last.item.afterDigest else { return nil }
                let diff = ProjectLineDiff(before: first.item.before, after: last.item.after, includeRows: false)
                let counted = first.item.directoryPaths == nil && !diff.replacedRange
                return .init(id: segment.id, operation: first.batch.plan.id, order: first.receipt.order,
                             kind: segment.kind, name: first.item.name, destination: last.item.destination,
                             status: .verified, reason: nil, added: counted ? diff.added : nil,
                             removed: counted ? diff.removed : nil, undone: segment.undone,
                             canUndo: false, canRedo: false, expires: expires, action: .apply,
                             directoryPaths: first.item.directoryPaths)
            }
            return .init(run: run, chat: chat, area: grant.area, project: grant.project, target: grant.grantor,
                         binding: grant.binding.revision, revision: revision, files: files, reviews: [])
        }
        guard let result else { throw Abort(.notFound) }
        return result
    }
}
