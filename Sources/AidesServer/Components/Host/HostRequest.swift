import AidesCore
import Foundation

/// Created by the gateway after resolving a live binding. No user-supplied
/// path, account, target, effect or endpoint is accepted as authority.
struct HostRequest: Sendable {
    let input: CJ
    let operation: CJ
    let execution: CJ
    let settings: CJ
    let action: String
    let capability: String
    let caller: String
    let profile: String?
    let binding: ComponentBinding
    let device: UUID
    let id: UUID
    let target: UUID?
    let directory: URL?
    let host: Host?
    let store: StateStore<ServerState>
    let selector: String?
    let localModel: Bool?
    let conditional: ConditionalRead?
    let check: @Sendable () async throws -> Void
    let credential: @Sendable () async throws -> String?

    // Computed by the gateway. Never decode an authority from input or output.
    var purposeGrant: DataPurposeGrant?
    var gitCapture: GitChatCapture?
    var apple: AppleHost?
    var mailBasis: TaskBasis?
    var modelGateway: ModelGateway?
    // Only trusted View mail routes use this context to resolve a second,
    // explicitly selected read grant in the same approval.
    var mailInvocation: ComponentInvocation?
    var accountLease: UUID?
    // Execution target and vault namespace can differ after desktop revocation.
    var credentialOwner: UUID?
    #if DEBUG
    var testIncomingTransport: ServiceTransport?
    #endif

    fileprivate func perform(_ kind: HostCapability) async throws -> CJ {
        switch kind {
        case .file: try await FileHost.execute(self)
        case .format: try await FormatHost.execute(self)
        case .account: try await AccountHost.execute(self)
        case .content: try await ContentHost.execute(self)
        case .sync: try await SyncHost.execute(self)
        case .service:
            try await ServiceTransport.$projectionOnly.withValue(caller == "widget" || ServiceTransport.projectionOnly) {
                try await ServiceHost.execute(self, transport: profile?.hasPrefix("oauth.") == true || profile == "googledrive"
                    ? OAuthCoordinator.current.transport : .init())
            }
        case .system: try await SystemHost.execute(self)
        case .command: try await CommandHost.execute(self)
        case .model: try await ModelHost.execute(self)
        case .apple: try await AppleHost.execute(self)
        }
    }
}

