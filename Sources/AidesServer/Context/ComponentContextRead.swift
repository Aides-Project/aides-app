import AidesCore
import Foundation

extension TaskBasis {
    // The v3 catalog can use only bindings frozen at admission. Hints have
    // no role in authorization, and do not change selectedConnectors.
    func permitsAreaTool(_ id: UUID) -> Bool {
        defaultTools && agentVersion == 1 && bindings[id.uuidString] != nil &&
            operationGrants?[id.uuidString] != nil
    }

    func permitsAreaSkill(_ id: UUID) -> Bool {
        defaultTools && agentVersion == 1 && bindings[id.uuidString] != nil
    }

    func permitsTool(_ id: UUID) -> Bool {
        selectedConnectors?.contains(id) == true || permitsAreaTool(id)
    }
}

extension ServerState {
    /// Account and folder state are outside the binding row. A same-ID replacement
    /// must invalidate the ceiling even if the connector did not change.
    func agentGrant(_ binding: ComponentBinding, _ settings: CJ) throws -> String {
        let account = settings["connection"]?.uuid.flatMap { components.connections[$0] }
        var pins: [CJ] = [settings, account ?? .null, components.directories[binding.id].map(CJ.string) ?? .null]
        if let id = settings["connection"]?.uuid { pins.append(.id(try connectionEpoch(id))) }
        return try TaskBasis.fingerprint(pins)
    }
}

/// Only opaque handles and approved operation metadata appear in a prompt.
/// choiceTitle is exclusively for the authenticated, human-facing chooser.
struct ComponentContextRead: Sendable {
    let binding: ComponentBinding
    let id: String
    let handle: String
    let title: String
    let parameters: String
    let revision: Int?
    let choiceTitle: String
    let component: String
    let searchable: String
    let effects: String
    let descriptor: CJ
    let explicit: Bool
    var privateDataset = false
    var connectorName: String?
    // Schema names only. Never infer a field or title from stored rows.
    var listFieldNames = Set<String>()
    // The same slot projection used by the storage gateway. Keep scalar
    // schemas for preflight, never row contents or the dataset itself.
    var listSelectors: [String:CJ] = [:]
    var projectedList = false
    var listFilterNames: Set<String> {
        guard let filter = descriptor["input"]?["properties"]?["filter"],
              filter["type"] == .string("object") else { return [] }
        if let properties = filter["properties"]?.objectValue {
            return listFieldNames.intersection(properties.keys)
        }
        return filter["additionalProperties"] == .bool(false) ? [] : listFieldNames
    }
    // "title" is the same display field the storage projection uses.
    // A column that cannot be matched here must not become an example.
    var canMatchTitle: Bool {
        listSelectors["title"]?["type"] == .string("string") &&
            listFilterNames.contains("title")
    }
    var listMenuFields: String {
        let filters = listFilterNames.sorted()
        let columns = listFieldNames.sorted()
        let selectors = filters.isEmpty ? "" : " input.filter {" + filters.joined(separator: ",") + "}"
        let title = canMatchTitle ? " row name = input.filter.title" : ""
        return title + selectors + (columns.isEmpty ? " counts only" : " output column {" + columns.joined(separator: ",") + "}")
    }
    var localAreaList = false
    var workspaceSafeList = false
    // Host-only identity. A binding can own multiple slots and a dataset
    // can be visible through more than one binding.
    var storageDataset: UUID?
    var accountBound = false
    var managedUse: Bool {
        privateDataset || descriptor["execution"].map(DataPurposePolicy.managed) == true
    }
    var privateTurn: Bool {
        privateDataset || descriptor["execution"].map(ContentUse.privateTurn) == true
    }

    var location: SourceLocation { .init(binding.id, version: binding.version, position: id) }
    var dependency: SourceUse { .operation(location, revision) }
    var directory: SourceUse { .operation(location, nil) }
    var fileExecution: CJ? {
        guard let execution = descriptor["execution"], FilePlanning.supports(execution) else { return nil }
        return execution
    }
    var mutatingAction: Bool {
        !Set(descriptor["effects"]?.strings ?? []).isSubset(of: ["read","outbound"]) ||
            descriptor["execution"]?["proposes"] != nil
    }

