import AidesCore
import Foundation
import Vapor

/// Body bytes live only for this authenticated request. The ordinary result
/// endpoint serializes file metadata, never this type or a host journal entry.
struct ProjectEditProjection: Sendable {
    let file: ProjectEditFile
    let before: String?
    let after: String?

    func readOnly() -> Self {
        guard file.canUndo || file.canRedo else { return self }
        let copy = ProjectEditFile(id: file.id, operation: file.operation, order: file.order,
                                   kind: file.kind, name: file.name, destination: file.destination,
                                   status: file.status, reason: file.reason ?? "unavailable",
                                   added: file.added, removed: file.removed, undone: file.undone,
                                   canUndo: false, canRedo: false, expires: file.expires, action: file.action)
        return .init(file: copy, before: before, after: after)
    }
}

struct ProjectEditResultScope {
    let run: Run
    let grant: ProjectEditGrant
    let editable: Bool
    private let policy: UUID?

    init(run id: UUID, device: UUID, state: ServerState, gateway: OperationGateway) throws {
        try state.requirePairedDevice(device)
        guard let run = state.runs.first(where: { $0.id == id }), run.editSeal != nil,
              let chat = state.app.chats.first(where: { $0.id == run.chatID }),
              let area = chat.areaID, let project = chat.projectID else { throw Abort(.notFound) }
        guard run.handoffID == nil, state.context.mail[id] == nil,
              state.context.forgotten[run.inputMessageID] == nil,
              state.context.requests[id]?.sensitiveReply == nil,
              chat.messages.contains(where: run.matches),
              !chat.messages.contains(where: { ($0.id == id || $0.id == run.inputMessageID) && $0.privateReplyExpiry != nil }),
              let grant = try? gateway.policy.editGrant(project: project, device: device, state: state,
                                                        workspace: gateway.registry.workspace),
              grant.area == area, grant.workspace == state.workspaceID else { throw Abort(.forbidden) }
        self.run = run
        self.grant = grant
        policy = chat.approval?.version
        editable = chat.archivedAt == nil && grant.binding.access.mode != .readOnly
    }

    func contains(_ batch: ProjectEditBatch) -> Bool {
        batch.plan.run == run.id && batch.chat == run.chatID && batch.origin == run.inputMessageID &&
            batch.grant == grant && batch.plan.project == grant.project && batch.plan.device == grant.grantor &&
            batch.plan.items.allSatisfy { grant.binding.access.allows($0.kind, path: $0.name, destination: $0.destination) }
    }

    func permitsReview(_ batch: ProjectEditBatch, state: ServerState) -> Bool {
        guard editable, batch.selected == nil, batch.plan.expires > .now, batch.policy == policy,
              (try? state.requirePairedDevice(batch.requester)) != nil else { return false }
        if batch.action != .apply { return true }
        return run.status == .waiting && run.error == "projectEditApproval" &&
            state.context.requests[run.id]?.editIntent?.revision == grant.binding.revision
    }

    func results(_ batches: [ProjectEditBatch], verified: [ProjectEditProjection], state: ServerState) throws
        -> (summary: ProjectEditResults, details: [ProjectEditProjection]) {
        let history = batches.filter(contains)
        guard let revision = history.map(\.revision).max() else { throw Abort(.notFound) }
        var details = editable ? verified : verified.map { $0.readOnly() }
        var reviews = [ProjectEditReview]()
        for batch in history {
            let plan = batch.plan
            let direction: ProjectEditDirection = switch batch.action {
            case .apply: .apply
            case .undo: .undo
            case .redo: .redo
            }
            let waiting = permitsReview(batch, state: state)
            if waiting {
                reviews.append(.init(id: plan.id, fingerprint: plan.fingerprint, sequence: plan.sequence,
                                     expires: plan.expires, selected: plan.items.map(\.id), action: direction))
            }
            for item in plan.items where item.status != .verified {
                let unavailable = item.status == .pending && !waiting
                let reason = unavailable ? (plan.expires <= .now ? "expired" : "unavailable")
                    : item.status == .pending ? "review" : item.status.rawValue
                let file = ProjectEditFile(id: item.id, operation: plan.id, order: batch.receipts[item.id]?.order ?? 0,
                                           kind: item.kind, name: item.name, destination: item.destination,
                                           status: unavailable ? .unavailable : item.status, reason: reason,
                                           added: nil, removed: nil, undone: false, canUndo: false, canRedo: false,
                                           expires: plan.expires, action: direction)
                details.append(.init(file: file, before: item.before, after: item.after))
            }
        }
        guard Set(details.map(\.file.id)).count == details.count else { throw Abort(.conflict) }
        return (.init(run: run.id, chat: run.chatID, area: grant.area, project: grant.project,
                      target: grant.grantor, binding: grant.binding.revision, revision: revision,
                      files: details.map(\.file), reviews: reviews), details)
    }
}
