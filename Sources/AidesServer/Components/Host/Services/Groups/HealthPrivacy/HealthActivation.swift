import AidesCore

/// Ordinary pages load every data source. Health's native review uses these
/// references only as a menu for one explicit, separately authorized read.
extension InstalledComponent {
    func activationReadsAvailable(_ page: CJ, kind: EntryKind, entry: String,
                                  connector: String, permitted: Set<String>) -> Bool {
        let sources = page["dataSources"]?.list ?? []
        let reads = Set(sources.compactMap { $0["operation"]?.stringValue })
        if reads.isSubset(of: permitted) { return true }
        guard manifest.id == "health", kind == .view, entry == connector,
              !reads.isDisjoint(with: permitted), reads.count == sources.count,
              page["presentationVersion"] == .int(4), page["refresh"] == nil,
              page["actions"]?.list.isEmpty != false, page["chat"] == nil,
              page["configuration"] == nil,
              manifest.views?.first(where: { $0.id == entry })?.requires == ["connector:" + connector],
              let target = manifest.connectors?.first(where: { $0.id == connector }),
              let operations = definitions?[target.entry]?["operations"]?.list else { return false }
        return sources.allSatisfy { source in
            guard let operation = operations.first(where: { $0["id"] == source["operation"] }),
                  let metric = HealthActivation.metric(operation, connector: connector) else { return false }
            return source["id"] == operation["id"] && source["input"]?["resource"] == .string(metric)
        }
    }
}

enum HealthActivation {
    /// The two reviewed adapters each use one scope per local metric. Don't
    /// infer a resource from the name of the operation or the package schema.
    static func metric(_ operation: CJ, connector: String) -> String? {
        guard operation["connection"] == .string(connector),
              operation["availability"] == .array([.string("view")]),
              operation["resources"] == .array([.string("metric")]),
              operation["execution"]?["capability"] == .string("service"),
              operation["execution"]?["action"] == .string("read"),
              operation["execution"]?["profile"]?["id"] == .string(connector),
              HostContract.permits(operation, "view"),
              let route = (GroupS10a.routes + GroupS10b.routes).first(where: {
                  $0.profile == connector && operation["id"] == .string($0.operation)
              }), route.scopes.count == 1 else { return nil }
        return route.scopes.first
    }
}