    static func available(_ binding: ComponentBinding, package: InstalledComponent,
                          state: ServerState, basis: TaskBasis?, offset: Int) throws -> [Self] {
        guard state.connectionEnabled(for: binding.id),
              let settings = state.components.settings[binding.id], binding.kind == .connector,
              let definition = package.definition(binding) else { return [] }
        let local = basis?.target.provider.isLocal != false
        let explicit = basis == nil || basis?.selectedConnectors?.contains(binding.id) == true
        let permittedBinding = explicit || basis?.permitsAreaTool(binding.id) == true
        guard !binding.manual || permittedBinding, local || (binding.eligible && permittedBinding) else { return [] }
        if let basis {
            let stamp = try basis.agentVersion == 1 ? state.agentGrant(binding, settings) : TaskBasis.fingerprint(settings)
            guard basis.operationGrants?[binding.id.uuidString] == stamp else { return [] }
        }
        let privateDataset = LocalDatasetUse.applies(binding, in: state)
        guard !privateDataset || (permittedBinding && local) else { return [] }
        let current = basis == nil || basis?.agentVersion == 1
        let account = settings["connection"]?.uuid.flatMap { state.components.connections[$0] }
        if settings["connection"] != nil {
            guard let id = settings["connection"]?.uuid, state.accountState(id) == .active,
                  account?["installation"]?.text == binding.component,
                  account?["entry"]?.text == binding.entry else { return [] }
        }
        let permitted = Set(settings["operations"]?.strings ?? [])
        let declarations = definition["operations"]?.list ?? []
        let label = settings["name"]?.stringValue ?? package.manifest.name
        let display = [label, settings["connection"]?.uuid.flatMap(state.connectionLabel), settings["dataset"]?.uuid.flatMap {
            state.components.datasets[$0]?.name
        }].compactMap { $0 }.joined(separator: " · ")
        let component = local && binding.entry != DriveUse.agent ? label : package.manifest.name
        let connector = package.manifest.connectors?.first { $0.id == binding.entry }
        let entry = connector?.searchable ?? ""
        // The same filter runs in both the catalog and Policy.agentAction
        // before dispatch. A named file grants no sibling action on a picker.
        let named = basis?.namedFile != nil
        let folder = named ? try HostFileSelection.grants(settings)["source"] : nil
        func selectedRead(_ op: CJ) -> Bool {
            guard local, explicit, let file = basis?.namedFile, basis?.approvedCloud == false, settings["connection"] == nil,
                  op["effects"]?.strings == ["read"], let execution = op["execution"],
                  execution["adapter"] == .string("host"), execution["proposes"] == nil else { return false }
            if GitChatPin.covers(execution) {
                return (execution["action"] != .string("status") || file.repositoryStatus) &&
                    settings["directoryID"] != nil && state.components.directories[binding.id] != nil &&
                    settings["directoryTarget"]?.uuid == state.devices?.host
            }
            guard let folder, folder.binding == binding.id, folder.installation == binding.component,
                  folder.area == binding.area, folder.entry == binding.entry, folder.target == state.devices?.host,
                  folder.pin.name == nil, folder.metric == nil, op["resources"]?.strings == [folder.resource],
                  settings["resources"]?.strings.contains(folder.resource) == true else { return false }
            switch (execution["capability"]?.text, execution["action"]?.text) {
            case ("file","list"): return execution["profile"] == nil && folder.actions.contains("list")
            case ("format","inspect"): return folder.actions.contains("read")
            default: return false
            }
        }
        let allowed = declarations.filter { permitted.contains($0["id"]?.text ?? "") && (!named || selectedRead($0)) }
        func eligible(_ op: CJ, child: Bool) -> Bool {
            guard let exec = op["execution"], let adapter = exec["adapter"]?.stringValue,
                  let effects = op["effects"]?.strings, !effects.isEmpty,
                  (op["connection"] == nil || account != nil),
                  OperationEligibility.permits(op, child ? "script" : "agent"),
                  ContentUse.permits(op, account: account, basis: basis, explicit: explicit, binding: binding.id),
                  (privateDataset && child) || ServiceModelUse.eligible(op, binding: binding, state: state, basis: basis, settings: settings) else { return false }
            if let account, let key = settings["connection"]?.uuid {
                do { try state.checkConnection(account,id:key,operation:op,definition:definition) }
                catch { return false }
            }
            if let origin = account?["origin"]?.stringValue, let url = exec["url"]?.stringValue,
               !url.hasPrefix(origin + "/") { return false }
            switch adapter {
            case "host":
                if GitChatPin.matches(exec) && (!local || !permittedBinding) { return false }
                if AppleHost.matches(exec),
                   (try? AppleHost.selection(op,caller:"agent",binding:binding,settings:settings,
                                             state:state,cloud:!local)) == nil { return false }
                if SystemSamplingHost.matches(exec),
                   (try? SystemSamplingHost.selection(settings, state:state, cloud:!local)) == nil { return false }
                guard current, !child, local || (permittedBinding && binding.eligible && !FilePlanning.supports(exec)),
                      !effects.contains("outbound") || permittedBinding, !effects.contains("delete") || permittedBinding,
                      op["resources"]?.list.isEmpty != false || settings["resources"]?.strings.isEmpty == false else { return false }
                return true
            case "storage":
                guard let data = try? state.grantedDataset(binding, execution: exec),
                      data.area == binding.area else { return false }
                switch exec["action"]?.text {
                case "documents":
                    guard current, effects == ["read"],
                          permittedBinding || basis?.suppressAutomaticDocuments != true else { return false }
                    let permissions = local ? ["search","reference"] : ["search","reference","outbound"]
                    return permissions.allSatisfy { permission in
                        (try? state.grantedDocuments(binding, slot: exec["slot"]?.stringValue, permission: permission)) != nil
                    }
                case "list" where !child && !local && basis?.defaultTools == true:
                    return permittedBinding && effects == ["read"] && ReadConditions.acceptsPageSize(op)
                case "list","get","summary": return permittedBinding && effects == ["read"]
                case "commit": return !child && current && !Set(effects).isDisjoint(with: ["create", "update"])
                case "delete": return !child && current && permittedBinding && effects.contains("delete")
                default: return false
                }
            case "javascript":
                guard !child, effects == ["read"] || (permittedBinding && current && Set(effects) == ["read","outbound"]) else { return false }
                if let proposal = exec["proposes"] {
                    guard current, allowed.contains(where: {
                        $0["id"] == proposal && $0["execution"]?["adapter"] != .string("javascript") && eligible($0, child: false)
                    }) else { return false }
                }
                return GitHubInspection.dependencies(op,binding:binding,package:package) { name in
                    allowed.contains { candidate in
                        candidate["id"] == .string(name) && eligible(candidate, child: true) &&
                            (candidate["effects"]?.strings.contains("outbound") != true || effects.contains("outbound"))
                    }
                }
            case "http":
                guard current, permittedBinding, effects.contains("outbound") else { return false }
                if exec["method"] == .string("GET") { return Set(effects) == ["read","outbound"] }
                return !child && (op["verification"]?["id"] != nil || op["verification"]?["equals"] != nil)
            case "cli":
                return current && local && !child && settings["directoryID"] != nil &&
                    Set(effects) == ["read","execute"] && ComponentExecutionContract.allowsProgram(
                        exec["program"]?.text ?? "", arguments: exec["arguments"]?.strings ?? [])
            default: return false
            }
        }
        var result: [Self] = []
        for op in allowed where eligible(op, child: false) {
            guard let id = op["id"]?.stringValue, let execution = op["execution"] else { continue }
            let title = String((component + " · " + (op["name"]?.text ?? id)).prefix(160))
            let schema = op["input"]
            let keys = schema?["properties"]?.objectValue ?? [:]
            // The projection requires a page size even if the component's
            // underlying endpoint accepts a request without one.
            let paged = execution["adapter"] == .string("storage") &&
                execution["action"] == .string("list") && ReadConditions.acceptsPageSize(op)
            let extras = ["aliases","keywords","examples"].flatMap { op[$0]?.strings ?? [] }
            if !local {
                let visible = CJ.object(["title": .string(title), "schema": schema ?? .null,
                                         "description": op["description"] ?? .null])
                guard try AgentProjection.publicResult(visible) == visible else { continue }
                let text = String(decoding: try JSONEncoder.sortedComponent(visible), as: UTF8.self)
                guard (try? CloudBoundary.validate(text)) != nil else { continue }
            }
            let searchable = ([title, entry, package.manifest.name, id, op["description"]?.text ?? ""] + extras).joined(separator: " ")
            let revision: Int?
            var storageDataset: UUID?
            var fieldNames = Set<String>()
            var selectors = [String:CJ]()
            var projected = false
            if execution["adapter"] == .string("storage") {
                let access = try state.storageAccess(binding, execution: execution)
                let dataset = access.dataset
                revision = dataset.revision
                storageDataset = dataset.id
                if execution["action"] == .string("list"),
                   let id = execution["collection"]?.text,
                   let collection = dataset.definition["collections"]?.list.first(where: { $0["id"]?.text == id }) {
                    projected = access.projection != nil
                    let properties = collection["schema"]?["properties"]?.objectValue ?? [:]
                    fieldNames = Set(properties.compactMap { key, shape -> String? in
                        guard access.projection?.contains(key) != false,
                              key != "id", key != "version", !key.isEmpty, key.utf8.count <= 64,
                              ["string","integer","number","boolean"].contains(shape["type"]?.text ?? ""),
                              key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                              shape["format"] != .string("credential"),
                              (try? CloudBoundary.validate(key, local: local)) != nil else { return nil }
                        // Advertise only names that survive this recipient's
                        // projection, even when the field occurs late in a wide schema.
                        let sample = CJ.object([key: .null])
                        let visible = try? (local ? AgentProjection.localResult(sample) : AgentProjection.publicResult(sample))
                        guard visible == sample else { return nil }
                        return key
                    })
                    selectors = properties.filter { fieldNames.contains($0.key) }
                    if access.projection?.contains("id") != false {
                        selectors["id"] = properties["id"] ?? .object(["type": .string("string")])
                    }
                    selectors["version"] = .object(["type": .string("integer")])
                }
            } else if execution["adapter"] == .string("javascript") {
                let revisions = try state.datasetRevisions(binding)
                revision = Int(try TaskBasis.fingerprint(revisions).prefix(15), radix: 16)
            } else { revision = nil }
            let inputKeys = keys.keys.filter { !projected || $0 != "ids" || selectors["id"] != nil }.sorted()
            let ordered = paged ? ["limit"] + inputKeys.filter { $0 != "limit" } : inputKeys
            let fields = ordered.map { key in
                let required = (paged && key == "limit") || schema?["required"]?.strings.contains(key) == true
                return key + (required ? ":" : "?:") + (keys[key]?["type"]?.text ?? "")
            }
            result.append(Self(binding: binding, id: id, handle: "o" + String(offset + result.count + 1),
                title: title, parameters: fields.joined(separator: ","), revision: revision,
                choiceTitle: display, component: component, searchable: searchable,
                effects: (op["effects"]?.strings ?? []).joined(separator: ","), descriptor: op, explicit: explicit, privateDataset: privateDataset,
                connectorName: connector?.name, listFieldNames: fieldNames, listSelectors: selectors, projectedList: projected,
                localAreaList: local && basis?.permitsAreaTool(binding.id) == true && account == nil &&
                    !privateDataset && execution["adapter"] == .string("storage") && execution["action"] == .string("list"),
                workspaceSafeList: basis?.permitsAreaTool(binding.id) == true && account == nil &&
                    !privateDataset && op["effects"]?.strings == ["read"] && execution["adapter"] == .string("storage") &&
                    execution["action"] == .string("list") && !ContentUse.privateTurn(execution) &&
                    !DataPurposePolicy.managed(execution),
                storageDataset: storageDataset, accountBound: settings["connection"] != nil))
        }
        return result
    }
}

