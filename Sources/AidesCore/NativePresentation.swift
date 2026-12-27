import Foundation

/// Both the installer and the paired app validate the same presentation dialect.
/// The capability flag only selects a renderer. It never grants permission.
package enum NativePresentation {
    package static let version = 2 // fallback for peers without negotiated presentation metadata
    package static let localizedVersion = 3
    package static let interactiveVersion = 4
    package static let supported = [version, localizedVersion, interactiveVersion]
    package static let inputs: Set<String> = [
        "input","toggle","picker","date","time","dateRange","number","decimal","multiline",
        "search","file","multiselect","segmented","slider"
    ]
    package static func localized(_ page: ComponentJSON) -> Bool {
        (page["presentationVersion"]?.intValue ?? 1) >= localizedVersion
    }
    package static let minimumHost = "0.6.0"
    package static let pageFields = "title layout dataSources state actions navigation configuration emptyState errorState accessibility size refresh target presentationVersion translations chat widgetPresentation"
    package static let nodeFields = "type id title text source fields children action options asset target visibleWhen accessibility"
    package static let extraFields = " columns createAction itemsKey documents highlight"
    private static let controls: Set<String> = ["stack","row","group","text","icon","image","markdown","list","table","stat","form","input","toggle","picker","chart","calendar","code","diff","button","navigation"]

    package static func accepts(_ page: ComponentJSON, capability: ComponentJSON?) -> Bool {
        guard let field = page["presentationVersion"] else { return true }
        guard let required = field.intValue, supported.contains(required) else { return false }
        return capability?.intValue == required
    }

    /// Samples are catalog metadata only. Do not expose them to the live
    /// renderer or send unknown fields to a pre-gallery client.
    package static func livePage(_ page: ComponentJSON) -> ComponentJSON {
        guard var fields = page.objectValue else { return page }
        // Older hosts accepted any size in a stored page. Repair the read-only
        // projection without changing the signed bytes or the user's layout.
        if fields["widgetPresentation"] == nil, let size = fields["size"],
           size.stringValue.flatMap(WidgetGridSize.init(rawValue:)) == nil {
            fields["size"] = nil
        }
        fields["widgetPresentation"] = nil
        return .object(fields)
    }

    package static func validate(_ page: ComponentJSON) throws {
        let invalid = StorageError("layout: unsupported presentation")
        let modern = page["presentationVersion"] != nil
        let interactive = page["presentationVersion"]?.intValue == interactiveVersion
        let localized = interactive || page["presentationVersion"]?.intValue == localizedVersion
        guard !modern || localized || page["presentationVersion"]?.intValue == version else { throw invalid }
        if try WidgetPresentation.parse(page) != nil, !localized { throw invalid }
        func text(_ string: String?) -> Bool {
            string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        if let entries = page["translations"] {
            guard modern, !localized, let pairs = entries.objectValue, pairs.count <= 256,
                  pairs.allSatisfy({ text($0.key) && text($0.value.stringValue) }) else { throw invalid }
        }
        _ = try ChatSummaryDeclaration.parse(page)
        let actions = Set((page["actions"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
        let allowed = Set((nodeFields + (modern ? extraFields : "") + (localized ? " arguments optionLabels" : "") + (interactive ? " required initialField scale integer reference range" : "")).split(separator: " ").map(String.init))
        var count = 0
        func visit(_ node: ComponentJSON, _ depth: Int) throws {
            count += 1
            guard depth <= 8, count <= 200, let body = node.objectValue, Set(body.keys).isSubset(of: allowed),
                  let type = node["type"]?.stringValue, controls.contains(type) || type == "map" || (interactive && (inputs.contains(type) || ["badge","tag","progress","plot","formula"].contains(type))) || (modern && ["result","sheet","binding"].contains(type)) else { throw invalid }
            if type == "map" { try MapControl.validate(node, page: page) }
            if node["range"] != nil && type != "slider" { throw invalid }
            if let children = node["children"] {
                guard let items = children.arrayValue else { throw invalid }
                for item in items { try visit(item, depth + 1) }
            }
            guard modern else { return }
            for key in ["id","title","text","source","action","asset","target","visibleWhen","accessibility","itemsKey","highlight","createAction"]
            where node[key] != nil && !text(node[key]?.stringValue) { throw invalid }
            for key in ["fields","options"] where node[key] != nil {
                guard let values = node[key]?.arrayValue, values.allSatisfy({ text($0.stringValue) }) else { throw invalid }
            }
            let fields = (node["fields"]?.arrayValue ?? []).compactMap(\.stringValue)
            guard fields.count <= 24, Set(fields).count == fields.count else { throw invalid }
            if interactive {
                if inputs.contains(type) {
                    guard text(node["id"]?.stringValue), text(node["title"]?.stringValue) else { throw invalid }
                }
                if let initial = node["initialField"], !inputs.contains(type) || !text(initial.stringValue) { throw invalid }
                if let required = node["required"], !inputs.contains(type) || required.boolValue == nil { throw invalid }
                if let integer = node["integer"], type != "number" || integer.boolValue == nil { throw invalid }
                if let scale = node["scale"], type != "decimal" || !(0...8).contains(scale.intValue ?? -1) { throw invalid }
                if ["picker","multiselect","segmented"].contains(type) {
                    if node["source"] != nil {
                        guard fields.count == 2, node["options"] == nil else { throw invalid }
                    } else {
                        guard let options = node["options"]?.arrayValue?.compactMap(\.stringValue),
                              !options.isEmpty, Set(options).count == options.count else { throw invalid }
                    }
                }
                if let reference = node["reference"] {
                    guard ["list","table"].contains(type), node["source"] != nil, node["documents"] == nil,
                          let keys = reference.arrayValue, !keys.isEmpty,
                          keys.allSatisfy({ fields.contains($0.stringValue ?? "") }),
                          Set(keys.compactMap(\.stringValue)).count == keys.count else { throw invalid }
                }
            }
            if type == "sheet", node["title"] == nil || node["children"]?.arrayValue?.isEmpty != false { throw invalid }
            if type == "result", node["action"] == nil || fields.isEmpty { throw invalid }
            if let create = node["createAction"] {
                guard type == "calendar", actions.contains(create.stringValue ?? "") else { throw invalid }
            }
            if type != "result", node["itemsKey"] != nil || node["highlight"] != nil { throw invalid }
            if let documents = node["documents"] {
                guard ["list","table","result"].contains(type), documents.boolValue != nil else { throw invalid }
            }
            if let columns = node["columns"] {
                guard let specs = columns.objectValue else { throw invalid }
                for (name, column) in specs {
                    guard fields.contains(name), let spec = column.objectValue,
                          Set(spec.keys).isSubset(of: ["label","format","scale","signed","currency","timeZone","unit","unitOne","detail"]),
                          text(column["label"]?.stringValue) else { throw invalid }
                    let format = (column["format"] ?? .string("text")).stringValue ?? ""
                    guard ["text","decimal","currency","percent","date","dateTime","path","lines"].contains(format) else { throw invalid }
                    if let scale = spec["scale"], !(0...8).contains(scale.intValue ?? -1) { throw invalid }
                    for key in ["signed","detail"] where spec[key] != nil && spec[key]?.boolValue == nil { throw invalid }
                    if let unit = spec["unit"], !text(unit.stringValue) { throw invalid }
                    if let unitOne = spec["unitOne"], spec["unit"] == nil || !text(unitOne.stringValue) { throw invalid }
                    if spec["scale"] != nil || spec["signed"] != nil {
                        guard ["decimal","currency","percent"].contains(format) else { throw invalid }
                    }
                    if format == "currency" {
                        guard spec["currency"]?.stringValue?.wholeMatch(of: /[A-Z]{3}/) != nil else { throw invalid }
                    } else if spec["currency"] != nil { throw invalid }
                    if format == "dateTime" {
                        guard ["local","UTC"].contains(spec["timeZone"]?.stringValue ?? "") else { throw invalid }
                    } else if spec["timeZone"] != nil { throw invalid }
                }
            }
        }
        for node in page["layout"]?.arrayValue ?? [] { try visit(node, 0) }
        try PlotPresentation.validate(page)
        _ = try PresentationEditor(page)
    }
}
