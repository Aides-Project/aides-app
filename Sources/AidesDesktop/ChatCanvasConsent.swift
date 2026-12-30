import AidesCore
import Foundation

private extension TurnOption {
    /// Match a restored grant to the host's source without granting export or
    /// turning an ordinary CSV selection into a canvas request.
    func matchesCanvas(_ grant: CanvasSummarySelection) -> Bool {
        kind == .reference && id == grant.documentID && version == grant.version &&
            canvasBindingID == grant.bindingID && label.lowercased().hasSuffix(".csv")
    }
}

extension TurnSelection {
    var hasReportChoices: Bool { reportCanvas != nil || analysisConnector != nil }

    /// Validate the purpose as well as the ID. A component's regular progress
    /// option can use the same binding ID without offering a read-only widget.
    func acceptsReport(in options: ContextOptions, local: Bool) -> Bool {
        guard acceptsReport(local: local) else { return false }
        if let analysisConnector, !options.replyWidgets.contains(where: { $0.id == analysisConnector }) {
            return false
        }
        guard let reportCanvas else { return true }
        return options.supportsReportCanvas == true &&
            options.items.contains { $0.matchesCanvas(reportCanvas) }
    }

    func acceptsCanvas(in items: [TurnOption]) -> Bool {
        guard canvasSummary != nil else { return true }
        guard let choice = scopedCanvasSummary else { return false }
        return items.contains { $0.matchesCanvas(choice) }
    }
}

extension ContextOptions {
    var replyWidgets: [TurnOption] {
        (analysisWidgets ?? []).filter { $0.kind == .progress && !$0.label.trimmed.isEmpty }
    }
}

extension CanvasSummarySelection {
    var canvasLabel: String {
        allowExport ? ccText("Canvas and export", "画布与导出") : ccText("Canvas only", "仅画布")
    }

    var projectionLabel: String {
        allowExport ? ccText("Weekly projection and export", "周报试算与导出") : ccText("Weekly projection", "周报试算")
    }
}
