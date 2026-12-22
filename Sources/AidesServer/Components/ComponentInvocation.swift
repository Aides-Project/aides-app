import AidesCore
import Foundation
import Vapor

private enum InvocationSource: Sendable {
    case page(ComponentBinding), rule(UUID), agent(ContextRequest)
    var name: String {
        switch self {
        case .page(let page): page.kind.rawValue
        case .rule: "automation"
        case .agent: "agent"
        }
    }
}

private struct ComponentInvocation: Sendable {
    let device: UUID
    let source: InvocationSource
    let binding: ComponentBinding
    let payload: CJ
    let settings: CJ
    let id: UUID
    let store: StateStore<ServerState>
    let gateway: OperationGateway
    let host: Host?
    let areaEpoch: UUID?
    var delivery = ComponentDelivery()
    var input: CJ { payload["input"] ?? .object([:]) }

    func resolve(_ state:ServerState, name:String, child:Bool = false) throws -> CJ {
        let invalid = ComponentAdapterError.denied
        let current = try state.activeBinding(binding.id)
        guard areaEpoch == state.components.areaEpochs?[binding.area], current.generation == binding.generation, current.version == binding.version,
              binding.kind == .connector, binding.area == payload["area"]?.uuid,
              let package = state.installed?[binding.component],
              state.components.settings[binding.id] == settings,
              settings["expires"]?.intValue ?? Int.max > Int(Date().timeIntervalSince1970),
              settings["operations"]?.strings.contains(name) == true,
              let op = package.definition(binding)?["operations"]?.list.first(where: { $0["id"]?.text == name }),
              op["availability"]?.strings.contains(child ? "script" : source.name) == true,
              let execution = op["execution"], let effects = op["effects"]?.strings, !effects.isEmpty else { throw invalid }
        _ = try gateway.policy.page(device,in:state)
        if let connection = settings["connection"]?.uuid {
            guard let account = state.components.connections[connection],
                  account["installation"]?.text == binding.component, account["entry"]?.text == binding.entry else { throw invalid }
            if let url = execution["url"]?.text {
                guard url.hasPrefix((try account.field("origin"))+"/") else { throw invalid }
            }
        } else if op["connection"] != nil { throw invalid }
        if child || payload["readOnly"] == .bool(true) {
            guard effects.contains("read"), Set(effects).isSubset(of:["read","outbound"]),
                  execution["adapter"]?.text != "mcp" else { throw invalid }
        }
        switch source {
        case .page(let original):
            let page = try state.activeBinding(original.id)
            guard page.generation == original.generation, page.version == payload["version"]?.intValue,
                  try state.pageConnector(page).id == binding.id,
                  let definition = package.definition(page),
                  NativePresentation.accepts(definition, capability: payload["presentationVersion"]) else { throw invalid }
            let key = payload["readOnly"] == .bool(true) ? "dataSources" : "actions"
            if !child && definition[key]?.list.contains(where: { $0["operation"]?.text == name }) != true { throw invalid }
        case .agent(let request):
            let scope = try gateway.policy.scope(for:request,in:state)
            guard scope.area == binding.area, binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.project }),
                  request.basis?.operationGrants?[binding.id.uuidString] == (try TaskBasis.fingerprint(settings)),
                  request.basis?.allows(binding,package:package) == true, request.basis?.target.provider.isLocal == true,
                  effects == ["read"], ["storage","javascript"].contains(execution["adapter"]?.text ?? "") else { throw invalid }
        case .rule(let key):
            guard let rule = state.components.rules[key], rule["enabled"] == .bool(true), rule["device"]?.uuid == device,
                  rule["binding"]?.uuid == binding.id, rule["bindingVersion"]?.intValue == binding.version,
                  rule["current"]?.uuid == id, rule["status"]?.text == "running",
                  rule["operation"] == payload["operation"], rule["input"] == input,
                  effects == ["read"] else { throw invalid }
        }
        return op
    }

    func execute(name:String, args:CJ, child:Bool = false) async throws -> CJ {
        let state = await store.snapshot()
        let op = try resolve(state,name:name,child:child)
        guard let execution = op["execution"], let schema = op["input"], let output = op["output"],
              let record = state.installed?[binding.component] else { throw ComponentAdapterError.invalid }
        try ComponentSchema.check(args,schema)
        let adapter = execution["adapter"]?.text
        var client = ComponentAdapterHost()
        client.transport = delivery.transport
        #if DEBUG
        client.testRunnerURL = delivery.testRunnerURL
        #endif
        client.bindingID = binding.generation ?? binding.id
        client.operationID = id
        client.config = settings["configuration"] ?? .object([:])
        client.directory = state.components.directories[binding.id].map { URL(fileURLWithPath:$0) }
        var resource = [String:CJ]()
        resource["directoryID"] = settings["directoryID"]
        if let url = execution["url"]?.text, let domain = URL(string:url)?.host {
            resource["origin"] = .string("https://"+domain)
        }
        if adapter == "mcp" {
            guard let pin = settings["mcpPins"]?[name], pin["schema"] == execution["schemaDigest"],
                  pin["program"] == execution["program"] else { throw ComponentAdapterError.denied }
            resource["schemaDigest"] = pin["schema"]
            resource["program"] = pin["program"]
            resource["programDigest"] = pin["digest"]
        }
        let resources = settings["resources"]?.strings ?? []
        if let selector = args["resource"]?.stringValue ?? (resources.count == 1 ? resources.first : nil) {
            guard resources.contains(selector) else { throw ComponentAdapterError.denied }
            let pair = selector.components(separatedBy:"/")
            resource["resource"] = .string(selector)
            if pair.count == 2 { resource["owner"] = .string(pair[0]); resource["repo"] = .string(pair[1]) }
        } else if op["resources"]?.list.isEmpty == false { throw ComponentAdapterError.denied }
        client.resource = .object(resource)
        client.publicResources = settings["resources"] ?? .array([])
        client.check = { _ in _ = try resolve(await store.snapshot(),name:name,child:child) }
        client.credential = {
            _ = try resolve(await store.snapshot(),name:name,child:child)
            guard op["connection"] != nil else { return nil }
            guard let host, let key = settings["connection"]?.uuid else { throw ComponentAdapterError.denied }
            return try host.apiKey(for:key)
        }
        if adapter == "javascript" {
            guard !child else { throw ComponentAdapterError.denied }
            let code = try ComponentRead.entry(record,path:execution.field("script"),registry:gateway.registry)
            client.script = String(decoding:code,as:UTF8.self)
            client.read = { operation,input in
                guard execution["reads"]?.strings.contains(operation) == true else { throw ComponentAdapterError.denied }
                let next = try resolve(await store.snapshot(),name:operation,child:true)
                if next["effects"]?.strings.contains("outbound") == true {
                    guard op["effects"]?.strings.contains("outbound") == true,
                          next["execution"]?["adapter"]?.text == "http",
                          input.objectValue?.allSatisfy({ key,value in
                              args[key] == value || (["page","per_page"].contains(key) && (1...100).contains(value.intValue ?? 0))
                          }) == true else { throw ComponentAdapterError.denied }
                }
                return try await execute(name:operation,args:input,child:true)
            }
        }
        client.storage = { execution, input in
            let effects = Set(op["effects"]?.strings ?? [])
            if execution["action"]?.text == "documents" {
                let current = await store.snapshot()
                _ = try resolve(current,name:name,child:child)
                guard case .page = source, !child else { throw ComponentAdapterError.denied }
                let preview = input["document"] != nil || input["version"] != nil
                let detailed = input["metadata"]?.boolValue == true
                if preview || detailed {
                    guard case .page(let page) = source, let definition = record.definition(page),
                          definition["presentationVersion"] != nil,
                          NativePresentation.accepts(definition, capability: payload["presentationVersion"]),
                          let properties = schema["properties"],
                          !preview || (!detailed && input["query"] == nil && input["document"]?.uuid != nil &&
                              input["version"]?.intValue != nil && properties["document"]?["format"]?.text == "uuid" &&
                              properties["version"]?["type"]?.text == "integer"),
                          !detailed || properties["metadata"]?["type"]?.text == "boolean" else {
                        throw ComponentAdapterError.denied
                    }
                }
                return try await gateway.documentRows(binding:binding, device:device, query:input["query"]?.stringValue,
                    document:input["document"]?.uuid, version:input["version"]?.intValue, detailed:detailed, store:store)
            }
            guard let key = settings["dataset"]?.uuid, let owner = UUID(uuidString:binding.component) else { throw ComponentAdapterError.denied }
            if effects.isSubset(of:["read"]) {
                let current = await store.snapshot()
                _ = try resolve(current,name:name,child:child)
                guard var copy = current.components.datasets[key], copy.area == binding.area else { throw ComponentAdapterError.denied }
                return try copy.perform(execution,input:input,effects:effects,installation:owner)
            }
            return try await store.update { current in
                _ = try resolve(current,name:name,child:child)
                guard var set = current.components.datasets[key], set.area == binding.area,
                      current.components.receipts[id]?["status"]?.text == "dispatching" else { throw ComponentAdapterError.denied }
                let result = try set.perform(execution,input:input,effects:effects,installation:owner)
                try ComponentSchema.check(result,output,strict:false)
                current.components.datasets[key] = set
                current.components.receipts[id] = try receipt("ok",result:result)
                current.contextRevision = (current.contextRevision ?? 0)+1
                current.revise()
                return result
            }
        }
        let result = try await client.execute(operation:op,input:args)
        try ComponentSchema.check(result,output,strict:false)
        if adapter == "http", let check = op["verification"] {
            try ComponentDelivery.verify(check, output: result, input: args)
        }
        return result
    }

    func receipt(_ status:String, result:CJ? = nil) throws -> CJ {
        var row:[String:CJ] = ["status":.string(status),"device":.id(device),"binding":.id(binding.id),
            "version":.int(binding.version),"digest":.string(try TaskBasis.fingerprint(payload)),
            "generation":binding.generation.map(CJ.id) ?? .null, "source":.string(source.name),
            "operation":payload["operation"] ?? .null, "timestamp":.int(Int(Date().timeIntervalSince1970))]
        if case .page(let page) = source {
            row["page"] = .id(page.id)
            row["pageVersion"] = .int(page.version)
            row["pageGeneration"] = page.generation.map(CJ.id) ?? .null
            row["area"] = .id(page.area)
        }
        if let result { row["resultDigest"] = .string(try TaskBasis.fingerprint(result)) }
        if status == "waiting" { row["payload"] = payload }
        return .object(row)
    }

    func dispatch(approval:Bool? = nil) async throws -> CJ {
        let name = try payload.field("operation")
        let op = try resolve(await store.snapshot(),name:name)
        let effects = Set(op["effects"]?.strings ?? [])
        let sensitive = !effects.isSubset(of:["read","outbound"]) || op["execution"]?["adapter"]?.text == "mcp" ||
            (effects.contains("outbound") && payload["readOnly"] != .bool(true))
        if sensitive {
            let decision: CJ? = try await store.update { state in
                _ = try resolve(state,name:name)
                let previous = state.components.receipts[id]
                let stamp = try receipt("waiting")
                if let previous {
                    guard previous["digest"] == stamp["digest"], previous["device"]?.uuid == device,
                          previous["generation"] == stamp["generation"] else { throw Abort(.conflict) }
                    guard previous["status"]?.text == "waiting" else {
                        return .object(["status":previous["status"] == .string("dispatching") ? .string("unknown") : previous["status"] ?? .null])
                    }
                    guard let approval, let time = previous["timestamp"]?.intValue, Date().timeIntervalSince1970 < Double(time)+300 else { throw Abort(.conflict) }
                    state.components.receipts[id] = try receipt(approval ? "dispatching" : "denied")
                    return approval ? nil : .object(["status":.string("denied")])
                }
                guard approval == nil else { throw Abort(.conflict) }
                let bytes = try JSONEncoder().encode(input)
                guard bytes.count <= 524288 else { throw ComponentAdapterError.limit }
                let fields: String
                if bytes.count > 8192, op["execution"]?["adapter"] == .string("storage"),
                   let batch = input["records"]?.arrayValue {
                    fields = "\(batch.count) records · SHA-256 " + (try TaskBasis.fingerprint(input))
                } else {
                    guard bytes.count <= 8192 else { throw ComponentAdapterError.limit }
                    fields = String(decoding:bytes,as:UTF8.self)
                }
                var target = op["execution"]?["url"]?.text ?? op["execution"]?["program"]?.text ?? op["execution"]?["collection"]?.text ?? name
                if let tool = op["execution"]?["tool"]?.stringValue {
                    target += " · " + tool
                    if let pin = settings["mcpPins"]?[name]?["digest"]?.stringValue { target += " · SHA-256 " + pin }
                }
                if op["execution"]?["program"] != nil {
                    let arguments = op["execution"]?["arguments"]?.strings ?? []
                    if !arguments.isEmpty { target += " " + arguments.joined(separator:" ") }
                    if let folder = state.components.directories[binding.id] { target += "\n" + folder }
                }
                if let key = settings["dataset"]?.uuid, let set = state.components.datasets[key], set.area == binding.area {
                    target += "\n" + set.name + " · " + key.uuidString
                }
                let account = settings["connection"]?.uuid.flatMap { state.components.connections[$0]?["name"]?.text } ?? ""
                let resources = settings["resources"]?.strings ?? []
                let summary = [name, effects.sorted().joined(separator: ", "), target, account,
                               resources.joined(separator: ", "), fields]
                let display = CJ.string(summary.joined(separator: "\n"))
                // Preserve the exact original summary for existing clients. Never
                // split the text back into fields: paths and names can span lines.
                let review = CJ.object(["operation": .string(name), "target": .string(target),
                    "effects": .array(effects.sorted().map(CJ.string)), "account": .string(account),
                    "resources": .array(resources.map(CJ.string)), "arguments": .string(fields)])
                var pending = stamp.objectValue ?? [:]
                pending["summary"] = display
                pending["review"] = review
                state.components.receipts[id] = .object(pending)
                return .object(["status":.string("waiting"),"approval":.id(id),"summary":display,"review":review])
            }
            if let decision { return decision }
        }
        do {
            let data = try await execute(name:name,args:input)
            if sensitive {
                try await store.update { state in
                    // A completed effect is final even if authority changed during delivery.
                    if state.components.receipts[id]?["status"] == .string("dispatching") {
                        state.components.receipts[id] = try receipt("ok",result:data)
                    }
                }
            }
            _ = try resolve(await store.snapshot(), name:name)
            return .object(["status":.string("ok"),"data":data])
        } catch {
            if sensitive {
                try await store.update { state in
                    if state.components.receipts[id]?["status"]?.text == "dispatching" {
                        // A transaction that failed before commit did not mutate
                        // the local dataset. External delivery is conservative.
                        let local = op["execution"]?["adapter"] == .string("storage")
                        state.components.receipts[id] = try receipt(local ? "failed" : "unknown")
                    }
                }
            }
            throw error
        }
    }
}

