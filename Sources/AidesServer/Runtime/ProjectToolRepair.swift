import AidesCore
import AidesExecution
import Foundation

extension TurnPreparation {
    /// Only a newly executed, independently authorized command can lead here.
    /// Recovery reads the ledger, never schedules an extra check or correction.
    func correctAfterCheck(_ operation: UUID, edits: ProjectToolResult, pin: ContextRequest, model: ModelProfile,
                           message: ModelMessage, deadline: ContinuousClock.Instant) async throws -> ProjectToolResult {
        guard let intent = pin.editIntent, let authority = pin.projectWork, authority.intent.runCheck,
              authority.operations.contains(where: { $0.id == operation && $0.action == .validate }),
              model.kind.isLocal, message.role == .user, ProjectEditDirective.requestsRepair(message.text)
        else { return edits }
        let book = try await gateway.store.operationBook(claim)
        guard let check = book.entries.last, check.operation.id == operation, check.status == .verified,
              check.attempt == claim.owner.attemptID, let code = check.exitCode, code != 0,
              check.outputBytes != nil, check.outputDigest != nil else { return edits }
        let state = await gateway.store.snapshot()
        try claim.validate(in: state, model: model)
        guard let chat = state.app.chats.first(where: { $0.id == claim.chatID }),
              try claim.run.acceptedInput(in: chat, request: pin).message.text.utf8.elementsEqual(message.text.utf8)
        else { throw ProjectIO.changed }
        let script = try Policy().current(pin, in: state)
        let grant = try intent.validate(request: pin, run: claim.run, state: state, workspace: registry.workspace)
        // A failed check for a different folder cannot justify a correction.
        let root = "\(script.root.device):\(script.root.inode):\(script.root.generation)"
        guard grant.grantor == script.grantor, grant.root.identity == root,
              !edits.versions.isEmpty, (1..<ProjectToolEdit.maxSteps).contains(edits.nextStep),
              LookupLimits.permitsProjectLookup(after: state.consumedLookups(for: pin.taskID), for: pin),
              LookupLimits.permitsRead(after: edits.reads), clock.now() < deadline else {
            var result = edits
            result.observation += " No correction was attempted. Check the folder, verified versions and available budget."
            return result
        }
        var result = try await planProjectEdits(pin, intent: intent, model: model, message: message,
                                                deadline: deadline, result: edits, checkExit: code)
        result.observation += " The failed check predates any correction. It has not been rerun."
        return result
    }
}