extension ComponentInvocation {
    /// Bind both the approval and long-running reads to one installation,
    /// provider account, source device and execution host. A same-id edit
    /// (including an automatic package replacement) invalidates this lease.
    func hostGrant(_ op: CJ, in state: ServerState) throws -> String {
        guard let workspace = state.workspaceID, let package = state.installed?[binding.component],
              package.storageKey == binding.component, let generation = package.generation,
              let definition = package.definition(binding), let minimum = package.manifest.minAidesVersion,
              let execution = op["execution"], execution["adapter"] == .string("host"),
              let schema = op["input"], try PackageContract.supports(minimum)
        else { throw ComponentAdapterError.denied }
        try ComponentExecutionContract.validate(op,in:definition,path:"host",minimum:minimum)
        try ComponentSchema.check(input,schema)
        // Local list/read helpers expose host files inside this same View.
        // They must not outlive its reviewed registration either.
        if binding.entry == "googledrive", execution["capability"] == .string("file") {
            guard case .page(let page) = source, page.kind == .view,
                  let key = settings["connection"]?.uuid, let row = state.components.connections[key]
            else { throw ComponentAdapterError.denied }
            let account = try HostAccount.decode(row)
            try account.validateAuthorization(in:state)
            try GoogleDriveService.requireView(account)
        }
        if let connection = op["connection"] {
            guard let key = settings["connection"]?.uuid, let account = state.components.connections[key],
                  connection.stringValue != nil else { throw ComponentAdapterError.denied }
            try state.checkConnection(account,id:key,operation:op,definition:definition)
        }
        let selector = try hostSelector(op)
        var pins = [workspace.uuidString, generation.uuidString, package.manifest.version, package.digest ?? "",
                    state.devices?.host?.uuidString ?? "", device.uuidString, source.name, areaEpoch?.uuidString ?? "",
                    try TaskBasis.fingerprint(op), try TaskBasis.fingerprint(binding), try state.agentGrant(binding,settings)]
        if GoogleOfficeFile(rawValue:binding.entry)?.agent == false {
            guard case .page(let page) = source, page.kind == .view,
                  payload["chatGesture"] == nil, payload["selectionSource"] == nil,
                  payload["selectionGrant"] == nil else { throw ComponentAdapterError.denied }
            if op["id"] == .string("export") {
                guard WorkspaceOffice.isExport(op,binding:binding), payload["readOnly"] == .bool(false),
                      let action = payload["source"]?.stringValue,
                      package.definition(page)?["actions"]?.list.contains(where:{
                          $0["id"] == .string(action) && $0["operation"] == .string("export")
                      }) == true else { throw ComponentAdapterError.denied }
                try WorkspaceOffice.verifyOutput(settings,binding:binding,target:state.devices?.host)
            }
        }
        if let product = GoogleOfficeFile(rawValue:binding.entry), execution["capability"] == .string("file") {
            guard !product.agent, case .page(let page) = source, page.kind == .view,
                  WorkspaceOffice.isOutputList(op), let selector,
                  let export = definition["operations"]?.list.first(where:{ WorkspaceOffice.isExport($0,binding:binding) }),
                  // Preflight the export ceiling without issuing an export
                  // grant to this local directory listing.
                  let grant = try DataPurposePolicy.grant(for:export,binding:binding,state:state,resource:selector),
                  ManualServiceCopy.permitted(grant)
            else { throw ComponentAdapterError.denied }
            try WorkspaceOffice.verifyOutput(settings,binding:binding,target:state.devices?.host)
            pins += grant.sources.sorted()
        }
        if ["dropbox","immich"].contains(binding.entry), execution["capability"] == .string("file") {
            guard case .page(let page) = source, page.kind == .view, !binding.eligible,
                  let selector, settings["resources"] == .array([.string(selector)]),
                  let connection = settings["connection"]?.uuid, let row = state.components.connections[connection],
                  let browse = definition["operations"]?.list.first(where:{ $0["id"] == .string("browse") }),
                  settings["operations"]?.strings.contains("browse") == true,
                  let grant = try purposeGrant(browse,in:state,selector:selector), grant.allowed.contains(.display),
                  let action = execution["action"]?.stringValue, ["list","read"].contains(action)
            else { throw ComponentAdapterError.denied }
            try state.checkConnection(row,id:connection,operation:browse,definition:definition)
            let account = try HostAccount.decode(row)
            guard account.installation.uuidString == binding.component, account.entry == binding.entry
            else { throw ComponentAdapterError.denied }
            if binding.entry == "immich" {
                try EcoE07.localGrant(selector,action:action,account:account)
            } else {
                guard EcoN09.content.isSubset(of:account.scopes),
                      action == "list" || EcoN09.write.isSubset(of:account.scopes)
                else { throw ComponentAdapterError.denied }
                _ = try DropboxRoot(selector,subject:account.subject)
            }
            pins += grant.sources.sorted()
        }
        if let authority = try purposeGrant(op, in: state, selector: selector) {
            // Exclude the rolling retention deadline from the approval digest.
            // Lease expiry is checked separately against the original request.
            pins += authority.sources.sorted() + authority.allowed.map(\.rawValue).sorted()
        }
        if AppleHost.matches(execution) {
            let apple = try AppleHost(self,op:op,grant:"",state:state)
            pins += [try package.appleProvenance(), apple.source.grant.uuidString,
                     apple.project?.uuidString ?? "", String(state.context.resourceHandoffFloor.timeIntervalSince1970)]
        }
        if execution["profile"]?["id"]?.stringValue?.hasPrefix("oauth.") == true {
            guard let identity = state.oauthIdentity(binding.entry),
                  identity.profile.matches(package), identity.profile.matches(operation: op),
                  settings["resources"] == .array([.string(identity.profile.id)]) else {
                throw ComponentAdapterError.denied
            }
            pins += [identity.profile.semanticDigest, String(identity.epoch)]
        }
        if case .page(let page) = source {
            pins.append(try TaskBasis.fingerprint(page))
            pins.append(try TaskBasis.fingerprint(state.components.settings[page.id]))
        }
        if ModelHost.supports(op) {
            pins.append(try ModelHost.grant(op,definition:definition,request:self,state:state))
        }
        return try TaskBasis.fingerprint(pins)
    }

