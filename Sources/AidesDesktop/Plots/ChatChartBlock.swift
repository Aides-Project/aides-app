import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The host issues chart artifacts for both samples and source-backed results.
/// A client never draws a model-supplied inline substitute for a denied read.
struct ChatChartBlock: View {
    let context: ChatBlockContext
    @ViewState private var data: ChatChartData?
    @ViewState private var failed = false
    @ViewState private var attempt = 0

    var body: some View {
        Group {
            if let data, context.isCurrent {
                ChatChartPanel(context: context, data: data)
            } else if failed, context.isCurrent, context.block.artifact != nil {
                VStack(alignment: .leading, spacing: 8) {
                    context.fallback
                    let language = DesktopLocalization.shared.language.resolved
                    Text(L10n.text("Chart unavailable.", language: language)).desktopUIFont(.callout)
                    Button(L10n.text("Retry loading")) { attempt += 1 }
                        .desktopUIFont(.callout).buttonStyle(.desktopFlat)
                }
            } else if context.block.artifact == nil || !context.isCurrent {
                context.fallback
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 272)
            }
        }
        .privacySensitive()
        .task(id: attempt) {
            guard context.isCurrent, context.block.artifact != nil else { return }
            failed = false
            do {
                let download = try await context.artifact(for: .display)
                let result = try await ChatChartData.load(download)
                try Task.checkCancellation()
                guard context.isCurrent else { return }
                data = result
            } catch {
                if !Task.isCancelled { data = nil; failed = true }
            }
        }
        .onDisappear { data = nil }
    }
}

