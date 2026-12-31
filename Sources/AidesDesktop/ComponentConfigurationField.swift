import AidesCore
import Foundation

/// A view of the *published* configuration/input schema. Labels can change
/// language without changing the key, the option value, or the storage type.
struct ComponentConfigurationField: Identifiable {
    enum Kind: Equatable {
        case text, number, toggle, choice, date, instant
        case reference(String), references(String), choices, list
        case unsupported
    }

    let id: String
    let spec: ComponentJSON
    let title: String
    let detail: String?
    let required: Bool

    var identifier: String { "component-configuration-" + id }

    static func fields(_ schema: ComponentJSON, copy: ComponentCopy) -> [Self] {
        var required = Set<String>()
        let properties = schema["properties"]?.objectValue ?? [:]
        let first = schema.strings("required").filter { properties[$0] != nil && required.insert($0).inserted }
        let remaining = properties.keys.filter { !required.contains($0) }.sorted()
        return (first + remaining).compactMap { key in
            guard let field = properties[key] else { return nil }
            let name = copy.resolve(field["title"]?.stringValue ?? key)
            return Self(id: key, spec: field, title: name.isEmpty ? key : name,
                        detail: field["description"]?.stringValue.map { copy.resolve($0) },
                        required: required.contains(key))
        }
    }

    @MainActor var kind: Kind {
        let format = spec.text("format")
        if ComponentConfiguration.referenceFormats.contains(format) { return .reference(format) }
        if !spec.items("enum").isEmpty { return .choice }
        switch spec.text("type") {
        case "boolean": return .toggle
        case "integer", "number": return .number
        case "string":
            switch format {
            case "date": return .date
            case "date-time": return .instant
            default: return .text
            }
        case "array":
            guard let item = spec["items"] else { return .unsupported }
            let kind = item.text("format")
            if ComponentConfiguration.referenceFormats.contains(kind) { return .references(kind) }
            return item.items("enum").isEmpty ? .list : .choices
        default: return .unsupported
        }
    }

    var options: [ComponentJSON] {
        (spec.text("type") == "array" ? spec["items"] : spec)?.items("enum") ?? []
    }

    /// A required key may legally contain an empty list or empty string.
    /// Choosing that value must remain distinct from leaving the key out.
    @MainActor var explicitEmpty: ComponentJSON? {
        guard required else { return nil }
        switch kind {
        case .text where accepts(.string("")): return .string("")
        case .list, .choices, .references: return accepts(.array([])) ? .array([]) : nil
        default: return nil
        }
    }

    @MainActor func textValue(_ text: String, locale: Locale = L10n.locale) -> ComponentJSON? {
        if text.isEmpty { return explicitEmpty }
        guard spec.text("format") == "decimal" else { return .string(text) }
        return .string(ComponentNumberFormat(locale: locale).storedDecimal(text))
    }

    func displayedText(_ value: ComponentJSON?, locale: Locale) -> String {
        let raw = value?.stringValue ?? ""
        guard spec.text("format") == "decimal" else { return raw }
        return ComponentNumberFormat(locale: locale).displayedDecimal(raw)
    }

    static func optionName(_ item: ComponentJSON) -> String {
        // An empty string is a value, not the "no selection" slot.
        item.stringValue?.trimmed.isEmpty == true ? item.prettyJSON : item.printable
    }

    func limits(locale: Locale) -> String? {
        switch spec.text("type") {
        case "integer", "number":
            let format = ComponentNumberFormat(locale: locale)
            let lo = spec["minimum"].map { format.display($0.printable) }
            let hi = spec["maximum"].map { format.display($0.printable) }
            if let lo, let hi { return "\(lo) – \(hi)" }
            if let lo { return "≥ \(lo)" }
            if let hi { return "≤ \(hi)" }
        case "array":
            let lo = spec["minItems"]?.intValue ?? 0
            if let hi = spec["maxItems"]?.intValue {
                if lo == hi { return L10n.plural("componentConfigurationList.items", count: hi) }
                if lo > 0 { return L10n.text("\(lo)–\(hi) items") }
                return L10n.plural("componentConfigurationList.maximum", count: hi)
            }
            if lo > 0 { return L10n.plural("componentConfigurationList.minimum", count: lo) }
        default: break
        }
        return nil
    }

    /// Presentation feedback only. The host still checks the entire draft.
    func invalidValue(_ value: ComponentJSON) -> String? {
        let invalid = L10n.text("Invalid value. Edit this field.")
        switch spec.text("type") {
        case "integer", "number":
            guard case let .number(n) = value else { return PageField.Issue.number.message }
            if spec.text("type") == "integer", value.intValue == nil { return PageField.Issue.integer.message }
            if case let .number(limit)? = spec["minimum"], n < limit { return invalid }
            if case let .number(limit)? = spec["maximum"], n > limit { return invalid }
        case "string":
            guard let string = value.stringValue else { return invalid }
            if spec.text("format") == "date" || spec.text("format") == "date-time" {
                guard ComponentConfigurationDate.parse(value, instant: spec.text("format") == "date-time") != nil
                else { return PageField.Issue.date.message }
            }
            if string.count < (spec["minLength"]?.intValue ?? 0) || string.count > (spec["maxLength"]?.intValue ?? 524288) {
                return L10n.text("Check the text length.")
            }
            if spec.text("format") == "decimal" {
                let node = spec.updating("type", .string("decimal"))
                if PageField.protocolNumber(string, node: node) != value {
                    return PageField.Issue.decimal(spec["scale"]?.intValue ?? 8).message
                }
            }
            if spec.text("format") == "uuid", UUID(uuidString: string) == nil { return invalid }
        case "array":
            guard let list = value.arrayValue else { return invalid }
            if list.count < (spec["minItems"]?.intValue ?? 0) || list.count > (spec["maxItems"]?.intValue ?? 10000) {
                return L10n.text("Check the number of items.")
            }
        default: break
        }
        return nil
    }
}

extension ComponentConfigurationField {
    @MainActor func accepts(_ value: ComponentJSON?) -> Bool {
        guard let value else { return !required }
        if !spec.items("enum").isEmpty && !spec.items("enum").contains(value) { return false }
        guard invalidValue(value) == nil else { return false }
        switch kind {
        case .toggle: return value.boolValue != nil
        case .list, .references, .choices:
            guard let item = spec["items"], let values = value.arrayValue else { return false }
            let member = Self(id: id, spec: item, title: title, detail: nil, required: true)
            return values.allSatisfy { member.accepts($0) }
        default: return true
        }
    }
}