extension TurnCatalog {
    func operation(_ location: SourceLocation) throws -> ComponentContextRead {
        guard let operation = operations.first(where: { $0.location == location }) else {
            throw StorageError("A component permission changed. Review the binding before continuing.")
        }
        return operation
    }

    func unambiguous(_ action: ComponentContextRead) -> Bool {
        let peers = operations.filter {
            $0.id == action.id && ($0.binding.component == action.binding.component ||
                $0.title.lowercased() == action.title.lowercased())
        }
        let selected = peers.filter(\.explicit)
        if Set((selected.isEmpty ? peers : selected).map(\.binding.id)) == [action.binding.id] {
            return true
        }
        // The IDs are authoritative. Visible names may only veto
        // ambiguous choices, including names clipped in the operation title.
        func visible(_ item: ComponentContextRead) -> String? {
            let label = item.component
            guard item.title.hasPrefix(label + " · "), !label.unicodeScalars.contains(where: {
                $0.properties.isDefaultIgnorableCodePoint ||
                    [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
            }) else { return nil }
            let folded = label.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                       locale: Locale(identifier: "en_US_POSIX"))
            let text = folded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return text.isEmpty ? nil : text
        }
        // Only an already authorized, local list can be distinguished by
        // its displayed label. Hints and undisclosed dataset names are not IDs.
        if action.localAreaList, let label = visible(action),
           peers.contains(where: { $0.location == action.location }),
           peers.allSatisfy({ other in
               guard other.localAreaList, other.binding.component == action.binding.component,
                     other.binding.entry == action.binding.entry, let title = visible(other) else { return false }
               return other.binding.id == action.binding.id || title != label
           }) { return true }
        // Comparing two explicitly chosen local reports uses separate operation
        // handles. FilePlanning and HostFiles still enforce each binding's grant.
        // Never extend this exception to writes, transfers or remote services.
        guard selected.count == 2, selected.contains(where: { $0.binding.id == action.binding.id }),
              selected.allSatisfy({ item in
                  guard item.binding.component == action.binding.component, item.binding.entry == action.binding.entry,
                        item.effects == "read", let execution = item.fileExecution else { return false }
                  switch (execution["capability"]?.text, execution["action"]?.text) {
                  case ("file","list"): return execution["profile"] == nil
                  case ("format","inspect"): return true
                  default: return false
                  }
              }) else { return false }
        guard let first = visible(selected[0]), let second = visible(selected[1]) else { return false }
        return first != second
    }

    func ranked(_ query: String, all: Bool = false, binding: UUID? = nil) -> [ComponentContextRead] {
        operations.compactMap { item -> (Int, ComponentContextRead)? in
            guard binding == nil || item.binding.id == binding else { return nil }
            let score = query == "*" || item.searchable.localizedCaseInsensitiveContains(query) ? 1 : 0
            return all || score > 0 ? (score, item) : nil
        }.sorted { a, b in
            if a.0 != b.0 { return a.0 > b.0 }
            if a.1.explicit != b.1.explicit { return a.1.explicit }
            if a.1.title != b.1.title { return a.1.title < b.1.title }
            if a.1.id != b.1.id { return a.1.id < b.1.id }
            return a.1.binding.id.uuidString < b.1.binding.id.uuidString
        }.map(\.1)
    }
}