extension OperationGateway {
    func invokeAgent(store:StateStore<ServerState>, request:ContextRequest, binding:ComponentBinding, operation:String,input:CJ) async throws -> CJ {
        let state = await store.snapshot()
        guard let settings = state.components.settings[binding.id] else { throw ComponentAdapterError.denied }
        let payload = CJ.object(["area":.id(binding.area),"operation":.string(operation),"input":input,"readOnly":.bool(true)])
        return try await ComponentInvocation(device:request.deviceID,source:.agent(request),binding:binding,payload:payload,
            settings:settings,id:UUID(),store:store,gateway:self,host:nil,areaEpoch:request.basis?.componentEpoch).execute(name:operation,args:input)
    }
}

extension AidesService {
    func invokeAutomation(_ payload:CJ, device:UUID, rule:UUID) async throws -> CJ {
        let state = await store.snapshot()
        let binding = try state.activeBinding(payload.identifier("binding"))
        return try await invoke(payload,from:.rule(rule),binding:binding,device:device,in:state)
    }

    fileprivate func invoke(_ payload:CJ, from source:InvocationSource,binding:ComponentBinding, device:UUID,in state:ServerState,approval:Bool? = nil,delivery:ComponentDelivery = .init()) async throws -> CJ {
        guard let settings = state.components.settings[binding.id] else { throw ComponentAdapterError.denied }
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:host.directory))
        let invocation = try ComponentInvocation(device:device,source:source,binding:binding,payload:payload,settings:settings,
            id:payload.identifier("requestID"),store:store,gateway:gateway,host:host,areaEpoch:state.components.areaEpochs?[binding.area],delivery:delivery)
        guard case .page(let page) = source, page.kind == .widget, payload["action"] == .string("invoke"),
              payload["readOnly"] == .bool(true), approval == nil else {
            return try await invocation.dispatch(approval:approval)
        }
        let name = try payload.field("operation")
        func authorizedKey(_ snapshot:ServerState) throws -> String {
            let operation = try invocation.resolve(snapshot,name:name)
            return try WidgetReads.key(page:page,connector:binding,operation:operation,input:invocation.input,state:snapshot)
        }
        let key = try authorizedKey(state)
        let response = try await widgetReads.join(key:key) { try await invocation.dispatch() }
        try Task.checkCancellation()
        guard try authorizedKey(await store.snapshot()) == key else { throw ComponentAdapterError.denied }
        return response
    }

    func invokePage(_ p:CJ,device:UUID,delivery:ComponentDelivery = .init()) async throws -> CJ {
        let state = await store.snapshot()
        let page = try state.activeBinding(p.identifier("binding"))
        let binding = try state.pageConnector(page)
        guard let definition = state.installed?[page.component]?.definition(page),
              NativePresentation.accepts(definition, capability: p["presentationVersion"]) else {
            throw StorageError("This page requires a newer Aides client.")
        }
        if p["action"]?.text == "approve" {
            guard let key = p["approval"]?.uuid, let original = state.components.receipts[key]?["payload"],
                  original["binding"]?.uuid == page.id, original["requestID"]?.uuid == key,
                  original["area"] == p["area"], original["version"] == p["version"], let allow = p["allow"]?.boolValue else { throw Abort(.conflict) }
            return try await invoke(original,from:.page(page),binding:binding,device:device,in:state,approval:allow,delivery:delivery)
        }
        return try await invoke(p,from:.page(page),binding:binding,device:device,in:state,delivery:delivery)
    }
}

