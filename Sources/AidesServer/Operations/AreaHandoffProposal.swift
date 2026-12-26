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

    private typealias Issue = AreaHandoffIntent.Issue

    /// Called again **inside** the delivery transaction. Even a still valid
    /// locator is insufficient if another candidate appeared after search.
    func validate(claim: ClaimedReply, in state: ServerState, gateway: OperationGateway) throws {
        guard searchRevision == state.app.revision, claim.run.handoffID == nil,
              state.handoff(forTargetTask: taskID) == nil, ordinal == 0, taskID == claim.run.id,
              attemptID == claim.owner.attemptID, origin == claim.origin,
              let model = state.app.models.first(where: { $0.id == claim.run.modelID }),
              let pin = state.context.requests[taskID], pin.deviceID == device, pin.handoffDigest == nil,
              pin.projectWork == nil, pin.deviceTurn?.clarify != true,
              state.agentReceipts(taskID).isEmpty, state.consumedLookups(for: taskID) == 0,
              state.context.mail[taskID] == nil, state.pendingChatAttachments?[taskID] == nil,
              let chat = state.app.chats.first(where: { $0.id == claim.chatID && $0.archivedAt == nil }),
              pin.accepts(try state.resolve(chat)) else { throw Issue.unavailable }
        try claim.validate(in: state, model: model)
        let scope = try gateway.policy.scope(for: pin, in: state)
        guard scope.workspace == source.workspace, scope.area != targetAreaID, scope.origin == origin,
              source.area == targetAreaID, source.project == projectID, source.kind == action.kind,
              scope.attempt == attemptID, pin.selection?.handoffChatID == targetChatID,
              pin.selection?.workspaceSources?.isEmpty != false || pin.selection?.workspaceSources == [source]
        else { throw Issue.target }
        if let targetChatID {
            guard let target = state.app.chats.first(where: { $0.id == targetChatID && $0.archivedAt == nil }),
                  target.role == .task, target.projectID == projectID,
                  try state.resolve(target).areaID == targetAreaID else { throw Issue.target }
        }
        try state.validateHandoffSource(source, for: pin)
        if case .markRead = action, !ExternalWorkspaceAdapter.isMail(source) { throw Issue.target }
        if case .rename = action {
            let file = try WorkspaceFileGrant.resolve(source, in: state)
            guard file.provider == .host,
                  pin.deviceTurn?.target == nil || pin.deviceTurn?.target == file.target
            else { throw Issue.target }
        }
        let input = try claim.run.acceptedInput(in: chat, request: pin).message
        try CloudBoundary.validate(input.text, local: model.kind.isLocal)
        guard let intent = try AreaHandoffIntent.parse(input.text, areas: state.app.areas),
              intent.action == action, intent.area == nil || intent.area == targetAreaID,
              !intent.deictic || pin.selection?.workspaceSources == [source] else { throw Issue.incomplete }
        if case .shiftEvent = action {
            guard source.binding != nil, source.generation != nil,
                  intent.matchesCalendarEvent(try RecordWorkspaceAdapter.calendarEvent(source, in: state),
                                               reference: claim.run.createdAt) else { throw Issue.unavailable }
        }
        if case .pauseRule = action, !intent.deictic {
            guard let name = state.components.rules[source.id]?["name"]?.stringValue,
                  name.caseInsensitiveCompare(intent.query) == .orderedSame else { throw Issue.unavailable }
        }
    }

    /// Rehydrate this one private argument from the original accepted input.
    /// Never look at the target placeholder, a model response or recent chats.
    func renameDestination(in state: ServerState) throws -> String {
        guard case .rename(let digest) = action, source.kind == .file,
              let run = state.runs.first(where: { $0.id == taskID && $0.inputMessageID == origin }),
              run.handoffID == nil, let pin = state.context.requests[taskID],
              pin.attemptID == attemptID, pin.deviceID == device, pin.scope.workspaceID == source.workspace,
              let chat = state.app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              pin.accepts(try state.resolve(chat)) else { throw Issue.unavailable }
        try state.requirePairedDevice(device)
        let message = try run.acceptedInput(in: chat, request: pin).message
        guard let intent = try AreaHandoffIntent.parse(message.text, areas: state.app.areas),
              let name = intent.newName, try TaskBasis.fingerprint(name) == digest,
              CloudBoundary.classify(name) != .credential else { throw Issue.unavailable }
        return name
    }
}

extension AreaHandoffIntent {
    var deictic: Bool {
        switch action {
        case .addTravelEvent: false
        case .markRead: ["这封邮件","这封","this email","this message"].contains(query.lowercased())
        case .rename: ["这个文件","此文件","this file"].contains(query.lowercased())
        case .pauseRule: ["这条规则","此规则","this rule"].contains(query.lowercased())
        case .shiftEvent: ["这场会议","这个日程","这场例会","this meeting","this event"].contains(query.lowercased())
        }
    }

    func matchesCalendarEvent(_ row: CJ, reference: Date) -> Bool {
        guard let title = row["title"]?.stringValue, let date = row["date"]?.stringValue,
              let clock = row["time"]?.stringValue, !clock.isEmpty, time == nil || time == clock,
              let zone = row["timeZone"]?.stringValue.flatMap(TimeZone.init(identifier:)),
              deictic || title.caseInsensitiveCompare(query) == .orderedSame ||
                (["例会","会议","meeting","standup"].contains(query.lowercased()) &&
                 title.lowercased().hasSuffix(query.lowercased())) else { return false }
        if let weekday {
            // Resolve relative weekdays once, in the event's own zone. A
            // restart on another day cannot choose a different occurrence.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let delta = (weekday - calendar.component(.weekday, from: reference) + 7) % 7
            guard let day = calendar.date(byAdding: .day, value: delta, to: reference) else { return false }
            let value = calendar.dateComponents([.year,.month,.day], from: day)
            return date == String(format: "%04d-%02d-%02d", value.year ?? 0, value.month ?? 0, value.day ?? 0)
        }
        return true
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
        let text = try work.acceptedInput(in: chat, request: request).message.text
        let foreign = state.app.areas.filter { $0.id != request.scope.areaID }
        guard !foreign.isEmpty else { return }
        if foreign.contains(where: { !$0.name.isEmpty && text.localizedCaseInsensitiveContains($0.name) }) {
            throw OperationGateway.Denied()
        }
        if text.range(of: #"会议|日历|例会|日程|\b(meeting|calendar|standup)\b"#, options: [.regularExpression,.caseInsensitive]) != nil,
           text.range(of: #"几点|看看|能不能|是否|能否|[?？]|\b(could|would|can|when|what)\b"#,
                      options: [.regularExpression,.caseInsensitive]) != nil {
            throw OperationGateway.Denied()
        }
    }
}
