import AidesCore
import Foundation

/// Freeze the visible selection for one save panel. A matching report ID
/// alone isn't sufficient if a sibling was withdrawn or a slider moved.
@MainActor
struct ChatWeeklyExport {
    let inputs: ChatWeeklyInputs
    let selection: ChatReportDraft.Selection
    let draft: ChatReportDraft
    let coverDigest: String?
    private let deadline: Date?

    init(inputs: ChatWeeklyInputs, selection: ChatReportDraft.Selection, draft: ChatReportDraft, coverDigest: String?) {
        self.inputs = inputs
        self.selection = selection
        self.draft = draft
        self.coverDigest = coverDigest
        deadline = draft.deadline(for: inputs.report)
    }

    var expiresAt: Date? {
        [deadline, inputs.lifetime.expiresAt, draft.deadline(for: inputs.report)].compactMap { $0 }.min()
    }

    var isCurrent: Bool {
        inputs.matches(selection) && draft.selection(for: inputs.report) == selection &&
        (coverDigest == nil) == (selection.cover == nil) && (expiresAt.map { $0 > .now } ?? true)
    }

    func download(originalDigest: String) async throws -> ArtifactDownload {
        guard isCurrent else { throw CancellationError() }
        let original = try await inputs.report.artifact(for: .display)
        guard isCurrent, original.sha256 == originalDigest, original.format == .markdown else { throw CancellationError() }
        let cover = try await inputs.cover?.artifact(for: .display)
        guard isCurrent, cover?.sha256 == coverDigest, cover == nil || cover?.format == .jpeg else {
            throw CancellationError()
        }
        let expected = try await Self.expected(original: original.data, cover: cover?.data, plan: selection.plan)
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        // Only locators, the plan and expected digest go to the host.
        // Only its authorized, byte-matched revision goes to the file.
        let result = try await inputs.report.exportWeeklyReport(selection: selection, expected: expected)
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        return result
    }

    @concurrent private static func expected(original: Data, cover: Data?, plan: WeeklyCanvasPlan?) async throws -> Data {
        try Task.checkCancellation()
        guard let expected = WeeklyReportRevision.markdown(original: original, coverJPEG: cover, plan: plan) else {
            throw ServerError.invalidResponse
        }
        return expected
    }
}