    private func hostSelector(_ op:CJ) throws -> String? {
        if AppleHost.matches(op["execution"]) {
            guard input["resource"] == nil || input["resource"] == .string("apple"),
                  settings["resources"]?.strings.contains("apple") == true else { throw ComponentAdapterError.denied }
            return "apple"
        }
        guard op["resources"]?.list.isEmpty == false else {
            guard input["resource"] == nil else { throw ComponentAdapterError.denied }
            return nil
        }
        let allowed = AppleSourceGrant.ordinaryResources(settings)
        guard let value = input["resource"] == nil && allowed.count == 1 ? allowed.first : input["resource"]?.stringValue,
              allowed.contains(value), !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              value.utf8.count <= 512, !value.contains(where:{ $0.isNewline || $0 == "\0" })
        else { throw ComponentAdapterError.denied }
        return value
    }

    /// Only the IMAP original check may share a send approval. Never dispatch
    /// an arbitrary operation or forward the sender's grant to another account.
    func mailOriginalRequest(in state: ServerState, sending: HostRequest) throws -> HostRequest {
        let op = try resolve(state,name:"compose")
        guard source.name == "view", IMAPService.providers[binding.entry] != nil,
              sending.id == id, sending.device == device, sending.caller == "view",
              op["execution"]?["profile"]?["id"] == .string(binding.entry),
              op["execution"]?["capability"] == .string("service"),
              op["execution"]?["action"] == .string("read"),
              Set(op["effects"]?.strings ?? []) == ["read","outbound"] else { throw ComponentAdapterError.denied }
        return try hostRequest(op,state:state,grant:hostGrant(op,in:state),reviewing:true,additionalCheck:sending.check)
    }

