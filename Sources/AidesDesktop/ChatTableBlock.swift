import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatTableBlock: View {
    let context: ChatBlockContext

    @ViewState private var source: ChatSourceTable?
    @ViewState private var failed = false
    @ViewState private var attempt = 0

    var body: some View {
        if context.block.artifact != nil {
            sourceView
                .task(id: attempt) {
                    guard context.isCurrent else { return }
                    failed = false
                    do {
                        let download = try await context.artifact(for: .display)
                        let value = try await Self.decode(context.block, download)
                        try Task.checkCancellation()
                        guard context.isCurrent else { return }
                        source = value
                    } catch {
                        if !Task.isCancelled { source = nil; failed = true }
                    }
                }
                .onDisappear { source = nil }
                .privacySensitive()
        } else if context.block.text == nil, !context.block.id.hasPrefix("src1:"),
           let payload = context.block.payload, let table = ChatTable(payload) {
            ChatDataTable(table: table, context: context)
        } else {
            context.fallback
        }
    }

    @ViewBuilder private var sourceView: some View {
        if let source, context.isCurrent {
            ChatDataTable(table: source.table, context: context, source: source)
        } else if failed, context.isCurrent {
            SettingsActions {
                Text(L10n.text("Source data unavailable.", id: "chatTable.unavailable"))
                Button(L10n.text("Retry loading")) { attempt += 1 }
            }
        } else if !context.isCurrent {
            context.fallback
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 144)
        }
    }

    @concurrent private static func decode(_ block: MessageBlock, _ download: ArtifactDownload) async throws -> ChatSourceTable {
        guard download.format == .csv, block.artifact == download.access.reference,
              let source = ChatSourceTable(block: block, csv: download.data), source.digest == download.sha256
        else { throw CancellationError() }
        return source
    }
}

/// Native Table virtualizes its rows, keeps the headers visible, and exposes
/// the same selection to VoiceOver, the keyboard and the action menu.
struct ChatDataTable: View {
    let table: ChatTable
    let context: ChatBlockContext
    // A chart may expose one selected point. Table IDs remain stable across
    // sorting and filtering. Multi-row selections stay local to the table.
    var chartSelection: Binding<Int?>? = nil
    var chartDigest: String? = nil
    var source: ChatSourceTable? = nil
    @Environment(\.desktopTypography) private var typography
    @Environment(\.selectionContext) private var selection
    @ViewState private var selected: Set<Int> = []
    @ViewState private var query = Query()
    @ViewState private var filterOpen = false
    @FocusState private var filtering: Int?
    @ViewState private var detailOpen = false
    @ViewState private var projection: Projection?
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var panelOwner = WorkspacePresentation()
    @ViewState private var panel: NSSavePanel?
    @ViewState private var failure: Notice?
    @ViewState private var success: Notice?

    // The outcome belongs to this table. Display it in the current language,
    // without replaying the operation when the user changes languages.
    private enum Notice {
        case copied, attached, saved, actionFailed, fewerRows, saveFailed

        var text: String {
            switch self {
            case .copied: L10n.text("Copied", id: "chatTable.copied")
            case .attached: L10n.text("Attached to draft", id: "chatTable.attached")
            case .saved: L10n.text("CSV saved on this Mac", id: "chatTable.saved")
            case .actionFailed: L10n.text("Could not complete the table action. Check access and try again.", id: "chatTable.actionFailed")
            case .fewerRows: L10n.text("Select fewer rows to attach to the draft.", id: "chatTable.fewerRows")
            case .saveFailed: L10n.text("Could not save the CSV. Choose a new filename and try again.", id: "chatTable.saveFailed")
            }
        }
    }

    private struct Query: Equatable, Sendable {
        var filters: [Int: String] = [:]
        var sort: [ChatTable.Sort] = []
        var group = ChatTableGroup.all
        var filtered: Bool { group != .all || !filters.isEmpty }
    }

    private struct Request: Equatable {
        let table: ChatTable
        let query: Query
        let source: ChatSourceTable?
    }

    private struct Projection {
        let request: Request
        let result: ChatTableProjection

        @concurrent static func compute(_ request: Request) async throws -> Self {
            let query = request.query
            if !query.filters.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
            try Task.checkCancellation()
            let result = ChatTableProjection(table: request.table, source: request.source,
                                             filters: query.filters, sort: query.sort, group: query.group)
            try Task.checkCancellation()
            return Projection(request: request, result: result)
        }
    }

    private var reading: Bool { source?.week != nil && context.block.id.hasSuffix(":weekly-table") }

