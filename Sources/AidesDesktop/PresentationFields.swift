import AidesCore
import Foundation
import SwiftUI

enum PageField {
    static func canonical(_ text: String, node: ComponentJSON, locale: Locale = L10n.locale) -> ComponentJSON? {
        let raw = ComponentNumberFormat(locale: locale).canonical(text.trimmingCharacters(in: .whitespacesAndNewlines))
        return protocolNumber(raw, node: node)
    }

    // Never parse money through Double, round out-of-scale drafts or
    // interpret a previously stored value using the current UI locale.
    static func protocolNumber(_ raw: String, node: ComponentJSON) -> ComponentJSON? {
        guard raw.wholeMatch(of: /-?(0|[1-9][0-9]{0,23})(\.[0-9]+)?/) != nil else { return nil }
        if node.text("type") == "decimal" {
            guard (raw.split(separator: ".").dropFirst().first?.count ?? 0) <= (node["scale"]?.intValue ?? 8) else { return nil }
            return .string(raw)
        }
        guard let n = Double(raw), n.isFinite, !node.flag("integer") || (!raw.contains(".") && abs(n) <= 9_007_199_254_740_991) else { return nil }
        return .number(n)
    }

    static func formatter(time: Bool = false, zone: TimeZone = .current) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = zone
        f.dateFormat = time ? "HH:mm" : "yyyy-MM-dd"
        return f
    }

    static func valid(_ node: ComponentJSON, value: ComponentJSON?, choices: [String]) -> Bool {
        if node["type"] == .string("slider") { return PlotSlider(node)?.index(value) != nil }
        guard let value else { return !node.flag("required") }
        guard value != .null else { return false }
        switch node.text("type") {
        case "dateRange":
            let f = formatter()
            let start = value.text("start"), end = value.text("end")
            return f.date(from: start).map { f.string(from:$0) == start } == true &&
                f.date(from: end).map { f.string(from:$0) == end } == true && start <= end
        case "date","time":
            let f = formatter(time: node.text("type") == "time")
            return f.date(from: value.printable).map { f.string(from: $0) == value.printable } == true
        case "file": return (!node.flag("required") && value == .object([:])) || (choices.contains(value.fieldID) && value["version"]?.intValue != nil)
        case "decimal","number":
            return protocolNumber(value.printable, node: node) == value
        case "picker" where !node.flag("required") && value == .string(""): return true
        case "segmented","picker": return choices.contains(value.printable)
        case "multiselect":
            guard let array = value.arrayValue, !array.isEmpty || !node.flag("required") else { return false }
            return array.allSatisfy { choices.contains($0.printable) }
        case "toggle": return value.boolValue != nil
        default: return !node.flag("required") || !value.printable.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        }
    }

    enum Issue: Equatable {
        case required, dateOrder, date, time, number, integer, decimal(Int), file, selection, noChoices

        var message: String {
            switch self {
            case .required: L10n.text("Complete this field.")
            case .dateOrder: L10n.text("Choose an end date on or after the start date.")
            case .date: L10n.text("Choose a valid date.")
            case .time: L10n.text("Choose a valid time.")
            case .number: L10n.text("Enter a valid number.")
            case .integer: L10n.text("Enter a whole number.")
            case .decimal(let places):
                L10n.text("Enter a number with up to \(places) decimal places.")
            case .file:
                L10n.text("Choose an available file again. The previous version is no longer available.")
            case .selection: L10n.text("Choose an available option.")
            case .noChoices: L10n.text("No options are available. Check the source and reload.")
            }
        }
    }

    static func issue(_ node: ComponentJSON, value: ComponentJSON?, choices: [String],
                      documents: [ComponentJSON], edited: Bool) -> Issue? {
        let type = node.text("type")
        let blank = value == nil || value == .null || value == .object([:]) ||
            value == .array([]) || value?.stringValue?.trimmed.isEmpty == true
        if type == "file", !blank,
           !documents.contains(where: { $0["id"] == value?["id"] && $0["version"] == value?["version"] }) {
            return .file
        }
        guard !valid(node, value:value, choices:choices), edited || !blank else { return nil }
        if value == .null || !blank {
            switch type {
            case "dateRange":
                let start = value?.text("start") ?? "", end = value?.text("end") ?? ""
                return !end.isEmpty && start > end ? .dateOrder : .date
            case "date": return .date
            case "time": return .time
            case "number": return node.flag("integer") ? .integer : .number
            case "decimal": return .decimal(node["scale"]?.intValue ?? 8)
            case "slider": return .number
            case "file": return .file
            default: break
            }
        }
        if ["picker", "multiselect", "segmented", "file"].contains(type) {
            return choices.isEmpty ? .noChoices : .selection
        }
        return .required
    }

    static func options(_ node: ComponentJSON, page: ComponentPage, data: [String:ComponentJSON],
                        documents: [ComponentJSON]) -> [(String,String)] {
        if node.text("type") == "file" { return documents.map { ($0.fieldID, $0.fieldName) } }
        if let source = node["source"]?.stringValue, node.strings("fields").count == 2 {
            let keys = node.strings("fields")
            var seen = Set<String>()
            return ComponentPage.rows(data[source]).compactMap { row in
                let id = row.text(keys[0])
                guard !id.isEmpty, seen.insert(id).inserted, let name = row[keys[1]]?.stringValue else { return nil }
                return (id,name)
            }
        }
        let labels = node.strings("optionLabels")
        return node.strings("options").enumerated().map { i, raw in
            (raw, labels.indices.contains(i) ? page.localize(labels[i]) : raw)
        }
    }
}

