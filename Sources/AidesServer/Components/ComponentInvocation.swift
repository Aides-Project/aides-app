import AidesCore
import Foundation
import Vapor

enum InvocationSource: Sendable {
    case page(ComponentBinding), rule(UUID), agent(ContextRequest)
    var name: String {
        switch self {
        case .page(let page): page.kind.rawValue
        case .rule: "automation"
        case .agent: "agent"
        }
    }
}

struct ComponentInvocation: Sendable {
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
    var appleTransfer: AppleFileTransferGrant?
    var modelGateway: ModelGateway?
    // Set only by the authenticated approval route, never by the page payload.
    var reviewer: UUID?
    var reviewDigest: CJ?
    // An IMAP original read shares the SMTP receipt. Only the host constructs
    // this nested invocation, whose own binding is still resolved below.
    var sendingPageID: UUID?
    // A server-resolved picker can never follow a replaced account, package or host.
    var fileLocationGrant: String?
    // Set by the native health report only. Never derived from client fields.
    var healthReview = false
    var input: CJ { payload["input"] ?? .object([:]) }

    func resolve(_ state:ServerState, name:String, child:Bool = false) throws -> CJ {
        let invalid = ComponentAdapterError.denied
        if payload["contactHandoff"] != nil || payload["contactGrant"] != nil {
            guard !child, case .page = source else { throw invalid }
            try CardEmailOffer.validate(payload, device: device, in: state)
        }
        if let key = payload["selectionSource"]?["cardApproval"] {
            guard let approval = key.uuid, state.context.contactOffers[approval]?.origin == device else { throw invalid }
        }
        if payload["selectionSource"] != nil || payload["selectionGrant"] != nil {
            guard case .page = source, !child else { throw invalid }
            try SelectionSourceGrant.check(payload,in:state)
        }
        if let fileLocationGrant {
            guard case .page(let page) = source, page.kind == .view,
                  try state.pageGrant(page, binding) == fileLocationGrant else { throw invalid }
        }
        if let reviewer { try state.requirePairedDevice(reviewer) }
        let current = try state.activeBinding(binding.id)
        if let prior = state.components.receipts[id],
           prior["status"] == .string("waiting") || prior["status"] == .string("dispatching") {
            if case .page(let page) = source, let pin = prior["pageGrant"] {
                if let sendingPageID {
                    let sender = try state.activeBinding(sendingPageID)
                    let connector = try state.pageConnector(sender)
                    guard prior["page"] == .id(sender.id), prior["binding"] == .id(connector.id),
                          pin == .string(try state.pageGrant(sender,connector)) else { throw invalid }
                } else {
                    guard pin == .string(try state.pageGrant(page,binding)) else { throw invalid }
                }
            }
            if let approver = prior["approver"]?.uuid { try state.requirePairedDevice(approver) }
            for reviewer in prior["serviceApprovers"]?.list ?? [] {
                guard let actor = reviewer.uuid else { throw invalid }
                try state.requirePairedDevice(actor)
            }
        }
        guard areaEpoch == state.componentEpoch(binding), current.generation == binding.generation, current.version == binding.version,
              binding.kind == .connector, binding.area == payload["area"]?.uuid,
              let package = state.installed?[binding.component],
              state.components.settings[binding.id] == settings,
              settings["expires"]?.intValue ?? Int.max > Int(Date().timeIntervalSince1970),
              settings["operations"]?.strings.contains(name) == true,
              let op = package.definition(binding)?["operations"]?.list.first(where: { $0["id"]?.text == name }),
              OperationEligibility.permits(op,child ? "script" : source.name),
              let execution = op["execution"], let effects = op["effects"]?.strings, !effects.isEmpty else { throw invalid }
        guard HealthPrivacy.allows(op, package: package.manifest.id, connector: binding.entry,
                                   source: source, payload: payload, nativeReport: healthReview, child: child)
        else { throw invalid }
        let favorite = KnowledgeFavorites.handles(op, binding: binding, state: state)
        if favorite {
            guard !child, case .page(let page) = source, payload["chatGesture"] == nil,
                  payload["selectionSource"] == nil, page.entry == binding.entry else { throw invalid }
            if name != "saved" {
                guard page.kind == .view, payload["readOnly"] == .bool(false),
                      let action = payload["source"]?.stringValue,
                      package.definition(page)?["actions"]?.list.contains(where: {
                          $0["id"] == .string(action) && $0["operation"] == .string(name)
                      }) == true else { throw invalid }
            }
        }
        let privateDataset = favorite || LocalDatasetUse.applies(binding, in: state)
        if privateDataset {
            // Review a private script as one operation. Its dependencies are
            // restricted again here, before and after each child execution.
            guard source.name != "automation", payload["chatGesture"] == nil,
                  payload["selectionSource"] == nil else { throw invalid }
            if execution["adapter"] == .string("files") {
                guard child, source.name == "view", payload["readOnly"] == .bool(false) else { throw invalid }
            }
            if ["commit", "delete"].contains(execution["action"]?.text ?? "") {
                guard !child, source.name == "view", payload["readOnly"] == .bool(false) else { throw invalid }
            }
        }
        if let preview = ServiceBitmapPreview(op) {
            guard !child, case .page(let page) = source, page.kind == .view,
                  payload["readOnly"] == .bool(false), payload["chatGesture"] == nil,
                  payload["selectionSource"] == nil, package.manifest.id == preview.component,
                  preview.permits(op,connector:binding.entry,view:page.entry,source:payload["source"]),
                  package.definition(page)?["actions"]?.list.contains(where: {
                      $0["id"] == .string(name) && $0["operation"] == .string(name)
                  }) == true else { throw invalid }
        }
        if ServiceLinks.privateOutput(op) {
            guard !child, case .page(let page) = source, page.kind == .view, payload["readOnly"] == .bool(false),
                  payload["chatGesture"] == nil, payload["source"] == .string(name),
                  package.definition(page)?["actions"]?.list.contains(where: {
                      $0["id"] == .string(name) && $0["operation"] == .string(name)
                  }) == true else { throw invalid }
        }
        // A transfer continuation is private to a manually invoked View action.
        if execution["adapter"] == .string("host"), execution["capability"] == .string("file"),
           input["transfer"] == .bool(true) {
            guard execution["action"] == .string("read"), execution["profile"] == nil else {
                throw ComponentAdapterError.invalid
            }
            guard !child, case .page(let page) = source, page.kind == .view, payload["readOnly"] == .bool(false),
                  let action = payload["source"]?.stringValue,
                  package.definition(page)?["actions"]?.list.contains(where: {
                      $0["id"] == .string(action) && $0["operation"] == .string(name) && $0["input"]?["transfer"] == .bool(true)
                  }) == true else { throw invalid }
        }
        if execution["profile"]?["id"] == .string("blogger") {
            guard !child, case .page(let page) = source, package.manifest.id == "blogger",
                  BloggerTile.permits(payload, page: page, definition: package.definition(page),
                                      settings: state.components.settings[page.id], operation: name)
            else { throw invalid }
        }
        // Flight status can incur charges. Never run it during automatic page loads.
        if execution["profile"]?["id"] == .string("aeroapi") {
            guard !child, source.name == "view", payload["readOnly"] == .bool(false),
                  payload["chatGesture"] == nil else { throw invalid }
        }
        if LogHost.handles(execution) {
            guard !child, LogHost.permits(execution, caller: source.name, automatic: payload["readOnly"] == .bool(true)),
                  state.devices?.host != nil else { throw invalid }
            if case .page(let page) = source, page.kind == .widget {
                guard page.projects.isEmpty, state.components.widgetLayout?[page.id]?["hidden"] != .bool(true) else { throw invalid }
            }
        }
        if execution["adapter"] == .string("host"), execution["capability"] == .string("service"),
           MailAttachmentService.operations.contains(name), ContentUse.mail(execution) {
            guard !child, source.name == "view", payload["readOnly"] != .bool(true) else { throw invalid }
        }
        if execution["adapter"] == .string("host"), execution["capability"] == .string("service"),
           ["webdav", "nextcloud"].contains(execution["profile"]?["id"]?.text ?? ""),
           ["download","previewfile"].contains(name) {
            guard !child, source.name == "view", payload["readOnly"] != .bool(true) else { throw invalid }
        }
        _ = try gateway.policy.page(device,in:state)
        if AppleHost.matches(execution) {
            guard !child else { throw invalid }
            _ = try AppleHost(self,op:op,grant:"",state:state)
        } else if appleTransfer != nil { throw invalid }
        if SystemSamplingHost.matches(execution) {
            _ = try SystemSamplingHost.selection(settings, state:state)
            if case .page(let page) = source {
                guard payload["readOnly"] == .bool(true),
                      page.kind != .widget || state.components.widgetLayout?[page.id]?["hidden"] != .bool(true)
                else { throw invalid }
            }
        }
        if let connection = settings["connection"]?.uuid {
            guard let account = state.components.connections[connection],
                  account["installation"]?.text == binding.component, account["entry"]?.text == binding.entry else { throw invalid }
            guard let definition = package.definition(binding) else { throw invalid }
            try state.checkConnection(account,id:connection,operation:op,definition:definition)
            if DriveUse.matches(execution,account:account) {
                guard !child, account["declaration"] == .string(binding.entry),
                      DriveUse.allowsRoute(op,entry:binding.entry,caller:source.name,automatic:payload["readOnly"] == .bool(true))
                else { throw invalid }
            }
            if account["declaration"] == .string("gmail") || account["origin"] == .string(GmailOAuth.origin) {
                guard !child, source.name == "view", GmailService.allows(op,account:account,
                    automatic:payload["readOnly"] == .bool(true)) else { throw invalid }
            }
            if binding.entry == "gmail", execution["capability"] != .string("account") {
                // Local file and draft helpers do not request an access token.
                // They must still be fenced by the same provider and grant.
                guard let provider = OAuthCoordinator.current.profile(origin:GmailOAuth.origin,declaration:"gmail")
                else { throw ComponentAdapterError.unavailable }
                if execution["capability"] == .string("file") || ["localdraft","localdrafts","localopen","attach"].contains(name) {
                    let principal = try HostAccount.decode(account)
                    try principal.validateAuthorization(in:state)
                    guard let host, let secret = try? HostAccountVault(host:host).read(principal),
                          provider.accepts(secret,for:principal) else { throw ComponentAdapterError.unavailable }
                }
            }
            if let url = execution["url"]?.text {
                guard url.hasPrefix((try account.field("origin"))+"/") else { throw invalid }
            }
        } else if op["connection"] != nil { throw invalid }
        if !child, GitHubInspection.split(op,binding:binding,package:package),
           !GitHubInspection.available(binding,in:state).contains(name) { throw invalid }
        if child || payload["readOnly"] == .bool(true) {
            guard effects.contains("read"), Set(effects).isSubset(of:["read","outbound"]),
                  execution["adapter"]?.text != "mcp" else { throw invalid }
        }
        switch source {
        case .page(let original):
            let page = try state.activeBinding(original.id)
            try state.requirePageProject(page, payload:payload)
            // Recheck visibility before dispatch and before delivering joined
            // reads. Hiding a card does not cancel its existing approval.
            if page.kind == .widget, reviewer == nil,
               state.components.widgetLayout?[page.id]?["hidden"] == .bool(true) { throw invalid }
            guard page.generation == original.generation, page.version == payload["version"]?.intValue,
                  try state.pageConnector(page).id == binding.id,
                  let definition = package.definition(page),
                  NativePresentation.accepts(definition, capability: payload["presentationVersion"]) else { throw invalid }
            if page.kind == .widget && payload["readOnly"] == .bool(true) {
                try WidgetReads.requireLocalProjection(op, child: child)
            }
            // Includes both sides of a joined widget read.
            if privateDataset || DataPurposePolicy.managed(execution) {
                _ = try ServiceDisplayUse(op, binding: binding, input: input, in: state)
            }
            if page.kind == .widget, ComponentCellMetric.supports(op) {
                guard payload["readOnly"] == .bool(true), page.projects.isEmpty,
                      state.components.widgetLayout?[page.id]?["hidden"] != .bool(true),
                      ComponentCellMetric.resource(in: package.definition(binding)) != nil else { throw invalid }
            }
            try package.requireClient(payload)
            try state.checkChatGesture(payload, device: device, request: id)
            // A model action on a mixed-purpose connector cannot prove a
            // form value was typed by a person rather than copied from mail.
            if execution["adapter"] == .string("host"), execution["capability"] == .string("model") {
                let account = settings["connection"]?.uuid.flatMap { state.components.connections[$0] }
                guard !ContentUse.isolated(execution,account:account),
                      package.definition(binding)?["operations"]?.list.contains(where: {
                          $0["execution"].map { ContentUse.isolated($0) || DataPurposePolicy.managed($0) } == true
                      }) != true else { throw invalid }
            }
            // OCR is an explicit page action, never an automatic data source.
            if payload["readOnly"] == .bool(true), execution["adapter"] == .string("host"),
               execution["capability"] == .string("system"), execution["action"] == .string("ocr") { throw invalid }
            // Body previews are explicit View actions, including those made
            // by trusted service adapters. Never resolve them on page load.
            if payload["readOnly"] == .bool(true), execution["adapter"] == .string("host"),
               execution["capability"] == .string("content") ||
                 (execution["capability"] == .string("service") && op["output"]?["properties"]?["contentPreview"] != nil) {
                throw invalid
            }
            // File scope reveals a host alias and skipped link names only on explicit request.
            if payload["readOnly"] == .bool(true), execution["adapter"] == .string("host"),
               execution["capability"] == .string("file"), execution["action"] == .string("read"),
               execution["profile"]?["id"] == .string("scope") { throw invalid }
            let key = payload["readOnly"] == .bool(true) ? "dataSources" : "actions"
            if !child && definition[key]?.list.contains(where: { $0["operation"]?.text == name }) != true { throw invalid }
        case .agent(let request):
            let scope = try gateway.policy.scope(for:request,in:state)
            guard scope.area == binding.area, request.deviceID == device else { throw invalid }
            let parent = try gateway.policy.agentAction(request, binding: binding, payload: payload, id: id, in: state)
            if child {
                guard parent["execution"]?["reads"]?.strings.contains(name) == true,
                      ["http","storage"].contains(execution["adapter"]?.text) else { throw invalid }
            } else if op != parent { throw invalid }
        case .rule(let key):
            _ = try state.ownedRule(key, event: id)
            guard let rule = state.components.rules[key], rule["enabled"] == .bool(true), (rule["executor"]?.uuid ?? rule["device"]?.uuid) == device,
                  rule["binding"]?.uuid == binding.id, rule["bindingVersion"]?.intValue == binding.version,
                  rule["current"]?.uuid == id, rule["status"]?.text == "running",
                  rule["operation"] == payload["operation"], rule["input"] == input,
                  (effects == ["read"] || (!child && rule["network"] == .bool(true) && rule["model"] == nil &&
                      (HostCapability.isSync(execution) ||
                       (execution["refresh"] == .bool(true) && execution["method"]?.text == "GET"))))
            else { throw invalid }
        }
        return op
    }

