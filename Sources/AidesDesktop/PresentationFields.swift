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
            return f.date(from: start).map { f.string(from:$0) == start } == true &&
                f.date(from: end).map { f.string(from:$0) == end } == true && start <= end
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

    enum Issue: Equatable {
        case required, dateOrder, date, time, number, integer, decimal(Int), file, selection, noChoices

        var message: String {
            switch self {
            case .required: ccText("Complete this field.", "请填写此项。")
            case .dateOrder: ccText("Choose an end date on or after the start date.", "结束日期不能早于开始日期。")
            case .date: ccText("Choose a valid date.", "请选择有效日期。")
            case .time: ccText("Choose a valid time.", "请选择有效时间。")
            case .number: ccText("Enter a valid number.", "请输入有效数字。")
            case .integer: ccText("Enter a whole number.", "请输入整数。")
            case .decimal(let places):
                ccText("Enter a number with up to \(places) decimal places.", "请输入最多含 \(places) 位小数的数字。")
            case .file:
                ccText("Choose an available file again. The previous version is no longer available.",
                       "原文件版本已不可用，请重新选择文件。")
            case .selection: ccText("Choose an available option.", "请选择可用的选项。")
            case .noChoices: ccText("No options are available. Check the source and reload.", "暂无可选项，请检查来源后重新载入。")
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

struct PresentationField: View {
    let node: ComponentJSON
    let label: String
    let copy: ComponentCopy
    let choices: [(String,String)]
    let documents: [ComponentJSON]
    @Binding var state: ComponentJSON
    @ViewState private var draft: String?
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
            field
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
        .onChange(of:key) { draft = nil; edited = false; lastEdit = nil }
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
