import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// This projection deliberately uses the same path at review and commit.
    /// No grants, datasets, device proofs or external calls are made here.
    func activationPreview(_ request: CJ, registry: ComponentRegistry, device: UUID) throws -> CJ {
        try requirePairedDevice(device)
        let area = try request.identifier("area")
        try requireArea(area)
        let installation = try request.identifier("installation")
        guard let workspaceID, request["workspaceID"]?.uuid == workspaceID,
              request["activationVersion"] == .int(1), request["revision"] == .int(contextRevision ?? 0),
              let package = installed?[installation.uuidString], package.installation == installation,
              let generation = package.generation, request["generation"]?.uuid == generation,
              request["version"] == .string(package.manifest.version), let digest = package.digest,
              !package.hashes.isEmpty, componentsEnabled(area),
              !componentPaused(package.storageKey, in: area) else { throw Abort(.conflict) }
        var trusted = package.github?.official == true && package.github?.digest == digest &&
            package.github?.version == package.manifest.version
        #if DEBUG
        if registry.testImports, package.github == nil {
            trusted = try TaskBasis.fingerprint(package.hashes) == digest
        }
        #endif
        guard trusted, package.github?.retired != true else { throw Abort(.forbidden) }
        try registry.verifyContents(package)
        if let minimum = package.manifest.minAidesVersion, try !PackageContract.supports(minimum) {
            throw Abort(.conflict)
        }
        try package.requireClient(request)
        guard request["hostCapabilities"]?.objectValue != nil,
              let versions = request["presentationVersions"]?.arrayValue,
              !versions.isEmpty, versions.allSatisfy({ $0.intValue != nil }),
              let intent = request["intent"] else { throw Abort(.badRequest) }
        for (kind, entry) in package.manifest.entries where kind == .widget || kind == .view {
            guard let page = package.definitions?[entry.entry],
                  versions.contains(where: { NativePresentation.accepts(page, capability: $0) }) else {
                throw Abort(.conflict)
            }
        }
        let planner = ActivationPlanner(state: self, request: request, intent: intent, package: package,
                                        workspace: workspaceID, area: area, installation: installation, device: device)
        let rows = try planner.entries()
        var result: [String:CJ] = ["activationVersion": .int(1), "revision": .int(contextRevision ?? 0),
                                  "featureSwitchVersion": ActivationPlanner.featureSwitchVersion,
                                  "entries": .array(rows), "workspaceID": .id(workspaceID), "area": .id(area),
                                  "installation": .id(installation), "generation": .id(generation)]
        let input = (request.objectValue ?? [:]).filter { !["action", "requestID", "digest"].contains($0.key) }
        let principal = try TaskBasis.fingerprint(tokenOwners.filter { $0.value == device })
        let review: [String:CJ] = ["input": .object(input), "plan": .object(result), "package": .string(digest),
                                  "principal": .string(principal), "device": .id(device)]
        result["digest"] = .string(try TaskBasis.fingerprint(review))
        return .object(result)
    }
}

struct ActivationPlanner {
    // Early v1 hosts repair the whole package on a single operation edit.
    // Advertise targeted edits separately and bind the capability to review.
    static let featureSwitchVersion = CJ.int(1)

    let state: ServerState
    let request: CJ
    let intent: CJ
    let package: InstalledComponent
    let workspace: UUID
    let area: UUID
    let installation: UUID
    let device: UUID

    var repair: Bool { intent["repair"] == .bool(true) }
    var editingFeatures: Bool { intent["operations"] != nil || intent["enabled"] != nil }

