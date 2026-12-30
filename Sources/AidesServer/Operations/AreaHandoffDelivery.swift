import AidesCore
import Foundation
import Vapor

extension OperationGateway {
    /// A waiting delivery has no claim yet. Attach one only after explicit
    /// target-side selection. Never infer cloud approval from the source run.
    func startHandoff(_ id: UUID, deviceID: UUID, modelID: UUID, approveCloud: Bool,
                      expectedRoute: ChatModelRoute? = nil, store: StateStore<ServerState>) async throws -> UUID {
        try await store.update { state in
            _ = try policy.page(deviceID, in: state)
            guard let record = state.handoffs?.records[id], record.workspaceID == state.workspaceID else {
                throw Abort(.notFound)
            }
            try state.requirePairedDevice(record.deviceID)
            if let run = state.runs.first(where: { $0.id == record.targetTaskID }) {
                guard run.handoffID == id, run.modelID == modelID, run.approvedCloud == approveCloud,
                      run.handoffDigest == (try record.digest()) else { throw Abort(.conflict) }
                return run.id
            }
            guard record.status.needsInput,
                  let target = state.app.chats.firstIndex(where: { $0.id == record.targetChatID }),
                  (state.app.chats[target].modelID ?? state.app.settings.defaultModelID) == modelID,
                  let model = state.app.models.first(where: { $0.id == modelID }),
                  let route = ChatModelRoute(model, in: state.app),
                  approveCloud == !model.kind.isLocal, expectedRoute == route || (expectedRoute == nil && !approveCloud)
            else { throw Abort(.conflict, reason: "Review the destination model and its connection again.") }
            let status = try state.admitHandoff(record, target: target, confirmed: route)
            guard status == .delivered else {
                throw Abort(.conflict, reason: "Review the target permissions and model for this request.")
            }
            state.handoffs?.records[id]?.status = .delivered
            state.handoffs?.records[id]?.updatedAt = .now
            state.context.replyRevision = nil
            state.revise()
            return record.targetTaskID
        }
    }
}

extension ServerState {
    mutating func admitHandoff(_ record: AreaHandoffRecord, target: Int,
                               confirmed: ChatModelRoute?) throws -> AreaHandoffStatus {
        // A matching signed workspace locator alone does not issue a transfer.
        // Only the destination of a pre-existing record may take a queue slot.
        guard let saved = handoffs?.records[record.id], try saved.digest() == record.digest(),
              saved.status == record.status, saved.receipt == nil,
              saved.status.needsInput || saved.status == .delivered,
              app.chats.indices.contains(target), app.chats[target].id == record.targetChatID,
              !runs.contains(where: { $0.id == record.targetTaskID || $0.handoffID == record.id }) else {
            throw ObsoleteAttempt()
        }
        try validateHandoffEndpoints(saved)
        let chat = app.chats[target]
        guard let selected = chat.modelID ?? app.settings.defaultModelID,
              let model = app.models.first(where: { $0.id == selected && app.canUse($0, interactively: true) })
        else { return .needsModel }
        let source = record.proposal.source
        if !model.kind.isLocal {
            guard !source.localOnly else { return .needsModel }
            guard confirmed?.modelID == selected, confirmed?.available(in: app) == true else { return .needsAuthorization }
        }
        guard let message = chat.messages.first(where: { $0.id == record.targetMessageID }),
              let pin = context.requests[record.sourceTaskID] else { throw ObsoleteAttempt() }
        var selection: TurnSelection?
        if let id = source.binding {
            guard let binding = try? activeBinding(id), binding.kind == .connector, connectionEnabled(for: id),
                  binding.area == record.targetAreaID, binding.generation == source.generation,
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == chat.projectID }),
                  model.kind.isLocal || binding.eligible, !binding.manual || confirmed != nil else {
                return .needsAuthorization
            }
            var choice = TurnSelection(revision: contextRevision ?? 0)
            choice.modelID = model.id
            choice.connectionID = app.cloudConnection(for: model)?.id
            choice.credentialRevision = app.cloudConnection(for: model)?.credentialRevision
            choice.approved = [id]
            choice.lookup = !model.kind.isLocal
            selection = choice
        }
        // The original initiator and locale are provenance. No source model,
        // old selection, cloud use, preference or unrelated target is copied.
        // Mail belongs to the workspace server. Its vault principal need not
        // be a currently paired desktop and must never be used as one.
        let targetDevice = record.proposal.action == .markRead ? nil : source.device
        let input = NewMessage(text: message.text, modelID: model.id, approveCloud: !model.kind.isLocal,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                               targetDevice: targetDevice, senderDescription: pin.deviceTurn?.initiatorInfo,
                               componentTimeZone: pin.componentTimeZone, componentLocale: pin.componentLocale,
                               expectedRoute: confirmed)
        // Stage the frozen task separately. A denied action still leaves a
        // visible delivery, with neither a partial Run nor an orphaned request.
        var candidate = self
        try candidate.enqueueMessage(message, input: input, replyID: record.targetTaskID, deviceID: record.deviceID,
                                     scope: resolve(chat), model: model, hostInfo: .current, handoff: record)
        if case .markRead = record.proposal.action {
            guard let request = candidate.context.requests[record.targetTaskID],
                  (try? MailHandoff.authorize(record, request: request, in: candidate)) != nil
            else { return .needsAuthorization }
        }
        if record.proposal.action.calendar {
            guard let id = source.binding, let binding = bindings?.first(where: { $0.id == id }),
                  let package = installed?[binding.component], let basis = candidate.context.requests[record.targetTaskID]?.basis,
                  basis.allows(binding, package: package),
                  let actions = try? ComponentContextRead.available(binding, package: package, state: candidate,
                                                                     basis: basis, offset: 0),
                  Set(["list", "schedule", "commit"]).isSubset(of: Set(actions.map(\.id))) else {
                return .needsAuthorization
            }
        }
        self = candidate
        return .delivered
    }
}
