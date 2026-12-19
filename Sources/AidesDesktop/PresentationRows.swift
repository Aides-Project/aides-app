import AidesCore
import AppKit
import SwiftUI

struct PresentationRows: View {
    @Environment(\.componentMessages) private var messages
    @FocusState private var searchFocused: Bool
    let table: Bool
    let title: String
    let columns: [PageColumn]
    let rows: [ComponentJSON]
    let action: String?
    let perform: (ComponentJSON) -> Void
    let reference: ((ComponentJSON) -> (() -> Void)?)?
    let reset: () -> Void
    let editor: (ComponentJSON) -> AnyView
    @ViewState private var search = ""
    @ViewState private var selection: Int?
    @ViewState private var width: CGFloat = 0

    private var visible: [PageColumn] { columns.filter { !$0.detailOnly } }
    private var wide: Bool { table && width >= CGFloat(visible.count * 126 + (action == nil ? 20 : 115)) }

    private func choose(_ index: Int?) {
        guard selection != index else { return }
        reset()
        selection = index
    }

    var body: some View {
        let matches = rows.indices.filter { index in
            search.isEmpty || columns.contains { rows[index][$0.key]?.printable.localizedCaseInsensitiveContains(search) == true }
        }
        VStack(alignment:.leading,spacing:8) {
            if !title.isEmpty { Text(title).desktopUIFont(.headline) }
            if rows.count > 6 || !search.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField((messages?.message("ui.filter") ?? L10n.text("Filter")), text: $search).focused($searchFocused)
                    DesktopClearSearch(text: $search) { searchFocused = true }
                }.desktopInput(.search)
                    .onChange(of:search) { choose(nil) }
            }
            if wide && !rows.isEmpty {
                HStack(spacing:10) {
                    ForEach(visible,id:\.key) { field in
                        Text(field.label).desktopUIFont(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth:.infinity, alignment:field.numeric ? .trailing : .leading)
                    }
                    Image(systemName:"chevron.right").hidden()
                    if let action { Button(action) {}.buttonStyle(.desktopFlat).hidden() }
                }.padding(.horizontal,8).accessibilityHidden(true)
            }
            if matches.isEmpty && !search.isEmpty { Text((messages?.message("ui.no_results") ?? L10n.text("No results"))).foregroundStyle(.secondary) }
            LazyVStack(alignment:.leading,spacing:0) {
                ForEach(matches,id:\.self) { index in
                    let item = rows[index]
                    let expanded = selection == index
                    VStack(alignment:.leading,spacing:10) {
                        HStack(spacing:10) {
                            Button { choose(expanded ? nil : index) } label: {
                                HStack(spacing:10) {
                                    cells(item)
                                    Image(systemName:"chevron.right")
                                        .desktopUIFont(.caption).foregroundStyle(.secondary)
                                        .rotationEffect(.degrees(expanded ? 90 : 0))
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(expanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
                            if let action { Button(action) { perform(item) }.buttonStyle(.desktopFlat) }
                        }
                        if expanded {
                            VStack(alignment:.leading,spacing:7) {
                                ForEach(columns,id:\.key) { field in
                                    if let value = item[field.key] {
                                        LabeledContent(field.label) {
                                            Text(field.display(value)).textSelection(.enabled)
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
                    .background(.primary.opacity(expanded ? 0.045 : 0),in:RoundedRectangle(cornerRadius:8))
                    if index != matches.last { Divider() }
                }
            }
        }
        .onGeometryChange(for:CGFloat.self) { $0.size.width } action:{ width = $0 }
        .onChange(of:rows) { choose(nil) }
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
                let more = visible.dropFirst().map { field in
                    field.label+" "+field.display(item[field.key])
                }.joined(separator:"  ·  ")
                if !more.isEmpty {
                    Text(more).desktopUIFont(.callout).foregroundStyle(.secondary).monospacedDigit()
                        .lineLimit(3).fixedSize(horizontal:false,vertical:true)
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

    var body: some View {
        let items = ComponentPage.rows(node["itemsKey"] == nil ? result : result[node.text("itemsKey")])
        VStack(alignment:.leading,spacing:10) {
            if !title.isEmpty { Text(title).desktopUIFont(.headline) }
            if result.flag("partial") { Text(L10n.text("Some results are incomplete.")).foregroundStyle(DesktopWarning()) }
            if items.isEmpty { Text((messages?.message("ui.no_results") ?? L10n.text("No results"))).foregroundStyle(.secondary) }
            ForEach(items.indices,id:\.self) { index in
                let item = items[index]
                if index > 0 { Divider() }
                ForEach(columns,id:\.key) { column in
                    if let entry = item[column.key] {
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
        .background(.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:10))
    }

    @ViewBuilder private func field(_ column: PageColumn, value: String) -> some View {
        if column.format == "path" || column.format == "lines" {
            let lines = value.split(separator:"\n",omittingEmptySubsequences:false)
            let entries = value.hasSuffix("\n") ? lines.dropLast() : lines[...]
            if value.isEmpty || entries.isEmpty { Text((messages?.message("ui.no_visible_entries") ?? L10n.text("No visible entries"))).foregroundStyle(.secondary) }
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
                Text(column.label).desktopUIFont(.callout).foregroundStyle(.secondary)
                if column.numeric { Spacer() }
                Text(highlight(value)).monospacedDigit().textSelection(.enabled)
                    .fixedSize(horizontal:false, vertical:true)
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
                                Rectangle().fill(.secondary).frame(width:1)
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
