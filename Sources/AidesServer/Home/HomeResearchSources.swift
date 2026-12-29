import AidesCore
import AidesExecution
import Foundation
import Vapor

/// Additional limits on a workspace read. A signed search hit identifies
/// a message, but doesn't grant its use by this device or model.
struct HomeResearchReader: Sendable {
    let device: UUID
    let draft: OptionsRequest
    let route: ChatModelRoute
    let target: TaskBasis.Model

    fileprivate init(in state: ServerState, destination: UUID, device: UUID, modelID: UUID) throws {
        try state.requirePairedDevice(device)
        guard let chat = state.app.chats.first(where: { $0.id == destination && $0.archivedAt == nil }),
              let model = state.app.models.first(where: { $0.id == modelID }),
              model.kind == .chatGPT, model.endpoint == ChatGPTPlan.resource,
              state.app.canUse(model, interactively: false), let route = ChatModelRoute(model, in: state.app),
              route.method == .chatGPTSubscription, route.connectionID != nil, route.credentialRevision != nil
        else { throw Abort(.conflict) }
        let scope = try state.resolve(chat)
        guard !state.homeMemoryPaused(scope),
              scope.areaID.map({ state.components.pausedAreas?.contains($0) }) != true else { throw Abort(.forbidden) }
        self.device = device
        draft = OptionsRequest(chat)
        self.route = route
        target = .init(model)
    }

    func permits(_ run: Run, chat: Chat, in state: ServerState) -> Bool {
        guard run.status == .completed, run.chatID != draft.id, run.handoffID == nil, run.hadComponentReview != true,
              run.approvedCloud, run.modelID == route.modelID, run.cloudCredentialRevision == route.credentialRevision,
              let prior = state.context.requests[run.id], prior.basisVersion == 1, prior.deviceID == device,
              prior.connectionID == route.connectionID, prior.credentialRevision == route.credentialRevision,
              prior.basis?.approvedCloud == true, prior.basis?.target == target, prior.basis?.method == route.method,
              prior.editIntent == nil, prior.projectWork == nil, prior.deviceTurn?.action == nil,
              prior.queuedAfter == nil, prior.steeredReplyID == nil,
              let trace = state.context.traces[run.id], trace.approved, trace.calls > 0, !trace.restricted,
              trace.completedAtRevision != nil,
              trace.localHistory == nil, trace.localMemory == nil, state.context.forgotten[run.id] == nil,
              let scope = state.homeFactGrant(run, in: chat), !state.homeMemoryPaused(scope) else { return false }
        return prior.steering.sequence == 0
    }

    static func accepts(_ text: String) -> Bool {
        // An older successful reply is not permission to re-send a message
        // with an unresolved restriction. Check both discovery and handoff.
        text.utf8.count <= 4096 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !TurnOmission.needsCloudRangeReview(text, prior: [], messageOnly: false)
    }

    fileprivate func material(_ source: WorkspaceSource, in state: ServerState,
                              pin: ContextRequest?) throws -> HomeResearchMaterial {
        guard source.kind == .message, source.position == MessageRole.user.rawValue, !source.localOnly,
              let run = state.runs.first(where: { $0.inputMessageID == source.id && $0.chatID == source.chat }),
              let chat = state.app.chats.first(where: { $0.id == run.chatID }), permits(run, chat: chat, in: state),
              let original = state.homeFactScope(run, in: chat) else { throw Abort(.conflict) }
        if let pin {
            try state.validateWorkspaceSource(source, for: pin)
        } else {
            try state.validateWorkspaceSource(source)
            // An approval bit alone does not prove the original ever left
            // this host. Verify the successful handoff before issuing or
            // accepting the review. The accepted pin binds its signed pair.
            guard let attempt = state.context.requests[run.id]?.attemptID,
                  state.context.calls.values.contains(where: {
                      $0.taskID == run.id && $0.attemptID == attempt && $0.purpose == .reply &&
                      $0.modelID == run.modelID && $0.dispatchedAt != nil && $0.receivedAt != nil
                  }) else { throw Abort(.conflict) }
        }
        let text = chat.messages[original.inputIndex].text
        guard Self.accepts(text) else { throw Abort(.conflict) }
        let title = MemoryWorkspaceAdapter().researchTitle(chat, in: state)
        try CloudBoundary.validate(title + "\n" + text)
        return .init(source: source, title: title, text: text)
    }
}