    private func validateIntent() throws {
        try intent.fields("repair operations enabled bindings datasets sources configurations timeZone", "activation")
        guard intent["repair"] == nil || intent["repair"]?.boolValue != nil else { throw Abort(.badRequest) }
        if let zone = intent["timeZone"], TimeZone(identifier: zone.text) == nil { throw Abort(.badRequest) }
        let connectors = Set((package.manifest.connectors ?? []).map(\.id))
        let entries = Set(package.manifest.entries.map { $0.0.rawValue + ":" + $0.1.id })
        for name in ["operations", "enabled", "bindings", "datasets", "sources", "configurations"] {
            guard let container = intent[name] else { continue }
            let allowed = ["operations", "datasets", "sources"].contains(name) ? connectors : entries
            guard let items = container.objectValue, Set(items.keys).isSubset(of: allowed) else { throw Abort(.badRequest) }
            for (key, value) in items {
                switch name {
                case "operations":
                    let ops = try container.packageArray(key, "activation")
                    guard Set(ops).count == ops.count else { throw Abort(.badRequest) }
                case "enabled":
                    guard value.boolValue != nil else { throw Abort(.badRequest) }
                case "bindings":
                    try value.fields("id version", "binding")
                case "sources":
                    guard items.count == 1, let ops = intent["operations"]?[key]?.strings,
                          let requested = value["operations"]?.arrayValue, requested.count == ops.count,
                          Set(requested.compactMap(\.stringValue)) == Set(ops) else { throw Abort(.badRequest) }
                default:
                    guard value.objectValue != nil else { throw Abort(.badRequest) }
                }
            }
        }
    }

    /// The first source review includes the page that presents the chosen
    /// operations. A later switch edit is never a request to add a page.
    private func presentsNewSource(_ entry: ComponentEntry, definition: CJ?, rows: [String:CJ]) -> Bool {
        guard let source = intent["sources"]?.objectValue?.keys.first,
              entry.requires == ["connector:" + source],
              let proposal = rows["connector:" + source], proposal["status"] == .string("ready"),
              proposal["binding"] == nil, let operations = proposal["operations"]?.strings else { return false }
        let references = (definition?["dataSources"]?.list ?? []) + (definition?["actions"]?.list ?? [])
        return references.contains { operations.contains($0["operation"]?.text ?? "") }
    }