    private func hostRequest(_ op:CJ, state:ServerState, grant:String, reviewing:Bool,
                             additionalCheck:(@Sendable () async throws -> Void)? = nil) throws -> HostRequest {
        guard let execution = op["execution"], let kind = HostCapability(rawValue:execution["capability"]?.text ?? ""),
              let action = execution["action"]?.stringValue, let name = op["id"]?.stringValue,
              let record = state.installed?[binding.component],
              let entry = record.manifest.connectors?.first(where: { $0.id == binding.entry }),
              try AppleInvocation.fitsInputBudget(input,
                  profile:appleTransfer == nil ? nil : execution["profile"]?["id"]?.stringValue, operation:name)
        else { throw ComponentAdapterError.invalid }
        _ = try ComponentRead.entry(record,path:"component.json",registry:gateway.registry)
        _ = try ComponentRead.entry(record,path:entry.entry,registry:gateway.registry)
        let selector = try hostSelector(op)
        let authority = try purposeGrant(op, in: state, selector: selector)
        let check: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            try await additionalCheck?()
            let current = await store.snapshot()
            guard (authority?.expiresAt ?? .distantFuture) > .now,
                  try resolve(current,name:name) == op, try hostGrant(op,in:current) == grant else {
                throw ComponentAdapterError.denied
            }
            if let appleTransfer {
                guard kind == .apple else { throw ComponentAdapterError.denied }
                try appleTransfer.check(current)
            } else if !reviewing && Self.needsApproval(op, payload:payload) {
                let row = current.components.receipts[id]
                guard row?["status"] == .string("dispatching"), row?["hostGrant"] == .string(grant),
                      row?["digest"]?.text == (try TaskBasis.fingerprint(payload)) else { throw ComponentAdapterError.denied }
            }
            try Task.checkCancellation()
        }
        let basis: TaskBasis?
        if case .agent(let request) = source { basis = request.basis } else { basis = nil }
        let apple = kind == .apple ? try AppleHost(self,op:op,grant:grant,state:state) : nil
        let target = SystemSamplingHost.matches(execution)
            ? try SystemSamplingHost.selection(settings, state:state).device : apple?.source.device ?? state.devices?.host
        var request = HostRequest(input:input, operation:op, execution:execution, settings:settings,
            action:action, capability:kind.rawValue, caller:source.name, profile:execution["profile"]?["id"]?.stringValue,
            binding:binding, device:device, id:id, target:target,
            directory:state.components.directories[binding.id].map { URL(fileURLWithPath:$0,isDirectory:true) },
            host:host, store:store, selector:selector, localModel:basis?.target.provider.isLocal, conditional:delivery.conditional,
            check:check, credential:{
                try await check()
                guard op["connection"] != nil else { return nil }
                // Host adapters must request explicit scopes via accountSecret.
                throw ComponentAdapterError.denied
            }, purposeGrant:authority, apple:apple, mailBasis:basis, modelGateway:kind == .model ? modelGateway : nil)
        if source.name == "view", kind == .service,
           MailComposeService.providers[request.profile ?? ""] != nil ||
            (name == "localdraft" && ContentUse.mail(execution) && payload["selectionSource"] != nil) {
            request.mailInvocation = self
        }
        request.gitCapture = delivery.gitCapture
        if op["connection"] != nil { request.credentialOwner = try HostAccount.custodian(in:state) }
        request.accountLease = try settings["connection"]?.uuid.map { try state.connectionEpoch($0) }
        return request
    }

    /// A workspace search may reuse only the authenticated person's existing
    /// automatic metadata list. This is not an action or review endpoint.
    func workspaceList(_ op: CJ, state: ServerState,
                       check: @escaping @Sendable () async throws -> Void) throws -> HostRequest {
        guard case .page(let page) = source, page.kind == .view,
              let profile = WorkspaceListProfile(op), !profile.apple,
              payload["readOnly"] == .bool(true), !Self.needsApproval(op, payload: payload),
              input == profile.input(resource: input["resource"]?.stringValue),
              try resolve(state, name: profile.operation) == op else { throw ComponentAdapterError.denied }
        return try hostRequest(op, state: state, grant: hostGrant(op, in: state),
                               reviewing: false, additionalCheck: check)
    }

    /// A copy plan owns both resource grants and a single business decision.
    /// This narrow interface never constructs a general service or script request.
    func transferHostRequest(_ op:CJ, state:ServerState,
                             check:@escaping @Sendable () async throws -> Void) throws -> HostRequest {
        guard case .page(let page) = source, page.kind == .view, let execution = op["execution"],
              execution["adapter"] == .string("host"), execution["capability"] == .string("service"),
              ["onedrive", "webdav", "googledrive", "dropbox"].contains(execution["profile"]?["id"]?.stringValue),
              try resolve(state,name:op.field("id")) == op else { throw ComponentAdapterError.denied }
        return try hostRequest(op,state:state,grant:hostGrant(op,in:state),reviewing:true,additionalCheck:check)
    }

    func fileReview(_ op: CJ, state: ServerState, grant: String?) async throws -> String? {
        guard let grant else { return nil }
        if AppleHost.matches(op["execution"]) {
            let request = try hostRequest(op,state:state,grant:grant,reviewing:true)
            try await request.check()
            guard let apple = request.apple else { throw ComponentAdapterError.denied }
            return try apple.review()
        }
        if ModelHost.supports(op) {
            return try await ModelHost.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("caldav") {
            return try await GroupX03b.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("mastodon") {
            return try await GroupS09.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("blogger") {
            return try await GroupS08.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("nextcloud") {
            return try await GroupX03a.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("googledrive") {
            return try await GoogleDrive.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("canva") {
            return try await EcoN10.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("paperless") {
            return try await EcoN18.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("wordpress") {
            return try await EcoN11.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           ["zoom", "zoomagent"].contains(op["execution"]?["profile"]?["id"]?.stringValue) {
            return try await EcoN19.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("googlebookslibrary") {
            return try await EcoN20b.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("outlookcalendar") {
            return try await EcoE01b.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           ["googledocs","googlesheets","googleslides"].contains(op["execution"]?["profile"]?["id"]?.stringValue ?? ""),
           op["id"] == .string("export") {
            return try await WorkspaceOffice.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           ["googlecalendar","googlecalendaragent"].contains(op["execution"]?["profile"]?["id"]?.stringValue ?? "") {
            return try await EcoE01a.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("immich") {
            return try await EcoE07.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("toggl") {
            return try await EcoE08.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           ["googledocs","googledocsagent"].contains(op["execution"]?["profile"]?["id"]?.stringValue ?? "") {
            return try await EcoE04.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           ["googlesheets","googlesheetsagent"].contains(op["execution"]?["profile"]?["id"]?.stringValue ?? "") {
            return try await EcoE05.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           ["googleslides","googleslidesagent"].contains(op["execution"]?["profile"]?["id"]?.stringValue ?? "") {
            return try await EcoE06.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("dropbox") {
            return try await EcoN09.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("onedrive") {
            return try await OneDrive.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("webdav") {
            return try await WebDAVService.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("command"),
           op["execution"]?["profile"]?["id"] == .string("git") {
            return try await CommandHost.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           MailAttachmentService.operations.contains(op["id"]?.text ?? ""), ContentUse.mail(op["execution"] ?? .null) {
            return try await MailAttachmentService.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("fastmail") {
            return try await FastmailComposeService.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("outlook") {
            return try await OutlookService.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           op["execution"]?["profile"]?["id"] == .string("gmail") {
            return try await GmailService.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        if op["execution"]?["capability"] == .string("service"),
           let profile = op["execution"]?["profile"]?["id"]?.stringValue, MailComposeService.providers[profile] != nil {
            return try await MailComposeService.review(hostRequest(op,state:state,grant:grant,reviewing:true))
        }
        guard op["execution"]?["capability"] == .string("file") else { return nil }
        #if DEBUG
        if delivery.testHostHandler != nil { return nil }
        #endif
        let request = try hostRequest(op, state: state, grant: grant, reviewing: true)
        if LogHost.extract(request.execution) { return try await LogHost.review(request) }
        let plan = try await FileSavePlan.make(request)
        return plan.steps.map { $0.review(id: id) }.joined(separator: "\n")
    }

    func executeHost(_ op:CJ, state:ServerState, grant:String) async throws -> CJ {
        let request = try hostRequest(op, state: state, grant: grant, reviewing: false)
        guard let kind = HostCapability(rawValue:request.capability), let output = op["output"] else {
            throw ComponentAdapterError.invalid
        }
        try await request.check()
        let result:CJ
        do {
            #if DEBUG
            if let handler = delivery.testHostHandler { result = try await handler(request) }
            else { result = try await request.perform(kind) }
            #else
            result = try await request.perform(kind)
            #endif
        } catch let error as AppleFailure where kind == .apple { throw error }
        catch let error as ComponentAdapterError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw ComponentAdapterError.failed }
        guard try JSONEncoder().encode(result).count <= 1 << 20 else { throw ComponentAdapterError.limit }
        try ComponentSchema.check(result,output)
        try await request.check()
        if request.caller == "agent", DictionaryChat.matches(request.execution) {
            return try await stageDictionaryResult(result, host: request.apple)
        }
        if request.caller == "agent", DriveUse.matches(request.execution) {
            guard request.profile == DriveUse.agent, request.localModel == true else { throw ComponentAdapterError.denied }
            return try DriveUse.project(result,operation:op.field("id"),input:request.input)
        }
        if request.caller == "agent", ContentUse.mail(request.execution) {
            return try ContentUse.projection(result, operation:op.field("id"))
        }
        return result
    }
}
