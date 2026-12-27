import AidesCore
import AppKit
import SwiftUI

extension ComponentPage {
    /// Only a completed, visible collection can establish that there are no rows.
    /// Option dictionaries and other metadata often arrive before the first page.
    func primaryListEmpty(data: [String:ComponentJSON], fields: ComponentJSON) -> Bool {
        var lists = Set<String>(), permanent = Set<String>(), options = Set<String>()
        var hasLists = false
        func collect(_ nodes: [ComponentJSON], visible: Bool, conditional: Bool) {
            for node in nodes {
                let shown = visible && (node["visibleWhen"] == nil || fields.flag(node.text("visibleWhen")))
                let optional = conditional || node["visibleWhen"] != nil
                let id = node.text("source")
                switch node.text("type") {
                case "list", "table", "calendar":
                    hasLists = true
                    if shown { lists.insert(id) }
                    if !optional { permanent.insert(id) }
                case "picker","multiselect","segmented": options.insert(id)
                default: collect(node.items("children"), visible:shown, conditional:optional)
                }
            }
        }
        collect(controls,visible:true,conditional:false)
        // A toggle can reveal an option catalog alongside the records.
        // Its metadata must not mask a completed, empty main collection.
        if !permanent.isEmpty { lists.subtract(options.subtracting(permanent)) }
        let ids = hasLists ? lists : Set(sources.map(\.fieldID))
        return !ids.isEmpty && ids.allSatisfy { id in
            guard let source = sources.first(where: { $0.fieldID == id }), let value = data[id],
                  !value.flag("partial"), ["", "ok", "success", "empty"].contains(value.text("status"))
            else { return false }
            // PageReadBatch supplies an empty placeholder before a search starts.
            if let query = source["input"]?["query"]?.stringValue, query.hasPrefix("$state."),
               fields.text(String(query.dropFirst(7))).trimmed.isEmpty { return false }
            if let array = value.arrayValue ?? value["items"]?.arrayValue { return array.isEmpty }
            return value.text("status") == "empty" && value["items"] == nil
        }
    }
}

