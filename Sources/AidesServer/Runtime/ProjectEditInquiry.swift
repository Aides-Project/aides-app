import AidesCore
import Foundation

/// Persist only the reference, including the distinction between a local
/// lookup with no source and an ordinary model turn. A later edit must never
/// silently become the answer to an older question.
struct ProjectEditInquiry: Codable, Sendable {
    let source: UUID?
}

extension ServerState {
    /// Only a recorded result can be viewed. The text of a new message is never a receipt.
    func hasRecordedEditInquiry(_ run: Run) -> Bool {
        guard run.status == .completed, run.editInquiry != nil,
              run.handoffID == nil, run.editSeal == nil,
              let request = context.requests[run.id], request.scope.projectID != nil,
              request.basis?.blocksDiscovery != true,
              request.handoffDigest == nil, request.sensitiveReply == nil, context.mail[run.id] == nil,
              let chat = app.chats.first(where: { $0.id == run.chatID }),
              (try? run.acceptedInput(in: chat, request: request)) != nil else { return false }
        return true
    }

    /// ServerState.runs is append-only. Do not skip an inaccessible or
    /// unsuccessful request in order to surface an older successful one.
    func priorEdit(for index: Int) -> UUID? {
        let question = runs[index]
        guard let request = context.requests[question.id], request.basis != nil,
              request.deviceTurn?.clarify != true, context.forgotten[question.inputMessageID] == nil,
              let source = runs.prefix(index).last(where: {
                  $0.chatID == question.chatID && ($0.editSeal != nil || context.requests[$0.id]?.editBlock != nil)
              }) else { return nil }
        let pin = context.requests[source.id]
        let intent: ProjectEditIntent
        if let save = source.weeklySave {
            guard source.status == .completed, pin == nil, save.intent.workspace == request.scope.workspaceID,
                  save.intent.project == request.scope.projectID, save.intent.area == request.scope.areaID,
                  save.intent.chat == request.scope.chatID else { return nil }
            intent = save.intent
        } else {
            guard let pin, let original = pin.editIntent, pin.scope.path == request.scope.path,
                  pin.scope.workspaceID == request.scope.workspaceID else { return nil }
            intent = original
        }
        guard request.scope.workspaceID == workspaceID, context.forgotten[source.inputMessageID] == nil,
              intent.revision == editRevisions?[intent.project],
              editFolders?[intent.project]?.binding.revision == intent.revision,
              request.deviceTurn?.target == nil || request.deviceTurn?.target == intent.target,
              let chat = app.chats.first(where: { $0.id == question.chatID }),
              let original = try? source.acceptedInput(in: chat, request: pin),
              let followUp = try? question.acceptedInput(in: chat, request: request),
              original.index < followUp.index else { return nil }
        return source.id
    }
}
