import AidesCore
import Foundation
import Vapor

extension ProjectEditAccess {
    /// An old one-way receipt may still be displayed. Never accept an offer
    /// to act on it from a peer that predates the inverse-permission check.
    func coversRemoteResult(_ file: ProjectEditFile) -> Bool {
        if file.canUndo || file.canRedo || file.status == .pending {
            return allows(file.kind, path: file.name, destination: file.destination)
        }
        return coversRecord(file.kind, path: file.name, destination: file.destination)
    }
}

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
                                   canUndo: false, canRedo: false, expires: file.expires, action: file.action,
                                   directoryPaths: file.directoryPaths)
        return .init(file: copy, before: before, after: after)
    }
}

struct ProjectEditResultScope {
    let run: Run
    let grant: ProjectEditGrant
    let history: ProjectEditHistoryScope
    var editable: Bool { history.editable }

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
        if let save = run.weeklySave {
            try run.checkAuthority(state.context.requests[id])
            guard grant.binding.revision == save.request.binding, grant.grantor == save.request.target else {
                throw Abort(.forbidden)
            }
            // An uncommitted preview remains a report, not project data.
            if run.status != .completed || run.weeklyWriteVerified != true {
                guard try save.request.read(in: state, device: device, directory: gateway.registry.workspace)
                    .attempt == save.sourceAttempt else { throw Abort(.forbidden) }
            }
        }
        self.run = run
        self.grant = grant
        let waiting = run.status == .waiting && run.error == "projectEditApproval" &&
            (state.context.requests[run.id]?.editIntent ?? run.weeklySave?.intent)?.revision == grant.binding.revision
        history = .init(run: run.id, chat: run.chatID, origin: run.inputMessageID,
                        editable: chat.archivedAt == nil && grant.binding.access.mode != .readOnly,
                        setting: chat.approval, waiting: waiting)
    }

    func contains(_ batch: ProjectEditBatch) -> Bool {
        history.contains(batch, grant: grant)
    }

    func permitsReview(_ batch: ProjectEditBatch, state: ServerState) -> Bool {
        if batch.action == .apply {
            guard batch.plan.id == (try? state.waitingEditID(run.id)) else { return false }
            if let pin = state.context.requests[run.id] {
                do { guard try pin.steering.editStamp() == batch.steeringStamp else { return false } }
                catch { return false }
            }
        }
        return history.permitsReview(batch) && (try? state.requirePairedDevice(batch.requester)) != nil
    }

    func results(_ batches: [ProjectEditBatch], verified: [ProjectEditProjection], state: ServerState) throws
        -> (summary: ProjectEditResults, details: [ProjectEditProjection]) {
        try history.results(batches, grant: grant, verified: verified) { permitsReview($0, state: state) }
    }
}

/// No message, credentials, local folder or server state crosses to the file
/// owner. The host revalidates this projection for every dispatch and permit.
struct ProjectEditHistoryScope: Codable, Equatable, Sendable {
    let run, chat, origin: UUID
    let editable: Bool
    let setting: ApprovalSetting?
    let waiting: Bool

    func contains(_ batch: ProjectEditBatch, grant: ProjectEditGrant) -> Bool {
        batch.plan.run == run && batch.chat == chat && batch.origin == origin &&
            batch.grant == grant && batch.plan.project == grant.project && batch.plan.device == grant.grantor &&
            batch.plan.items.allSatisfy {
                grant.binding.access.coversRecord($0.kind, path: $0.name, destination: $0.destination)
            }
    }

    func permitsReview(_ batch: ProjectEditBatch) -> Bool {
        editable && batch.selected == nil && batch.plan.expires > .now && batch.policy == setting?.version &&
            (batch.action != .apply || waiting) && batch.plan.items.allSatisfy {
                batch.grant.binding.access.allows($0.kind, path: $0.name, destination: $0.destination)
            }
    }

    func results(_ batches: [ProjectEditBatch], grant: ProjectEditGrant, verified: [ProjectEditProjection],
                 now: Date = .now, review: (ProjectEditBatch) -> Bool) throws
        -> (summary: ProjectEditResults, details: [ProjectEditProjection]) {
        let history = batches.filter { contains($0, grant: grant) }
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
            let waiting = review(batch)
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
                                           expires: item.status == .unknown ? batch.expires : plan.expires,
                                           action: direction, directoryPaths: item.directoryPaths)
                details.append(.init(file: file, before: item.before, after: item.after))
            }
        }
        guard Set(details.map(\.file.id)).count == details.count else { throw Abort(.conflict) }
        // Unresolved dispatches remain quarantined for safety. Their private
        // journal must not become an indefinite alternative download path.
        let visible = details.filter {
            $0.file.status != .unknown || ($0.file.expires ?? .distantPast) > now
        }
        return (.init(run: run, chat: chat, area: grant.area, project: grant.project,
                      target: grant.grantor, binding: grant.binding.revision, revision: revision,
                      files: details.map(\.file), reviews: reviews), visible)
    }
}
