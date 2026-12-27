import AidesCore
import SwiftUI

extension TurnOption {
    var canvasChoice: CanvasSummarySelection? {
        guard kind == .reference, let binding = canvasBindingID, let version,
              label.lowercased().hasSuffix(".csv") else { return nil }
        return .init(documentID: id, version: version, bindingID: binding)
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
        var grant = reportCanvas
        grant.allowExport = false
        return options.supportsReportCanvas == true &&
            options.items.contains { $0.canvasChoice == grant }
    }

    /// The export switch is independent. Never transfer it between sources
    /// or from the older, model-authored category dashboard.
    func addingReportCanvas(_ source: CanvasSummarySelection, reviewed: Bool,
                            in options: ContextOptions, local: Bool) -> Self? {
        guard reviewed, reportCanvas == nil, revision == options.revision else { return nil }
        var proposal = self
        proposal.reportCanvas = source
        proposal.reportCanvas?.allowExport = false
        guard proposal.acceptsReport(in: options, local: local) else { return nil }
        return proposal
    }

    func choosingWidget(_ id: UUID?, in options: ContextOptions, local: Bool) -> Self? {
        var proposal = self
        proposal.analysisConnector = id
        guard id == nil || (revision == options.revision && proposal.acceptsReport(in: options, local: local))
        else { return nil }
        return proposal
    }

    func acceptsCanvas(in items: [TurnOption]) -> Bool {
        guard canvasSummary != nil else { return true }
        guard let choice = scopedCanvasSummary else { return false }
        return items.contains { item in
            guard let source = item.canvasChoice else { return false }
            return source.documentID == choice.documentID && source.version == choice.version &&
                   source.bindingID == choice.bindingID
        }
    }
}

extension ContextOptions {
    var replyWidgets: [TurnOption] {
        (analysisWidgets ?? []).filter { $0.kind == .progress && !$0.label.trimmed.isEmpty }
    }
}

struct ChatCanvasConsent: View {
    @Binding var selection: TurnSelection
    let source: CanvasSummarySelection
    let reviewed: Bool

    private var chinese: Bool { DesktopLocalization.shared.language.resolved == .simplifiedChinese }
    private var included: Bool { selection.canvasSummary?.documentID == source.documentID }
    private var available: Bool {
        var proposed = selection
        proposed.canvasSummary = source
        return reviewed && proposed.scopedCanvasSummary != nil
    }

    static func label(export: Bool) -> String {
        if DesktopLocalization.shared.language.resolved == .simplifiedChinese {
            return export ? "画布与导出" : "仅画布"
        }
        return export ? "Canvas and export" : "Canvas only"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(chinese ? "允许本轮画布保存和使用分类合计" : "Let this canvas store and use category totals",
                   isOn: Binding(get: { included }, set: { enabled in
                if enabled && available { selection.canvasSummary = source }
                else if !enabled { selection.canvasSummary = nil }
            }))
            .disabled(!included && !available)
            .accessibilityIdentifier("canvas-summary-consent")
            if included {
                Toggle(chinese ? "允许从此画布导出数据和画面" : "Allow exporting this canvas and its data",
                       isOn: Binding(get: { selection.canvasSummary?.allowExport == true },
                                     set: { selection.canvasSummary?.allowExport = $0 }))
                .accessibilityIdentifier("canvas-summary-export")
            }
            Text(chinese
                 ? "请先查看内容。仅选这一份 CSV，使用“分类,合计”两列，最多 99 行数据。在下一条消息中要求创建交互看板。模型只会收到表格结构，配对设备可在来源有效时使用汇总值。"
                 : "Review the contents first. Select just this CSV with two columns (category,total) and up to 99 data rows. Ask for an interactive dashboard next. Only the table structure goes to the model. Paired devices can use the totals while the source remains available.")
                .desktopUIFont(.caption)
                .foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.switch)
    }
}