    private var request: Request { Request(table: table, query: query, source: source) }
    private var rows: [ChatTable.Row] {
        guard let projection, projection.request.table == table else { return [] }
        return projection.result.rows
    }
    private var updating: Bool { projection?.request != request }
    private var busy: Bool { pending != nil || panel != nil || updating }
    private var filtered: [Int] { rows.map(\.id) }
    private var chosen: [Int] { rows.compactMap { selected.contains($0.id) ? $0.id : nil } }

    private var count: String {
        ChatTableCount.label(shown: rows.count, loaded: table.rows.count, total: table.totalRows,
                             filtered: query.filtered)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let source {
                SettingsPairLayout {
                    Text(reading ? L10n.text("Daily reading log", id: "chatTable.daily") : L10n.text("Source data", id: "chatTable.source"))
                        .desktopContentFont().fontWeight(.semibold)
                    if let groups = projection?.result.groups, !groups.isEmpty {
                        groupPicker(groups, weekly: source.week != nil)
                    }
                }
            } else if chartDigest == nil {
                Text(L10n.text("Generated table", id: "chatTable.generated")).desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            if projection?.request.table == table {
                if let chartSelection {
                    data
                        .onChange(of: chartSelection.wrappedValue, initial: true) { _, id in
                            if let id, rows.contains(where: { $0.id == id }) {
                                selected = [id]
                            } else if selected.count == 1 {
                                selected = []
                            }
                        }
                        .onChange(of: selected) { _, ids in
                            chartSelection.wrappedValue = ids.count == 1 ? ids.first : nil
                        }
                } else {
                    data
                }
            } else {
                Color.clear.frame(height: tableHeight)
            }
            if updating {
                ProgressView().controlSize(.small)
            } else {
                let summary = (projection?.result.totals ?? []).reduce(count) { prefix, total in
                    L10n.text("\(prefix)  \(total.label())", id: "chatTable.summary")
                }
                Text(verbatim: summary)
                    .foregroundStyle(.secondary)
                    .desktopUIFont(.callout, monospacedDigit: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("table-result-summary")
            }
            SettingsActions { controls }
            if let failure {
                Text(verbatim: failure.text).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            } else if let success {
                Label(success.text, systemImage: "checkmark.circle").desktopUIFont(.callout)
            }
        }
        .desktopUIFont(.body)
        .onChange(of: query) { success = nil }
        .onChange(of: selected) { success = nil }
        .privacySensitive()
        .onChange(of: table) {
            cancel()
            reset()
            filterOpen = false
            detailOpen = false
        }
        .task(id: request) {
            do {
                let value = try await Projection.compute(request)
                try Task.checkCancellation()
                selected.formIntersection(value.result.rows.map(\.id))
                projection = value
            } catch { /* A superseded projection is never displayed. */ }
        }
        .onDisappear { cancel() }
        .background { WorkspaceWindowAnchor(owner: panelOwner).allowsHitTesting(false).accessibilityHidden(true) }
        .accessibilityIdentifier("chat-data-table")
    }

    @ViewBuilder private func groupPicker(_ groups: [ChatTableGroup], weekly: Bool) -> some View {
        if weekly {
            Picker(L10n.text("Filter records", id: "chatTable.filterRecords"), selection: $query.group) {
                Text(L10n.text("All", id: "chatTable.all")).tag(ChatTableGroup.all)
                Text(L10n.text("Weekdays", id: "chatTable.weekdays")).tag(ChatTableGroup.weekdays)
                Text(L10n.text("Weekend", id: "chatTable.weekend")).tag(ChatTableGroup.weekend)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("table-week-group")
        } else {
            DesktopPicker(L10n.text("Group", id: "chatTable.group"), selection: $query.group, options: groups.map { group in
                if case .category(_, let value) = group { return DesktopOption(group, value) }
                return DesktopOption(group, L10n.text("All groups", id: "chatTable.allGroups"))
            })
            .accessibilityIdentifier("table-category-group")
        }
    }

    private var tableHeight: CGFloat {
        let shown = source == nil || projection == nil ? table.rows.count : rows.count
        return ChatTableLayout.viewportHeight(rows: shown, metrics: ChatReadingMetrics(typography),
                                              expanded: context.isExpanded)
    }

    // Localize recognized weekly headers only. Clipboard, draft attachments
    // and CSV always use the original column names and original row offsets.
    private var displayTable: ChatTable {
        guard reading else { return table }
        let names = table.columns.map { name in
            switch name.trimmingCharacters(in: .whitespaces).lowercased() {
            case "day", "date", "日期": L10n.text("Date", id: "chatTable.date")
            case "activity", "活动": L10n.text("Reading", id: "chatTable.reading")
            case "minutes", "分钟": L10n.text("Minutes", id: "chatTable.minutes")
            default: name
            }
        }
        return ChatTable(columns: names, rows: table.rows) ?? table
    }

    private var data: some View {
        ChatNativeTable(table: displayTable, rows: rows, selected: $selected, sort: $query.sort,
                        missing: L10n.text("No value", id: "chatTable.noValue"),
                        copyRows: { if !busy, !selected.isEmpty { copy(chosen) } },
                        menu: { NSHostingMenu(rootView: selectionActions($0)) }) { id in
            selected = [id]
            detailOpen = true
        }
        .frame(height: tableHeight)
        .overlay {
            if !updating && rows.isEmpty {
                Text(table.rows.isEmpty ? L10n.text("No rows loaded", id: "chatTable.noRows") :
                    L10n.text("No matching rows", id: "chatTable.noResults")).foregroundStyle(.secondary)
            }
        }
        .accessibilityHint(L10n.text("Select rows with the arrow keys. Press Command-C to copy the selection."))
    }

    @ViewBuilder private var controls: some View {
        Button { filterOpen.toggle() } label: {
            Label(L10n.text("Filter", id: "chatTable.filter"),
                  systemImage: query.filters.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityIdentifier("table-filters")
        .desktopPopover(isPresented: $filterOpen, width: 320) { filters }
        .help(L10n.text("Filter columns", id: "chatTable.filterColumns"))
        .disabled(table.rows.isEmpty)
        if query != Query() {
            Button { reset() } label: {
                Text(L10n.text("Reset", id: "chatTable.reset"))
            }
            .help(L10n.text("Reset table", id: "chatTable.resetTable"))
        }
        if selected.count == 1 {
            Button(L10n.text("View full row", id: "chatTable.fullRow")) { detailOpen = true }
                .desktopPopover(isPresented: $detailOpen, width: 360) { details }
                .disabled(busy)
        }
        DesktopActionMenu(L10n.text("Copy & export", id: "chatTable.copyExport")) {
            if !selected.isEmpty {
                selectionActions(selected)
                Divider()
            }
            Button(L10n.text("Copy visible data", id: "chatTable.copyVisible")) { copy(filtered) }
                .disabled(rows.isEmpty)
            Button(L10n.text("Export current result as CSV…", id: "chatTable.exportVisible")) { export(filtered, scope: L10n.text("Rows in the current result")) }
                .disabled(rows.isEmpty)
            if query != Query() {
                Button(L10n.text("Export all loaded rows as CSV…", id: "chatTable.exportLoaded")) {
                    export(Array(table.rows.indices), scope: L10n.text("All loaded rows"))
                }
            }
        }
        .disabled(busy || table.rows.isEmpty)
        .accessibilityIdentifier("table-actions")
    }

    private func selectionActions(_ ids: Set<Int>) -> some View {
        let indices = rows.compactMap { ids.contains($0.id) ? $0.id : nil }
        return Group {
            Button(L10n.text("Copy selected rows", id: "chatTable.copySelected")) { copy(indices) }
            Button(L10n.text("Attach selected rows to draft", id: "chatTable.attachSelected")) { cite(indices) }
                .disabled(selection?.ask == nil)
            Button(L10n.text("Export selected rows as CSV…", id: "chatTable.exportSelected")) { export(indices, scope: L10n.text("Selected rows only")) }
        }.disabled(busy || indices.isEmpty)
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("Filter columns", id: "chatTable.filterColumns")).desktopUIFont(.headline)
            ForEach(table.columns.indices, id: \.self) { column in
                Text(verbatim: displayTable.columns[column]).desktopUIFont(.callout)
                let filter = Binding<String>(
                    get: { query.filters[column] ?? "" },
                    set: { query.filters[column] = $0.isEmpty ? nil : String($0.prefix(256)) }
                )
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField(L10n.text("Contains", id: "chatTable.contains"), text: filter)
                        .focused($filtering, equals: column)
                        .accessibilityLabel(Text(verbatim: displayTable.columns[column]))
                    DesktopClearSearch(text: filter) { filtering = column }
                }
                .desktopInput(.search)
            }
            Divider()
            HStack {
                Button(L10n.text("Reset", id: "chatTable.reset")) { reset() }.disabled(query == Query())
                Spacer(minLength: 0)
                Button(L10n.text("Done", id: "chatTable.done")) { filterOpen = false }.buttonStyle(.desktopFlatProminent).keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.desktopFlat)
        }
    }

    @ViewBuilder private var details: some View {
        if let row = chosen.first, table.rows.indices.contains(row) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(table.columns.indices, id: \.self) { column in
                    let value = table.rows[row][column]
                    Text(verbatim: displayTable.columns[column]).desktopUIFont(.headline)
                    Text(verbatim: value == .null ? L10n.text("No value", id: "chatTable.noValue") : ChatTable.text(value))
                        .desktopContentFont().fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func reset() {
        query = Query()
        selected = []
        failure = nil
        success = nil
    }

    private func cancel() {
        pending?.cancel()
        pending = nil
        let active = panel
        panel = nil
        active?.cancel(nil)
    }

    @concurrent private static func prepare(_ table: ChatTable, indices: [Int], export: Bool) async -> String {
        export ? table.csv(indices: indices) : table.clipboard(indices: indices)
    }

    private func perform(_ purpose: ArtifactPurpose, indices: [Int],
                         action: @escaping @MainActor (String) throws -> Void) {
        guard !busy, context.isCurrent, !indices.isEmpty, indices.allSatisfy(table.rows.indices.contains) else { return }
        failure = nil
        success = nil
        pending = Task {
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let text = await Self.prepare(table, indices: indices, export: purpose == .export)
                try Task.checkCancellation()
                if context.block.artifact != nil {
                    let checked: ArtifactDownload
                    do {
                        checked = try await context.artifact(for: purpose)
                    } catch {
                        // Access can disappear before the journal update arrives.
                        // Drop the old row views when the host rejects a fresh use.
                        if source != nil, case ServerError.response(let status, _) = error,
                           [401, 403, 404, 410].contains(status) { context.lifetime.invalidate() }
                        throw error
                    }
                    if let source {
                        guard checked.format == .csv, checked.sha256 == source.digest, source.table == table
                        else { context.lifetime.invalidate(); throw CancellationError() }
                    } else {
                        guard let chartDigest, checked.format == .chart, checked.sha256 == chartDigest
                        else { throw CancellationError() }
                    }
                }
                try Task.checkCancellation()
                guard context.isCurrent else { throw CancellationError() }
                try action(text)
                if failure == nil {
                    switch purpose {
                    case .copy: success = .copied
                    case .cite: success = .attached
                    case .export: success = .saved
                    default: break
                    }
                }
            } catch {
                if !Task.isCancelled {
                    failure = .actionFailed
                }
            }
        }
    }

    private func copy(_ indices: [Int]) {
        perform(.copy, indices: indices) { text in
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(text, forType: .string) else { throw CancellationError() }
        }
    }

    private func cite(_ indices: [Int]) {
        perform(.cite, indices: indices) { text in
            guard let selection, selection.active(), let ask = selection.ask,
                  let excerpt = SelectionExcerpt(text, range: NSRange(location: 0, length: text.utf16.count)) else {
                failure = .fewerRows
                return
            }
            try ask(excerpt.attachment)
        }
    }

    private func export(_ indices: [Int], scope: String) {
        guard !busy, !indices.isEmpty, indices.allSatisfy(table.rows.indices.contains),
              context.isCurrent, let parent = panelOwner.window, parent.isVisible, parent.attachedSheet == nil else { return }
        failure = nil
        success = nil
        let count = ChatTableCount.exporting(indices.count, total: table.totalRows)
        let warning = L10n.text("Formula-like text gets a leading apostrophe. Check before opening in a spreadsheet.", id: "chatTable.formulaWarning")
        let choice = ReadingExport(basename: "Table", suffix: "csv",
                                   scope: [scope, count, warning].joined(separator: "\n"))
        let picker = choice.panel()
        panel = picker
        picker.beginSheetModal(for: parent) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, panelOwner.window === parent, context.isCurrent, let destination = picker.url else { return }
            guard parent.isVisible, choice.accepts(destination) else {
                failure = .saveFailed
                return
            }
            perform(.export, indices: indices) { text in
                let bytes = Data(text.utf8)
                do { try PlotExport.write(bytes, to: destination) }
                catch {
                    failure = .saveFailed
                }
            }
        }
    }
}

enum ChatTableCount {
    static func label(shown: Int, loaded: Int, total: Int, filtered: Bool,
                      language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let locale = language.resolved.locale
        if loaded == 0 && total > 0 {
            return L10n.plural("chatTable.notLoaded", count: total, language: language)
        }
        if loaded < total {
            let available = L10n.plural("chatTable.partial", count: total,
                                        values: [loaded.formatted(.number.locale(locale))], language: language)
            guard filtered else { return available }
            let matches = L10n.plural("chatTable.matches", count: shown, language: language)
            return matches + "\n" + available
        }
        if !filtered { return L10n.plural("chatTable.rows", count: total, language: language) }
        return L10n.plural("chatTable.filtered", count: total,
                           values: [shown.formatted(.number.locale(locale))], language: language)
    }

    static func exporting(_ selected: Int, total: Int,
                          language: AppLanguage = DesktopLocalization.shared.language) -> String {
        L10n.plural("chatTable.exporting", count: total,
                    values: [selected.formatted(.number.locale(language.resolved.locale))], language: language)
    }
}