    func execute(name:String, args:CJ, child:Bool = false) async throws -> CJ {
        let state = await store.snapshot()
        let op = try resolve(state,name:name,child:child)
        if case .agent(let request) = source { try state.checkComponentSteering(request, operation: op) }
        guard let execution = op["execution"], let schema = op["input"], let output = op["output"],
              let record = state.installed?[binding.component] else { throw ComponentAdapterError.invalid }
        if case .agent = source, !child {
            guard let entry = record.manifest.connectors?.first(where: { $0.id == binding.entry }) else {
                throw ComponentAdapterError.denied
            }
            _ = try ComponentRead.entry(record, path: "component.json", registry: gateway.registry)
            _ = try ComponentRead.entry(record, path: entry.entry, registry: gateway.registry)
        }
        if case .agent = source, payload["readOnly"] != .bool(true) {
            guard state.components.receipts[id]?["status"] == .string("dispatching"),
                  state.components.receipts[id]?["digest"]?.text == (try TaskBasis.fingerprint(payload)) else {
                throw ComponentAdapterError.denied
            }
        }
        try ComponentSchema.check(args,schema)
        let adapter = execution["adapter"]?.text
        var client = ComponentAdapterHost()
        client.transport = delivery.transport
        let inspection = (child ? record.definition(binding)?["operations"]?.list.first(where: {
            $0["id"] == payload["operation"]
        }) : op).map { GitHubInspection.split($0,binding:binding,package:record) } ?? false
        client.githubInspection = inspection
        #if DEBUG
        client.testRunnerURL = delivery.testRunnerURL
        #endif
        client.bindingID = binding.generation ?? binding.id
        client.operationID = id
        if adapter == "cli", !child, case .agent(let request) = source {
            guard let program = CommandDisplay.Program(execution: execution) else { throw ComponentAdapterError.denied }
            client.commandCapture = ComponentCommandCapture(cache: state.context.commandOutputs, task: request.taskID,
                operation: id, fingerprint: try TaskBasis.fingerprint(payload), program: program)
        }
        if adapter == "javascript" {
            let zone: String?, locale:String?
            switch source {
            case .rule(let rule):
                zone = state.components.rules[rule]?["timeZone"]?.stringValue
                locale = nil
            case .agent(let request):
                zone = settings["timeZone"]?.stringValue ?? request.componentTimeZone
                locale = request.componentLocale
            case .page:
                zone = settings["timeZone"]?.stringValue ?? payload["timeZone"]?.stringValue
                locale = payload["locale"]?.stringValue
            }
            client.context = try ComponentClock.context(zone:zone,locale:locale)
        }
        client.config = settings["configuration"] ?? .object([:])
        client.directory = state.components.directories[binding.id].map { URL(fileURLWithPath:$0) }
        var resource = [String:CJ]()
        resource["directoryID"] = settings["directoryID"]
        if adapter == "mcp" {
            guard let pin = settings["mcpPins"]?[name], pin["schema"] == execution["schemaDigest"],
                  pin["program"] == execution["program"] else { throw ComponentAdapterError.denied }
            resource["schemaDigest"] = pin["schema"]
            resource["program"] = pin["program"]
            resource["programDigest"] = pin["digest"]
        }
        let legacy = try PackageContract.precedes(record.manifest.minAidesVersion ?? "0.5.0","0.8.0")
        let resources = AppleSourceGrant.ordinaryResources(settings)
        let selector = args["resource"]?.stringValue ?? (resources.count == 1 ? resources.first : nil)
        if let selector {
            guard resources.contains(selector) else { throw ComponentAdapterError.denied }
        } else if op["resources"]?.list.isEmpty == false { throw ComponentAdapterError.denied }
        let resolved = try BoundService.resolve(execution,selector:selector,config:client.config,legacy:legacy)
        resource.merge(resolved.objectValue ?? [:]) { current,_ in current }
        if case .rule = source { client.conditional = delivery.conditional }
        client.resource = .object(resource)
        client.publicResources = .array(resources.map(CJ.string))
        client.check = { _ in _ = try resolve(await store.snapshot(),name:name,child:child) }
        client.credential = {
            let current = await store.snapshot()
            _ = try resolve(current,name:name,child:child)
            guard op["connection"] != nil else { return nil }
            guard let host, let key = settings["connection"]?.uuid else { throw ComponentAdapterError.denied }
            return try HostAccountVault(host:host).httpKey(for:key,in:current)
        }
        if adapter == "javascript" {
            guard !child else { throw ComponentAdapterError.denied }
            let code = try ComponentRead.entry(record,path:execution.field("script"),registry:gateway.registry)
            client.script = String(decoding:code,as:UTF8.self)
            client.read = { operation,input in
                guard execution["reads"]?.strings.contains(operation) == true else { throw ComponentAdapterError.denied }
                let current = await store.snapshot()
                if case .agent(let request) = source, request.handoffDigest != nil {
                    guard let record = current.handoff(forTargetTask: request.taskID),
                          operation == "list" else { throw ComponentAdapterError.denied }
                    let move = try CalendarHandoff(record, binding: binding, request: request, in: current)
                    try move.check(operation: operation, input: input)
                }
                let patChecks = inspection && operation == "checks" &&
                    settings["connection"]?.uuid.flatMap { current.components.connections[$0] }?["generation"] == nil
                if inspection {
                    // Validate child inputs even when the user omitted this read. An
                    // unauthorized branch cannot probe or change the reviewed target.
                    guard let descriptor = record.definition(binding)?["operations"]?.list.first(where: {
                        $0["id"] == .string(operation)
                    }), let schema = descriptor["input"], let mapping = descriptor["execution"],
                          BoundService(mapping,legacy:false).permits(input,from:args)
                    else { throw ComponentAdapterError.denied }
                    try ComponentSchema.check(input,schema)
                    if !GitHubInspection.available(binding,in:current).contains(operation) {
                        _ = try resolve(current,name:name)
                        throw patChecks ? GitHubReadFailure.patChecks : GitHubReadFailure.denied
                    }
                }
                let next = try resolve(current,name:operation,child:true)
                if next["effects"]?.strings.contains("outbound") == true {
                    guard op["effects"]?.strings.contains("outbound") == true,
                          next["execution"]?["adapter"]?.text == "http",
                          let mapping = next["execution"], BoundService(mapping,legacy:legacy).permits(input,from:args) else { throw ComponentAdapterError.denied }
                }
                do {
                    return try await execute(name:operation,args:input,child:true)
                } catch GitHubReadFailure.denied where patChecks {
                    throw GitHubReadFailure.patChecks
                } catch ComponentAdapterError.failed where inspection {
                    throw GitHubReadFailure.failed
                }
            }
        }
        client.storage = { execution, input in
            let effects = Set(op["effects"]?.strings ?? [])
            if execution["action"]?.text == "documents" {
                let current = await store.snapshot()
                _ = try resolve(current,name:name,child:child)
                if case .agent(let request) = source { try current.checkComponentSteering(request, operation: op) }
                let slot = execution["slot"]?.stringValue
                if case .rule = source { throw ComponentAdapterError.denied }
                if child || source.name == "agent" {
                    guard let slot, let granted = settings["slots"]?[slot]?["permissions"]?.strings,
                          granted.contains("reference"), input["metadata"] == nil,
                          input["query"]?.stringValue != nil || (input["location"]?.stringValue != nil &&
                            input["document"]?.uuid != nil && input["version"]?.intValue != nil) else { throw ComponentAdapterError.denied }
                    if case .agent(let request) = source, request.basis?.target.provider.isLocal != true,
                       !granted.contains("outbound") { throw ComponentAdapterError.denied }
                    if child, input["document"] != nil {
                        guard self.input["document"] == input["document"], self.input["version"] == input["version"],
                              self.input["location"] == input["location"] else { throw ComponentAdapterError.denied }
                    }
                }
                let preview = input["document"] != nil || input["version"] != nil
                let detailed = input["metadata"]?.boolValue == true
                if (preview || detailed) && !child && source.name != "agent" {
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
                // Only a declared Agent search needs a replayable collection stamp.
                // Preserve the response shape of Views, script dependencies and old packages.
                let stamped = !child && source.name == "agent" && input["query"] != nil
                    && output["properties"]?["revision"]?["type"] == .string("integer")
                // A storage grant may cover outbound native text, never OCR.
                // A script dependency has no directly verified presentation target.
                let local: Bool
                switch source {
                case .agent(let request): local = request.basis?.target.provider.isLocal == true
                case .page: local = true
                default: local = false
                }
                return try await gateway.documentRows(binding:binding, device:device, query:input["query"]?.stringValue,
                    document:input["document"]?.uuid, version:input["version"]?.intValue, detailed:detailed, slot:slot,
                    location:input["location"]?.stringValue, bounded:child || source.name == "agent",
                    includeRevision:stamped, allowRecognition:local && !child, store:store)
            }
            guard let owner = UUID(uuidString:binding.component) else { throw ComponentAdapterError.denied }
            if effects.isSubset(of:["read"]) {
                let current = await store.snapshot()
                _ = try resolve(current,name:name,child:child)
                if case .agent(let request) = source { try current.checkComponentSteering(request, operation: op) }
                if KnowledgeFavorites.handles(op, binding: binding, state: current),
                   try !KnowledgeFavorites.canRetain(op, binding: binding, state: current) {
                    return .object(["items": .array([]), "revision": .int(0), "total": .int(0), "partial": .bool(false)])
                }
                let access = try current.storageAccess(binding,execution:execution)
                let cloud: Bool
                if case .agent(let request) = source { cloud = request.basis?.target.provider.isLocal != true }
                else { cloud = false }
                return try access.dataset.query(execution,input:input,projection:access.projection,cloudAgent:cloud)
            }
            return try await store.update { current in
                _ = try resolve(current,name:name,child:child)
                if case .agent(let request) = source { try current.checkComponentSteering(request, operation: op) }
                var set = try current.grantedDataset(binding,execution:execution)
                guard current.components.receipts[id]?["status"]?.text == "dispatching" else { throw ComponentAdapterError.denied }
                if record.manifest.id == "travel", binding.entry == "itinerary",
                   set.definition["id"] == .string("itinerary") {
                    try EcoN15.validate(input, execution: execution, dataset: set, binding: binding.id, in: current)
                }
                let favorite = KnowledgeFavorites.handles(op, binding: binding, state: current)
                if favorite, name == "save" {
                    let key = try current.knowledgeOffer(for: payload, device: device, binding: binding)
                    current.context.knowledgeFavorites[key] = nil
                    set.favoriteBinding = binding.id
                    set.ordinaryRecordScope = nil
                }
                let display = try (favorite || LocalDatasetUse.applies(binding, in: current))
                    ? ServiceDisplayUse(op, binding: binding, input: input, in: current) : nil
                let result = try set.perform(execution,input:input,effects:effects,installation:owner)
                try ComponentSchema.check(result,output,strict:false)
                if payload["chatGesture"] != nil {
                    try ChatCardEdit.verify(set, execution: execution, input: input, result: result)
                }
                var confirmation = try receipt("ok",result:result)
                if case .agent(let request) = source {
                    try set.verifyAgentChange(execution, input: input, result: result)
                    // Atomically retire this task's superseded private excerpts.
                    // Recovery must never reuse the old same-key page.
                    if request.basis?.defaultTools == true,
                       let before = payload["revisions"]?[set.id.uuidString]?.intValue, before < set.revision {
                        for (key, row) in current.components.receipts where
                            row["source"] == .string("agent") && row["task"]?.uuid == request.taskID &&
                            row["status"] == .string("excerpt") && row["previewDataset"]?.uuid == set.id &&
                            row["previewRevision"]?.intValue == before {
                            current.components.receipts[key] = nil
                        }
                    }
                    if let entry = try RecordEvidence.shared.read(request,state:current,local:request.basis?.target.provider.isLocal == true),
                       try entry.replaced(by:execution,input:input,binding:binding,updated:set,before:current),
                       var proof = confirmation.objectValue {
                        proof["retiredRecord"] = .id(entry.token)
                        confirmation = .object(proof)
                    }
                }
                current.components.datasets[set.id] = set
                current.recordOutcome(confirmation, id:id)
                if case .agent(let request) = source, request.handoffDigest != nil {
                    guard let record = current.handoff(forTargetTask: request.taskID),
                          record.proposal.action.calendar, record.receipt == id,
                          record.proposal.source.id == set.id, result["changed"] == .int(1),
                          result["revision"] == .int(record.proposal.source.version + 1) else {
                        throw ComponentAdapterError.conflict
                    }
                    try current.completeAreaHandoff(request, receipt: id)
                }
                current.keepPageResult(result,id:id,serviceView:display)
                current.contextRevision = (current.contextRevision ?? 0)+1
                current.revise()
                return result
            }
        }
        func validatePageOutput(_ result: CJ) throws {
            // Display validation must not turn an already committed mutation
            // into a retryable failure. The client rechecks every payload.
            guard !child, case .page(let page) = source, let definition = record.definition(page),
                  let effects = op["effects"]?.strings, Set(effects).isSubset(of: ["read","outbound"]) else { return }
            try PlotPresentation.validateOutput(result, page:definition, operation:name,
                                                read:payload["readOnly"] == .bool(true))
        }
        if execution["refresh"] == .bool(true), !child, case .page = source,
           let cached = state.networkCache(for:binding,operation:name,input:args,device:device) {
            try ComponentSchema.check(cached,output,strict:false)
            try validatePageOutput(cached)
            let latest = await store.snapshot()
            _ = try resolve(latest,name:name)
            guard latest.networkCache(for:binding,operation:name,input:args,device:device) == cached else {
                throw ComponentAdapterError.denied
            }
            return cached
        }
        // A cache miss is not permission to invoke the external provider.
        // Apply the same rule to script dependencies before reaching a client.
        if source.name == "widget", payload["readOnly"] == .bool(true),
           adapter != "storage" && adapter != "javascript" { throw ComponentAdapterError.unavailable }
        let result:CJ
        if let github = try await performGitHub(op,args:args,state:state,child:child) {
            result = github
        } else {
            result = try await client.execute(operation:op,input:args)
        }
        do { try ComponentSchema.check(result,output,strict:false) }
        catch where child && inspection { throw GitHubReadFailure.failed }
        try validatePageOutput(result)
        if adapter == "http", let check = op["verification"] {
            try ComponentDelivery.verify(check, output: result, input: args)
        }
        return result
    }

    func receipt(_ status:String, result:CJ? = nil, grant:String? = nil, fileJournal:CJ? = nil) throws -> CJ {
        var row:[String:CJ] = ["status":.string(status),"device":.id(device),"binding":.id(binding.id),
            "version":.int(binding.version),"digest":.string(try TaskBasis.fingerprint(payload)),
            "generation":binding.generation.map(CJ.id) ?? .null, "source":.string(source.name),
            "operation":payload["operation"] ?? .null, "timestamp":.int(Int(Date().timeIntervalSince1970))]
        if case .page(let page) = source {
            row["chatGesture"] = payload["chatGesture"]
            row["project"] = payload["project"]
            row["page"] = .id(page.id)
            row["pageVersion"] = .int(page.version)
            row["pageGeneration"] = page.generation.map(CJ.id) ?? .null
            row["area"] = .id(page.area)
        }
        if case .agent(let request) = source {
            row["task"] = .id(request.taskID)
            row["actionKey"] = payload["actionKey"]
            row["revisions"] = payload["revisions"]
            row["requestDigest"] = payload["requestDigest"]
            // A resumed attempt executes the original approved proposal.
            // Keep its provenance when replacing the waiting row atomically.
            if let attempt = payload["proposalAttempt"] {
                row["attempt"] = attempt
                row["proposalWorkspace"] = payload["proposalWorkspace"]
                row["proposalSequence"] = payload["proposalSequence"]
            }
            if let result, status == "ok" {
                // Private bounded recovery evidence. Never present in task events.
                let bytes = try JSONEncoder.sortedComponent(result)
                row["evidence"] = bytes.count <= 8192 ? result : .object(["truncated":.bool(true)])
            }
        }
        if let result, ![DriveUse.view,DriveUse.agent,"gmailagent","gmail","nextcloud"].contains(binding.entry) {
            row["resultDigest"] = .string(try TaskBasis.fingerprint(result))
        }
        row["hostGrant"] = grant.map(CJ.string)
        row["fileJournal"] = fileJournal
        if status == "waiting" { row["payload"] = payload }
        if binding.entry == "mastodon" {
            GroupS09.stamp(&row, entry: binding.entry, input: input, result: result)
        }
        return .object(row)
    }

    static func needsApproval(_ op:CJ, payload:CJ) -> Bool {
        let effects = Set(op["effects"]?.strings ?? [])
        if let execution = op["execution"], LogHost.extract(execution) ||
            (DataPurposePolicy.managed(execution) && payload["requestDigest"] != nil) { return true }
        return !effects.isSubset(of:["read","outbound"]) || op["execution"]?["adapter"]?.text == "mcp" ||
            (effects.contains("outbound") && payload["readOnly"] != .bool(true))
    }

    func dispatch(approval:Bool? = nil) async throws -> CJ {
        guard let connection = settings["connection"]?.uuid else { return try await dispatchCurrent(approval) }
        return try await AccountConnectionWork.shared.run(in: store, connection: connection) {
            try await dispatchCurrent(approval)
        }
    }

    private func dispatchCurrent(_ approval: Bool?) async throws -> CJ {
        let name = try payload.field("operation")
        let initial = await store.snapshot()
        let op = try resolve(initial,name:name)
        if case .agent(let request) = source { try initial.checkComponentSteering(request, operation: op) }
        if payload["chatGesture"] != nil {
            guard case .page(let page) = source, page.kind == .view,
                  let record = initial.installed?[binding.component],
                  let view = record.manifest.views?.first(where: { $0.id == page.entry }),
                  let connector = record.manifest.connectors?.first(where: { $0.id == binding.entry })
            else { throw ComponentAdapterError.denied }
            for path in ["component.json", view.entry, connector.entry] {
                _ = try ComponentRead.entry(record, path: path, registry: gateway.registry)
            }
        }
        let grant = try op["execution"]?["adapter"] == .string("host") ? hostGrant(op,in:initial) : nil
        let effects = Set(op["effects"]?.strings ?? [])
        let favorite = KnowledgeFavorites.handles(op, binding: binding, state: initial)
        let privateDataset = favorite || LocalDatasetUse.applies(binding, in: initial)
        let sensitive = Self.needsApproval(op,payload:payload) || (privateDataset && source.name == "agent")
        let apple = AppleHost.matches(op["execution"])
        // A local draft can carry a selected address. It belongs in private
        // draft storage only after approval, never in the receipt journal.
        let draftView = source.name == "view" && name == "localdraft" &&
            op["execution"]?["capability"] == .string("service") && ContentUse.mail(op["execution"] ?? .null)
        // Gmail View approvals include full addresses, quoted messages and
        // attachment names. Keep even remote drafts and sends off disk.
        let gmailView = source.name == "view" && binding.entry == "gmail"
        let serviceView: ServiceDisplayUse?
        if source.name == "view", privateDataset || op["execution"].map(DataPurposePolicy.managed) == true {
            if approval != nil {
                guard let prior = initial.context.appleReviews[id]?.serviceView,
                      prior.bindingID == binding.id, prior.operation == op, prior.valid(in: initial) else {
                    throw ComponentAdapterError.denied
                }
                serviceView = prior
            } else {
                serviceView = try ServiceDisplayUse(op, binding: binding, input: input, in: initial)
            }
        } else { serviceView = nil }
        let privateView = serviceView != nil || gmailView || draftView ||
            (source.name == "view" && binding.entry == DriveUse.view) ||
            (source.name == "view" && binding.entry == "nextcloud" &&
             op["execution"]?["adapter"] == .string("host") && op["execution"]?["capability"] == .string("file"))
        if !sensitive && approval != nil { throw Abort(.conflict) }
        if sensitive {
            let fileDetails = approval == nil && initial.components.receipts[id] == nil
                ? try await fileReview(op, state:initial, grant:grant) : nil
            let comment = approval == nil && initial.components.receipts[id] == nil
                ? try await reviewGitHubComment(op,state:initial) : nil
            let decision: CJ? = try await store.update { state in
                guard try resolve(state,name:name) == op else { throw Abort(.conflict) }
                if case .agent(let request) = source { try state.checkComponentSteering(request, operation: op) }
                if let grant, try hostGrant(op,in:state) != grant { throw Abort(.conflict) }
                let previous = state.components.receipts[id]
                // Local storage has no HostRequest. Pin its live source
                // fingerprint in the same private page approval journal.
                let reviewPin = try serviceView.map { try TaskBasis.fingerprint($0.grant.sources.sorted()) }
                let stamp = try receipt("waiting", grant: grant ?? reviewPin)
                if let previous {
                    guard previous["digest"] == stamp["digest"], previous["device"]?.uuid == device,
                          previous["generation"] == stamp["generation"], previous["hostGrant"] == stamp["hostGrant"] else { throw Abort(.conflict) }
                    guard previous["status"]?.text == "waiting" else {
                        guard approval == nil else { throw Abort(.conflict) }
                        if apple, let reason = previous["appleFailure"] { return .object(["status":previous["status"] ?? .null,"appleFailure":reason]) }
                        return .object(["status":previous["status"] == .string("dispatching") ? .string("unknown") : previous["status"] ?? .null])
                    }
                    guard let approval, let time = previous["timestamp"]?.intValue, Date().timeIntervalSince1970 < Double(time)+300 else { throw Abort(.conflict) }
                    if apple || privateView {
                        guard state.appleReview(previous,id:id)["payload"] == payload else { throw Abort(.conflict) }
                    }
                    if case .agent = source {
                        guard approval == true, previous["approved"] == .bool(true), previous["source"] == .string("agent") else {
                            throw Abort(.conflict)
                        }
                    }
                    if case .page = source {
                        guard let reviewer else { throw Abort(.conflict) }
                        let review = try state.reviewPage(id,payload:payload,device:reviewer)
                        guard (reviewer == device && reviewDigest == nil && payload["chatGesture"] == nil) || reviewDigest == review["reviewDigest"],
                              var fields = previous.objectValue else { throw Abort(.conflict) }
                        fields["approver"] = .id(reviewer)
                        fields["decisionTime"] = .int(Int(Date().timeIntervalSince1970 * 1000))
                        state.components.receipts[id] = .object(fields)
                    }
                    if approval, let key = previous["githubComment"]?.stringValue {
                        try GitHubCommentReview.requireUnresolvedFree(key,receipts:state.components.receipts,excluding:id)
                    }
                    if apple || privateView { state.context.appleReviews[id] = nil }
                    if let pin = previous["modelTask"] {
                        guard state.modelApproval(id,device:device) == payload else { throw Abort(.conflict) }
                        state.context.modelApprovals[id] = nil
                        var next = state.components.receipts[id]?.objectValue ?? [:]
                        next["status"] = .string(approval ? "dispatching" : "denied")
                        next["modelTask"] = pin
                        state.components.receipts[id] = .object(next)
                    } else {
                        state.recordOutcome(try receipt(approval ? "dispatching" : "denied",grant:grant), id:id)
                    }
                    if case .page = source { state.revise() }
                    return approval ? nil : .object(["status":.string("denied")])
                }
                guard approval == nil else { throw Abort(.conflict) }
                if favorite, name == "save" {
                    _ = try state.knowledgeOffer(for: payload, device: device, binding: binding)
                }
                let bytes = try JSONEncoder().encode(input)
                guard bytes.count <= 524288 else { throw ComponentAdapterError.limit }
                let service = apple ? try AppleHost(self,op:op,grant:grant ?? "",state:state) : nil
                let fields: String
                if payload["contactHandoff"] != nil {
                    fields = try state.contactReview(payload, device: device)
                } else if let fileDetails {
                    let limit = service.map { AppleReview.argumentLimit($0.route) } ?? 32768
                    guard fileDetails.utf8.count <= limit else { throw ComponentAdapterError.limit }
                    fields = fileDetails
                } else if bytes.count > 8192, op["execution"]?["adapter"] == .string("storage"),
                   let batch = input["records"]?.arrayValue {
                    fields = "\(batch.count) records · SHA-256 " + (try TaskBasis.fingerprint(input))
                } else {
                    guard bytes.count <= 8192 else { throw ComponentAdapterError.limit }
                    fields = String(decoding:bytes,as:UTF8.self)
                }
                var target = op["execution"]?["url"]?.text ?? op["execution"]?["program"]?.text ?? op["execution"]?["collection"]?.text ?? name
                if let service {
                    target = try service.destination(in:state)
                } else if grant != nil, let execution = op["execution"], let package = state.installed?[binding.component] {
                    let account = settings["connection"]?.uuid.flatMap { state.components.connections[$0] }
                    let machine = state.devices?.profiles.first { $0.id == state.devices?.host }?.alias ?? ProcessInfo.processInfo.hostName
                    let details = [machine, package.manifest.name + " " + package.manifest.version,
                        execution["capability"]?.stringValue, execution["action"]?.stringValue,
                        execution["profile"]?["id"]?.stringValue, account?["origin"]?.stringValue,
                        state.components.directories[binding.id]].compactMap { $0 }
                    target = details.joined(separator:" · ")
                }
                if let tool = op["execution"]?["tool"]?.stringValue {
                    target += " · " + tool
                    if let pin = settings["mcpPins"]?[name]?["digest"]?.stringValue { target += " · SHA-256 " + pin }
                }
                if op["execution"]?["program"] != nil {
                    let arguments = op["execution"]?["arguments"]?.strings ?? []
                    if !arguments.isEmpty { target += " " + arguments.joined(separator:" ") }
                    if let folder = state.components.directories[binding.id] { target += "\n" + folder }
                }
                if let execution = op["execution"], execution["adapter"] == .string("storage") {
                    let set = try state.grantedDataset(binding,execution:execution)
                    target += "\n" + set.name + " · " + set.id.uuidString
                }
                let account = op["execution"]?["capability"] == .string("apple") ? "" :
                    comment?.actor ??
                    (settings["connection"]?.uuid.flatMap(state.connectionLabel) ?? "")
                let resources = service.map { [$0.source.label] } ?? AppleSourceGrant.ordinaryResources(settings)
                if op["execution"]?["adapter"] == .string("cli"), case .page = source {
                    target = ProcessInfo.processInfo.hostName + "\n" + target
                }
                if !apple, case .agent(let request) = source {
                    target = try agentDestination(op, state: state, request: request, fallback: target)
                }
                if let comment {
                    try GitHubCommentReview.requireUnresolvedFree(comment.key,receipts:state.components.receipts,excluding:id)
                    target = source.name == "agent" ? target + "\n" + comment.target : comment.target
                }
                let summary = [name, effects.sorted().joined(separator: ", "), target, account,
                               resources.joined(separator: ", "), fields]
                let display = CJ.string(summary.joined(separator: "\n"))
                // Preserve the exact original summary for existing clients. Never
                // split the text back into fields: paths and names can span lines.
                var reviewFields: [String:CJ] = ["operation": .string(name), "target": .string(target),
                    "effects": .array(effects.sorted().map(CJ.string)), "account": .string(account),
                    "resources": .array(resources.map(CJ.string)), "arguments": .string(fields)]
                reviewFields["appleNotice"] = service?.appleNotice.map(CJ.string)
                let review = CJ.object(reviewFields)
                var pending = stamp.objectValue ?? [:]
                pending["githubComment"] = comment.map { .string($0.key) }
                pending["githubStamp"] = comment.map { .string($0.stamp) }
                if case .page(let page) = source {
                    pending["pageGrant"] = .string(try state.pageGrant(page,binding))
                }
                pending["executionDevice"] = (service?.source.device ?? state.devices?.host).map(CJ.id)
                pending["summary"] = display
                pending["review"] = review
                if ModelHost.supports(op) {
                    guard let grant, let fileDetails else { throw ComponentAdapterError.denied }
                    try state.retainModelReview(&pending,id:id,binding:binding,device:device,grant:grant,details:fileDetails)
                }
                if case .agent(let request) = source {
                    guard let run = state.runs.first(where: { $0.id == request.taskID }),
                          let attempt = request.attemptID, request.projectWork == nil else { throw Abort(.conflict) }
                    let owner = AttemptToken(workspaceID: request.scope.workspaceID, taskID: request.taskID, attemptID: attempt)
                    let claim = ClaimedReply(owner: owner, run: run, reviewModelID: request.reviewModelID)
                    if let execution = op["execution"], privateDataset || ContentUse.privateTurn(execution) {
                        let use = try (privateDataset || DataPurposePolicy.managed(execution))
                            ? ServiceModelUse(receipt: id, operation: op, input: input, request: request,
                                              binding: binding, state: state) : nil
                        try state.retainMailReview(&pending, id: id, binding: binding, request: request,
                                                   log: LogHost.extract(execution), serviceUse: use)
                    }
                    pending["attempt"] = .id(attempt)
                    pending["operationID"] = .id(id)
                    let runIndex = try claim.index(in:state)
                    state.runs[runIndex].hadComponentReview = true
                    try state.stopReply(claim, status: .waiting, reason: "componentApproval")
                    if request.handoffDigest != nil {
                        try state.updateHandoff(for: request.taskID, status: .awaitingApproval, receipt: id)
                    }
                }
                var response: [String:CJ] = ["status":.string("waiting"),"approval":.id(id),"summary":display,"review":review,"pickup":.bool(true)]
                if let service {
                    pending["apple"] = .bool(true)
                    pending["project"] = service.project.map(CJ.id)
                    try state.retainAppleReview(&pending,id:id)
                    response["executionDevice"] = .id(service.source.device)
                    response["originDevice"] = .id(device)
                }
                if privateView {
                    let marker = serviceView != nil ? "serviceView" :
                        (gmailView ? "gmailView" : (draftView ? "draftView" : "driveView"))
                    pending[marker] = .bool(true)
                    try state.retainAppleReview(&pending, id: id, serviceView: serviceView)
                }
                state.components.receipts[id] = .object(pending)
                if case .page = source {
                    // Page decisions do not transition a Run. Publish the
                    // review in the same commit as its private receipt.
                    state.context.homePageReviews?.insert(id)
                    state.revise()
                }
                return .object(response)
            }
            if let decision {
                if decision["status"] == .string("waiting") {
                    if apple || privateView { AppleReview.scheduleExpiry(id,store:store) }
                    if case .agent(let request) = source, let execution = op["execution"], privateDataset || ContentUse.privateTurn(execution) {
                        MailTurn.scheduleExpiry(request.taskID,store:store)
                    }
                }
                if ModelHost.supports(op), decision["status"] == .string("waiting") {
                    ModelTaskApproval.scheduleExpiry(id,store:store)
                }
                return decision
            }
        }
        do {
            let raw: CJ
            if let grant { raw = try await executeHost(op,state:initial,grant:grant) }
            else { raw = try await execute(name:name,args:input) }
            if let preview = ServiceBitmapPreview(op) {
                guard serviceView != nil, preview.accepts(raw) else { throw ComponentAdapterError.denied }
            }
            let data: CJ
            if privateDataset, case .agent = source {
                data = try AgentProjection.localResult(raw)
                guard try JSONEncoder.sortedComponent(data).count <= 8192 else { throw ComponentAdapterError.limit }
            } else { data = raw }
            // Keep Apple Maps content out of *all* model evidence, including
            // recovery and local inference. Only the initiating native card
            // can ask for this short-lived projection.
            let map = apple && source.name == "agent" &&
                op["execution"]?["profile"]?["id"] == .string(MapControl.profile)
            // CLI bytes are for the authorized native display only. Even local
            // inference and recovery receive just the verified process status.
            let answer: CJ
            if case .agent = source, op["execution"]?["adapter"] == .string("cli") {
                guard data["exitCode"]?.intValue == 0 else { throw ComponentAdapterError.failed }
                answer = .object(["exitCode": .int(0)])
            } else { answer = map ? AppleReview.mapReceipt : data }
            if sensitive {
                try await store.update { state in
                    // A completed effect is final even if authority changed during delivery.
                    if state.components.receipts[id]?["status"] == .string("dispatching") {
                        var confirmation = try receipt("ok",result:answer,grant:grant,fileJournal:state.components.receipts[id]?["fileJournal"])
                        if case .agent(let request) = source, let execution = op["execution"], privateDataset || ContentUse.privateTurn(execution) {
                            var fields = confirmation.objectValue ?? [:]
                            fields["evidence"] = nil
                            if privateDataset || DataPurposePolicy.managed(execution) { fields["resultDigest"] = nil }
                            fields["mail"] = .bool(true)
                            confirmation = .object(fields)
                            if state.context.mail[request.taskID]?.active(request.taskID,in:state) == true {
                                state.context.mail[request.taskID]?.driveUse?.accept(name,input:input,result:data)
                                state.context.mail[request.taskID]?.pending[id] = nil
                                state.context.mail[request.taskID]?.evidence[id] = data
                            }
                        }
                        if apple {
                            guard try resolve(state,name:name) == op, try hostGrant(op,in:state) == grant
                            else { throw ComponentAdapterError.denied }
                        }
                        state.recordOutcome(ModelHost.completion(confirmation,prior:state.components.receipts[id]), id:id)
                        if apple, case .agent = source, var fields = state.components.receipts[id]?.objectValue {
                            try state.retainAppleReview(&fields,id:id,map:map ? data : nil)
                            state.components.receipts[id] = .object(fields)
                        }
                        try state.offerContactEmail(data, id: id, payload: payload, display: serviceView)
                        state.keepPageResult(data, id: id, serviceView: serviceView)
                    }
                }
            }
            let latest = await store.snapshot()
            if latest.context.bloggerTiles[id] != nil { BloggerTile.scheduleExpiry(id, in: store) }
            if latest.context.pageResults[id] != nil { PageDecisionResult.scheduleExpiry(id,in:store) }
            if apple, latest.context.appleReviews[id] != nil { AppleReview.scheduleExpiry(id,store:store) }
            // A successful local handoff has already closed the target run
            // atomically with the write. Its old event reference is now stale.
            // Return only confirmation to the owning worker, never row data.
            if case .agent(let request) = source, request.handoffDigest != nil,
               op["execution"]?["adapter"] == .string("storage"), sensitive {
                guard let record = latest.handoff(forTargetTask: request.taskID), record.receipt == id,
                      record.status == .completed, latest.components.receipts[id]?["status"] == .string("ok"),
                      latest.components.receipts[id]?["digest"]?.text == (try TaskBasis.fingerprint(payload))
                else { throw ComponentAdapterError.denied }
                return .object(["status": .string("ok"), "data": .object([:])])
            }
            _ = try resolve(latest,name:name)
            if let serviceView, !serviceView.valid(in: latest) { throw ComponentAdapterError.denied }
            if (ModelHost.supports(op) || (apple && sensitive)), latest.components.receipts[id]?["status"] != .string("ok") {
                throw ComponentAdapterError.denied
            }
            if let grant, try hostGrant(op,in:latest) != grant { throw ComponentAdapterError.denied }
            if source.name == "widget", op["execution"]?["profile"]?["id"] == .string("blogger") {
                let tile = try latest.bloggerTile(device: device, binding: binding.id,
                                                  resource: input["resource"]?.text ?? "", operation: op)
                guard tile.counts.data == answer else { throw ComponentAdapterError.denied }
                return .object(["status": .string("ok"), "data": answer,
                                "displayUntil": .int(Int(tile.expires.timeIntervalSince1970))])
            }
            if let offer = latest.context.contactOffers[id], offer.delivered, offer.target == nil,
               offer.origin == device, name == "emails" {
                return .object(["status": .string("ok"), "data": answer, "cardHandoff": .bool(true)])
            }
            return .object(["status":.string("ok"),"data":answer])
        } catch {
            if sensitive {
                try await store.update { state in
                    if state.components.receipts[id]?["status"]?.text == "dispatching" {
                        // A transaction that failed before commit did not mutate
                        // the local dataset. External delivery is conservative.
                        let local = op["execution"]?["adapter"] == .string("storage")
                        let journal = state.components.receipts[id]?["fileJournal"]
                        let conflict = (error as? ComponentAdapterError) == .conflict && journal == nil
                        let reason = apple ? error as? AppleFailure : nil
                        var terminal = try receipt(reason?.receiptStatus ?? (local || conflict ? "failed" : "unknown"),grant:grant,fileJournal:journal)
                        if local, error is SteeringChanged, var fields = terminal.objectValue {
                            fields["steeredBeforeLaunch"] = .bool(true)
                            terminal = .object(fields)
                        }
                        if let reason, var fields = terminal.objectValue {
                            fields["appleFailure"] = .string(reason.rawValue)
                            terminal = .object(fields)
                        }
                        state.recordOutcome(ModelHost.completion(terminal,prior:state.components.receipts[id]), id:id)
                    }
                }
            }
            if apple, case .page = source, let reason = error as? AppleFailure {
                if sensitive, await store.snapshot().components.receipts[id]?["appleFailure"] != .string(reason.rawValue) {
                    return AppleFailure.unknown.response
                }
                return reason.response
            }
            throw error
        }
    }
}

extension AidesService {
    func invokeAutomation(_ payload:CJ, device:UUID, rule:UUID, delivery:ComponentDelivery = .init()) async throws -> CJ {
        let state = await store.snapshot()
        let binding = try state.activeBinding(payload.identifier("binding"))
        return try await invoke(payload,from:.rule(rule),binding:binding,device:device,in:state,delivery:delivery)
    }

