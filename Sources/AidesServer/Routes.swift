import AidesCore
#if DEBUG
import AidesExecution
private enum FixtureSubmission: StorageKey { typealias Value = String }
#endif
import Foundation
import Vapor

/// Only a bearer can establish this identity. Its digest also pins the
/// credential generation across an await, even if the device ID is retained.
struct WorkspaceSession: Sendable, Equatable {
    @TaskLocal static var current: WorkspaceSession?
    let workspace: UUID
    let device: UUID
    let credential: String

    func validate(in state: ServerState) throws {
        guard workspace == state.workspaceID, state.tokenOwners[credential] == device,
              state.app.devices.contains(where: { $0.id == device }) else {
            throw Abort(.unauthorized, reason: "Pair this device to continue.")
        }
    }
}

extension AidesService {
    func authenticatedSession(_ request: Request) async throws -> WorkspaceSession {
        guard let token = request.headers.bearerAuthorization?.token, token.utf8.count == 64 else {
            throw Abort(.unauthorized, reason: "Pair this device to continue.")
        }
        let credential = Host.digest(token)
        let state = await store.snapshot()
        guard let workspace = state.workspaceID, let device = state.tokenOwners[credential] else {
            throw Abort(.unauthorized, reason: "Pair this device to continue.")
        }
        let session = WorkspaceSession(workspace: workspace, device: device, credential: credential)
        try session.validate(in: state)
        if let pinned = WorkspaceSession.current, pinned != session { throw Abort(.unauthorized) }
        return session
    }
}

private struct SelfRevoked: StorageKey { typealias Value = Bool }

/// Clients discard the whole pairing on 401. A membership check deep in
/// an operation may have failed for its origin, executor or approver instead.
struct WorkspaceSessionMiddleware: AsyncMiddleware {
    let service: AidesService

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let session = try await service.authenticatedSession(request)
        let response: Response
        do {
            response = try await WorkspaceSession.$current.withValue(session) {
                try await ChatProjection.withRequest(request) { try await next.respond(to: request) }
            }
        } catch {
            try await session.validate(in: service.store.snapshot())
            if let failure = error as? Abort, failure.status == .unauthorized {
                throw Abort(.conflict, reason: "A participating device was revoked.")
            }
            throw error
        }
        // The server sets this flag only after committing a self-revocation.
        // A client cannot opt out by passing a target ID or a header.
        if request.storage[SelfRevoked.self] != true {
            #if DEBUG
            if let name = request.storage[FixtureSubmission.self] { ContextFixtureTiming.validating.record(name) }
            #endif
            try await session.validate(in: service.store.snapshot())
            #if DEBUG
            if let name = request.storage[FixtureSubmission.self] { ContextFixtureTiming.validated.record(name) }
            #endif
        }
        return response
    }
}