    func entries() throws -> [CJ] {
        try validateIntent()
        let bindings = (state.bindings ?? []).filter { $0.area == area && $0.component == package.storageKey }
        let history = (state.components.activationChoices ?? []).filter {
            $0.workspace == workspace && $0.area == area && $0.installation == installation
        }
        let member = state.componentMembership[area]?.contains(package.storageKey) == true
        let fresh = !member && bindings.isEmpty && history.isEmpty
        var rows = [String:CJ]()
        var restoringSources = Set<UUID>()
        var pending = package.manifest.entries
        while !pending.isEmpty {
            let first = pending.firstIndex { _, entry in
                (entry.requires ?? []).allSatisfy { rows[$0] != nil }
            }
            let (kind, entry) = pending.remove(at: first ?? 0)
            let key = kind.rawValue + ":" + entry.id
            let candidates = bindings.filter { $0.kind == kind && $0.entry == entry.id }
            var row: [String:CJ] = ["entry": .string(entry.id), "kind": .string(kind.rawValue)]
            let existing: ComponentBinding?
            if let selected = intent["bindings"]?[key] {
                guard let match = candidates.first(where: { $0.id == selected["id"]?.uuid }),
                      selected["version"] == .int(match.version) else { throw Abort(.conflict) }
                existing = match
            } else if candidates.count > 1 {
                rows[key] = status(row, "needsChoice", "binding")
                continue
            } else {
                existing = candidates.first
            }
            if let existing {
                row["binding"] = .id(existing.id)
                row["version"] = .int(existing.version)
            }
            let choice = history.first { $0.kind == kind && $0.entry == entry.id && $0.binding == existing?.id }
            let historyKey = choice == nil ? (fresh ? "first" : "legacy") : (choice?.removed == true ? "removed" : "reviewed")
            row["history"] = .string(historyKey)
            let explicit = intent["enabled"]?[key]?.boolValue
            let operations = kind == .connector ? intent["operations"]?[entry.id] : nil
            let suspended = existing?.enabled == false && kind == .connector && choice?.suspendedSelection == true
            let definition = package.definitions?[entry.entry]
            if kind == .connector, let definition {
                let declared = Set(definition["operations"]?.list.compactMap { $0["id"]?.stringValue } ?? [])
                let request = operations?.strings
                if let request, !Set(request).isSubset(of: declared) { throw Abort(.badRequest) }
                let previous = existing.flatMap { state.components.settings[$0.id]?["operations"]?.strings }
                var selected = request.map { Set($0) } ?? choice?.selected ?? previous.map { Set($0) } ?? declared
                var reasons = [String:String]()
                if request == nil, let choice {
                    // Project the same definition changes even when a pause,
                    // migration or missing dependency stops planning early.
                    let current = try ActivationChoice.signatures(definition, package: package)
                    selected.formIntersection(declared)
                    for id in declared where choice.reviewed[id] != current[id] {
                        selected.remove(id)
                        reasons[id] = "definitionChanged"
                    }
                }
                // A paused binding may retain settings for recovery. Do not
                // preselect them when the user turns on one operation.
                if existing?.enabled == false && !suspended && request == nil { selected.removeAll() }
                row["selected"] = .array(selected.sorted().map(CJ.string))
                row["options"] = options(definition, selected: selected, effective: [], pending: reasons)
            }
            if let config = intent["configurations"]?[key] {
                guard existing == nil, let schema = definition?["configuration"] else { throw Abort(.badRequest) }
                try ComponentSchema.check(config, schema)
            }
            let turnOff = explicit == false || operations == .array([])
            let restoring = existing?.enabled == false && !turnOff &&
                (kind == .connector ? operations != nil : explicit == true)
            let prior = existing.map {
                state.activationRepair($0, resume: restoring || suspended, restoringSources: restoringSources)
            }
            if let issue = prior?.issue,
               !turnOff || !["unavailable", "connectorChanged", "configuration"].contains(issue) {
                var reason = issue
                if issue == "disabled", let existing {
                    if let blocked = state.activationRepair(existing, resume: true, restoringSources: restoringSources).issue {
                        reason = blocked
                    } else {
                        row["canResume"] = .bool(true)
                    }
                }
                // A known connector that is off is a dependency, not a
                // suggestion to choose another same-named account.
                if reason == "connectorChanged", let existing,
                   let linked = state.components.settings[existing.id]?["connector"]?.uuid,
                   let dependency = rows.first(where: {
                       $0.value["kind"] == .string("connector") && $0.value["binding"]?.uuid == linked &&
                           $0.value["status"] != .string("ready")
                   }) {
                    row["dependencies"] = .array([.string(dependency.key)])
                    reason = "dependency"
                }
                let statusKey = issue == "disabled" ? "disabled" : reason == "dependency" ? "unavailable" : "review"
                rows[key] = status(row, statusKey, reason)
                continue
            }
            if restoring { row["restoring"] = .bool(true) }
            if choice?.requiresReview == true, explicit == nil, operations == nil {
                rows[key] = status(row, "disabled", "definitionChanged")
                continue
            }
            if turnOff || (!suspended && choice?.enabled == false && explicit != true && operations == nil) {
                if turnOff && (existing?.enabled == true || suspended) { row["shouldDisable"] = .bool(true) }
                if kind == .connector, let definition {
                    row["options"] = options(definition, selected: [], effective: [], pending: [:])
                    row["selected"] = .array([])
                }
                rows[key] = status(row, "disabled", choice?.removed == true ? "removed" : "disabled")
                continue
            }
            // A targeted edit must not also approve unrelated missing
            // features in legacy installations. An explicit repair still can.
            if !fresh && existing == nil && choice == nil && (!repair || editingFeatures) &&
                explicit != true && operations == nil && intent["configurations"]?[key] == nil &&
                (kind != .connector || intent["datasets"]?[entry.id] == nil) &&
                !(repair && kind == .view && presentsNewSource(entry, definition: definition, rows: rows)) {
                rows[key] = status(row, "review", "unreviewed")
                continue
            }
            let missing = (entry.requires ?? []).filter { rows[$0]?["status"] != .string("ready") }
            if !missing.isEmpty {
                row["dependencies"] = .array(missing.map(CJ.string))
                let waiting = missing.contains { rows[$0]?["status"] == .string("needsChoice") }
                rows[key] = status(row, waiting ? "needsChoice" : "unavailable", "dependency")
                continue
            }
            if let schema = definition?["configuration"] {
                let configuration = intent["configurations"]?[key] ??
                    existing.flatMap { state.components.settings[$0.id]?["configuration"] } ?? .object([:])
                if (try? ComponentSchema.check(configuration, schema)) == nil {
                    rows[key] = status(row, "needsChoice", "configuration")
                    continue
                }
            }
            if kind == .connector {
                guard let definition else { throw Abort(.conflict) }
                let candidate = try connector(row, entry: entry, definition: definition, existing: existing,
                                              choice: choice, previous: prior)
                if suspended && !restoring && candidate["status"] == .string("ready") {
                    // The previous selection was blocked. Even if eligibility
                    // improved, repair alone is not a new grant.
                    rows[key] = status(candidate.objectValue ?? row, "review", "permissionsChanged")
                } else {
                    rows[key] = candidate
                }
                if restoring, let existing, rows[key]?["status"] == .string("ready") {
                    restoringSources.insert(existing.id)
                }
            } else {
                rows[key] = dependent(row, kind: kind, entry: entry, existing: existing, rows: rows)
            }
        }
        return package.manifest.entries.compactMap { rows[$0.0.rawValue + ":" + $0.1.id] }
    }

