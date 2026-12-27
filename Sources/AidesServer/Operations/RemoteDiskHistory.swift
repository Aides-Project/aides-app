import AidesCore
import Foundation

/// Work sent only over the existing paired resource channel. No caller can
/// supply paths, replacement bytes, a grant, or a recovery reference here.
struct RemoteDiskHistory: Codable, Sendable {
    enum Action: Codable, Sendable {
        case summary
        case original(ProjectEditOriginalRequest)
        case page(Int, UUID, Int)
        case reverse(ProjectEditReverseRequest)
        case replay(ProjectEditReviewRequest)
        case commit(ProjectEditReviewRequest)
        case decide(ProjectEditReviewRequest, ProjectEditIntent?)
    }

    let scope: ProjectEditHistoryScope
    let members: Set<String>
    let action: Action

    // Compare historical requesters without exporting the device roster.
    static func member(_ device: UUID, run: UUID) -> String {
        LocalImport.digest(Data((run.uuidString + device.uuidString).utf8))
    }

    func permits(_ batch: ProjectEditBatch) -> Bool {
        scope.permitsReview(batch) && members.contains(Self.member(batch.requester, run: scope.run))
    }
}

/// A fresh routine reversal may be completed only within the same host
/// request. Status, page, duplicate requests and historical reads never arm it.
struct RemoteHistoryReply: Codable, Sendable {
    let summary: ProjectEditResults
    let detail: ProjectEditPage?
    let automatic: Bool
    var settled: [UUID]?
}

extension RemoteEditDisk {
    func summary(_ intent: ProjectEditIntent, batches: [ProjectEditBatch], journal: ProjectEditJournal) throws
        -> ProjectEditResults {
        let scope = ProjectEditHistoryScope(run: intent.task, chat: intent.chat, origin: intent.origin,
                                            editable: true, setting: intent.setting, waiting: true)
        let command = RemoteDiskHistory(scope: scope,
            members: [RemoteDiskHistory.member(intent.device, run: intent.task)], action: .summary)
        return try historyReply(command, batches: batches, journal: journal, automatic: false).summary
    }

    func performHistory(_ command: RemoteDiskHistory, journal: ProjectEditJournal,
                        batches: [ProjectEditBatch]) throws -> Data {
        let scope = command.scope
        guard journal.workspace == grant.workspace, grant.workspace == job.workspace, grant.binding == job.binding,
              grant.project == job.project, grant.area == job.area,
              command.members.contains(RemoteDiskHistory.member(job.requester, run: scope.run)),
              batches.contains(where: { $0.action == .apply && scope.contains($0, grant: grant) }),
              batches.allSatisfy({ $0.action != .apply || $0.remoteAdmission?.selection == job.selection }),
              batches.allSatisfy({ $0.plan.run != scope.run || scope.contains($0, grant: grant) }) else {
            throw ProjectIO.changed
        }
        var automatic = false
        var latest = batches
        switch command.action {
        case .summary, .page: break
        case .original(let request):
            return try AppJSON.encoder().encode(scope.original(request, batches: batches, grant: grant, workspace: directory))
        case .reverse(let request):
            let prepared = try gateway.prepareReversal(scope: scope, grant: grant, request: request,
                                                      batches: batches, device: job.requester, journal: journal)
            automatic = prepared?.rule == .routine
            latest = try history(journal)
        case .replay(let request):
            let choice = ProjectEditDecision(id: request.id, fingerprint: request.fingerprint,
                                             sequence: request.sequence, selected: request.selected)
            guard scope.editable, batches.contains(where: { scope.contains($0, grant: grant) &&
                $0.decision == choice && $0.approver == job.requester
            }) else { throw ProjectIO.changed }
        case .commit(let request):
            try resolve(command, request: request, automatic: true, intent: nil, journal: journal, batches: batches)
            latest = try history(journal)
        case .decide(let request, let intent):
            try resolve(command, request: request, automatic: false, intent: intent, journal: journal, batches: batches)
            latest = try history(journal)
        }
        return try AppJSON.encoder().encode(historyReply(command, batches: latest, journal: journal, automatic: automatic))
    }

