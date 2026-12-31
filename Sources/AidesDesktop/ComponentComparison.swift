import AidesCore
import AppKit
import SwiftUI

/// Created by the native page after a direct approval or a paired pickup.
@MainActor
struct ComponentComparison {
    let report: ComparisonReport
    let approval: String
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    private let session: ChatSession
    private let epoch: UUID
    private let project: UUID?
    private let action: ComponentJSON

    init?(workspace: Workspace, client: ComponentClient, binding: ComponentJSON, action: ComponentJSON,
          result: ComponentJSON, approval: ComponentJSON?) {
        guard action.fieldID == "compare", let session = ChatSession(workspace),
              let key = approval?.stringValue, UUID(uuidString: key) != nil,
              let operation = client.nativeHostOperation(action, page: binding),
              let source = ComparisonReport.Source(operation: operation),
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let report = ComparisonReport(source: source, result: result, resources: connector.strings("resources")) else { return nil }
        self.report = report
        self.approval = key
        self.workspace = workspace
        self.client = client
        self.binding = binding
        self.action = action
        self.session = session
        epoch = client.epoch
        project = client.chatProject
    }

    var active: Bool {
        guard session == ChatSession(workspace), epoch == client.epoch, project == client.chatProject,
              let operation = client.nativeHostOperation(action, page: binding),
              ComparisonReport.Source(operation: operation) == report.source else { return false }
        return true
    }

    var allowsSaving: Bool {
        guard active, let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              connector.flag("enabled"), connector["version"] == binding["connectorVersion"],
              connector.strings("dataPurposes").contains("storage") else { return false }
        if let rules = connector["resourcePurposes"] {
            let resources = connector.strings("resources")
            return !resources.isEmpty && resources.allSatisfy { rules.strings($0).contains("storage") }
        }
        return true
    }

    func save(to url: URL) async throws {
        guard allowsSaving, let bytes = report.csv() else { throw CancellationError() }
        let claim = ComponentJSON.object(["approval": .string(approval), "digest": .string(LocalImport.digest(bytes))])
        let start = ContinuousClock.now
        let authorized = try await client.pageRequest("page", binding: binding, fields: ["comparisonExport": claim])
        try Task.checkCancellation()
        guard authorized == claim, allowsSaving, start.duration(to: .now) < .seconds(10) else { throw CancellationError() }
        try PlotExport.write(bytes, to: url)
    }
}

struct ComparisonPanel: View {
    let context: ComponentComparison
    let serviceLinks: ComponentServiceLinks?
    let columns: [PageColumn]
    let title: String
    let language: AppLanguage
    @Environment(\.componentMessages) private var messages
    @Environment(\.desktopPalette) private var palette
    @ViewState private var chart = true
    @ViewState private var selected: Int?

    private var report: ComparisonReport { context.report }
    private var keys: [String] {
        report.source == .sec ? ["year", "metric", "value", "unit", "status", "end", "filed", "form"]
            : report.source.columns
    }
    private func localized(_ english: String) -> String {
        L10n.lookup(english, language: language)
    }

    private func label(_ key: String) -> String {
        columns.first(where: { $0.key == key })?.label ?? key
    }
    private func cell(_ row: ComponentJSON, _ key: String) -> String {
        guard let value = row[key], value != .null else { return "—" }
        let text = ChatTable.text(value)
        if report.source == .toggl, key == "project", text == "0" { return localized("No project") }
        if report.source == .sec {
            if ["metric", "basis"].contains(key), let name = messages?.message(key + "." + text) { return name }
            if key == "kind" {
                if text == "instant" { return localized("Point in time") }
                if text == "annual" { return localized("Annual period") }
            }
            if key == "status", let label = Self.filingStatuses[text] { return localized(label) }
        }
        return text.isEmpty ? "—" : text
    }

    private static let filingStatuses = [
        "unverifiedFY": "Fiscal year unverified", "missing": "No comparable value",
        "unitMismatch": "Unit mismatch", "ambiguous": "Conflicting disclosures",
        "original": "Original disclosure", "repeated": "Repeated without change",
        "changed": "Revised value", "partial": "Partial coverage", "ok": "Complete coverage"
    ]