/// A continuation is an opaque value for one existing read, never a new
/// operation. Only recognize the exact field used by the read. In particular,
/// do not copy values to another source, to action parameters or to a widget.
struct PresentationContinuation {
    let next: String?
    let cursor: String
    let grant: [ComponentJSON?]
    let currentSource: Bool
    let refresh: () -> Void

    private static func source(for key: String, page: ComponentPage) -> String? {
        guard !key.isEmpty else { return nil }
        let path = ComponentJSON.string("$state." + key)
        func occurrences(_ value: ComponentJSON) -> Int {
            if let object = value.objectValue { return object.values.reduce(0) { $0 + occurrences($1) } }
            if let array = value.arrayValue { return array.reduce(0) { $0 + occurrences($1) } }
            return value == path ? 1 : 0
        }
        guard let source = page.sources.first(where: { $0["input"]?["cursor"] == path }),
              (page.sources + page.content.items("actions")).reduce(0, {
                  $0 + occurrences($1["input"] ?? .null)
              }) == 1 else { return nil }
        func collection(_ nodes: [ComponentJSON]) -> Bool {
            nodes.contains {
                (["list","table"].contains($0.text("type")) && $0["source"] == source["id"]) ||
                    collection($0.items("children"))
            }
        }
        return collection(page.controls) ? source.fieldID : nil
    }

    private static func eligible(_ node: ComponentJSON) -> Bool {
        ["input","search"].contains(node.text("type")) && node["action"] == nil &&
            node["initialField"] == nil && !node.flag("required")
    }

    /// Changing a filter must return to the first page of the same source.
    /// Never rewrite a field shared by an action or another query.
    static func resetCursor(on page: ComponentPage, from old: ComponentJSON, to new: ComponentJSON) -> ComponentJSON {
        guard old != new else { return new }
        var result = new
        for source in page.sources {
            guard let path = source["input"]?["cursor"]?.stringValue, path.hasPrefix("$state.") else { continue }
            let key = String(path.dropFirst(7))
            guard !old.text(key).isEmpty, old[key] == new[key],
                  Self.source(for:key, page:page) == source.fieldID,
                  hasInput(key, in:page.controls),
                  PageReadBatch.current([source.fieldID],page:page,from:old,to:new).isEmpty else { continue }
            result = result.updating(key, .string(""))
        }
        return result
    }

    private static func hasInput(_ key: String, in controls: [ComponentJSON]) -> Bool {
        controls.contains {
            (eligible($0) && $0.fieldID == key) || hasInput(key,in:$0.items("children"))
        }
    }

    static func showsCursor(_ node: ComponentJSON, page: ComponentPage) -> Bool {
        guard node.text("type") == "text", [["next"], ["nextCursor"]].contains(node.strings("fields")),
              let name = node["source"]?.stringValue,
              let path = page.sources.first(where:{ $0.fieldID == name })?["input"]?["cursor"]?.stringValue,
              path.hasPrefix("$state.") else { return false }
        let key = String(path.dropFirst(7))
        return source(for:key,page:page) == name && hasInput(key,in:page.controls)
    }