    private func resolve(_ command: RemoteDiskHistory, request: ProjectEditReviewRequest,
                         automatic: Bool, intent: ProjectEditIntent?,
                         journal: ProjectEditJournal, batches: [ProjectEditBatch]) throws {
        let scope = command.scope
        let current = batches.filter { scope.contains($0, grant: grant) }
        guard scope.editable, var batch = current.first(where: { $0.plan.id == request.id }) else {
            throw ProjectIO.changed
        }
        let decision = ProjectEditDecision(id: request.id, fingerprint: request.fingerprint,
                                           sequence: request.sequence, selected: request.selected)
        if batch.selected != nil {
            guard !automatic, batch.decision == decision, batch.approver == job.requester else {
                throw ProjectIO.changed
            }
            return
        }
        let items = batch.plan.items.map(\.id)
        guard current.map(\.revision).max() == request.revision, command.permits(batch),
              request.fingerprint == batch.plan.fingerprint, request.sequence == batch.plan.sequence,
              request.selected.count == Set(request.selected).count, Set(request.selected).isSubset(of: items)
        else { throw ProjectIO.changed }
        if batch.action == .apply {
            guard !automatic, let intent, intent.chat == scope.chat, intent.task == scope.run,
                  intent.origin == scope.origin, intent.device == batch.requester,
                  intent.setting == scope.setting, intent.workspace == grant.workspace, intent.area == grant.area,
                  intent.project == grant.project, intent.target == grant.grantor, intent.revision == grant.binding.revision,
                  try ProjectToolEdit.step(run: scope.run, operation: request.id) != nil else { throw ProjectIO.changed }
            try decide(&batch, intent: intent, decision: decision, journal: journal)
            return
        }
        guard intent == nil, !automatic || (batch.requester == job.requester && request.selected == items)
        else { throw ProjectIO.changed }
        if request.selected.isEmpty {
            try execute(&batch, decision: decision, journal: journal) { try Task.checkCancellation() }
            return
        }
        let reversal = try gateway.recheckReversal(batch, selected: request.selected, setting: scope.setting,
                                                   automatic: automatic, journal: journal)
        try execute(&batch, decision: automatic ? nil : decision, journal: journal, validate: reversal.check)
    }

    private func historyReply(_ command: RemoteDiskHistory, batches: [ProjectEditBatch],
                              journal: ProjectEditJournal, automatic: Bool) throws -> RemoteHistoryReply {
        let scope = command.scope
        guard batches.allSatisfy({ $0.plan.run != scope.run || scope.contains($0, grant: grant) }) else {
            throw ProjectIO.changed
        }
        let chains = try gateway.editChains(run: scope.run, batches: batches, grant: grant)
        let verified = chains.map {
            ProjectEditProjection(file: $0.file, before: $0.steps.first?.item.before, after: $0.steps.last?.item.after)
        }
        let available = journal.availableEdits(verified, batches: batches)
        let records = try scope.results(batches, grant: grant, verified: available, review: command.permits)
        var detail: ProjectEditPage?
        if case .page(let revision, let file, let offset) = command.action {
            guard revision == records.summary.revision, let entry = records.details.first(where: { $0.file.id == file })
            else { throw ProjectIO.changed }
            detail = try ProjectLineDiff.page(before: entry.before, after: entry.after, file: file,
                                              revision: revision, offset: offset)
        }
        let settled = batches.filter { batch in
            batch.action == .apply && scope.contains(batch, grant: grant) && batch.selected != nil &&
                !batch.plan.items.isEmpty && batch.plan.items.allSatisfy {
                    $0.status != .pending && $0.status != .dispatched && $0.status != .unavailable
                }
        }
        return .init(summary: records.summary, detail: detail, automatic: automatic,
                     settled: scope.waiting ? settled.map(\.plan.id) : nil)
    }
}