extension ServerState {
    func projectedReceipts(area:UUID, device:UUID, now:Date = .now) throws -> CJ {
        try requirePairedDevice(device)
        try requireArea(area)
        let items = components.receipts.compactMap { id,row -> CJ? in
            guard row["device"]?.uuid == device, row["area"]?.uuid == area,
                  let pageID = row["page"]?.uuid, let page = try? activeBinding(pageID),
                  page.area == area, page.generation == row["pageGeneration"]?.uuid,
                  let binding = try? pageConnector(page), binding.id == row["binding"]?.uuid,
                  binding.generation == row["generation"]?.uuid, let name = row["operation"],
                  let time = row["timestamp"]?.intValue, let status = row["status"]?.text else { return nil }
            let summary: CJ
            switch status {
            case "waiting":
                guard now.timeIntervalSince1970 < Double(time)+300, let display = row["summary"] else { return nil }
                summary = display
            case "unknown","dispatching": summary = .string(name.text+" · "+id.uuidString)
            default: return nil
            }
            return .object(["id":.id(id),"status":.string(status == "waiting" ? "waiting" : "unknown"),
                            "operation":name,"summary":summary,"binding":.id(pageID),
                            "review":status == "waiting" ? (row["review"] ?? .null) : .null,
                            "area":.id(area),"version":.int(page.version),"timestamp":.int(time),"expires":status == "waiting" ? .int(time+300) : .null])
        }.sorted { ($0["timestamp"]?.intValue ?? 0) > ($1["timestamp"]?.intValue ?? 0) }
        return .object(["items":.array(items)])
    }
}
