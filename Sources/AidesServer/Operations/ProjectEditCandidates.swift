import AidesCore
import Foundation

enum ProjectEditCandidates {
    /// Optional display format on the already approved reply. The provider
    /// gets no folder metadata, file contents, paths or operation capability.
    static func allowsDrafts(for plan: ContextPlan) -> Bool {
        plan.projectDraftsAllowed && plan.purpose == .reply && plan.input.currentMessage.role == .user &&
            !plan.trace.restricted && plan.trace.sources.isEmpty && plan.trace.attachmentLabels == nil &&
            plan.input.attachments.isEmpty && plan.input.excerpts.isEmpty && plan.coverage.missing == 0 &&
            plan.canvasInput == nil && plan.dependencies.canvasRevision == nil &&
            plan.dependencies.lookup.isEmpty && plan.dependencies.projectTool == nil &&
            !plan.dependencies.mail && !plan.dependencies.deviceOperation
    }

    /// Called only after the gateway verifies the user-selected ticket and
    /// its authority. Never accept a client projection or inspect other turns.
    static func resolve(run: UUID, items: [ProjectEditInput], state: ServerState) throws -> [UUID: String] {
        let selected = items.filter(\.model)
        guard !selected.isEmpty else { return [:] }
        let unavailable = StorageError("These file drafts are unavailable. Request new drafts or enter the proposed text.")
        guard items.count <= 16, Set(items.map(\.id)).count == items.count,
              selected.allSatisfy({ ($0.kind == .create || $0.kind == .modify) && $0.text == nil && $0.destination == nil }),
              let work = state.runs.first(where: { $0.id == run }), work.status == .completed,
              let request = state.context.requests[run], let attempt = request.attemptID,
              request.basis != nil, request.selection == nil, request.projectWork == nil,
              request.editIntent == nil, request.editBlock == nil, work.editSeal == nil,
              request.scope.projectID != nil, request.needsNewApproval != true,
              let chat = state.app.chats.first(where: { $0.id == work.chatID && $0.archivedAt == nil }),
              request.accepts(try state.resolve(chat)), state.context.mail[run] == nil,
              let trace = state.context.traces[run], !trace.restricted, trace.completedAtRevision != nil,
              trace.sources.isEmpty, trace.attachmentLabels == nil,
              state.context.forgotten[work.inputMessageID] == nil, state.context.forgotten[run] == nil,
              state.context.calls.values.contains(where: {
                  $0.taskID == run && $0.attemptID == attempt && $0.purpose == .reply &&
                      $0.modelID == request.modelID && $0.dispatchedAt != nil && $0.receivedAt != nil
              }) else { throw unavailable }
        try state.requirePairedDevice(request.deviceID)
        let origin = try work.acceptedInput(in: chat, request: request)
        guard origin.message.attachments == nil, chat.messages.indices.contains(origin.index + 1),
              chat.messages[origin.index + 1].id == run else { throw unavailable }
        let drafts = ProjectEditDrafts.texts(reply: chat.messages[origin.index + 1])
        guard drafts.count == selected.count else { throw unavailable }

        var bytes = items.reduce(0) { $0 + ($1.text?.utf8.count ?? 0) }
        var result = [UUID: String]()
        for (item, draft) in zip(selected, drafts) {
            bytes += draft.utf8.count
            guard bytes <= ProjectEditChoice.totalLimit else { throw unavailable }
            result[item.id] = draft
        }
        return result
    }
}