func configureRoutes(_ app: Application, service: AidesService) {
    configurePrivateHTTP(app)
    let v1 = app.grouped("api", "v1")
    v1.get("health") { _ in try json(HealthResult()) }
    v1.post("pair") { request in
        let input = try decode(PairingRequest.self, request)
        return try await json(service.pair(code: input.code, name: input.name))
    }

    let api = v1.grouped(WorkspaceSessionMiddleware(service: service))
    if ProcessInfo.processInfo.environment["AIDES_DISABLE_SYNC"] != "1" {
        api.get("sync", "bootstrap") { request in
            let device = try await service.authenticatedDevice(request)
            let result = try await service.bootstrap(deviceID: device)
            _ = try await service.authenticatedDevice(request)
            return try json(result)
        }
        api.get("sync", "changes") { request in
            let device = try await service.authenticatedDevice(request)
            let cursor = SyncCursor(token: request.query[String.self, at: "after"] ?? "")
            let result = try await service.changes(after: cursor, deviceID: device)
            _ = try await service.authenticatedDevice(request)
            return try json(result)
        }
        api.get("tasks", ":id", "progress") { request in
            let device = try await service.authenticatedDevice(request)
            let result = try await service.taskProgress(id(request), after: request.query[Int.self, at: "after"] ?? 0,
                                                        deviceID: device)
            _ = try await service.authenticatedDevice(request)
            return try json(result)
        }
    }
    api.get("state") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.state(deviceID: device))
    }
    api.get("events") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.state(after: request.query[Int.self, at: "after"], deviceID: device))
    }
    api.get("reply-preview") { request in
        _ = try await service.authenticatedDevice(request)
        let update = try await service.jobs.notifications.preview(
            after: request.query[UUID.self, at: "after"],
            byteCount: request.query[Int.self, at: "bytes"] ?? 0
        )
        _ = try await service.authenticatedDevice(request)
        return try json(update)
    }
    api.post("pair", "invites") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.createInvite(deviceID: device))
    }
    api.delete("devices", ":id") { request in
        let device = try await service.authenticatedDevice(request)
        let target = try id(request)
        let result = try await service.revoke(target, deviceID: device)
        if target == device {
            request.storage[SelfRevoked.self] = true
            return try json(AppState())
        }
        return try json(result)
    }
    api.post("aide") { request in
        let session = try await service.authenticatedSession(request)
        return try await json(service.createAide(decode(AideSetup.self, request), for: session))
    }
    registerChatRoutes(api.grouped("chats"), service: service)
    // Older desktop clients still use the original endpoint names.
    registerChatRoutes(api.grouped("threads"), service: service)
    registerChatContentRoutes(api, service: service)
    registerComponentRoutes(api, service: service)
    registerTurnRoutes(api, service: service)
    registerContextDocumentRoute(api, service: service)
    registerMemoryRoutes(api, service: service)
    registerAboutMeRoutes(api, service: service)
    registerAreaRoutes(api, service: service)
    registerProjectOperations(api, service: service)
    registerFileLocationRoutes(api, service: service)
    registerServiceApprovals(api, service: service)
    registerAppleBridgeRoutes(api, service: service)
    api.post("device-files") { req in
        let device = try await service.authenticatedDevice(req)
        let response = try await service.deviceCall(decode(DeviceCall.self,req),device:device)
        _ = try await service.authenticatedDevice(req)
        return try json(response)
    }
    api.post("settings") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.updateSettings(decode(SettingsChange.self, request), deviceID: device))
    }
    api.post("models") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.addModel(decode(NewModel.self, request), deviceID: device))
    }
    registerChatGPTRoutes(app, api: api, service: service)
    registerCloudConnectionRoutes(api, service: service)
    registerOperationReviewerRoutes(api, service: service)
    registerHomeRoutes(api, service: service)
    registerHomeLinkRoutes(api, service: service)
    registerLocalModelRoutes(api, service: service)
    api.post("local-models", "profile") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.configureLocalModel(decode(LocalModelProfileChange.self, request), deviceID: device))
    }
    api.post("handoffs", ":id", "start") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.startHandoff(id(request), input: decode(HandoffStart.self, request), deviceID: device))
    }
    api.get("tasks", ":id", "tool-review") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.reviewToolAction(task: id(request), device: device, decision: nil))
    }
    api.on(.POST, "tasks", ":id", "tool-review", body: .collect(maxSize: "1kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let decision = try decode(AgentActionReviews.Decision.self, request)
        return try await json(service.reviewToolAction(task: id(request), device: device, decision: decision))
    }
    api.post("tasks", ":id", "cancel") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.cancelTask(id(request), deviceID: device))
    }
    api.on(.POST, "tasks", ":id", "subagents", ":child", "cancel", body: .collect(maxSize: "4kb")) { request in
        let device = try await service.authenticatedDevice(request)
        guard let child = request.parameters.get("child", as: UUID.self) else { throw Abort(.badRequest) }
        let input = try decode(SubagentCancellation.self, request)
        return try await json(service.cancelSubagent(id(request), child: child, input: input, deviceID: device))
    }
    api.post("tasks", ":id", "resume") { request in
        let device = try await service.authenticatedDevice(request)
        let raw = request.query[String.self, at: "after"]
        let sequence = raw.flatMap(Int.init)
        guard raw == nil || sequence != nil else { throw Abort(.badRequest) }
        return try await json(service.resumeTask(id(request), after: sequence, deviceID: device))
    }
    api.post("tasks", ":id", "model") { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(ChatModelSelection.self, request)
        return try await json(service.rebindTaskModel(id(request), to: input.modelID, deviceID: device))
    }
}