    init?(node: ComponentJSON, page: ComponentPage, data: [String:ComponentJSON],
          fields: ComponentJSON, binding: ComponentJSON?, refresh: (() -> Void)?, currentSources: Set<String>) {
        guard Self.eligible(node), let binding, binding.text("kind") == "view", binding.flag("enabled"),
              let refresh, let id = Self.source(for:node.fieldID, page:page),
              let current = fields[node.fieldID]?.stringValue else { return nil }
        self.refresh = refresh
        cursor = current
        grant = ["id","version","connector","connectorVersion","area","installation"].map { binding[$0] }
        currentSource = currentSources.contains(id)
        guard currentSource, let response = data[id],
              response["items"]?.arrayValue != nil,
              ["", "ok", "success", "partial"].contains(response.text("status")),
              let token = (response["next"] ?? response["nextCursor"])?.stringValue,
              !token.isEmpty, token != current, token.utf8.count <= 4096,
              token.rangeOfCharacter(from:.controlCharacters) == nil else { next = nil; return }
        next = token
    }
}

struct PresentationField: View {
    let node: ComponentJSON
    let label: String
    let copy: ComponentCopy
    let choices: [(String,String)]
    let documents: [ComponentJSON]
    @Binding var state: ComponentJSON
    var continuation: PresentationContinuation? = nil
    @ViewState private var previous = [String]()
    @ViewState private var draft: ComponentNumberDraft?
    @ViewState private var edited = false
    @ViewState private var lastEdit: ComponentJSON?
    @FocusState private var focused: Bool
    @Environment(\.locale) private var locale
    private var key: String { node.fieldID }
    private var type: String { node.text("type") }
    private var title: String { label + (node.flag("required") ? " *" : "") }
    private var value: ComponentJSON? { state[key] }
    private func change(_ item: ComponentJSON?) {
        edited = true
        lastEdit = item
        state = state.updating(key,item)
    }

    private func date(_ part: String? = nil) -> Binding<Date> {
        let f = PageField.formatter(time: type == "time")
        return Binding(get: {
            let string = part.map { value?.text($0) ?? "" } ?? value?.printable ?? ""
            return f.date(from:string) ?? Date()
        },set: { date in
            let result = ComponentJSON.string(f.string(from:date))
            change(part.map { (value ?? .object([:])).updating($0,result) } ?? result)
        })
    }

    private var selection: Binding<String> {
        Binding(get: { (type == "file" ? value?.fieldID : value?.stringValue) ?? "" }, set: { id in
            if type == "file" {
                if id.isEmpty && !node.flag("required") { change(.object([:])); return }
                let item = documents.first { $0.fieldID == id }
                change(item?["version"].map { .object(["id":.string(id),"version":$0]) })
            } else { change(.string(id)) }
        })
    }