extension ServerState {
    func researchMaterials(_ sources: [WorkspaceSource], for destination: UUID, device: UUID,
                           route: ChatModelRoute, pin: ContextRequest? = nil) throws -> [HomeResearchMaterial] {
        guard sources.count == 2, sources[0].id != sources[1].id else { throw Abort(.badRequest) }
        if let pin {
            guard pin.deviceID == device, pin.scope.chatID == destination, pin.homeResearch?.route == route,
                  pin.selection?.workspaceSources == sources else { throw Abort(.conflict) }
        } else if homeAgent?.settings.enabled == false { throw Abort(.forbidden) }
        let reader = try HomeResearchReader(in: self, destination: destination, device: device, modelID: route.modelID)
        guard reader.route == route else { throw Abort(.conflict) }
        // A comparison is indivisible. No substitution, clipping or fallback to the other message.
        do { return try sources.map { try reader.material($0, in: self, pin: pin) } }
        catch { throw Abort(.conflict, reason: "Review both original messages and the recipient again.") }
    }

    /// Resuming a paused path must not revive an earlier confirmation. Use
    /// ordered values, including the nil epochs of scopes never paused.
    func researchEpoch(_ sources: [WorkspaceSource]) throws -> String {
        struct Stamp: Encodable {
            let source: WorkspaceSource
            let epochs: [UUID?]
            let area: UUID?
        }
        guard sources.count == 2, sources[0].id != sources[1].id else { throw Abort(.badRequest) }
        let stamps = try sources.map { source -> Stamp in
            guard let chat = app.chats.first(where: { $0.id == source.chat && $0.archivedAt == nil }),
                  let scope = try? resolve(chat), scope.workspaceID == source.workspace, scope.areaID == source.area,
                  scope.projectID == source.project, !homeMemoryPaused(scope),
                  scope.areaID.map({ components.pausedAreas?.contains($0) }) != true else { throw Abort(.conflict) }
            return Stamp(source: source, epochs: scope.path.map { automaticEpochs?[$0] },
                         area: scope.areaID.flatMap { components.areaEpochs?[$0] })
        }
        return try TaskBasis.fingerprint(stamps)
    }
}

extension AidesService {
    func researchSources(_ input: HomeResearchSourceRequest, device: UUID) async throws -> [HomeResearchMaterial] {
        let query = input.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(query.count) else { throw Abort(.badRequest) }
        let before = await store.snapshot()
        guard before.workspaceID == input.workspaceID, before.homeAgent?.settings.enabled != false else {
            throw Abort(.conflict)
        }
        let reader = try HomeResearchReader(in: before, destination: input.chatID, device: device, modelID: input.modelID)
        let search = WorkspaceSearchRequest(workspace: input.workspaceID, draft: reader.draft, query: query,
                                            kind: .message, limit: 8)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        let page = try await gateway.searchWorkspace(search, caller: .page(device: device, draft: reader.draft),
                                                     in: before, research: reader)
        let current = await store.snapshot()
        guard current.workspaceID == input.workspaceID, current.homeAgent?.settings.enabled != false,
              before.contextRevision == current.contextRevision else { throw Abort(.conflict) }
        let latest = try HomeResearchReader(in: current, destination: input.chatID, device: device, modelID: input.modelID)
        guard latest.route == reader.route, latest.target == reader.target else { throw Abort(.conflict) }
        return page.hits.compactMap { hit in
            guard let material = try? latest.material(hit.source, in: current, pin: nil),
                  material.title.utf8.elementsEqual(hit.title.utf8) else { return nil }
            return material
        }
    }
}
