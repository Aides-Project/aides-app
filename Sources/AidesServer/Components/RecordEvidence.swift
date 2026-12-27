import AidesCore
import Foundation

/// Bounded, workspace and device scoped evidence. Only the host can issue an
/// opaque handle, as part of an authorized read. No user-supplied row is trusted.
/// A restart discards outstanding handles instead of replaying a network read.
final class RecordEvidence: @unchecked Sendable {
    static let shared = RecordEvidence()
    private let lock = NSLock()
    private var entries = [UUID: Entry]()

    struct Entry: Sendable {
        let token: UUID
        let workspace: UUID
        let device: UUID
        let page: ComponentBinding
        let connector: ComponentBinding
        let generation: UUID?
        let epoch: UUID?
        let settings: String
        let accountStamp: String?
        let operation: String
        let execution: CJ
        let rowID: String
        let version: Int?
        let projected: CJ
        let cloudEligible: Bool
        let label: String
        let text: String
        let expires: Date
        var task: UUID?

        /// False means this exact task already changed the selected row.
        /// Its old values must no longer enter any subsequent model request.
        func verify(_ request: ContextRequest, state: ServerState, local: Bool, now: Date) throws -> Bool {
            let error = StorageError("A source or its authorization changed. Review the selection and send a new message.")
            try state.requirePairedDevice(device)
            guard !LocalDatasetUse.applies(connector, in: state), !DataPurposePolicy.managed(execution),
                  now < expires, request.deviceID == device, request.scope.workspaceID == workspace,
                  workspace == state.workspaceID, request.scope.areaID == page.area, request.scope.projectID == nil,
                  state.componentEpoch(page) == epoch, page.projects.isEmpty, connector.projects.isEmpty,
                  let current = try? state.activeBinding(page.id), current.version == page.version,
                  current.generation == page.generation, current.component == page.component,
                  let package = state.installed?[current.component], package.generation == generation,
                  let active = try? state.pageConnector(current), active.id == connector.id,
                  active.generation == connector.generation, active.version == connector.version,
                  let config = state.components.settings[active.id], config["operations"]?.strings.contains(operation) == true,
                  try TaskBasis.fingerprint(config) == settings,
                  local || (cloudEligible && active.eligible && request.selection?.approveRecord == true) else { throw error }
            if let key = config["connection"]?.uuid {
                guard let account = state.components.connections[key], account["installation"]?.text == active.component,
                      account["entry"]?.text == active.entry, try TaskBasis.fingerprint(account) == accountStamp else { throw error }
                guard !ContentUse.isolated(execution, account: account) else { throw error }
                if account["generation"] != nil {
                    let principal = try HostAccount.decode(account)
                    try principal.validateOwner(in:state)
                    guard !principal.expired else { throw error }
                }
            }
            if AppleHost.matches(execution) {
                guard let op = package.definition(active)?["operations"]?.list.first(where:{ $0["id"] == .string(operation) }),
                      op["execution"] == execution else { throw error }
                _ = try AppleHost.selection(op,caller:"agent",binding:active,settings:config,state:state,
                                            cloud:!local,target:request.deviceTurn?.target)
                guard local || (try? AgentProjection.publicResult(projected)) == projected else { throw error }
            }
            if execution["adapter"]?.text == "storage" {
                guard let version, let collection = execution["collection"]?.text else { throw error }
                if task == request.taskID, let receipt = state.agentReceipts(request.taskID).first(where:{
                    $0.1["retiredRecord"]?.uuid == token
                })?.1 {
                    let set = try state.grantedDataset(active,execution:execution)
                    guard receipt["status"] == .string("ok"), receipt["device"]?.uuid == device,
                          receipt["binding"]?.uuid == connector.id, receipt["generation"]?.uuid == connector.generation,
                          receipt["requestDigest"]?.text == (try state.actionStamp(request)),
                          let result = receipt["evidence"], result["revision"]?.intValue == set.revision,
                          result["changed"]?.intValue ?? 0 > 0,
                          receipt["resultDigest"]?.text == (try TaskBasis.fingerprint(result)) else { throw error }
                    return false
                }
                let row = try state.grantedRecord(active, slot:execution["slot"]?.stringValue,
                                                  collection:collection,id:rowID,version:version)
                guard local || AgentProjection.allowsCloud(row),
                      projected.objectValue?.allSatisfy({ row[$0.key] == $0.value }) == true else { throw error }
            }
            return true
        }

        /// Called inside the approved mutation transaction, using the pre-write
        /// snapshot. An unrelated record, connector, or slot cannot retire this pin.
        func replaced(by write:CJ, input:CJ, binding:ComponentBinding, updated:ComponentDataset,
                      before:ServerState) throws -> Bool {
            guard connector.id == binding.id, execution["adapter"] == .string("storage"),
                  let version, let collection = execution["collection"]?.stringValue,
                  write["collection"]?.stringValue == collection,
                  try before.grantedDataset(binding,execution:execution).id == updated.id else { return false }
            let changes = write["action"]?.text == "delete" ? [input] : input["records"]?.list ?? []
            guard changes.contains(where:{ $0["id"]?.text == rowID && $0["version"]?.intValue == version }) else { return false }
            return updated.records[collection]?.first(where:{ $0["id"]?.text == rowID })?["version"]?.intValue != version
        }
    }

