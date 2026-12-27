import AidesCore
import CryptoKit
import Foundation

/// The workspace key stays in the private server database. A signature
/// authenticates the exact host locator, not the caller or a current grant.
struct WorkspaceSourceAuth {
    private let key: SymmetricKey

    static func newKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    init(_ state: ServerState) throws {
        guard let bytes = state.workspaceSourceKey, bytes.count == 32 else {
            throw StorageError("Workspace references are unavailable.")
        }
        key = SymmetricKey(data: bytes)
    }

    private func payload(_ source: WorkspaceSource) throws -> Data {
        Data(("workspace-source-v1/" + (try TaskBasis.fingerprint(source.unsigned))).utf8)
    }

    func issue(_ source: WorkspaceSource) throws -> WorkspaceSource {
        var signed = source
        let tag = HMAC<SHA256>.authenticationCode(for: try payload(source), using: key)
        signed.signature = Data(tag).base64EncodedString()
        return signed
    }

    func verify(_ source: WorkspaceSource) throws {
        guard source.signature.utf8.count == 44, let tag = Data(base64Encoded: source.signature),
              tag.base64EncodedString() == source.signature,
              HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: try payload(source), using: key)
        else { throw StorageError("Invalid workspace source. Search again.") }
    }

    func cursor(offset: Int, digest: String) -> String {
        let bytes = Data("workspace-cursor-v1/\(offset)/\(digest)".utf8)
        let tag = HMAC<SHA256>.authenticationCode(for: bytes, using: key)
        return "\(offset)." + Data(tag).base64EncodedString()
    }
}

extension ContextRequest {
    /// The handoff grammar authenticates only the original instruction.
    /// An old host may have closed the source and marked its amendments
    /// unapplied while the destination was still waiting for approval.
    var permitsOriginalHandoff: Bool {
        followUps?.contains { $0.display.mode == .steer && $0.steeringText != nil } != true
    }
}

extension ServerState {
    func requireWorkspaceOwner(area: UUID?, project: UUID?, chat: UUID?) throws {
        let invalid = StorageError("The workspace owner is ambiguous or unavailable.")
        if let area, app.areas.filter({ $0.id == area }).count != 1 { throw invalid }
        if let project, app.projects.filter({ $0.id == project }).count != 1 { throw invalid }
        if let chat, app.chats.filter({ $0.id == chat }).count != 1 { throw invalid }
    }

    func validateWorkspaceOwner(_ source: WorkspaceSource) throws {
        guard source.workspace == workspaceID, source.version >= 0, source.position.utf8.count <= 4096,
              (1...256).contains(source.fingerprint.utf8.count),
              try chatArea(source.area, projectID: source.project) == source.area
        else { throw StorageError("Workspace source changed. Search again.") }
        try requireWorkspaceOwner(area: source.area, project: source.project, chat: source.chat)
        if let id = source.chat {
            guard let chat = app.chats.first(where: { $0.id == id && $0.archivedAt == nil }),
                  chat.projectID == source.project, try resolve(chat).areaID == source.area
            else { throw StorageError("Workspace source moved. Search again.") }
        }
    }

    /// Synchronous current-state checks for selection, handoff, dispatch, and
    /// recovery. Actual bytes are only read through a caller-specific gateway.
    func validateWorkspaceSource(_ source: WorkspaceSource) throws {
        try WorkspaceSourceAuth(self).verify(source)
        try validateWorkspaceOwner(source)
        try WorkspaceAdapters.adapter(for: source).validate(source, in: self)
    }

    func workspaceHandoffIntent(_ request: ContextRequest) throws -> AreaHandoffIntent {
        guard context.requests[request.taskID]?.permitsOriginalHandoff == true,
              request.basis?.blocksDiscovery != true, request.handoffDigest == nil, request.projectWork == nil, request.sensitiveReply == nil,
              request.scope.workspaceID == workspaceID, request.basis?.workspaceRead != nil,
              let work = runs.first(where: { $0.id == request.taskID && $0.handoffID == nil }),
              let chat = app.chats.first(where: { $0.id == work.chatID && $0.archivedAt == nil }),
              request.accepts(try resolve(chat)),
              let intent = try AreaHandoffIntent.parse(work.acceptedInput(in: chat, request: request).message.text,
                                                       areas: app.areas),
              request.basis?.target.provider.isLocal == true || [.record, .rule].contains(intent.action.kind)
        else { throw OperationGateway.Denied() }
        return intent
    }

    /// Host-only uniqueness checks may include local records even when the
    /// model is remote. They never grant a read through the model gateway.
    func validateHandoffSource(_ source: WorkspaceSource, for request: ContextRequest) throws {
        let intent = try workspaceHandoffIntent(request)
        if case .addTravelEvent = intent.action {
            // A create pin represents an empty slot, never a readable row.
            try WorkspaceSourceAuth(self).verify(source)
            try validateWorkspaceOwner(source)
            guard try TravelCalendarHandoff(intent: intent, request: request, state: self).source == source else {
                throw OperationGateway.Denied()
            }
            return
        }
        try validateWorkspaceSource(source)
        let adapter = try WorkspaceAdapters.adapter(for: source)
        guard intent.action.kind == source.kind, intent.area == nil || intent.area == source.area,
              let frozen = request.basis?.workspaceRead?.frozen(for: adapter),
              adapter.allows(source, frozen: frozen, in: self) else { throw OperationGateway.Denied() }
    }

    func validateWorkspaceSource(_ source: WorkspaceSource, for request: ContextRequest) throws {
        try validateWorkspaceSource(source)
        let adapter = try WorkspaceAdapters.adapter(for: source)
        guard request.scope.workspaceID == workspaceID, let basis = request.basis,
              basis.workspaceRead?.fileLocation.map({ source.kind == .file && source.id == $0.item &&
                  source.area == $0.area && source.project == nil }) != false,
              !basis.blocksDiscovery || request.selection?.workspaceSources?.contains(source) == true,
              let frozen = basis.workspaceRead?.frozen(for: adapter),
              basis.target.provider.isLocal || (basis.approvedCloud && !source.localOnly &&
                (request.selection?.lookup == true || request.selection?.workspaceSources?.contains(source) == true)),
              adapter.allows(source, frozen: frozen, in: self)
        else { throw StorageError("The source is outside the authorized turn.") }
    }
}

extension OperationGateway {
    func validateWorkspaceSource(_ source: WorkspaceSource, in state: ServerState) throws {
        try state.validateWorkspaceSource(source)
    }
}
