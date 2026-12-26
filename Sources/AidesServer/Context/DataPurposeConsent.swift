import AidesCore

/// Part of the paired user's binding settings. Never read from a package,
/// model argument, returned record or provider response.
struct DataPurposeConsent {
    let user: Set<DataPurpose>
    private let resources: [String:Set<DataPurpose>]?

    init(_ settings: CJ) throws {
        user = try settings["dataPurposes"].map(Self.parse) ?? [.display]
        guard let rules = settings["resourcePurposes"] else {
            resources = nil
            return
        }
        guard let map = rules.objectValue, map.count <= 1024, map.keys.allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 512 && !$0.contains(where: { $0.isNewline || $0 == "\0" })
        }) else { throw ComponentAdapterError.denied }
        resources = try map.mapValues(Self.parse)
    }

    private static func parse(_ value: CJ) throws -> Set<DataPurpose> {
        guard let raw = value.arrayValue, raw.count <= DataPurpose.allCases.count else {
            throw ComponentAdapterError.denied
        }
        let uses = Set(raw.compactMap { $0.stringValue.flatMap(DataPurpose.init(rawValue:)) })
        guard uses.count == raw.count else { throw ComponentAdapterError.denied }
        return uses
    }

    /// Unscoped operations spanning multiple roots inherit the most
    /// restrictive ceiling. A rule for one root cannot bless an unknown one.
    func ceiling(for roots: [String]) -> Set<DataPurpose> {
        guard let resources else { return user }
        guard !roots.isEmpty else { return [] }
        return roots.reduce(user) { $0.intersection(resources[$1] ?? []) }
    }

    static func save(_ input: CJ, previous: CJ?, into fields: inout [String:CJ]) throws {
        guard input["dataPurposes"] != nil || input["resourcePurposes"] != nil ||
              previous?["dataPurposes"] != nil || previous?["resourcePurposes"] != nil else { return }
        // A client unaware of this setting must not silently undo an opt-out.
        let changed = previous != nil && previous?["connection"] != input["connection"]
        fields["dataPurposes"] = input["dataPurposes"] ?? previous?["dataPurposes"]
        let selected = Set(fields["resources"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        let previousRoots = Set(previous?["resources"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        let operations = Set(fields["operations"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        let priorOperations = Set(previous?["operations"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        let expanded = previous != nil &&
            (!selected.isSubset(of: previousRoots) || !operations.isSubset(of: priorOperations))
        if (changed || expanded) && input["dataPurposes"] == nil {
            let old = try previous.map(Self.init)?.user ?? [.display]
            fields["dataPurposes"] = .array(old.contains(.display) ? [.string("display")] : [])
        }
        if input["resourcePurposes"] == .null {
            // Deliberate reset in the paired editor. Missing keys have a
            // different meaning on older clients and during source repair.
            fields["resourcePurposes"] = nil
        } else if let explicit = input["resourcePurposes"] {
            guard let keys = explicit.objectValue?.keys,
                  Set(keys).isSubset(of: selected)
            else { throw ComponentAdapterError.denied }
            fields["resourcePurposes"] = explicit
        } else if let old = previous?["resourcePurposes"] {
            guard let map = old.objectValue else { throw ComponentAdapterError.denied }
            fields["resourcePurposes"] = .object(changed ? [:] : map.filter { selected.contains($0.key) })
        }
        _ = try Self(.object(fields))
    }
}
