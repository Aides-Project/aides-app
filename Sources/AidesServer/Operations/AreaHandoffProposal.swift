import AidesCore
import Foundation

/// Issued only by the host for one running attempt. There is no matching HTTP
/// request or model tool schema accepting any of these identity fields.
struct AreaHandoffProposal: Codable, Equatable, Sendable {
    let source: WorkspaceSource
    let targetAreaID: UUID
    let projectID: UUID?
    let targetChatID: UUID?
    let ordinal: Int
    let action: AreaHandoffAction
    let origin: UUID
    let device: UUID
    let taskID: UUID
    let attemptID: UUID
    var searchRevision: Int? = nil

    /// Never derive an executable filename from prose. A legacy request
    /// without a separately held argument cannot be executed.
    func renameDestination(in state: ServerState) throws -> String {
        guard case .rename(let digest) = action, source.kind == .file,
              let run = state.runs.first(where: { $0.id == taskID && $0.inputMessageID == origin }),
              run.handoffID == nil, let pin = state.context.requests[taskID],
              pin.attemptID == attemptID, pin.deviceID == device, pin.scope.workspaceID == source.workspace,
              let chat = state.app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              pin.accepts(try state.resolve(chat)) else { throw OperationGateway.Denied() }
        try state.requirePairedDevice(device)
        _ = try run.acceptedInput(in: chat, request: pin)
        guard let name = state.handoffs?.renameArguments[taskID],
              try TaskBasis.fingerprint(name) == digest,
              CloudBoundary.classify(name) != .credential else { throw OperationGateway.Denied() }
        return name
    }

    /// A suggestion using a same-named local connector cannot stand in for an
    /// owner-area write. Target runs have an independent exact-action gate.
    static func checkLocalAction(_ request: ContextRequest, in state: ServerState) throws {
        guard request.handoffDigest == nil, state.handoff(forTargetTask: request.taskID) == nil,
              request.selection?.handoffChatID == nil,
              request.selection?.workspaceSources?.contains(where: { $0.area != request.scope.areaID }) != true,
              let work = state.runs.first(where: { $0.id == request.taskID && $0.handoffID == nil }),
              let chat = state.app.chats.first(where: { $0.id == work.chatID && $0.archivedAt == nil }),
              request.accepts(try state.resolve(chat)) else { throw OperationGateway.Denied() }
        _ = try work.acceptedInput(in: chat, request: request)
    }
}