    fileprivate func invoke(_ payload:CJ, from source:InvocationSource,binding:ComponentBinding, device:UUID,in state:ServerState,approval:Bool? = nil,reviewer:UUID? = nil,reviewDigest:CJ? = nil,delivery:ComponentDelivery = .init()) async throws -> CJ {
        guard let settings = state.components.settings[binding.id] else { throw ComponentAdapterError.denied }
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:host.directory))
        let invocation = try ComponentInvocation(device:device,source:source,binding:binding,payload:payload,settings:settings,
            id:payload.identifier("requestID"),store:store,gateway:gateway,host:host,areaEpoch:state.componentEpoch(binding),delivery:delivery,
            modelGateway:ModelGateway(host:host,store:store,chatGPT:chatGPT,localModels:localModels,client:.init()),
            reviewer:reviewer,reviewDigest:reviewDigest)
        guard case .page(let page) = source, page.kind == .widget, payload["action"] == .string("invoke"),
              payload["readOnly"] == .bool(true), approval == nil else {
            return try await invocation.dispatch(approval:approval)
        }
        let name = try payload.field("operation")
        func authorizedKey(_ snapshot:ServerState) throws -> String {
            let operation = try invocation.resolve(snapshot,name:name)
            if ComponentCellMetric.supports(operation) {
                try WorkbookMetric.checkCurrent(page, in: snapshot)
            }
            // A refresh may read a legacy device-only snapshot, even if it
            // arrived after joining the flight. Never share that flight across
            // readers. Each can still hit the same authorized workspace cache.
            let refresh = operation["execution"]?["refresh"] == .bool(true)
            let scoped = refresh || operation["execution"]?["adapter"] == .string("host")
            let origin = scoped ? CJ.id(device) : .null
            let cached = refresh ? snapshot.networkCache(for: binding, operation: name, input: invocation.input,
                                                         device: device) : nil
            let context = CJ.array([invocation.input,payload["timeZone"] ?? .null,payload["locale"] ?? .null,
                                    origin,cached ?? .null])
            return try WidgetReads.key(page:page,connector:binding,operation:operation,input:context,state:snapshot)
        }
        let key = try authorizedKey(state)
        let response = try await widgetReads.join(key:key) {
            try await WidgetReadTiming.project { try await invocation.dispatch() }
        }
        try Task.checkCancellation()
        let delivered = await store.snapshot()
        guard try authorizedKey(delivered) == key else { throw ComponentAdapterError.denied }
        if name == "queue", response["displayUntil"] != nil {
            let op = try invocation.resolve(delivered, name: name)
            let tile = try delivered.bloggerTile(device: device, binding: binding.id,
                resource: invocation.input["resource"]?.text ?? "", operation: op)
            guard response["data"] == tile.counts.data, response["displayUntil"] == .int(Int(tile.expires.timeIntervalSince1970))
            else { throw ComponentAdapterError.denied }
        }
        return response
    }

    func invokePage(_ p:CJ,device:UUID,delivery:ComponentDelivery = .init()) async throws -> CJ {
        // These identifiers are derived exclusively from verified host state.
        guard p["chatGesture"] == nil, p["selectionGrant"] == nil, p["selectionSource"] == nil || p["action"] == .string("invoke"),
              p["sendingPageID"] == nil, p["pageGrant"] == nil, p["hostGrant"] == nil,
              p["reviewer"] == nil, p["approver"] == nil, p["serviceApprovers"] == nil
        else { throw Abort(.badRequest) }
        let state = await store.snapshot()
        guard p["workspaceID"] == nil || (state.workspaceID != nil && p["workspaceID"]?.uuid == state.workspaceID) else {
            throw Abort(.conflict)
        }
        let page = try state.activeBinding(p.identifier("binding"))
        let binding = try state.pageConnector(page)
        guard let definition = state.installed?[page.component]?.definition(page),
              NativePresentation.accepts(definition, capability: p["presentationVersion"]) else {
            throw StorageError("This page requires a newer Aides client.")
        }
        try state.installed?[page.component]?.requireClient(p)
        if p["action"]?.text == "approve" {
            guard let key = p["approval"]?.uuid else { throw Abort(.badRequest) }
            if p["appleOperation"] != nil {
                return try await stopTranslation(key, payload:p, device:device, page:page, binding:binding, state:state)
            }
            let receipt = try state.pageReceipt(key,payload:p,device:device)
            if p["pickup"] == .bool(true) || p["inspect"] == .bool(true) {
                guard p["allow"] == nil, p["cancel"] == nil, p["reviewDigest"] == nil,
                      (p["pickup"] == nil) != (p["inspect"] == nil) else { throw Abort(.badRequest) }
                if p["pickup"] != nil { return try await pickupPageResult(key,payload:p,device:device) }
                return try state.reviewPage(key,payload:p,device:device)
            }
            guard p["inspect"] == nil, p["pickup"] == nil else { throw Abort(.badRequest) }
            if p["cancel"] != nil || (p["allow"] == .bool(false) && receipt["status"] == .string("dispatching")) {
                return try await store.update { try $0.cancelModelTask(key,payload:p,page:page,device:device) }
            }
            guard receipt["status"] == .string("waiting"), let origin = receipt["device"]?.uuid,
                  let original = receipt["payload"] ?? state.modelApproval(key,device:device),
                  original["binding"]?.uuid == page.id, original["requestID"]?.uuid == key,
                  original["area"] == p["area"], original["version"] == p["version"],
                  let allow = p["allow"]?.boolValue else { throw Abort(.conflict) }
            let result = try await invoke(original,from:.page(page),binding:binding,device:origin,in:state,
                approval:allow,reviewer:device,reviewDigest:p["reviewDigest"],delivery:delivery)
            if origin != device {
                var fields: [String:CJ] = ["status":result["status"] ?? .null]
                fields["appleFailure"] = result["appleFailure"]
                return .object(fields)
            }
            return result
        }
        let sealed = try SelectionSourceGrant.seal(state.sealContact(p, device: device),in:state)
        let result = try await invoke(sealed,from:.page(page),binding:binding,device:device,in:state,delivery:delivery)
        // Bookmark reads cannot mint a generic model reference, even if a
        // replacement package adds reference fields to its native layout.
        if let package = state.installed?[binding.component],
           KnowledgeFavorites.detail(binding.entry, package: package) != nil { return result }
        return try RecordEvidence.shared.issue(result,payload:p,device:device,page:page,connector:binding,state:state)
    }
}

