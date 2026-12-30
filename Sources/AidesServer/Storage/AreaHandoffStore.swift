import AidesCore
import Foundation
import Vapor

/// Server-only. No body, title, path, model output or executable parameters here.
/// The proposal contains typed operations and signed, versioned object references.
struct AreaHandoffStore: Codable, Sendable {
    struct Destination: Codable, Sendable {
        let workspace: UUID
        let area: UUID
        let project: UUID?
        let chat: UUID
    }

    // The journal never contains the private filename. A digest alone is
    // insufficient to resume a pending rename after the host restarts.
    private enum CodingKeys: String, CodingKey { case destinations, records }
    var renameArguments: [UUID: String] = [:]

    var destinations: [Destination] = []
    var records: [UUID: AreaHandoffRecord] = [:]
}

enum AreaHandoffStatus: String, Codable, Sendable {
    case delivered, needsModel, needsAuthorization, awaitingApproval, processing
    case completed, declined, cancelled, failed, unknown

    var needsInput: Bool { self == .needsModel || self == .needsAuthorization }

    var mayExecute: Bool {
        switch self {
        case .delivered, .awaitingApproval, .processing: true
        default: false
        }
    }
}

struct AreaHandoffRecord: Codable, Sendable {
    let id: UUID
    let workspaceID: UUID
    let sourceAreaID: UUID?
    let sourceChatID: UUID
    let targetChatID: UUID
    let targetMessageID: UUID
    let targetTaskID: UUID
    let proposal: AreaHandoffProposal
    let createdAt: Date
    var updatedAt: Date
    var status: AreaHandoffStatus
    var receipt: UUID?

    var deviceID: UUID { proposal.device }
    var sourceMessageID: UUID { proposal.origin }
    var sourceTaskID: UUID { proposal.taskID }
    var targetAreaID: UUID { proposal.targetAreaID }

    /// Mutable lifecycle data never changes the scope of an authorization.
    func digest() throws -> String {
        try TaskBasis.fingerprint([id.uuidString, workspaceID.uuidString, sourceAreaID?.uuidString ?? "",
            sourceChatID.uuidString, targetChatID.uuidString, targetMessageID.uuidString, targetTaskID.uuidString,
            TaskBasis.fingerprint(proposal)])
    }
}

extension ServerState {
    /// An explicit, invalid destination must never fall back to the inbox.
    mutating func handoffDestination(area: UUID, project: UUID?, preferred: UUID?, chinese: Bool) throws -> Int {
        try requireArea(area)
        guard let workspaceID, try chatArea(area, projectID: project) == area else {
            throw StorageError("Review the destination Area and project.")
        }
        func destination(_ id: UUID) throws -> Int {
            let matches = app.chats.indices.filter { app.chats[$0].id == id }
            guard matches.count == 1, let index = matches.first, app.chats[index].role == .task,
                  app.chats[index].archivedAt == nil, app.chats[index].projectID == project,
                  try resolve(app.chats[index]).areaID == area else {
                throw Abort(.conflict, reason: "Choose an active chat in the destination Area and project.")
            }
            return index
        }
        if let preferred { return try destination(preferred) }
        if handoffs == nil { handoffs = .init() }
        let matches: (AreaHandoffStore.Destination) -> Bool = {
            $0.workspace == workspaceID && $0.area == area && $0.project == project
        }
        if let inbox = handoffs?.destinations.first(where: matches) {
            if let index = try? destination(inbox.chat) { return index }
            handoffs?.destinations.removeAll(where: matches)
        }
        let chat = Chat(title: chinese ? "来自其他领域" : "From other Areas", role: .task,
                        projectID: project, areaID: area)
        app.chats.append(chat)
        handoffs?.destinations.append(.init(workspace: workspaceID, area: area, project: project, chat: chat.id))
        return app.chats.count - 1
    }

    func handoff(forTargetTask task: UUID) -> AreaHandoffRecord? {
        handoffs?.records.values.first { $0.targetTaskID == task }
    }