private func registerChatRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.post { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.createChat(decode(NewChat.self, request), deviceID: device))
    }
    api.post(":id", "model") { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(ChatModelSelection.self, request)
        return try await json(service.selectChatModel(input.modelID, in: id(request), deviceID: device,
                                                      expecting: input.expectedRoute, previous: input.previousModelID))
    }
    // Never reinterpret an in-flight submission as a new, ordinary turn.
    api.on(.POST, ":id", "follow-ups", body: .collect(maxSize: "32kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decodeInput(ChatFollowUpRequest.self, request)
        let fields: Set<String> = ["workspaceID", "chatID", "taskID", "originMessageID", "attemptID",
                                   "requestID", "mode", "text", "expectedRoute", "approveCloud", "cloudPreferenceRevision",
                                   "expectedApproval", "homeTask", "inputPolicyVersion"]
        guard let body = request.body.data,
              let values = try? JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any],
              fields.isSuperset(of: ((values["explicitInput"] as? [String: Any]) ?? values).keys) else {
            throw Abort(.badRequest, reason: "Follow-ups are unavailable for this task or message.")
        }
        return try await json(service.followUp(in: id(request), input: input, deviceID: device))
    }
    api.on(.POST, ":id", "withdraw-follow-up", body: .collect(maxSize: "4kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(ChatFollowUpWithdrawal.self, request)
        return try await json(service.withdrawFollowUp(in: id(request), input: input, deviceID: device))
    }
    // An older server must reject the path instead of accepting a
    // message after silently discarding its recipient restrictions.
    api.on(.POST, ":id", "comparison-v2", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request, for: .comparison)
        // Keep the original value for digest-based lost-ack retries.
        return try await json(composerSubmission(request, input: input, device: device, service: service))
    }
    api.on(.POST, ":id", "shared-checks", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request, for: .shared)
        return try await json(composerSubmission(request, input: input, device: device, service: service))
    }
    // Separate path so an older host that ignores new JSON fields
    // cannot reinterpret an exclusive submission as an ordinary one.
    api.on(.POST, ":id", "preferred-name", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        return try await json(service.message(in: id(request), input: input, deviceID: device, preferredNameRoute: true))
    }
    api.on(.POST, ":id", "browse-reply", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        return try await json(service.message(in: id(request), input: input, deviceID: device, browseRoute: true))
    }
    api.on(.POST, ":id", "agent-terminal-v2", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        return try await json(service.message(in: id(request), input: input, deviceID: device,
                                              agentToolRoute: true, terminalVersion: 2))
    }
    // A legacy host must reject this action, not decode it as a plain reference.
    api.on(.POST, ":id", "area-change-v1", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        return try await json(service.message(in: id(request), input: input, deviceID: device, areaChangeRoute: true))
    }
    api.on(.POST, ":id", "agent-tools-v1", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        return try await json(service.message(in: id(request), input: input, deviceID: device, agentToolRoute: true))
    }
    api.on(.POST, ":id", "message-only", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        guard input.selection?.messageOnly == true else {
            throw Abort(.badRequest, reason: "Only this message cannot be combined with other sources or actions.")
        }
        return try await json(composerSubmission(request, input: input, device: device, service: service))
    }
    api.on(.POST, ":id", "selected-messages", body: .collect(maxSize: "2mb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        guard input.selection?.selectedOnly == true else {
            throw Abort(.badRequest, reason: "Review the selected materials before sending.")
        }
        return try await json(composerSubmission(request, input: input, device: device, service: service))
    }
    // Keep nil selection: replacing it with an empty grant would change
    // history, named-file and follow-up behavior. The route also prevents
    // an older host from inferring a team after a version change.
    api.on(.POST, ":id", "local-reply", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        guard input.selection == nil, input.attachments?.isEmpty != false,
              input.operation == nil, input.targetDevice == nil, input.sensitiveReply == nil,
              input.approveCloud == false, input.cloudPreferenceRevision == nil, input.requestID != nil,
              let route = input.expectedRoute, route.kind.isLocal, route.modelID == input.modelID
        else { throw Abort(.badRequest) }
        return try await json(composerSubmission(request, input: input, device: device, service: service))
    }
    api.on(.POST, ":id", "messages", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        guard input.selection?.messageOnly != true else {
            throw Abort(.badRequest, reason: "Use the dedicated route for this message.")
        }
        guard input.attachments?.isEmpty != false else {
            throw Abort(.badRequest, reason: "Use the attachment endpoint to send images or files.")
        }
        if input.inputPolicyVersion == nil {
            // Never pass a previous client's retry back to the admission path.
            let state = await service.store.snapshot()
            return try legacyMessageReceipt(request, input: input, device: device, state: state)
        }
        let result = try await composerSubmission(request, input: input, device: device, service: service)
        #if DEBUG
        if let model = result.models.first(where:{ $0.id == input.modelID }), model.kind == .mock {
            request.storage[FixtureSubmission.self] = model.model
            ContextFixtureTiming.committed.record(model.model)
        }
        #endif
        return try json(result)
    }
    api.on(.POST, ":id", "attachment-messages", body: .collect(maxSize: "2mb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try chatSubmission(request)
        guard input.attachments?.isEmpty == false else {
            throw Abort(.badRequest, reason: "Attach at least one item.")
        }
        return try await json(composerSubmission(request, input: input, device: device, service: service))
    }
    api.post(":id", "archive") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.archive(id: id(request), report: decode(ArchiveChat.self, request).report, deviceID: device))
    }
}

