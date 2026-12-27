import AidesCore
import Foundation

extension ChatBlockContext {
    /// The user has already chosen a destination. Reissue all grants on the
    /// host, then fetch the exact immutable version over the paired channel.
    func exportWeeklyReport(selection: ChatReportDraft.Selection, expected: Data) async throws -> ArtifactDownload {
        try Task.checkCancellation()
        guard isCurrent, isVisible, message.role == .assistant, block.id == "weekly-report",
              block.kind == "file", let report = block.artifact, let workspaceID = scope.workspaceID,
              ArtifactFormat.markdown.accepts(expected) else { throw CancellationError() }
        let source = ArtifactAccess(workspaceID: workspaceID, areaID: scope.areaID, chatID: chat.id,
                                    messageID: message.id, reference: report, purpose: .export)
        let request = WeeklyReportRevisionRequest(report: source, cover: selection.cover, canvas: selection.canvas,
                                                  plan: selection.plan, expectedDigest: ArtifactFormat.digest(expected))
        guard request.valid, source.owningMessage(in: workspace.state) == message else { throw CancellationError() }
        let client = try workspace.authenticated()
        let issued: ArtifactAccess = try await client.post(["chat", "reports", "revise"], body: request)
        try Task.checkCancellation()
        guard isCurrent, isVisible, issued.reference.id == report.id, issued.reference.revision > report.revision,
              issued == request.access(issued.reference, for: .saveAs),
              source.owningMessage(in: workspace.state) == message else { throw CancellationError() }
        // The immutable export is a child of the message, not a new chat
        // block. Only its original can be resolved in the projected AppState.
        let result = try await client.artifact(issued)
        try Task.checkCancellation()
        guard isCurrent, isVisible, source.owningMessage(in: workspace.state) == message,
              result.expiresAt.map({ $0 > .now }) ?? true else { throw CancellationError() }
        guard result.access == issued, result.format == .markdown, result.sha256 == request.expectedDigest,
              result.data == expected else { throw ServerError.invalidResponse }
        return result
    }
}
