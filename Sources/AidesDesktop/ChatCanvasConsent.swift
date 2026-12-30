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
            Group {
                Text(chinese
                     ? "请先查看内容，只选择这一份 CSV。表头可用“分类,合计”，最多 99 行数据，不含表头。"
                     : "Review the contents and select only this CSV. Use two columns such as category,total and up to 99 data rows.")
                Text(chinese
                     ? "开启后，这份 CSV 只向模型提供表结构。来源有效时，配对设备可使用汇总值。导出需另行授权。"
                     : "Only the table structure from this CSV goes to the model when enabled. Paired devices can use the totals while the source remains available. Export requires separate permission.")
            }
            .desktopUIFont(.caption)
            .foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.switch)
    }
}

/// A separate grant for host-built controls. The ordinary local document
/// permission stays visible and is not narrowed to a schema-only model input.
struct ChatReportCanvasConsent: View {
    @Binding var selection: TurnSelection
    let source: CanvasSummarySelection
    let options: ContextOptions
    let reviewed: Bool

    private var included: Bool { selection.reportCanvas?.documentID == source.documentID }
    private var proposal: TurnSelection? {
        selection.addingReportCanvas(source, reviewed: reviewed, in: options, local: true)
    }

    static func label(export: Bool) -> String {
        export ? ccText("Weekly projection and export", "周报试算与导出") : ccText("Weekly projection", "周报试算")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(ccText("Use this week to plan next week", "用这周的记录试算下周时长"),
                   isOn: Binding(get: { included }, set: { enabled in
                if enabled, let proposal { selection = proposal }
                else if !enabled && included { selection.reportCanvas = nil }
            }))
            .disabled(!included && proposal == nil)
            .accessibilityIdentifier("report-canvas-consent")
            if included {
                Toggle(ccText("Allow export of the projection and its data", "允许导出试算结果和数据"),
                       isOn: Binding(get: { selection.reportCanvas?.allowExport == true },
                                     set: { enabled in
                    if included && (!enabled || reviewed) { selection.reportCanvas?.allowExport = enabled }
                }))
                .disabled(!reviewed && selection.reportCanvas?.allowExport != true)
                .accessibilityIdentifier("report-canvas-export")
            }
            Text(verbatim: explanation)
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.switch)
    }

    private var explanation: String {
        if !included && selection.addingReportCanvas(source, reviewed: true, in: options, local: true) == nil {
            return ccText("Select only this CSV and up to one other document for the projection.",
                          "试算时请选择这份 CSV，另外最多选一份文档。")
        }
        let review = reviewed ? "" : ccText("Review the contents first. ", "请先查看内容。")
        return review + ccText(
            "Select a Monday–Sunday CSV with day and minutes columns. The local model can read the selected documents. The canvas stores only minutes for each weekday target, Saturday, Sunday and the weekly total. It won’t edit your records.",
            "请选择包含 day、minutes 列的周一至周日记录。本地模型可读取所选文档全文。试算画布仅保存工作日每天、周六、周日和全周合计的分钟数，不修改原记录。")
    }
}

struct ChatReplyWidgetPicker: View {
    @Binding var selection: TurnSelection
    let options: ContextOptions

    var body: some View {
        let widgets = options.replyWidgets.map { item in
            DesktopOption(Optional(item.id), item.label,
                          disabled: selection.choosingWidget(item.id, in: options, local: true) == nil)
        }
        let blocked = widgets.allSatisfy(\.disabled) && selection.analysisConnector == nil
        VStack(alignment: .leading, spacing: 6) {
            DesktopPicker(ccText("Reply widget", "回复中的小组件"), selection: Binding(
                get: { selection.analysisConnector },
                set: { id in
                    if let next = selection.choosingWidget(id, in: options, local: true) { selection = next }
                }
            ), options: [DesktopOption<UUID?>(nil, L10n.text("None"))] + widgets)
            .disabled(blocked)
            .accessibilityIdentifier("chat-reply-widget")
            Text(verbatim: blocked
                 ? ccText("To show a widget, clear other sources or select up to two documents only.",
                          "要显示小组件，请清除其他来源，或只选一到两份文档。")
                 : ccText("Show this widget only in the reply. Its data won’t be sent to the model.",
                          "小组件仅在回复中显示，数据不会发送给模型。"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