private struct ChatChartPanel: View {
    let context: ChatBlockContext
    let data: ChatChartData
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopAccent) private var accent
    @Environment(\.colorScheme) private var scheme
    @ViewState private var filter = ChatChartFilter()
    @ViewState private var details = false
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var panel: NSSavePanel?
    @ViewState private var savedFile: String?
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var failed = false

    private var language: AppLanguage { DesktopLocalization.shared.language.resolved }
    private var indices: [Int] { data.indices(hiding: filter.hidden) }

    var body: some View {
        let visible = indices
        let chart = ChatChartContext(chart: data.chart, visibleIndices: visible,
                                     selection: $filter.selected, zoom: $filter.zoom,
                                     resetID: filter.resetID, isExpanded: context.isExpanded, language: language)
        VStack(alignment: .leading, spacing: 8) {
            ChatChartGraphic(data: data, context: chart, hidden: filter.hidden) { index in
                filter.toggle(index, in: data)
            }
            SettingsPairLayout {
                HStack(spacing: 6) { zoomControls }
                    .labelStyle(.iconOnly)
                    .buttonStyle(DesktopIconButtonStyle())
                DesktopActionMenu {
                    if !filter.hidden.isEmpty {
                        section(hidden: filter.hidden, count: visible.count)
                    }
                    section(hidden: [], count: data.chart.points.count)
                } label: {
                    if pending != nil { ProgressView().controlSize(.small) }
                    else { Label(L10n.text("Export"), systemImage: "square.and.arrow.up") }
                }
                .accessibilityLabel(L10n.text("Export chart or data", language: language))
                .disabled(pending != nil || panel != nil)
                .accessibilityIdentifier("chat-chart-export")
                .background { WorkspaceWindowAnchor(owner: owner) }
            }
            if let savedFile {
                PlotSaveNotice(filename: savedFile)
            } else if failed {
                Text(L10n.text("Export failed. Check access and choose a new filename.", language: language))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            DisclosureGroup(L10n.text("View data", language: language), isExpanded: $details) {
                if details {
                    ChatChartTable(context: context, data: data, indices: visible,
                                   selection: $filter.selected, language: language)
                        .id(filter.hidden).id(filter.resetID).id(language)
                }
            }
            .accessibilityIdentifier("chat-chart-data")
        }
        .desktopUIFont(.body)
        .onDisappear {
            pending?.cancel()
            pending = nil
            let active = panel
            panel = nil
            active?.cancel(nil)
        }
    }

    @ViewBuilder private var zoomControls: some View {
        if ![.pie, .donut].contains(data.chart.kind) {
            Button { filter.zoom = min(8, filter.zoom * 2) } label: {
                Label(L10n.text("Zoom in", language: language), systemImage: "plus.magnifyingglass")
            }.disabled(filter.zoom >= 8).help(L10n.text("Zoom in", language: language))
                .accessibilityIdentifier("chat-chart-zoom-in")
            Button { filter.zoom = max(1, filter.zoom / 2) } label: {
                Label(L10n.text("Zoom out", language: language), systemImage: "minus.magnifyingglass")
            }.disabled(filter.zoom <= 1).help(L10n.text("Zoom out", language: language))
                .accessibilityIdentifier("chat-chart-zoom-out")
        }
        Button { filter.reset() } label: {
            Label(L10n.text("Reset chart", language: language), systemImage: "arrow.counterclockwise")
        }.help(L10n.text("Reset chart", language: language))
            .accessibilityIdentifier("chat-chart-reset")
    }

    private func section(hidden: Set<Int>, count: Int) -> some View {
        let choice = PlotExportChoice.chat(filtered: !hidden.isEmpty, rows: count)
        return Section(choice.title(language: language)) {
            if ChatChartGraphic.canDraw(data.chart, indices: data.indices(hiding: hidden)) {
                Button(choice.label(png: true, language: language) + "…") { export(png: true, hidden: hidden) }
            }
            Button(choice.label(png: false, language: language) + "…") { export(png: false, hidden: hidden) }
        }
    }

    private func export(png: Bool, hidden: Set<Int>) {
        guard pending == nil, panel == nil, context.isCurrent, let parent = owner.window,
              parent.isVisible, parent.attachedSheet == nil else { return }
        failed = false
        savedFile = nil
        let count = data.indices(hiding: hidden).count
        // Freeze the language for this export, from the save panel to PNG or CSV.
        let language = self.language
        let choice = PlotExportChoice.chat(filtered: !hidden.isEmpty, rows: count).file(png: png, language: language)
        let picker = choice.panel()
        panel = picker
        picker.beginSheetModal(for: parent) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, owner.window === parent, let destination = picker.url else { return }
            guard parent.isVisible, choice.accepts(destination), context.isCurrent else { failed = true; return }
            pending = Task {
                defer { if !Task.isCancelled { pending = nil } }
                do {
                    let bytes: Data
                    if png {
                        guard let image = ChatChartGraphic.png(data: data, hidden: hidden, language: language,
                                                               typography: typography, scheme: scheme, accent: accent)
                        else { throw CancellationError() }
                        bytes = image
                    } else {
                        bytes = try await data.csv(data.indices(hiding: hidden), language: language)
                    }
                    // Check after the save dialog and encoding, immediately
                    // before writing. A display lease cannot grant export.
                    let checked = try await context.artifact(for: .export)
                    try Task.checkCancellation()
                    guard context.isCurrent, checked.format == .chart, checked.sha256 == data.sha256
                    else { throw CancellationError() }
                    try PlotExport.write(bytes, to: destination)
                    savedFile = destination.lastPathComponent
                } catch {
                    if !Task.isCancelled { failed = true }
                }
            }
        }
    }
}

struct ChatChartTable: View {
    let context: ChatBlockContext
    let data: ChatChartData
    let indices: [Int]
    @Binding var selection: Int?
    let language: AppLanguage
    @ViewState private var table: ChatTable?
    @ViewState private var retry = 0
    @ViewState private var failed = false

    var body: some View {
        Group {
            if let table, context.isCurrent {
                let row = Binding<Int?>(
                    get: { selection.flatMap { indices.firstIndex(of: $0) } },
                    set: { id in selection = id.flatMap { indices.indices.contains($0) ? indices[$0] : nil } }
                )
                ChatDataTable(table: table, context: context, chartSelection: row, chartDigest: data.sha256)
            } else if failed, context.isCurrent {
                Text(L10n.text("Could not display these rows.", language: language)).desktopUIFont(.callout)
                Button(L10n.text("Retry loading")) { retry += 1 }.buttonStyle(.desktopFlat)
            } else if context.isCurrent {
                ProgressView().controlSize(.small)
            } else {
                context.fallback
            }
        }
        .task(id: retry) {
            guard context.isCurrent else { return }
            failed = false
            do {
                let result = try await data.projectedRows(indices, language: language)
                try Task.checkCancellation()
                guard context.isCurrent else { return }
                table = result
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