    var body: some View {
        let trends = report.trends(yearLabel: label("year"), valueLabel: label("value"))
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).desktopUIFont(.headline)
            if report.result.text("status") == "partial" {
                Text(L10n.text("Some results are incomplete.")).foregroundStyle(DesktopWarning())
            }
            if let name = report.result["name"]?.stringValue {
                Text(verbatim: name).desktopUIFont(.body, weight: .medium)
            }
            if report.source == .toggl {
                let total = report.rows.reduce(0) { $0 + ($1["seconds"]?.intValue ?? 0) }
                field(localized("Completed entries"), report.rows.count.formatted(.number.locale(language.locale)))
                field(localized("Total seconds"), total.formatted(.number.locale(language.locale)))
                Text(localized("Entries are selected by start time. Full durations count, including overlaps. Local timers are excluded."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                ComparisonSave(context: context)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack { switcher(trends); Spacer(); ComparisonSave(context: context) }
                    VStack(alignment: .leading) { switcher(trends); ComparisonSave(context: context) }
                }
            }
            if !context.allowsSaving {
                Text(L10n.text("To export, allow storage in the connector’s source data settings and reload the report."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if chart && !trends.isEmpty {
                if report.source == .sec {
                    let metrics = Set(report.rows.map { $0.text("metric") }).sorted()
                    ForEach(metrics, id: \.self) { key in
                        if let name = messages?.message("metric." + key) { field(key, name) }
                    }
                }
                ForEach(trends.indices, id: \.self) { index in
                    ComparisonTrend(trend: trends[index], language: language, selection: $selected)
                }
            } else {
                table
            }
            if let selected, report.rows.indices.contains(selected) {
                details(report.rows[selected])
            }
            Divider()
            metadata
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.shade.color, in: RoundedRectangle(cornerRadius: 10))
        .privacySensitive()
    }

    @ViewBuilder private func switcher(_ trends: [ComparisonReport.Trend]) -> some View {
        if !trends.isEmpty {
            Picker(title, selection: $chart) {
                Text(localized("Trend")).tag(true)
                Text(localized("Table")).tag(false)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    private var table: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    ForEach(keys, id: \.self) { key in
                        Text(verbatim: label(key)).desktopUIFont(.callout, weight: .medium)
                    }
                }
                ForEach(report.rows.indices, id: \.self) { index in
                    let row = report.rows[index]
                    GridRow {
                        ForEach(keys, id: \.self) { key in
                            let value = cell(row, key)
                            Button { selected = index } label: {
                                Text(verbatim: value).monospacedDigit()
                                    .foregroundStyle(index == selected ? palette.link : palette.text.color)
                                    .underline(index == selected)
                                    .lineLimit(3)
                                    .frame(maxWidth: ["description", "tags"].contains(key) ? 260 : nil, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: label(key)))
                            .accessibilityValue(Text(verbatim: value))
                            .accessibilityHint(localized("Show the source row and citation"))
                        }
                    }
                }
            }.padding(.bottom, 10)
        }
    }

    private func details(_ row: ComponentJSON) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(localized("Source row")).desktopUIFont(.headline)
            ForEach(report.source.columns, id: \.self) { key in
                if key == "url", let url = ComparisonReport.filing(row) {
                    link(url)
                } else {
                    field(label(key), cell(row, key))
                }
            }
        }
    }

    private func field(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: name).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            Text(verbatim: value).monospacedDigit().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func link(_ url: URL) -> some View {
        if let serviceLinks, serviceLinks.approval == context.approval,
           let target = serviceLinks.destination(url.absoluteString) {
            ServiceLinkButton(context: serviceLinks, target: target)
                .id(serviceLinks.approval + target.serviceLinkDigest)
        } else {
            Text(verbatim: url.absoluteString)
        }
    }

    private var metadata: some View {
        let labels = ["Source", "Updated", "Retrieved", "Links", "License", "Attribution",
                      "Coverage", "Common years", "Definitions"].map(localized)
        let names = Dictionary(uniqueKeysWithValues: zip(ComparisonReport.Source.worldbank.metadata, labels))
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(report.source.metadata, id: \.self) { key in
                if key == "url", !report.indicatorLinks.isEmpty {
                    ForEach(report.indicatorLinks, id: \.self) { link($0) }
                } else if report.result[key] != nil {
                    field(names[key] ?? label(key), cell(report.result, key))
                }
            }
        }
    }
}

private struct ComparisonTrend: View {
    let trend: ComparisonReport.Trend
    let language: AppLanguage
    @Binding var selection: Int?
    @ViewState private var filter = ChatChartFilter()

    var body: some View {
        let data = ChatChartData(chart: trend.chart, sha256: "")
        let point = Binding<Int?>(get: {
            selection.flatMap { trend.indices.firstIndex(of: $0) }
        }, set: { index in
            selection = index.flatMap { trend.indices.indices.contains($0) ? trend.indices[$0] : nil }
        })
        let chart = ChatChartContext(chart: trend.chart, visibleIndices: data.indices(hiding: filter.hidden),
                                     selection: point, zoom: $filter.zoom, resetID: filter.resetID,
                                     isExpanded: false, language: language)
        ChatChartGraphic(data: data, context: chart, hidden: filter.hidden) { series in
            filter.toggle(series, in: data)
            if let index = point.wrappedValue, filter.hidden.contains(data.series[index]) { selection = nil }
        }
    }
}
