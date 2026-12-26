import AidesCore
import Foundation

@MainActor extension ServerClient {
    func submitProjectEdits(_ run: UUID, submission: ProjectEditSubmission) async throws -> ProjectEditPlan {
        try await post(["tasks", run.uuidString, "edits", "proposal"], body: submission)
    }

    func prepareProjectEdits(_ run: UUID, request: ProjectEditRequest) async throws -> ProjectEditPlan {
        try await post(["tasks", run.uuidString, "edits"], body: request)
    }

    func projectEditHistory(_ run: UUID) async throws -> ProjectEditHistory {
        try await get(["tasks", run.uuidString, "edits"])
    }

    func decideProjectEdits(_ run: UUID, decision: ProjectEditDecision) async throws -> ProjectEditPlan {
        try await post(["tasks", run.uuidString, "edits", "decision"], body: decision)
    }

    func undoProjectEdits(_ run: UUID, operation: UUID) async throws -> ProjectEditPlan {
        try await post(["tasks", run.uuidString, "edits", operation.uuidString, "undo"], body: [String: String]())
    }
}