struct PresentationRows: View {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.componentMessages) private var messages
    @Environment(\.desktopTypography) private var typography
    @FocusState private var searchFocused: Bool
    let table: Bool
    let title: String
    let columns: [PageColumn]
    let rows: [ComponentJSON]
    let action: String?
    let perform: (ComponentJSON) -> Void
    let reference: ((ComponentJSON) -> (() -> Void)?)?
    var highlightedRecord: String? = nil
    var openRow: ((ComponentJSON) -> Void)?
    var scroll: ScrollViewProxy?
    private struct Anchor: Hashable {
        let list: UUID
        let index: Int
    }
    @ViewState private var list = UUID()
    let reset: (ComponentJSON?) -> Void
    let editor: (ComponentJSON) -> AnyView
    @ViewState private var search = ""
    @ViewState private var selection: Int?
    @ViewState private var sort = ""
    @ViewState private var descending = false
    @ViewState private var page = 0
    var drivePager: ComponentDrivePager?
    // The server already bounded the page and supplied its continuation.
    // Do not present two competing sets of pagination controls.
    private var pageSize: Int { drivePager == nil ? 25 : 500 }
    @ViewState private var width: CGFloat = 0

    private var visible: [PageColumn] { columns.filter { !$0.detailOnly } }
    private var wide: Bool {
        table && width >= CGFloat(visible.count * 126 + (action == nil ? 20 : 115)) * typography.uiSize / 13
    }

    private func choose(_ index: Int?) {
        guard selection != index else { return }
        reset(index.flatMap { rows.indices.contains($0) ? rows[$0] : nil })
        selection = index
    }

    private var matching: [Int] {
        let matches = rows.indices.filter { index in
            search.isEmpty || columns.contains { $0.display(rows[index][$0.key]).localizedCaseInsensitiveContains(search) }
        }
        guard !sort.isEmpty else { return matches }
        return matches.sorted { a,b in
            let x = rows[a][sort]?.printable ?? "", y = rows[b][sort]?.printable ?? ""
            let comparison: ComparisonResult
            if let column = columns.first(where: { $0.key == sort }), column.numeric,
               let amount = Decimal(string:x), let other = Decimal(string:y) {
                comparison = NSDecimalNumber(decimal:amount).compare(NSDecimalNumber(decimal:other))
            } else { comparison = x.localizedStandardCompare(y) }
            return comparison == (descending ? .orderedDescending : .orderedAscending)
        }
    }

    var body: some View {
        let filtered = matching
        let matches = filtered.dropFirst(page * pageSize).prefix(pageSize)
        VStack(alignment:.leading,spacing:8) {
            if !title.isEmpty { Text(title).desktopUIFont(.headline) }
            drivePager
            if rows.count > 6 || (table && rows.count > 1) || !search.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    TextField((messages?.message("ui.filter") ?? L10n.text("Filter")), text: $search).focused($searchFocused)
                    DesktopClearSearch(text: $search) { searchFocused = true }
                }.desktopInput(.search)
                    .onChange(of:search) { page = 0; choose(nil) }
                if filtered.count > pageSize {
                    ViewThatFits(in: .horizontal) {
                        HStack { sortPicker; Spacer(); pager(filtered.count) }.fixedSize()
                        VStack(alignment: .leading) { sortPicker; pager(filtered.count) }
                    }
                } else { sortPicker }
            }
            if wide && !matches.isEmpty {
                HStack(spacing:10) {
                    ForEach(visible,id:\.key) { field in
                        Text(field.label).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            .frame(maxWidth:.infinity, alignment:field.numeric ? .trailing : .leading)
                    }
                    Image(systemName:"chevron.right").hidden()
                    if let action { Button(action) {}.buttonStyle(.desktopFlat).hidden() }
                }.padding(.horizontal,8).accessibilityHidden(true)
            }
            if filtered.isEmpty && !rows.isEmpty && !search.isEmpty {
                Text(ccText("No records match this filter.", "没有符合此筛选条件的记录。"))
                    .foregroundStyle(DesktopSecondary())
            }
            LazyVStack(alignment:.leading,spacing:0) {
                ForEach(matches,id:\.self) { index in
                    let item = rows[index]
                    let expanded = selection == index
                    VStack(alignment:.leading,spacing:10) {
                        HStack(spacing:10) {
                            Button {
                                if let openRow { openRow(item) }
                                else { choose(expanded ? nil : index) }
                            } label: {
                                HStack(spacing:10) {
                                    cells(item)
                                    Image(systemName:"chevron.right")
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                        .rotationEffect(.degrees(expanded ? 90 : 0))
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(openRow == nil ? (expanded ? L10n.text("Expanded") : L10n.text("Collapsed")) : L10n.text("Open view"))
                            .accessibilityIdentifier(openRow == nil ? "component-record" : "component-widget-open-record")
                            if let action { Button(action) { perform(item) }.buttonStyle(.desktopFlat) }
                        }
                        if expanded {
                            VStack(alignment:.leading,spacing:7) {
                                ForEach(columns,id:\.key) { field in
                                    if let value = item[field.key] {
                                        LabeledContent(field.label) {
                                            SelectionText(field.display(value))
                                                .fixedSize(horizontal:false,vertical:true)
                                        }
                                    }
                                }
                                if let use = reference?(item) {
                                    Button(L10n.text("Use in a Chat"),action:use).buttonStyle(.desktopFlat)
                                }
                                editor(item)
                            }
                            .padding(6)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth:.infinity,alignment:.leading)
                    .background(expanded ? palette.bubble.background : .clear,in:RoundedRectangle(cornerRadius:8))
                    .overlay(alignment:.bottom) { if index != matches.last { Divider() } }
                    .id(Anchor(list:list,index:index))
                }
            }
        }
        .onGeometryChange(for:CGFloat.self) { $0.size.width } action:{ width = $0 }
        .onChange(of:rows,initial:true) { page = 0; choose(nil); highlight() }
        .onChange(of:highlightedRecord) { highlight() }
        .task(id:selection) {
            guard let selection, rows.indices.contains(selection),
                  rows[selection].fieldID == highlightedRecord else { return }
            scroll?.scrollTo(Anchor(list:list,index:selection),anchor:.center)
        }
    }

    private func pager(_ count: Int) -> some View {
        HStack(spacing: 8) {
            Button(L10n.text("Previous page")) { page -= 1; choose(nil) }.disabled(page == 0)
            Text("\(page+1) / \((count + pageSize - 1) / pageSize)").monospacedDigit()
            Button(L10n.text("Next page")) { page += 1; choose(nil) }
                .disabled((page+1)*pageSize >= count)
        }.buttonStyle(.desktopFlat)
    }

    private var sortPicker: some View {
        let selection = Binding(get: { sort }, set: { key in
            descending = sort == key && !descending
            sort = key
            page = 0
            choose(nil)
        })
        let options = columns.map { field in
            DesktopOption(field.key, field.label, systemImage: sort == field.key
                ? (descending ? "arrow.down" : "arrow.up") : nil)
        }
        return DesktopPicker(L10n.text("Sort"), selection: selection, options: options,
                             showsLabel: false, allowsReselection: true)
    }

    private func highlight() {
        guard let id = highlightedRecord, let index = rows.firstIndex(where:{ $0.fieldID == id }) else { return }
        search = ""
        sort = ""
        page = index / pageSize
        choose(index)
    }

    /// Compact rows have no shared column headers. Omit a secondary label
    /// only when its formatted value is blank, keeping explicit placeholders.
    static func compactDetails(_ item: ComponentJSON, columns: [PageColumn]) -> [String] {
        let values = columns.lazy.filter { !$0.detailOnly }.dropFirst().compactMap { field -> String? in
            let value = field.display(item[field.key])
            guard !value.trimmed.isEmpty else { return nil }
            return field.label + " " + value
        }
        return Array(values.prefix(2))
    }

    @ViewBuilder private func cells(_ item: ComponentJSON) -> some View {
        if wide {
            ForEach(visible,id:\.key) { field in
                let value = field.display(item[field.key])
                Text(value).monospacedDigit().lineLimit(2).help(value)
                    .frame(maxWidth:.infinity,alignment:field.numeric ? .trailing : .leading)
            }
        } else {
            VStack(alignment:.leading,spacing:4) {
                if let first = visible.first {
                    Text(first.display(item[first.key])).fontWeight(.medium).lineLimit(2)
                }
                let more = Self.compactDetails(item,columns:columns)
                ForEach(more.indices, id: \.self) { index in
                    Text(verbatim:more[index]).desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).monospacedDigit()
                        .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

struct PresentationResult: View {
    @Environment(\.componentMessages) private var messages
    @Environment(\.desktopPalette) private var palette
    let node: ComponentJSON
    let title: String
    let result: ComponentJSON
    let columns: [PageColumn]
    let query: String
    let reference: ((ComponentJSON) -> (() -> Void)?)?
    var serviceLinks: ComponentServiceLinks?
    var readSummary: ServiceReadSummary? = nil

    var body: some View {
        let items = ComponentPage.rows(node["itemsKey"] == nil ? result : result[node.text("itemsKey")])
        VStack(alignment:.leading,spacing:10) {
            if !title.isEmpty { Text(title).desktopUIFont(.headline) }
            if let warning = Self.warning(result:result,itemsKey:node["itemsKey"]?.stringValue,summary:readSummary) {
                Text(verbatim:warning).foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
            } else if items.isEmpty {
                Text(messages?.message("ui.no_results") ?? L10n.text("No results")).foregroundStyle(DesktopSecondary())
            }
            ForEach(items.indices,id:\.self) { index in
                let item = items[index]
                if index > 0 { Divider() }
                ForEach(columns,id:\.key) { column in
                    if let serviceLinks,
                       let target = serviceLinks.destination(column: column.key, item: item, index: index) {
                        ServiceLinkButton(context: serviceLinks, target: target)
                            .id(serviceLinks.approval + target.serviceLinkDigest)
                    } else if let entry = item[column.key] {
                        if let strings = entry.arrayValue {
                            field(column, value:strings.isEmpty ? "—" : strings.map(\.printable).joined(separator:", "))
                        } else { field(column, value:column.display(entry)) }
                    }
                }
                if let use = reference?(item) {
                    Button(L10n.text("Use in a Chat"),action:use).buttonStyle(.desktopFlat)
                }
            }
        }
        .padding(14).frame(maxWidth:.infinity,alignment:.leading)
        .background(palette.shade.color,in:RoundedRectangle(cornerRadius:10))
    }

    static func warning(result: ComponentJSON, itemsKey: String?, summary: ServiceReadSummary?) -> String? {
        if itemsKey == "items", let summary { return summary.message }
        return notice(result:result,itemsKey:itemsKey)?.message
    }

    static func notice(result: ComponentJSON, itemsKey: String?) -> ExternalServiceState? {
        let key = itemsKey ?? "items"
        if (itemsKey != nil || result[key] != nil), ComponentPage.rows(result[key]).isEmpty {
            if let issue = ExternalServiceState.notice(result) { return issue }
            if result[key]?.arrayValue == nil || !["", "ok", "success", "empty"].contains(result.text("status")) {
                return .unavailable
            }
        }
        return result.flag("partial") ? .partial : nil
    }

    @ViewBuilder private func field(_ column: PageColumn, value: String) -> some View {
        if column.format == "path" || column.format == "lines" {
            let lines = value.split(separator:"\n",omittingEmptySubsequences:false)
            let entries = value.hasSuffix("\n") ? lines.dropLast() : lines[...]
            if value.isEmpty || entries.isEmpty { Text((messages?.message("ui.no_visible_entries") ?? L10n.text("No visible entries"))).foregroundStyle(DesktopSecondary()) }
            else {
                HStack(alignment:.top) {
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:5) {
                            ForEach(entries.indices,id:\.self) { i in
                                Label(String(entries[i]),systemImage:column.format == "path" ? "folder" : "doc")
                                    .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(height:min(260, CGFloat(entries.count)*26 + 38))
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value,forType:.string)
                    } label: { Label((messages?.message("ui.copy") ?? L10n.text("Copy")),systemImage:"doc.on.doc") }
                        .labelStyle(.iconOnly).buttonStyle(.desktopFlat).help((messages?.message("ui.copy") ?? L10n.text("Copy")))
                }
            }
        } else {
            HStack(alignment:.firstTextBaseline,spacing:12) {
                Text(column.label).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if column.numeric { Spacer() }
                if node.text("action") == "lookup", result.text("source") == "system", column.key != "term" {
                    Text(highlight(value)).textSelection(.disabled).fixedSize(horizontal:false,vertical:true)
                } else if column.numeric {
                    Text(highlight(value)).monospacedDigit().textSelection(.enabled)
                        .fixedSize(horizontal:false, vertical:true)
                } else {
                    SelectionText(value,style:column.key == "text" ? .content : .body,emphasis:query)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
        }
    }

    private func highlight(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        let needle = query.trimmingCharacters(in:.whitespacesAndNewlines)
        if !needle.isEmpty, let range = value.range(of:needle,options:[.caseInsensitive,.diacriticInsensitive]) {
            value[range].backgroundColor = palette.selection.background
            value[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return value
    }
}

struct PresentationBars: View {
    @Environment(\.desktopPalette) private var palette
    let title: String
    let rows: [ComponentJSON]
    let columns: [PageColumn]

    var body: some View {
        if let label = columns.first, let amount = columns.last, !rows.isEmpty {
            let values = rows.prefix(50).map { Double($0[amount.key]?.printable ?? "") ?? .nan }
            let axis = SignedAxis(values)
            VStack(alignment:.leading,spacing:11) {
                if !title.isEmpty { Text(title).desktopUIFont(.headline) }
                ForEach(values.indices,id:\.self) { index in
                    let number = values[index]
                    let name = label.display(rows[index][label.key])
                    let formatted = amount.display(rows[index][amount.key])
                    HStack(spacing:10) {
                        Text(name).lineLimit(2).frame(maxWidth:108,alignment:.leading)
                        GeometryReader { geometry in
                            let start = axis.zero * geometry.size.width
                            let finish = axis.position(number) * geometry.size.width
                            ZStack(alignment:.leading) {
                                Color.clear
                                Capsule().fill(number < 0 ? palette.warning : palette.focus)
                                    .frame(width:abs(finish-start),height:7).offset(x:min(start,finish))
                                Rectangle().fill(palette.secondary.color).frame(width:1)
                                    .offset(x:min(start,max(0,geometry.size.width-1)))
                            }
                        }.frame(height:15)
                        Text(formatted).monospacedDigit().frame(minWidth:76,alignment:.trailing)
                            .lineLimit(2).minimumScaleFactor(0.8).help(formatted)
                    }
                    .accessibilityElement(children:.ignore)
                    .accessibilityLabel(name).accessibilityValue(formatted)
                }
            }
        }
    }
}