    func validateHandoffChats(_ record: AreaHandoffRecord) throws {
        try requirePairedDevice(record.deviceID)
        let proposal = record.proposal
        guard workspaceID == record.workspaceID, proposal.source.workspace == record.workspaceID,
              record.sourceAreaID != record.targetAreaID, proposal.source.area == record.targetAreaID,
              proposal.source.project == proposal.projectID,
              proposal.targetChatID == nil || proposal.targetChatID == record.targetChatID,
              let origin = runs.first(where: { $0.id == record.sourceTaskID && $0.status == .completed }),
              origin.handoffID == nil, origin.chatID == record.sourceChatID, origin.inputMessageID == record.sourceMessageID,
              let source = app.chats.first(where: { $0.id == record.sourceChatID && $0.archivedAt == nil }),
              let pin = context.requests[origin.id], pin.deviceID == record.deviceID,
              pin.attemptID == proposal.attemptID, pin.scope.areaID == record.sourceAreaID,
              pin.accepts(try resolve(source)), pin.selection?.handoffChatID == proposal.targetChatID,
              let destination = app.chats.first(where: { $0.id == record.targetChatID && $0.archivedAt == nil }),
              destination.role == .task, destination.projectID == proposal.projectID,
              try resolve(destination).areaID == record.targetAreaID,
              destination.messages.contains(where: { $0.id == record.targetMessageID && $0.role == .user })
        else { throw StorageError("Review this request in its original Area.") }
        _ = try origin.acceptedInput(in: source, request: pin)
    }

    func validateHandoffEndpoints(_ record: AreaHandoffRecord) throws {
        try validateHandoffChats(record)
        guard let pin = context.requests[record.sourceTaskID] else { throw ObsoleteAttempt() }
        try validateHandoffSource(record.proposal, for: pin)
        if case .rename = record.proposal.action {
            _ = try record.proposal.renameDestination(in: self)
        }
    }

    /// Must be repeated by the target executor at each approval/dispatch boundary.
    func checkedHandoff(for claim: ClaimedReply) throws -> AreaHandoffRecord {
        let status: WorkStatus = runs.contains(where: {
            $0.id == claim.run.id && $0.status == .waiting && $0.error == "componentApproval"
        }) ? .waiting : .running
        let run = runs[try claim.index(in: self, status: status)]
        guard let id = run.handoffID, let record = handoffs?.records[id], record.id == id,
              record.status.mayExecute, record.targetTaskID == run.id, record.targetChatID == run.chatID,
              record.targetMessageID == run.inputMessageID, claim.run.handoffID == id,
              run.handoffDigest == (try record.digest()), claim.run.handoffDigest == run.handoffDigest,
              let request = context.requests[run.id], request.deviceID == record.deviceID,
              request.scope.areaID == record.targetAreaID, request.scope.projectID == record.proposal.projectID,
              let model = app.models.first(where: { $0.id == run.modelID })
        else { throw StorageError("The handoff no longer matches the target task.") }
        try claim.validate(in: self, model: model, status: status)
        try validateHandoffEndpoints(record)
        if let bindingID = record.proposal.source.binding {
            let binding = try activeBinding(bindingID)
            guard binding.area == record.targetAreaID, binding.generation == record.proposal.source.generation,
                  let package = installed?[binding.component], request.basis?.allows(binding, package: package) == true,
                  connectionEnabled(for: bindingID) else { throw StorageError("Review the destination authorization.") }
        }
        return record
    }

    /// Only target-side execution may record success. An answer is not a receipt.
    mutating func updateHandoff(for taskID: UUID, status: AreaHandoffStatus, receipt: UUID? = nil) throws {
        guard let id = runs.first(where: { $0.id == taskID })?.handoffID,
              var record = handoffs?.records[id], record.targetTaskID == taskID, record.workspaceID == workspaceID,
              status != .completed || receipt != nil else { throw StorageError("Missing handoff or operation receipt.") }
        if status == record.status, receipt == record.receipt { return }
        guard !status.needsInput, record.status.mayExecute ||
                (record.status == .unknown && receipt != nil && receipt == record.receipt && !status.mayExecute)
        else { throw StorageError("Review the current handoff status.") }
        record.status = status
        record.receipt = receipt ?? record.receipt
        record.updatedAt = .now
        handoffs?.records[id] = record
        if !status.mayExecute { handoffs?.renameArguments[record.sourceTaskID] = nil }
        if status == .completed, record.proposal.action == .pauseRule {
            context.homeDependencyIDs?.insert(id)
        }
        context.replyRevision = nil
    }
}
