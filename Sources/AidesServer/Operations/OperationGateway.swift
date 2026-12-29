import AidesCore
import Foundation

/// The host supplies the principal. A page or maintenance job has no artificial Run.
struct OperationScope: Sendable, Equatable {
    let workspace: UUID
    let device: UUID?
    var area: UUID? = nil
    var project: UUID? = nil
    var chat: UUID? = nil
    var run: UUID? = nil
    var origin: UUID? = nil
    var attempt: UUID? = nil
}

/// No query, path, file name, model output or free-form error in diagnostics.
struct OperationAudit: Sendable {
    enum Outcome: String, Sendable { case allowed, denied, failed, completed }
    let scope: OperationScope
    let id: UUID
    let action: String
    let fingerprint: String
    let outcome: Outcome
    var target: UUID? = nil
}

struct Policy: Sendable {
    func scope(for request: ContextRequest, in state: ServerState) throws -> OperationScope {
        try Task.checkCancellation()
        guard let run = state.runs.first(where: { $0.id == request.taskID && $0.status == .running }),
              let pin = state.context.requests[run.id], pin.homeResearch == nil, request.homeResearch == nil,
              let attempt = pin.attemptID,
              attempt == request.attemptID, pin.scope == request.scope, pin.deviceID == request.deviceID,
              pin.origin == request.origin, pin.modelID == request.modelID, pin.cutoff == request.cutoff,
              pin.deviceTurn == request.deviceTurn, pin.basisVersion == request.basisVersion, pin.needsNewApproval != true,
              try TaskBasis.fingerprint(pin.basis) == TaskBasis.fingerprint(request.basis),
              try TaskBasis.fingerprint(pin.selection) == TaskBasis.fingerprint(request.selection),
              let model = state.replyProfile(for: run), model.id == pin.modelID,
              model.kind.isLocal || run.approvedCloud else {
            throw StorageError("This attempt or its scope has changed. Send a new message.")
        }
        try state.validateRequest(run, model: model)
        return OperationScope(workspace: pin.scope.workspaceID, device: pin.deviceID, area: pin.scope.areaID,
                              project: pin.scope.projectID, chat: run.chatID, run: run.id,
                              origin: run.inputMessageID, attempt: attempt)
    }

    func page(_ device: UUID, in state: ServerState) throws -> OperationScope {
        try Task.checkCancellation()
        try state.requirePairedDevice(device)
        guard let workspace = state.workspaceID else { throw StorageError("Missing workspace identity.") }
        return OperationScope(workspace: workspace, device: device)
    }
}

struct OperationGateway: Sendable {
    let registry: ComponentRegistry
    let policy: Policy

    init(registry: ComponentRegistry, policy: Policy = Policy()) {
        self.registry = registry
        self.policy = policy
    }

    func record(_ audit: OperationAudit) {
        registry.onOperation?(audit)
    }

    /// Logical reads retain their identity on recovery. A new attempt still
    /// has to resolve the original scope and receive a fresh execution grant.
    func observed<Value>(_ action: String, scope: OperationScope, target: UUID? = nil, key: String,
                         _ execute: () throws -> Value) throws -> Value {
        try Task.checkCancellation()
        let digest = try TaskBasis.fingerprint([scope.workspace.uuidString, scope.run?.uuidString ?? "",
                                                target?.uuidString ?? "", action, key])
        let id = try Self.operationID(digest)
        func report(_ outcome: OperationAudit.Outcome) {
            record(.init(scope: scope, id: id, action: action, fingerprint: digest, outcome: outcome, target: target))
        }
        do {
            let value = try execute()
            try Task.checkCancellation()
            report(.completed)
            return value
        } catch {
            report(error is Denied ? .denied : .failed)
            throw error
        }
    }

    struct Denied: Error {}

    static func operationID(_ digest: String) throws -> UUID {
        let bytes = Array(digest.prefix(32))
        let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
        guard bytes.count == 32, let id = UUID(uuidString: groups.map({ String(bytes[$0]) }).joined(separator: "-"))
        else { throw StorageError("Invalid operation identity.") }
        return id
    }
}
