import AidesCore
import AppKit
import SwiftUI

private struct ComponentReferenceKey: EnvironmentKey {
    static let defaultValue: (@MainActor (UUID, Int) -> Void)? = nil
}

extension EnvironmentValues {
    var componentReference: (@MainActor (UUID, Int) -> Void)? {
        get { self[ComponentReferenceKey.self] }
        set { self[ComponentReferenceKey.self] = newValue }
    }
}

struct ComponentRenderer: View {
    let page: ComponentPage
    let data: [String: ComponentJSON]
    @Binding var state: ComponentJSON
    var result: ComponentJSON?
    var resultAction: String? = nil
    let perform: (String, ComponentJSON) -> Void
    let navigate: (String) -> Void
    var binding: ComponentJSON? = nil
    var connector: ComponentJSON? = nil
    var documents: [ComponentJSON] = []

    var body: some View {
        controls(page.controls)
            .environment(\.openURL, OpenURLAction { _ in .discarded })
            .accessibilityElement(children: .contain)
            .accessibilityLabel(page.content["accessibility"]?.stringValue ?? page.title)
    }

    private func controls(_ nodes: [ComponentJSON]) -> some View {
        ForEach(nodes.indices, id: \.self) { index in
            let node = nodes[index]
            if node["visibleWhen"] == nil || state.flag(node.text("visibleWhen")) {
                control(node)
            }
        }
    }

    private func value(_ key: String) -> Binding<String> {
        Binding(get: { state[key]?.printable ?? "" }, set: { state = state.updating(key, .string($0)) })
    }

    private func control(_ node: ComponentJSON) -> AnyView {
        let title = node.text("title")
        let fields = node.strings("fields")
        let response = data[node.text("source")]
        let rows = ComponentPage.rows(response)
        let text = fields.first.flatMap { rows.first?[$0]?.printable } ?? node["text"]?.stringValue ?? title
        let key = node.fieldID
        let action = node.text("action")
        let children = node.items("children")
        switch node.text("type") {
        case "row": return AnyView(HStack(alignment: .top, spacing: 12) { controls(children) })
        case "stack": return AnyView(VStack(alignment: .leading, spacing: 12) { controls(children) })
        case "group", "form":
            return AnyView(GroupBox(title) {
                VStack(alignment: .leading, spacing: 10) { controls(children) }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
            })
        case "text": return AnyView(Text(text).textSelection(.enabled))
        case "icon": return AnyView(Image(systemName: text).accessibilityLabel(node.text("accessibility")))
        case "image":
            if let value = page.assets[node.text("asset")]?.stringValue, value.utf8.count <= 700_000,
               let bytes = Data(base64Encoded: value), bytes.starts(with: [137,80,78,71,13,10,26,10]),
               let source = CGImageSourceCreateWithData(bytes as CFData, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1024
               ] as CFDictionary) {
                return AnyView(Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(maxHeight: 220).accessibilityLabel(node.text("accessibility")))
            }
            return AnyView(Text(L10n.text("Image unavailable")).foregroundStyle(.secondary))
        case "markdown":
            var rich = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
            rich.link = nil
            return AnyView(Text(rich).textSelection(.enabled))
        case "stat":
            return AnyView(VStack(alignment: .leading) {
                Text(title).font(.callout).foregroundStyle(.secondary)
                Text(response?[fields.first ?? ""]?.printable ?? (rows.isEmpty ? "—" : text)).font(.title).monospacedDigit()
            })
        case "input":
            return AnyView(TextField(title, text: value(key), axis: .vertical).lineLimit(1...8).textFieldStyle(.roundedBorder))
        case "toggle":
            return AnyView(Toggle(title, isOn: Binding(get: { state.flag(key) },
                set: { state = state.updating(key, .bool($0)) })))
        case "picker":
            return AnyView(Picker(title, selection: value(key)) {
                Text(L10n.text("None")).tag("")
                ForEach(node.strings("options"), id: \.self) { Text($0).tag($0) }
            })
        case "button":
            return AnyView(Button(title) { perform(action, .null) }
                .disabled(page.action(action).map { !ComponentActionForm.ready($0, result: result) } ?? true)
                .accessibilityIdentifier("component-action-" + action))
        case "navigation":
            return AnyView(Button { navigate(node.text("target")) } label: {
                Label(title, systemImage: "arrow.right")
            })
        case "list", "table":
            return AnyView(ComponentRows(table: node.text("type") == "table", title: title,
                fields: fields, rows: rows, action: page.action(action)) { perform(action, $0) })
        case "calendar":
            return AnyView(ComponentCalendar(rows: rows, writable: page.action(action) != nil) { perform(action, $0) })
        case "chart":
            return AnyView(ComponentBars(title: title, rows: rows, fields: fields))
        case "code", "diff":
            let lines = String(text.prefix(100_000)).components(separatedBy: "\n")
            return AnyView(ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(lines.indices, id: \.self) { i in
                        Text(lines[i]).foregroundStyle(node.text("type") != "diff" ? Color.primary :
                            lines[i].hasPrefix("-") ? .red : lines[i].hasPrefix("+") ? .green : .primary)
                    }
                }.font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            })
        default: return AnyView(Text(L10n.text("Unsupported component page.")))
        }
    }
}

