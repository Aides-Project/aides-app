import AidesCore
import Foundation
import SwiftUI

enum PageField {
    static func canonical(_ text: String, node: ComponentJSON, locale: Locale = .current) -> ComponentJSON? {
        // Never parse money through Double or round an out-of-scale draft.
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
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
            return f.date(from: start) != nil && f.date(from: end) != nil && start <= end
        case "date","time":
            let f = formatter(time: node.text("type") == "time")
            return f.date(from: value.printable).map { f.string(from: $0) == value.printable } == true
        case "file": return (!node.flag("required") && value == .object([:])) || (choices.contains(value.fieldID) && value["version"]?.intValue != nil)
        case "decimal","number":
            return canonical(value.printable,node:node,locale:Locale(identifier:"en_US_POSIX")) == value
        case "picker" where !node.flag("required") && value == .string(""): return true
        case "segmented","picker": return choices.contains(value.printable)
        case "multiselect":
            guard let array = value.arrayValue, !array.isEmpty || !node.flag("required") else { return false }
            return array.allSatisfy { choices.contains($0.printable) }
        case "toggle": return value.boolValue != nil
        default: return !node.flag("required") || !value.printable.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        }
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

struct PresentationField: View {
    let node: ComponentJSON
    let label: String
    let copy: ComponentCopy
    let choices: [(String,String)]
    let documents: [ComponentJSON]
    @Binding var state: ComponentJSON
    @ViewState private var draft: String?
    @FocusState private var focused: Bool
    @Environment(\.locale) private var locale
    private var key: String { node.fieldID }
    private var type: String { node.text("type") }
    private var title: String { label + (node.flag("required") ? " *" : "") }
    private var value: ComponentJSON? { state[key] }
    private func change(_ item: ComponentJSON?) { state = state.updating(key,item) }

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
            field
            if !PageField.valid(node,value:value,choices:choices.map(\.0)) {
                Text(L10n.text("Complete the required fields first.")).desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            }
        }
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("component-field-"+key)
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
                let formatted = String(format:"%.12g",scale.rawValue(index)).replacingOccurrences(
                    of:".",with:locale.decimalSeparator ?? ".")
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
                draft ?? (value?.printable ?? "").replacingOccurrences(of:".",with:locale.decimalSeparator ?? ".")
            },set:{ raw in
                draft = raw
                change(raw.isEmpty ? nil : PageField.canonical(raw,node:node,locale:locale) ?? .null)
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