extension ServerState {
    /// Never transfer arguments, answers or response data between receipts.
    mutating func recordOutcome(_ receipt: CJ, id: UUID) {
        var fields = receipt.objectValue ?? [:]
        if let previous = components.receipts[id] {
            if previous["mail"] == .bool(true) { fields["mail"] = .bool(true) }
            for key in ["approver","executionDevice","decisionTime","serviceApprovals","serviceApprovers","pageGrant","apple","driveView","draftView","gmailView","serviceView","project","githubComment","githubStamp","githubMatch"] {
                fields[key] = previous[key]
            }
        }
        if fields["serviceView"] == .bool(true) { fields["resultDigest"] = nil }
        components.receipts[id] = .object(fields)
    }

    /// Migration closes both grants. A previously dispatched operation still
    /// warrants a settings warning on its unchanged pair of disabled rows.
    /// Never use this path to read a result, approve, retry or open a page.
    private func retiredDispatchPage(_ row: CJ, area: UUID, project: UUID?) -> ComponentBinding? {
        guard row["status"] == .string("unknown"), row["payload"] == nil,
              let pageID = row["page"]?.uuid, let sourceID = row["binding"]?.uuid,
              let page = bindings?.first(where: { $0.id == pageID }), !page.enabled,
              page.kind == .view || page.kind == .widget, page.area == area,
              row["source"] == .string(page.kind.rawValue),
              page.generation != nil, page.generation == row["pageGeneration"]?.uuid,
              page.version == row["statusPageVersion"]?.intValue,
              page.projects.isEmpty || project.map(page.projects.contains) == true,
              componentsAllowed(page), bindingInTime(pageID),
              let settings = components.settings[pageID], settings["connector"]?.uuid == sourceID,
              let prior = row["version"]?.intValue, prior > 0, prior < Int.max,
              settings["connectorVersion"]?.intValue == prior,
              let source = bindings?.first(where: { $0.id == sourceID }), !source.enabled,
              source.kind == .connector, source.area == area, source.component == page.component,
              source.projects.isEmpty || project.map(source.projects.contains) == true,
              source.generation != nil, source.generation == row["generation"]?.uuid,
              source.version == prior + 1, componentsAllowed(source), bindingInTime(sourceID)
        else { return nil }
        return page
    }

