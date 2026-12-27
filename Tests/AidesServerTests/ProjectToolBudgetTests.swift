import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct ProjectToolBudgetTests {
    @Test func eachRequestedWorkerKeepsOneSlotAcrossAttempts() {
        let scope = ResolvedScope(workspaceID: UUID(), areaID: UUID(), projectID: UUID(), chatID: UUID(), revision: 1)
        var pin = ContextRequest(scope: scope, deviceID: UUID(), taskID: UUID(), origin: UUID(), modelID: UUID(),
                                 connectionID: nil, credentialRevision: nil, preferenceRevision: 0, cutoff: 1)
        for workers in 0...3 {
            var selection = TurnSelection(revision: scope.revision)
            selection.documents = (0..<max(1, workers)).map { _ in UUID() }
            selection.approved = selection.documents
            if workers > 0 { selection.analysisDocuments = selection.documents }
            pin.selection = selection
            pin.lookupCount = 0
            // The frozen request can lag the latest durable handoff count.
            for consumed in 0...3 {
                #expect(LookupLimits.permitsProjectLookup(after: consumed, for: pin) == (consumed + workers < 3))
            }
        }
    }
}