    private var menu: some View {
        DesktopPicker(title, selection: selection,
                      options: [.init("", copy.emptySelectionLabel)] + choices.map { .init($0.0, $0.1) },
                      placeholder: copy.emptySelectionLabel)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if let continuation {
                paging(continuation)
            } else { field }
            if let issue = PageField.issue(node, value:value, choices:choices.map(\.0),
                                           documents:documents, edited:edited && value == lastEdit) {
                Text(issue.message).desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal:false, vertical:true)
                    .accessibilityIdentifier("component-field-issue-" + key)
            }
        }
        .onChange(of:value) {
            if value != lastEdit { draft = nil; edited = false; lastEdit = nil }
        }
        .onChange(of:key) { draft = nil; edited = false; lastEdit = nil; previous = [] }
        .onChange(of:continuation?.grant) { previous = [] }
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("component-field-"+key)
    }

    @ViewBuilder private func paging(_ page: PresentationContinuation) -> some View {
        if !page.cursor.isEmpty || page.next != nil {
            let canGoBack = page.currentSource && !previous.isEmpty
            HStack {
                Button(!canGoBack && !page.cursor.isEmpty ? L10n.text("First page") : L10n.text("Previous page")) {
                    guard value == .string(page.cursor), !page.cursor.isEmpty else { return }
                    if !canGoBack { previous = [] }
                    change(.string(previous.popLast() ?? ""))
                    page.refresh()
                }.disabled(page.cursor.isEmpty)
                Button(L10n.text("Next page")) {
                    guard value == .string(page.cursor), let next = page.next else { return }
                    if previous.count == 32 { previous.removeFirst() }
                    previous.append(page.cursor)
                    change(.string(next))
                    page.refresh()
                }.disabled(page.next == nil)
            }.buttonStyle(.desktopFlat)
        }
        DisclosureGroup(L10n.text("Page cursor")) {
            field
            Button(L10n.text("Reload")) { previous = []; page.refresh() }.buttonStyle(.desktopFlat)
        }.onChange(of:state) { old, new in
            if value != lastEdit || old.updating(key,nil) != new.updating(key,nil) { previous = [] }
        }
    }

    @ViewBuilder private var field: some View {
        switch type {
        case "date","time","dateRange":
            if value == nil {
                Button {
                    let now = ComponentJSON.string(PageField.formatter(time:type == "time").string(from:Date()))
                    change(type == "dateRange" ? .object(["start":now,"end":now]) : now)
                } label: { Label(title,systemImage:type == "time" ? "clock" : "calendar") }.buttonStyle(.desktopFlat)
            } else if type == "dateRange" {
                Text(title).desktopUIFont(.callout)
                DatePicker(L10n.text("Start date"),selection:date("start"),displayedComponents:.date).desktopSelectionControl()
                DatePicker(L10n.text("End date"),selection:date("end"),displayedComponents:.date).desktopSelectionControl()
            } else {
                DatePicker(title,selection:date(),displayedComponents:type == "time" ? .hourAndMinute : .date).desktopSelectionControl()
            }
        case "input":
            TextField("",text:selection).desktopInput(label:title)
        case "slider":
            if let scale = PlotSlider(node) {
                let index = scale.index(value) ?? 0
                let formatted = ComponentNumberFormat(locale: locale).display(String(format:"%.12g",scale.rawValue(index)))
                HStack {
                    Text(title)
                    Spacer()
                    Text(verbatim:formatted).monospacedDigit()
                }.desktopUIFont(.callout)
                Slider(value:Binding(get:{ Double(index) },set:{ next in
                    if next.isFinite { change(scale.value(Int(max(0,min(Double(scale.steps),next.rounded()))))) }
                }),in:0...Double(scale.steps),step:1) { Text(title) }
                    .labelsHidden().accessibilityLabel(title).accessibilityValue(formatted)
            }
        case "number","decimal":
            TextField("",text:Binding(get:{
                draft?.visible(for: value, in: locale) ?? ComponentNumberFormat(locale: locale).display(value?.printable ?? "")
            },set:{ raw in
                let parsed: ComponentJSON? = raw.isEmpty ? nil : PageField.canonical(raw,node:node,locale:locale) ?? .null
                draft = ComponentNumberDraft(text: raw, locale: locale, value: parsed)
                change(parsed)
            })).desktopInput(label:title)
        case "multiselect":
            Text(title).desktopUIFont(.callout)
            ForEach(choices,id:\.0) { item in
                Toggle(item.1,isOn:Binding(get:{ state.strings(key).contains(item.0) },set:{ enabled in
                    var values = state.strings(key).filter { $0 != item.0 }
                    if enabled { values.append(item.0) }
                    change(.array(values.map(ComponentJSON.string)))
                })).toggleStyle(.switch)
            }
        case "segmented":
            ViewThatFits(in:.horizontal) {
                Picker(title,selection:selection) {
                    ForEach(choices,id:\.0) { item in Text(item.1).tag(item.0) }
                }.pickerStyle(.segmented).fixedSize()
                menu
            }
        case "multiline":
            Text(title).desktopUIFont(.callout)
            TextEditor(text:selection).desktopContentFont().scrollContentBackground(.hidden)
                .frame(minHeight:112).desktopInput(.multiline).accessibilityLabel(title)
        case "search":
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(title,text:selection).textFieldStyle(.plain).focused($focused)
                DesktopClearSearch(text:selection) { focused = true }
            }.desktopInput(.search)
        default: menu
        }
    }
}
