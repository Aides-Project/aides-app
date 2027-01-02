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
    /// The stored transfer only covers its originally approved parameters.
    /// An old host may have closed the source and marked its amendments
    /// unapplied while the destination was still waiting for approval.
    var permitsOriginalHandoff: Bool {
        followUps?.contains { $0.display.mode == .steer } != true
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

    /// Manual search of the current chat. It is bound to the actual page
    /// device. Other chats, notes and independent transfers use their own checks.
    func validateWorkspaceSource(_ source: WorkspaceSource, in chat: UUID, device: UUID) throws {
        guard source.kind == .message, source.chat == chat else { return try validateWorkspaceSource(source) }
        try WorkspaceSourceAuth(self).verify(source)
        try validateWorkspaceOwner(source)
        guard let origin = app.chats.first(where: { $0.id == chat }) else { throw OperationGateway.Denied() }
        let saved = SavedMessageIndex(in: origin, device: device, state: self, cloud: false)
        try MemoryWorkspaceAdapter().validate(source, in: self, for: nil, originals: saved)
    }

    /// Only a persisted typed transfer may be resumed. Verify the original
    /// attempt and the object's frozen grant without interpreting its prose.
    func validateHandoffSource(_ proposal: AreaHandoffProposal, for request: ContextRequest) throws {
        let source = proposal.source
        guard let pin = context.requests[proposal.taskID], pin.taskID == request.taskID,
              pin.attemptID == proposal.attemptID, request.attemptID == proposal.attemptID,
              pin.deviceID == proposal.device, pin.permitsOriginalHandoff, pin.basis?.selectionPolicy == AppState.currentInputPolicy,
              pin.basis?.blocksDiscovery != true, pin.handoffDigest == nil,
              pin.projectWork == nil, pin.sensitiveReply == nil,
              pin.scope.workspaceID == workspaceID, pin.basis?.workspaceRead != nil,
              pin.selection?.handoffChatID == proposal.targetChatID,
              pin.selection?.workspaceSources?.isEmpty != false || pin.selection?.workspaceSources == [source],
              source.kind == proposal.action.kind, source.area == proposal.targetAreaID,
              source.area != pin.scope.areaID, source.project == proposal.projectID,
              let work = runs.first(where: { $0.id == pin.taskID && $0.handoffID == nil }),
              work.inputMessageID == proposal.origin,
              let chat = app.chats.first(where: { $0.id == work.chatID && $0.archivedAt == nil }),
              pin.accepts(try resolve(chat)),
              pin.basis?.target.provider.isLocal == true || [.record, .rule].contains(source.kind)
        else { throw OperationGateway.Denied() }
        // Old receipts remain displayable. A prior host's inference cannot
        // be upgraded into a current typed, mutable operation. Bind every
        // issued action to the originally approved object and parameters.
        if let change = pin.selection?.areaChange {
            guard pin.selection?.workspaceSources == [source], pin.selection?.lookup == true,
                  try change.handoffAction() == proposal.action else { throw OperationGateway.Denied() }
        }
        try requirePairedDevice(proposal.device)
        _ = try work.acceptedInput(in: chat, request: pin)
        if case .addTravelEvent(let reference) = proposal.action {
            // A create pin represents an empty slot, never a readable row.
            try WorkspaceSourceAuth(self).verify(source)
            try validateWorkspaceOwner(source)
            guard try TravelCalendarHandoff(reference: reference, target: proposal.targetAreaID, request: pin, state: self).source == source else {
                throw OperationGateway.Denied()
            }
            return
        }
        try validateWorkspaceSource(source)
        let adapter = try WorkspaceAdapters.adapter(for: source)
        switch proposal.action {
        case .markRead:
            guard ExternalWorkspaceAdapter.isMail(source) else { throw OperationGateway.Denied() }
        case .shiftEvent(let minutes):
            guard (-720...720).contains(minutes), minutes != 0, source.binding != nil,
                  source.generation != nil else { throw OperationGateway.Denied() }
            _ = try RecordWorkspaceAdapter.calendarEvent(source, in: self)
        case .rename:
            let file = try WorkspaceFileGrant.resolve(source, in: self)
            guard file.provider == .host,
                  pin.deviceTurn?.target == nil || pin.deviceTurn?.target == file.target
            else { throw OperationGateway.Denied() }
        case .pauseRule: break
        case .addTravelEvent: throw OperationGateway.Denied()
        }
        guard let frozen = pin.basis?.workspaceRead?.frozen(for: adapter),
              adapter.allows(source, frozen: frozen, in: self) else { throw OperationGateway.Denied() }
    }

    func validateWorkspaceSource(_ source: WorkspaceSource, for request: ContextRequest) throws {
        try WorkspaceSourceAuth(self).verify(source)
        try validateWorkspaceOwner(source)
        let adapter = try WorkspaceAdapters.adapter(for: source)
        if source.kind == .message, source.chat == request.scope.chatID, request.homeResearch == nil {
            try MemoryWorkspaceAdapter().validate(source, in: self, for: request)
        } else {
            try adapter.validate(source, in: self)
        }
        guard request.scope.workspaceID == workspaceID, let basis = request.basis,
              basis.workspaceRead?.fileLocation.map({ source.kind == .file && source.id == $0.item &&
                  source.area == $0.area && source.project == nil }) != false,
              !basis.blocksDiscovery || request.selection?.workspaceSources?.contains(source) == true,
              let frozen = basis.workspaceRead?.frozen(for: adapter),
              basis.target.provider.isLocal || (basis.approvedCloud && !source.localOnly &&
                (request.permitsWorkspaceDiscovery || request.selection?.workspaceSources?.contains(source) == true)),
              adapter.allows(source, frozen: frozen, in: self)
        else { throw StorageError("The source is outside the authorized turn.") }
    }
}

extension OperationGateway {
    func validateWorkspaceSource(_ source: WorkspaceSource, in state: ServerState) throws {
        try state.validateWorkspaceSource(source)
    }
}
