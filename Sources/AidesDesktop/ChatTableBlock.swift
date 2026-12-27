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
            let chinese = DesktopLocalization.shared.language.resolved == .simplifiedChinese
            SettingsActions {
                Text(chinese ? "无法读取明细。" : "Source data unavailable.")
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
    @ViewState private var failure: String?
    @ViewState private var success: String?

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

    private var chinese: Bool { DesktopLocalization.shared.language.resolved == .simplifiedChinese }

    private func label(_ english: String, _ chineseLabel: String) -> String {
        chinese ? chineseLabel : english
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
                             filtered: query.filtered, chinese: chinese)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let source {
                SettingsPairLayout {
                    Text(reading ? label("Daily reading log", "每日阅读记录") : label("Source data", "数据明细"))
                        .desktopContentFont().fontWeight(.semibold)
                    if let groups = projection?.result.groups, !groups.isEmpty {
                        groupPicker(groups, weekly: source.week != nil)
                    }
                }
            } else if chartDigest == nil {
                Text(label("Generated table", "模型生成的表格")).desktopUIFont(.callout).foregroundStyle(.secondary)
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
                let totals = projection?.result.totals.map { $0.label(chinese: chinese) } ?? []
                Text(verbatim: ([count] + totals).joined(separator: chinese ? "，" : "  "))
                    .foregroundStyle(.secondary)
                    .desktopUIFont(.callout, monospacedDigit: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("table-result-summary")
            }
            SettingsActions { controls }
            if let failure {
                Text(verbatim: failure).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            } else if let success {
                Label(success, systemImage: "checkmark.circle").desktopUIFont(.callout)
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
            Picker(label("Filter records", "筛选记录"), selection: $query.group) {
                Text(label("All", "全部")).tag(ChatTableGroup.all)
                Text(label("Weekdays", "工作日")).tag(ChatTableGroup.weekdays)
                Text(label("Weekend", "周末")).tag(ChatTableGroup.weekend)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("table-week-group")
        } else {
            DesktopPicker(label("Group", "分组"), selection: $query.group, options: groups.map { group in
                if case .category(_, let value) = group { return DesktopOption(group, value) }
                return DesktopOption(group, label("All groups", "全部分组"))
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
            case "day", "date", "日期": label("Date", "日期")
            case "activity", "活动": label("Reading", "阅读内容")
            case "minutes", "分钟": label("Minutes", "分钟")
            default: name
            }
        }
        return ChatTable(columns: names, rows: table.rows) ?? table
    }

    private var data: some View {
        ChatNativeTable(table: displayTable, rows: rows, selected: $selected, sort: $query.sort,
                        missing: label("No value", "空值"),
                        copyRows: { if !busy, !selected.isEmpty { copy(chosen) } },
                        menu: { NSHostingMenu(rootView: selectionActions($0)) }) { id in
            selected = [id]
            detailOpen = true
        }
        .frame(height: tableHeight)
        .overlay {
            if !updating && rows.isEmpty {
                Text(table.rows.isEmpty ? label("No rows loaded", "没有已载入的行") :
                    label("No matching rows", "没有匹配的行")).foregroundStyle(.secondary)
            }
        }
        .accessibilityHint(L10n.text("Select rows with the arrow keys. Press Command-C to copy the selection."))
    }

    @ViewBuilder private var controls: some View {
        Button { filterOpen.toggle() } label: {
            Label(label("Filter", "筛选"),
                  systemImage: query.filters.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityIdentifier("table-filters")
        .desktopPopover(isPresented: $filterOpen, width: 320) { filters }
        .help(label("Filter columns", "按列筛选"))
        .disabled(table.rows.isEmpty)
        if query != Query() {
            Button { reset() } label: {
                Text(label("Reset", "重置"))
            }
            .help(label("Reset table", "重置表格"))
        }
        if selected.count == 1 {
            Button(label("View full row", "查看完整行")) { detailOpen = true }
                .desktopPopover(isPresented: $detailOpen, width: 360) { details }
                .disabled(busy)
        }
        DesktopActionMenu(label("Copy & export", "复制与导出")) {
            if !selected.isEmpty {
                selectionActions(selected)
                Divider()
            }
            Button(label("Copy visible data", "复制当前结果")) { copy(filtered) }
                .disabled(rows.isEmpty)
            Button(label("Export current result as CSV…", "将当前结果导出为 CSV…")) { export(filtered, scope: L10n.text("Rows in the current result")) }
                .disabled(rows.isEmpty)
            if query != Query() {
                Button(label("Export all loaded rows as CSV…", "将已载入的全部行导出为 CSV…")) {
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
            Button(label("Copy selected rows", "复制所选行")) { copy(indices) }
            Button(label("Attach selected rows to draft", "将所选行引用到草稿")) { cite(indices) }
                .disabled(selection?.ask == nil)
            Button(label("Export selected rows as CSV…", "将所选行导出为 CSV…")) { export(indices, scope: L10n.text("Selected rows only")) }
        }.disabled(busy || indices.isEmpty)
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(label("Filter columns", "按列筛选")).desktopUIFont(.headline)
            ForEach(table.columns.indices, id: \.self) { column in
                Text(verbatim: displayTable.columns[column]).desktopUIFont(.callout)
                let filter = Binding<String>(
                    get: { query.filters[column] ?? "" },
                    set: { query.filters[column] = $0.isEmpty ? nil : String($0.prefix(256)) }
                )
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField(label("Contains", "包含"), text: filter)
                        .focused($filtering, equals: column)
                        .accessibilityLabel(Text(verbatim: displayTable.columns[column]))
                    DesktopClearSearch(text: filter) { filtering = column }
                }
                .desktopInput(.search)
            }
            Divider()
            HStack {
                Button(label("Reset", "重置")) { reset() }.disabled(query == Query())
                Spacer(minLength: 0)
                Button(label("Done", "完成")) { filterOpen = false }.buttonStyle(.desktopFlatProminent).keyboardShortcut(.defaultAction)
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
                    Text(verbatim: value == .null ? label("No value", "空值") : ChatTable.text(value))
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
                    case .copy: success = label("Copied", "已复制")
                    case .cite: success = label("Attached to draft", "已引用到草稿")
                    case .export: success = label("CSV saved on this Mac", "CSV 已存到本机")
                    default: break
                    }
                }
            } catch {
                if !Task.isCancelled {
                    failure = label("Could not complete the table action. Check access and try again.",
                                    "表格操作失败，请检查访问权限后重试。")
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
                failure = label("Select fewer rows to attach to the draft.", "请减少要引用到草稿的行数。")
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
        let count = label("Exporting \(indices.count) of \(table.totalRows) rows to CSV.",
                          "共 \(table.totalRows) 行，将导出 \(indices.count) 行到 CSV。")
        let warning = label("Formula-like text gets a leading apostrophe. Check before opening in a spreadsheet.",
                            "疑似公式的文本会加上前导单引号。请核对后再用电子表格打开。")
        let choice = ReadingExport(basename: "Table", suffix: "csv",
                                   scope: [scope, count, warning].joined(separator: "\n"))
        let picker = choice.panel()
        panel = picker
        picker.beginSheetModal(for: parent) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, panelOwner.window === parent, context.isCurrent, let destination = picker.url else { return }
            guard parent.isVisible, choice.accepts(destination) else {
                failure = label("Could not save the CSV. Choose a new filename and try again.",
                                "无法保存 CSV，请换一个文件名后重试。")
                return
            }
            perform(.export, indices: indices) { text in
                let bytes = Data(text.utf8)
                do { try PlotExport.write(bytes, to: destination) }
                catch {
                    failure = label("Could not save the CSV. Choose a new filename and try again.",
                                    "无法保存 CSV，请换一个文件名后重试。")
                }
            }
        }
    }
}

enum ChatTableCount {
    static func label(shown: Int, loaded: Int, total: Int, filtered: Bool, chinese: Bool) -> String {
        if loaded == 0 && total > 0 {
            return chinese ? "共 \(total) 行，尚未载入数据" : "0 of \(total) rows loaded"
        }
        if loaded < total {
            if chinese {
                let available = "共 \(total) 行，仅载入前 \(loaded) 行"
                return filtered ? "匹配 \(shown) 行\n" + available : available
            }
            let available = "Loaded the first \(loaded) of \(total) rows"
            let matches = shown == 1 ? "1 match" : "\(shown) matches"
            return filtered ? matches + "\n" + available : available
        }
        if !filtered { return chinese ? "共 \(total) 行" : "Rows: \(total)" }
        if chinese { return "匹配 \(shown) 行，共 \(total) 行" }
        return total == 1 ? "\(shown) of 1 row" : "\(shown) of \(total) rows"
    }
}