    /// Settings needs to know which bindings have pending decisions or
    /// uncertain writes. Never enumerate the operations or their identifiers.
    func componentPending(area: UUID, device: UUID, project: UUID? = nil, now: Date = .now) throws -> CJ {
        try requirePairedDevice(device)
        try requireArea(area)
        if let project { _ = try chatArea(area, projectID:project) }
        let scope = project.map(CJ.id)
        struct Warning {
            let version: Int
            var expires: Int?
            var modelRunning: Bool?
        }
        var warnings = [UUID: Warning]()
        for (id, row) in components.receipts {
            guard row["project"] == scope, let origin = row["device"]?.uuid, row["area"]?.uuid == area,
                  let pageID = row["page"]?.uuid, row["operation"] != nil,
                  let time = row["timestamp"]?.intValue, let status = row["status"]?.text,
                  ["waiting", "unknown", "dispatching"].contains(status) else { continue }
            let page: ComponentBinding
            if let active = try? activeBinding(pageID) {
                guard active.projects.isEmpty || project.map(active.projects.contains) == true,
                      active.area == area, active.generation == row["pageGeneration"]?.uuid,
                      active.version == row["pageVersion"]?.intValue ||
                        (status == "unknown" && active.generation != nil &&
                         active.version == row["statusPageVersion"]?.intValue),
                      let binding = try? pageConnector(active), binding.id == row["binding"]?.uuid,
                      binding.generation == row["generation"]?.uuid, binding.version == row["version"]?.intValue
                else { continue }
                page = active
            } else if let retired = retiredDispatchPage(row, area: area, project: project) {
                page = retired
            } else { continue }
            var warning = warnings[pageID] ?? Warning(version: page.version)
            if status == "waiting" {
                let (expires, overflow) = time.addingReportingOverflow(Int(OperationLimits.approvalLifetime))
                guard !overflow, now.timeIntervalSince1970 < Double(expires), (try? requirePairedDevice(origin)) != nil,
                      row["pageGrant"] != nil || origin == device,
                      row["modelTask"] == nil || context.modelApprovals[id]?.active(id,in:self) == true,
                      appleReview(row, id: id)["summary"] != nil || context.modelApprovals[id]?.summary != nil
                else { continue }
                if project != nil || row["chatGesture"] != nil {
                    var lookup: [String:CJ] = ["area":.id(area), "binding":.id(page.id), "version":.int(page.version)]
                    lookup["project"] = scope
                    lookup["workspaceID"] = workspaceID.map(CJ.id)
                    guard (try? reviewPage(id, payload:.object(lookup), device:device)) != nil else { continue }
                }
                warning.expires = max(warning.expires ?? expires, expires)
            } else {
                // A running model must never mask an uncertain write.
                warning.modelRunning = warning.modelRunning != false && status == "dispatching" && row["modelTask"] != nil
            }
            warnings[pageID] = warning
        }
        var items = [CJ]()
        for (id, warning) in warnings.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            var fields: [String:CJ] = ["binding": .id(id), "area": .id(area), "version": .int(warning.version)]
            fields["project"] = scope
            if let expires = warning.expires {
                items.append(.object(fields.merging(["status": .string("waiting"), "expires": .int(expires)]) { _, v in v }))
            }
            if let running = warning.modelRunning {
                items.append(.object(fields.merging(["status": .string("unknown"), "modelRunning": .bool(running)]) { _, v in v }))
            }
        }
        return .object(["items":.array(items)])
    }
}