    func status(_ row: [String:CJ], _ status: String, _ reason: String? = nil) -> CJ {
        var values = row
        if values["restoring"] == .bool(true) { values["unchanged"] = nil }
        values["status"] = .string(status)
        values["reason"] = reason.map(CJ.string)
        return .object(values)
    }

    private func dependent(_ base: [String:CJ], kind: EntryKind, entry: ComponentEntry,
                           existing: ComponentBinding?, rows: [String:CJ]) -> CJ {
        var row = base
        if kind == .skill {
            let sources = (entry.requires ?? []).filter { $0.hasPrefix("connector:") }
            if sources.count == 1, let source = sources.first.flatMap({ rows[$0] }) {
                row["connector"] = source["entry"]
                if let existing, let linked = state.components.settings[existing.id]?["connector"] {
                    guard linked == source["binding"] else { return status(row, "review", "connectorChanged") }
                    row["unchanged"] = .bool(true)
                }
            } else if existing != nil { row["unchanged"] = .bool(true) }
            return status(row, "ready")
        }
        guard let page = package.definitions?[entry.entry] else { return status(row, "unavailable", "definition") }
        let reads = page["dataSources"]?.list.compactMap { $0["operation"]?.stringValue } ?? []
        let actions = page["actions"]?.list.compactMap { $0["operation"]?.stringValue } ?? []
        let required = (entry.requires ?? []).filter { $0.hasPrefix("connector:") }
        let possible = required.isEmpty ? (entry.optionalRequires ?? []).filter { $0.hasPrefix("connector:") } : required
        if possible.isEmpty || (required.isEmpty && reads.isEmpty && actions.isEmpty) {
            if existing != nil { row["unchanged"] = .bool(true) }
            return status(row, "ready")
        }
        guard possible.count == 1, let source = possible.first.flatMap({ rows[$0] }),
              source["status"] == .string("ready"), let connector = source["entry"]?.stringValue else {
            return status(row, "needsChoice", "connector")
        }
        row["connector"] = .string(connector)
        let permitted = Set((source["options"]?.list ?? []).compactMap { option -> String? in
            guard option["available"] == .bool(true), option["availability"]?.strings.contains(kind.rawValue) == true
            else { return nil }
            return option["id"]?.stringValue
        })
        let limited = Set(reads + actions).subtracting(permitted)
        if !limited.isEmpty { row["limited"] = .array(limited.sorted().map(CJ.string)) }
        if !package.activationReadsAvailable(page, kind: kind, entry: entry.id, connector: connector, permitted: permitted)
            || (reads.isEmpty && !actions.isEmpty && permitted.isDisjoint(with: actions)) {
            return status(row, "unavailable", "operation")
        }
        if let existing {
            let settings = state.components.settings[existing.id]
            guard let id = settings?["connector"]?.uuid, source["binding"]?.uuid == id else {
                return status(row, "review", "connectorChanged")
            }
            if source["unchanged"] == .bool(true), settings?["connectorVersion"] == source["version"] {
                row["unchanged"] = .bool(true)
            } else if settings?["connectorVersion"] != source["version"] && !repair {
                return status(row, "review", "connectorVersion")
            }
        }
        return status(row, "ready")
    }
}