private struct ComponentRows: View {
    let table: Bool
    let title: String
    let fields: [String]
    let rows: [ComponentJSON]
    let action: ComponentJSON?
    let perform: (ComponentJSON) -> Void
    @ViewState private var search = ""
    @ViewState private var detail: ComponentJSON?

    private var matches: [ComponentJSON] {
        guard !search.isEmpty else { return rows }
        return rows.filter { row in fields.contains { row[$0]?.printable.localizedCaseInsensitiveContains(search) == true } }
    }

    var body: some View {
        let items = matches
        VStack(alignment: .leading, spacing: 10) {
            if !title.isEmpty { Text(title).font(.headline) }
            if rows.count > 6 { TextField(L10n.text("Filter"), text: $search).textFieldStyle(.roundedBorder) }
            if table {
                HStack {
                    ForEach(fields, id: \.self) { Text($0).font(.caption).frame(maxWidth: .infinity, alignment: .leading) }
                    if let action { Button(action.fieldName) {}.hidden().accessibilityHidden(true) }
                }.foregroundStyle(.secondary)
            }
            ForEach(items.indices, id: \.self) { i in
                let item = items[i]
                HStack {
                    Button { detail = detail == item ? nil : item } label: {
                        let layout = table ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
                        layout {
                            ForEach(fields, id: \.self) { key in
                                Text(item[key]?.printable ?? "—").lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if let action { Button(action.fieldName) { perform(item) } }
                }
                if detail == item {
                    ForEach(fields, id: \.self) { key in
                        LabeledContent(key, value: item[key]?.printable ?? "—").textSelection(.enabled)
                    }
                }
                Divider()
            }
        }
    }
}

private struct ComponentBars: View {
    let title: String
    let rows: [ComponentJSON]
    let fields: [String]
    var body: some View {
        let values = rows.prefix(50).map { Double($0[fields.last ?? "value"]?.printable ?? "") ?? 0 }
            .map { $0.isFinite ? abs($0) : 0 }
        let maximum = max(values.max() ?? 1, 0.000001)
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            ForEach(values.indices, id: \.self) { i in
                let item = rows[i]
                HStack {
                    Text(item[fields.first ?? "label"]?.printable ?? "").lineLimit(1).frame(maxWidth: 110, alignment: .leading)
                    GeometryReader { geometry in
                        Capsule().fill(Color.accentColor).frame(width: geometry.size.width * values[i] / maximum)
                    }.frame(height: 8)
                    Text(item[fields.last ?? "value"]?.printable ?? "").monospacedDigit()
                }.accessibilityElement(children: .combine)
            }
        }
    }
}

/// Drag payloads are transient local identifiers. The date displayed never changes
/// optimistically. A successful server refresh is the only way to move an event.
private struct ComponentCalendar: View {
    let rows: [ComponentJSON]
    let writable: Bool
    let reschedule: (ComponentJSON) -> Void
    @ViewState private var date = Date()
    @ViewState private var token = UUID().uuidString

    private func key(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    var body: some View {
        let days = (0..<7).compactMap { Calendar.current.date(byAdding: .day, value: $0, to: date) }
        VStack(alignment: .leading) {
            DatePicker(L10n.text("Start date"), selection: $date, displayedComponents: .date)
            ForEach(days, id: \.self) { day in
                let dayKey = key(day)
                HStack(alignment: .top) {
                    Text(day, format: .dateTime.weekday().day().month()).frame(width: 110, alignment: .leading)
                    VStack(alignment: .leading) {
                        ForEach(rows.indices, id: \.self) { i in
                            if rows[i].text("date") == dayKey {
                                let label = Text(rows[i].text("title")).padding(4).background(.tint.opacity(0.1), in: .rect(cornerRadius: 5))
                                if writable { label.draggable(token + String(i)) } else { label }
                            }
                        }
                    }
                    Spacer()
                }
                .padding(6).frame(minHeight: 36).contentShape(Rectangle())
                .dropDestination(for: String.self) { items, _ in
                    guard writable, let payload = items.first, payload.hasPrefix(token),
                          let index = Int(payload.dropFirst(token.count)), rows.indices.contains(index),
                          rows[index].text("date") != dayKey else { return false }
                    token = UUID().uuidString
                    reschedule(rows[index].updating("date", .string(dayKey)))
                    return true
                }
                Divider()
            }
        }.onChange(of: rows) { token = UUID().uuidString }
    }
}