/// A versioned pre-upgrade request can only recover its original receipt.
/// Never supply today's model, credentials or policy on an old sender's behalf.
private func composerSubmission(_ request: Request, input: NewMessage, device: UUID,
                                service: AidesService) async throws -> AppState {
    let chat = try id(request)
    guard let version = input.inputPolicyVersion, (1..<AppState.currentInputPolicy).contains(version) else {
        return try await service.message(in: chat, input: input, deviceID: device)
    }
    let state = await service.store.snapshot()
    let selection = input.selection
    let endpoint = request.url.path.split(separator: "/").last
    guard let key = input.requestID, input.agentToolProof == nil,
          (selection?.selectedOnly == true) == (endpoint == "selected-messages"),
          (selection?.messageOnly == true) == (endpoint == "message-only"),
          selection?.agentTools == nil, selection?.chatBrowse == nil,
          selection?.areaChange == nil, selection?.handoffChatID == nil, selection?.preferredName == nil,
          let body = request.body.data,
          let raw = try JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? NSDictionary,
          ((raw["explicitInput"] as? NSDictionary) ?? raw)
            .isEqual(try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(input))),
          try state.acceptedSubmission(key, digest: TaskBasis.fingerprint(input), chatID: chat, deviceID: device)
    else { throw Abort(.conflict, reason: "Update the sending app and review this message and its sources again.") }
    return state.chatState(for: device)
}

/// An old submission digest did not cover the endpoint. Only acknowledge
/// shapes unique to /messages. In particular a local request without a
/// selection could have used /local-reply, so it must refresh instead.
private func legacyMessageReceipt(_ request: Request, input: NewMessage, device: UUID,
                                  state: ServerState) throws -> Response {
    let review = Abort(.conflict, reason: "Update the sending app and review this message and its sources again.")
    let selection = input.selection
    guard let key = input.requestID, let route = input.expectedRoute, route.modelID == input.modelID,
          !route.kind.isLocal || selection != nil,
          input.operation == nil, input.expectedApproval == nil, input.sensitiveReply == nil,
          input.targetDevice == nil, input.agentToolProof == nil,
          selection?.agentTools == nil, selection?.chatBrowse == nil, selection?.preferredName == nil,
          selection?.messageOnly != true, selection?.selectedOnly != true,
          selection?.handoffChatID == nil, selection?.areaChange == nil, selection?.subagents != true,
          let raw = request.body.data,
          let original = try JSONSerialization.jsonObject(with: Data(raw.readableBytesView)) as? NSDictionary,
          original.isEqual(try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(input))),
          try state.acceptedSubmission(key, digest: TaskBasis.fingerprint(input), chatID: id(request),
                                       deviceID: device, legacyOrdinaryReceipt: true) else { throw review }
    return try json(state.chatState(for: device))
}

private enum ChatSubmissionRoute { case ordinary, comparison, shared }

