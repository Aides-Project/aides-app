import AidesCore
import Foundation

/// User choices in the revision-bound connector editor. These are ceilings, never
/// execution grants. Only the App Server can issue or renew an operation grant.
struct ComponentDataPurposeSelection {
    enum Use: String, CaseIterable, Hashable {
        case display, localModel, cloudModel, storage, index, vector, automation
    }

    let draft: ComponentJSON
    let operations: [ComponentJSON]
    private let limits: [String: Set<Use>]
    let resources: [String]
    let canScopeResources: Bool
    let selected: Set<Use>
    private let rules: [String: Set<Use>]?

    init?(connector: ComponentJSON, draft: ComponentJSON) {
        guard draft.text("kind") == "connector" else { return nil }
        let declarations = connector["purposeUses"]?.objectValue ?? [:]
        let managed = connector.items("operations").filter { declarations[$0.fieldID] != nil }
        guard !managed.isEmpty || Self.configured(draft) else { return nil }
        self.draft = draft
        let enabled = Set(draft.strings("operations"))
        operations = managed.filter { enabled.contains($0.fieldID) }
        limits = declarations.mapValues(Self.decode)
        selected = draft["dataPurposes"].map(Self.decode) ?? [.display]
        let roots = Self.roots(draft)
        let names = roots.map { String(decoding: $0, as: UTF8.self) }
        // A Swift dictionary cannot safely represent canonically equivalent
        // byte-distinct identifiers. Do not offer a lossy scope editor.
        canScopeResources = roots.count <= 1024 && Set(names).count == roots.count && names.allSatisfy {
            $0.utf8.count <= 512 && !$0.contains(where: { $0.isNewline || $0 == "\0" })
        }
        resources = canScopeResources ? names.sorted() : []
        if let stored = draft["resourcePurposes"], stored != .null {
            let matching = (stored.objectValue ?? [:]).filter { roots.contains(Array($0.key.utf8)) }
            rules = matching.mapValues(Self.decode)
        } else {
            rules = nil
        }
    }

    private static func configured(_ value: ComponentJSON) -> Bool {
        value["dataPurposes"] != nil || value["resourcePurposes"] != nil
    }

    private static func roots(_ value: ComponentJSON) -> Set<[UInt8]> {
        Set(value.strings("resources").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }.map { Array($0.utf8) })
    }

    private static func decode(_ value: ComponentJSON) -> Set<Use> {
        guard let list = value.arrayValue, list.count <= Use.allCases.count else { return [] }
        let result = Set(list.compactMap { $0.stringValue.flatMap(Use.init(rawValue:)) })
        return result.count == list.count ? result : []
    }

    private static func encode(_ choices: Set<Use>) -> ComponentJSON {
        .array(Use.allCases.filter(choices.contains).map { .string($0.rawValue) })
    }

    /// Do not carry broader opt-ins into newly added operations, roots or a
    /// replacement account. In particular, an explicit empty list stays empty.
    static func restrictAfterChange(from old: ComponentJSON, to new: ComponentJSON) -> ComponentJSON {
        guard old.text("kind") == "connector", configured(old) else { return new }
        let changed = old["connection"] != new["connection"]
        let roots = Self.roots(new)
        let expanded = changed || !roots.isSubset(of: Self.roots(old)) ||
            !Set(new.strings("operations")).isSubset(of: old.strings("operations"))
        var result = new
        if expanded {
            let prior = old["dataPurposes"].map(decode) ?? [.display]
            result = result.updating("dataPurposes", encode(prior.intersection([.display])))
                .updating("eligible", .bool(false))
        }
        if let saved = old["resourcePurposes"]?.objectValue, expanded || roots != Self.roots(old) {
            let retained = saved.filter { !changed && roots.contains(Array($0.key.utf8)) }
            result = result.updating("resourcePurposes", .object(expanded ?
                retained.mapValues { encode(decode($0).intersection([.display])) } : retained))
        }
        return result
    }

    var scoped: Bool { rules != nil }
    var available: Set<Use> {
        operations.reduce(into: []) { $0.formUnion(limit(for: $1)) }
    }

    func limit(for operation: ComponentJSON) -> Set<Use> {
        limits[operation.fieldID] ?? []
    }

    func choices(for resource: String) -> Set<Use> {
        guard resources.contains(where: { $0.utf8.elementsEqual(resource.utf8) }) else { return [] }
        guard let rules else { return selected }
        return selected.intersection(rules[resource] ?? [])
    }

    /// No map means the connector-wide selection applies. Once a map exists,
    /// unlisted roots are denied. Clearing it must be an explicit user action.
    func scope(_ on: Bool) -> ComponentJSON {
        guard on != scoped else { return draft }
        if on && resources.isEmpty { return draft }
        let map = Dictionary(uniqueKeysWithValues: resources.map { ($0, Self.encode(selected)) })
        return draft.updating("resourcePurposes", on ? .object(map) : .null)
    }

    func setting(_ use: Use, enabled: Bool, resource: String? = nil) -> ComponentJSON {
        guard !enabled || available.contains(use) else { return draft }
        if let resource {
            guard var rules, resources.contains(where: { $0.utf8.elementsEqual(resource.utf8) }), !enabled || selected.contains(use) else { return draft }
            var choices = self.choices(for: resource)
            if enabled { choices.insert(use) } else { choices.remove(use) }
            rules[resource] = choices
            return draft.updating("resourcePurposes", .object(rules.mapValues(Self.encode)))
        }
        var choices = selected
        if enabled { choices.insert(use) } else { choices.remove(use) }
        var result = draft.updating("dataPurposes", Self.encode(choices))
        if let rules {
            // Re-enabling a purpose never restores a revoked resource grant.
            let narrowed = rules.mapValues { Self.encode($0.intersection(selected).intersection(choices)) }
            result = result.updating("resourcePurposes", .object(narrowed))
        }
        if use == .cloudModel && !enabled { result = result.updating("eligible", .bool(false)) }
        return result
    }

    func revokingAll() -> ComponentJSON {
        var result = draft.updating("dataPurposes", .array([])).updating("eligible", .bool(false))
        if scoped { result = result.updating("resourcePurposes", .object([:])) }
        return result
    }
}
