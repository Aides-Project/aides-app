import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Vapor

/// The workspace locator is not a ticket to start a comparison. A search
/// signs a separate address for this reader, destination and subscription.
/// Neither address can be substituted for the other at the wire boundary.
private struct ResearchAddress {
    let device: UUID
    let destination: UUID
    let route: ChatModelRoute
    let key: SymmetricKey

    init(_ state: ServerState, device: UUID, destination: UUID, route: ChatModelRoute) throws {
        guard let bytes = state.workspaceSourceKey, bytes.count == 32 else { throw Abort(.conflict) }
        self.device = device
        self.destination = destination
        self.route = route
        key = SymmetricKey(data: bytes)
    }

    private func payload(_ source: WorkspaceSource, in state: ServerState) throws -> Data {
        let digest = try TaskBasis.fingerprint([
            device.uuidString, destination.uuidString, TaskBasis.fingerprint(route),
            TaskBasis.fingerprint(state.researchStamp(source.unsigned))
        ])
        return Data(("home-comparison-source-v1/" + digest).utf8)
    }

    func issue(_ source: WorkspaceSource, in state: ServerState) throws -> WorkspaceSource {
        var signed = source.unsigned
        let tag = HMAC<SHA256>.authenticationCode(for: try payload(source, in: state), using: key)
        signed.signature = Data(tag).base64EncodedString()
        return signed
    }

    func resolve(_ source: WorkspaceSource, in state: ServerState) throws -> WorkspaceSource {
        guard source.signature.utf8.count == 44, let tag = Data(base64Encoded: source.signature),
              tag.base64EncodedString() == source.signature,
              HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: try payload(source, in: state), using: key)
        else { throw Abort(.conflict) }
        return try WorkspaceSourceAuth(state).issue(source.unsigned)
    }
}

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
              let prior = state.context.requests[run.id], prior.basisVersion == 1,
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
        // Availability still requires a signed source, a successful handoff
        // on the same account and another explicit review of both originals.
        text.utf8.count <= 4096 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (try? CloudBoundary.validate(text)) != nil
    }

    fileprivate func material(_ source: WorkspaceSource, presenting address: WorkspaceSource, in state: ServerState,
                              pin: ContextRequest?, legacy: Bool = false) throws -> HomeResearchMaterial {
        guard source.kind == .message, source.position == MessageRole.user.rawValue, !source.localOnly,
              source.unsigned == address.unsigned, source.intervalOnly == nil, source.confirmedChatStart == nil,
              let run = state.runs.first(where: { $0.inputMessageID == source.id && $0.chatID == source.chat }),
              !legacy || state.context.requests[run.id]?.deviceID == device,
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
        return .init(source: address, title: title, text: text)
    }
}

extension ServerState {
    /// Only after verifying the Home addresses may ordinary source validation
    /// and the existing no-discovery frozen selection use workspace locators.
    func researchLocators(_ sources: [WorkspaceSource], for destination: UUID, device: UUID,
                          route: ChatModelRoute) throws -> [WorkspaceSource] {
        let address = try ResearchAddress(self, device: device, destination: destination, route: route)
        return try sources.map { try address.resolve($0, in: self) }
    }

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
        do {
            if let pin {
                guard let epoch = pin.homeResearch?.sourceEpoch else { throw Abort(.conflict) }
                // Earlier receipts committed to ordinary workspace locators.
                // Preserve their original same-device ceiling, never upgrade
                // those locators into fresh search results.
                if try researchEpoch(sources) == epoch {
                    return try sources.map { try reader.material($0, presenting: $0, in: self, pin: pin, legacy: true) }
                }
                let address = try ResearchAddress(self, device: device, destination: destination, route: route)
                let reviewed = try sources.map { try address.issue($0, in: self) }
                guard try researchEpoch(reviewed) == epoch else { throw Abort(.conflict) }
                return try zip(sources, reviewed).map { try reader.material($0, presenting: $1, in: self, pin: pin) }
            }
            let locators = try researchLocators(sources, for: destination, device: device, route: route)
            return try zip(locators, sources).map { try reader.material($0, presenting: $1, in: self, pin: nil) }
        }
        catch { throw Abort(.conflict, reason: "Review both original messages and the recipient again.") }
    }

    fileprivate struct ResearchStamp: Encodable {
        let source: WorkspaceSource
        let epochs: [UUID?]
        let area: UUID?
    }

    fileprivate func researchStamp(_ source: WorkspaceSource) throws -> ResearchStamp {
        guard let chat = app.chats.first(where: { $0.id == source.chat && $0.archivedAt == nil }),
              let scope = try? resolve(chat), scope.workspaceID == source.workspace, scope.areaID == source.area,
              scope.projectID == source.project, !homeMemoryPaused(scope),
              scope.areaID.map({ components.pausedAreas?.contains($0) }) != true else { throw Abort(.conflict) }
        return ResearchStamp(source: source, epochs: scope.path.map { automaticEpochs?[$0] },
                             area: scope.areaID.flatMap { components.areaEpochs?[$0] })
    }

    /// Resuming a paused path must not revive an earlier confirmation. Use
    /// ordered values, including the nil epochs of scopes never paused.
    func researchEpoch(_ sources: [WorkspaceSource]) throws -> String {
        guard sources.count == 2, sources[0].id != sources[1].id else { throw Abort(.badRequest) }
        return try TaskBasis.fingerprint(sources.map(researchStamp))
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
        let address = try ResearchAddress(current, device: device, destination: input.chatID, route: latest.route)
        return page.hits.compactMap { hit in
            guard let locator = try? address.issue(hit.source, in: current),
                  let material = try? latest.material(hit.source, presenting: locator, in: current, pin: nil),
                  material.title.utf8.elementsEqual(hit.title.utf8) else { return nil }
            return material
        }
    }
}