// A missing field and an explicit JSON null decode identically in
// NewMessage. Only omission is a legacy submission. Reject misplaced,
// null or competing grants before checking a lost acknowledgement.
private struct ChatSubmissionBody: Decodable {
    private enum Key: String, CodingKey { case selection, delivery, sharedSubagentInput }
    let value: NewMessage
    let route: ChatSubmissionRoute

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: Key.self)
        guard !root.contains(.delivery), !root.contains(.sharedSubagentInput) else { throw Abort(.badRequest) }
        value = try NewMessage(from: decoder)
        guard let choice = value.selection else { route = .ordinary; return }
        let selection = try root.nestedContainer(keyedBy: Key.self, forKey: .selection)
        let comparison = selection.contains(.delivery)
        let shared = selection.contains(.sharedSubagentInput)
        guard comparison == (choice.delivery != nil), shared == (choice.sharedSubagentInput != nil),
              !(comparison && shared) else { throw Abort(.badRequest) }
        route = comparison ? .comparison : (shared ? .shared : .ordinary)
    }
}

private func chatSubmission(_ request: Request, for endpoint: ChatSubmissionRoute = .ordinary) throws -> NewMessage {
    let body = try decodeInput(ChatSubmissionBody.self, request)
    let input = body.value
    guard endpoint == body.route else {
        throw Abort(.badRequest, reason: "Use the dedicated route for this message.")
    }
    guard endpoint != .ordinary else { return input }

    // Do not stage attachments, inspect project actions or acknowledge
    // retries until the declared audience and the endpoint agree.
    let invalid = Abort(.badRequest, reason: "Review the model and sources for these read-only checks.")
    guard let selection = input.selection, selection.lookup, selection.subagents == true,
          input.requestID != nil, let route = input.expectedRoute, route.modelID == input.modelID,
          input.attachments?.isEmpty != false, input.operation == nil,
          input.targetDevice == nil, input.sensitiveReply == nil else { throw invalid }
    if endpoint == .shared {
        // Preserve the exact selection for ordinary document, connector,
        // preference and live route checks. No implicit source or upgrade.
        guard selection.sharedSubagentInput?.matches(input.text) == true,
              selection.modelID == route.modelID, selection.connectionID == route.connectionID,
              selection.credentialRevision == route.credentialRevision,
              selection.permitsSubagents(local: route.kind.isLocal) else { throw invalid }
    } else {
        guard selection.scopedComparisonOnly,
              input.expectedApproval == nil, input.cloudPreferenceRevision == nil else { throw invalid }
    }
    return input
}

func id(_ request: Request) throws -> UUID {
    guard let value = request.parameters.get("id"), let id = UUID(uuidString: value) else {
        throw Abort(.badRequest, reason: "Invalid identifier.")
    }
    return id
}

/// The explicit client wraps its request, so a legacy server cannot
/// interpret text or actions using an earlier selection policy. A bare
/// request still has to pass the policy-version gate in the service. This
/// preserves read-only calls that share a route with Home questions.
struct ExplicitSubmission<Value: Decodable>: Decodable {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    let value: Value

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: Key.self)
        let key = Key(stringValue: "explicitInput")
        guard root.contains(key) else {
            value = try Value(from: decoder)
            return
        }
        guard root.allKeys.count == 1 else { throw Abort(.badRequest) }
        value = try root.decode(Value.self, forKey: key)
    }
}

func decodeInput<Value: Decodable>(_ type: Value.Type, _ request: Request) throws -> Value {
    try decode(ExplicitSubmission<Value>.self, request).value
}

func decode<Value: Decodable>(_ type: Value.Type, _ request: Request) throws -> Value {
    guard let body = request.body.data else { throw Abort(.badRequest, reason: "Missing request body.") }
    do {
        return try AppJSON.decoder().decode(type, from: Data(body.readableBytesView))
    } catch {
        throw Abort(.badRequest, reason: "The request does not match the expected data format.")
    }
}

func json(_ value: some Encodable) throws -> Response {
    var headers = HTTPHeaders()
    headers.replaceOrAdd(name: .contentType, value: "application/json; charset=utf-8")
    headers.replaceOrAdd(name: .cacheControl, value: "no-store")
    return Response(status: .ok, headers: headers, body: .init(data: try AppJSON.encoder().encode(value)))
}