    func read(_ request: ContextRequest, state: ServerState, local: Bool, claim: Bool = false, now: Date = .now) throws -> Entry? {
        guard let token = request.selection?.record else { return nil }
        let invalid = StorageError("A source or its authorization changed. Review the selection and send a new message.")
        guard let item = lock.withLock({ entries[token] }) else { throw invalid }
        guard try item.verify(request,state:state,local:local,now:now) else { return nil }
        return try lock.withLock {
            guard var latest = entries[token], latest.task == request.taskID || (claim && latest.task == nil) else { throw invalid }
            latest.task = request.taskID
            entries[token] = latest
            return latest
        }
    }

    func issue(_ result:CJ, payload:CJ, device:UUID, page:ComponentBinding, connector:ComponentBinding,
               state:ServerState, now:Date = .now) throws -> CJ {
        guard payload["readOnly"] == .bool(true), var response = result.objectValue, let data = result["data"],
              let rows = data["items"]?.arrayValue ?? data.arrayValue,
              let workspace = state.workspaceID, let package = state.installed?[page.component],
              let definition = package.definition(page), definition["presentationVersion"]?.intValue == 4,
              let operation = payload["operation"]?.stringValue,
              let op = package.definition(connector)?["operations"]?.list.first(where: { $0["id"]?.text == operation }),
              let execution = op["execution"], let config = state.components.settings[connector.id],
              let source = definition["dataSources"]?.list.first(where: {
                  $0["id"] == payload["source"] && $0["operation"] == payload["operation"]
              })?["id"] else { return result }
        var groups = [[String]]()
        func scan(_ n:CJ) {
            if n["source"] == source, let keys = n["reference"]?.strings, !keys.isEmpty { groups.append(keys) }
            for child in n["children"]?.list ?? [] { scan(child) }
        }
        for node in definition["layout"]?.list ?? [] { scan(node) }
        guard !groups.isEmpty else { return result }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        let stamp = now.ISO8601Format()
        let configHash = try TaskBasis.fingerprint(config)
        let account = config["connection"]?.uuid.flatMap { state.components.connections[$0] }
        // A native display grant cannot issue a generic model token.
        // Managed results require selection and an approval-backed receipt.
        guard !LocalDatasetUse.applies(connector, in: state), !DataPurposePolicy.managed(execution),
              !ContentUse.isolated(execution, account: account) else { return result }
        let apple = AppleHost.matches(execution)
        if apple, (try? AppleHost.selection(op,caller:"agent",binding:connector,settings:config,state:state)) == nil {
            return result
        }
        let cloud = connector.eligible && (!apple || config["apple"]?["cloud"] == .bool(true))
        let accountStamp = try account.map { try TaskBasis.fingerprint($0) }
        let bindingLabel = ServiceRowText.recordSource(binding: config["name"]?.stringValue,
            account: account?["name"]?.stringValue, shortID: String(connector.id.uuidString.prefix(8)))
        // The review title is UI text. Entry.label remains the source evidence
        // used by TurnSession and must keep the original operation and stamp.
        let offerTitle = ServiceRowText.qualified(package.manifest.name, by: operation)
        var offers = [CJ](), issued = [Entry]()
        var remaining = 512_000
        for keys in groups.prefix(4) {
            for (index,row) in rows.prefix(500).enumerated() {
                guard let id = row["id"]?.stringValue ?? row["id"]?.intValue.map(String.init),
                      !id.isEmpty, id.utf8.count <= 256 else { continue }
                let values = (row.objectValue ?? [:]).filter { keys.contains($0.key) }
                guard !values.isEmpty, values.values.allSatisfy({ $0.objectValue == nil && $0.arrayValue == nil }) else { continue }
                let projection = CJ.object(values)
                guard try AgentProjection.localResult(projection) == projection,
                      CloudBoundary.classify(id) != .credential else { continue }
                let eligible = cloud && AgentProjection.allowsCloud(row) &&
                    (try? AgentProjection.publicResult(projection)) == projection
                let token = UUID()
                let label = package.manifest.name + " · " + operation + " · " + stamp
                let text = String(decoding:try encoder.encode(projection),as:UTF8.self)
                guard text.utf8.count <= 8192, text.utf8.count < remaining else { continue }
                remaining -= text.utf8.count
                issued.append(Entry(token:token,workspace:workspace,device:device,page:page,connector:connector,
                    generation:package.generation,epoch:state.componentEpoch(page),settings:configHash,accountStamp:accountStamp,
                    operation:operation,execution:execution,rowID:id,version:row["version"]?.intValue,projected:projection,cloudEligible:eligible,
                    label:label,text:text,expires:now.addingTimeInterval(600)))
                let identity = try row["version"]?.intValue.map { "v" + String($0) } ?? String(TaskBasis.fingerprint(projection).prefix(12))
                let details = ServiceRowText.details([bindingLabel, ServiceRowText.qualified(id, by: identity), stamp])
                offers.append(.object(["details":.string(details),"index":.int(index),"token":.id(token),"fields":.array(keys.map(CJ.string)),
                    "preview":.string(text),"label":.string(offerTitle),"eligible":.bool(eligible)]))
            }
        }
        lock.withLock {
            entries = entries.filter { $0.value.expires > now }
            if entries.count + issued.count > 2048 {
                for value in entries.values.filter({ $0.task == nil }).sorted(by:{ $0.expires < $1.expires })
                    .prefix(entries.count + issued.count - 2048) { entries[value.token] = nil }
            }
            if entries.count + issued.count <= 2048 {
                for entry in issued { entries[entry.token] = entry }
                response["recordOffers"] = .array(offers)
            }
        }
        return .object(response)
    }
}
