import AidesCore
import Foundation
import Vapor

/// Paired configuration edits and constrained official replacements are separate.
/// Neither a Run nor a client-supplied principal can mint this grant.
struct ComponentAdministration: ~Copyable {
    fileprivate let workspace: URL
    fileprivate let identity: UUID
    fileprivate let device: UUID?
    fileprivate let expiry: ContinuousClock.Instant

    func check(_ registry: ComponentRegistry, in state: ServerState) throws {
        try Task.checkCancellation()
        guard registry.workspace == workspace, state.workspaceID == identity, ContinuousClock.now < expiry
        else { throw StorageError("Component access expired.") }
        if let device { try state.requirePairedDevice(device) }
    }
}

extension OperationGateway {
    func apply(_ edit: ComponentEdit, device: UUID, state: inout ServerState,
               revoke: (Set<UUID>) -> Void = { _ in }) throws -> [URL] {
        let scope = try policy.page(device, in: state)
        return try observed("component_edit", scope: scope, key: TaskBasis.fingerprint(edit)) {
            let grant = ComponentAdministration(workspace: registry.workspace, identity: scope.workspace,
                                                device: device, expiry: .now + .seconds(30))
            return try registry.apply(edit, device: device, state: &state, using: grant, revoke: revoke)
        }
    }

    func bootstrap(_ store: StateStore<ServerState>) async throws {
        // Freeze legacy restrictions before normalizing membership. No
        // recovery or package cleanup may use the pre-migration snapshot.
        try await store.bootstrapComponentMembership(registry: registry)
        let membership = await store.snapshot()
        if membership.documents?.isEmpty == false || membership.components.datasets.values.contains(where:{ !$0.documentIDs.isEmpty }) {
            try await store.update { try $0.migrateDocumentCollections(registry:registry) }
        }
        let current = await store.snapshot()
        let live = Set((current.installed ?? [:]).values.map(\.directoryName))
        if let files = try? ChatAttachmentFiles.list(in:registry.root) {
            for name in files where name.hasSuffix("/") {
                let dir = String(name.dropLast())
                guard dir.wholeMatch(of: /[A-F0-9-]{36}-[A-F0-9-]{36}/) != nil, !live.contains(dir) else { continue }
                try? FileManager.default.removeItem(at: registry.root.appending(path:dir))
            }
        }
        let invalid = Set(try damagedPackages(current))
        if !invalid.isEmpty {
            try await store.update { state in
                for i in (state.bindings ?? []).indices {
                    guard let binding = state.bindings?[i], invalid.contains(binding.component), binding.enabled,
                          state.installed?[binding.component]?.definitions != nil,
                          state.installed?[binding.component]?.generation == current.installed?[binding.component]?.generation
                    else { continue }
                    state.retireSyncs(binding: binding.id)
                    state.bindings?[i].enabled = false
                    state.bindings?[i].version += 1
                    state.contextRevision = (state.contextRevision ?? 0) + 1
                }
            }
        }
        index(await store.snapshot().documents ?? [], store: store)
    }
}

extension ComponentRegistry {
    func staged(_ id: UUID) throws -> LocalImport {
        let file = data.appending(path: id.uuidString + ".json")
        let bytes = try LocalImport.read(file, limit: 18_000_000)
        try FileManager.default.removeItem(at: file)
        return try JSONDecoder().decode(LocalImport.self, from: bytes)
    }

    fileprivate func apply(_ edit: ComponentEdit, device: UUID, state: inout ServerState,
                           using grant: borrowing ComponentAdministration,
                           revoke: (Set<UUID>) -> Void) throws -> [URL] {
        try grant.check(self, in: state)
        try state.beginContextEdit(edit.revision, device: device)
        var deleted = [URL]()
        func removeLibraries(_ bindings: Set<UUID>, state: inout ServerState) {
            revoke(state.detach(bindings))
            state.bindings?.removeAll { bindings.contains($0.id) }
        }
        switch edit.change {
        case .install(let id):
            #if DEBUG
            guard testImports else { throw Abort(.forbidden) }
            try install(staged(id), state: &state, using: grant)
            #else
            throw Abort(.forbidden)
            #endif
        case .uninstall(let id, let areas):
            guard UUID(uuidString:id) != nil, let installed = state.installed?[id], Set(areas) == Set(state.componentMembership.compactMap { $0.value.contains(id) ? $0.key : nil }) else { throw Abort(.conflict) }
            revoke(state.uninstallComponent(id))
            deleted.append(root.appending(path: installed.directoryName))
        case .bind(var binding):
            if UUID(uuidString:binding.component) == nil {
                let matches = (state.installed ?? [:]).values.filter { $0.manifest.id == binding.component }
                guard matches.count == 1, let match = matches.first else { throw Abort(.conflict) }
                binding.component = match.storageKey
            }
            try state.requireMember(binding.component, in: binding.area)
            // A legacy import now creates a managed collection using the old binding ID.
            // Keep its pause switch usable without accepting edits to any resource grant.
            if let collection = state.components.datasets[binding.id] {
                guard binding.kind == .connector, collection.definition == ComponentDataset.documents,
                      collection.area == binding.area, collection.manager?.uuidString == binding.component,
                      let prior = state.bindings?.first(where: { $0.id == binding.id }),
                      prior.enabled != binding.enabled, prior.projects == binding.projects,
                      prior.manual == binding.manual, prior.eligible == binding.eligible,
                      let settings = state.components.settings[binding.id]?.objectValue,
                      settings.count == 1, let slots = settings["slots"]?.objectValue, slots.count == 1,
                      slots.values.first?["dataset"]?.uuid == collection.id,
                      !binding.enabled || collection.copiesVerified == true else { throw Abort(.conflict) }
                if binding.enabled, let installed = state.installed?[binding.component] { try verifyContents(installed) }
                revoke(state.suspendComponentWork([binding.id]))
                try state.bind(binding)
                break
            }
            guard binding.kind == .skill || binding.kind == .connector, state.components.settings[binding.id] == nil,
                  state.documents?.contains(where:{ $0.binding == binding.id }) != true || state.bindings?.contains(where:{$0.id == binding.id}) == true
            else { throw Abort(.conflict) }
            if binding.enabled, let installed = state.installed?[binding.component] { try verifyContents(installed) }
            if state.bindings?.contains(where: { $0.id == binding.id }) == true {
                revoke(state.suspendComponentWork([binding.id]))
            }
            try state.bind(binding)
        case .remove(let id): removeLibraries([id], state: &state)
        case .deleteDocument(let id), .deleteCopy(_,let id,_):
            guard let document = state.documents?.first(where: { $0.id == id }) else { throw Abort(.notFound) }
            if var set = state.components.datasets[document.binding] {
                guard case .deleteCopy(let collection,_,let version) = edit.change, set.id == collection,
                      document.version == version else { throw Abort(.forbidden) }
                try state.requireArea(set.area)
                guard set.copiesVerified != false, set.definition == ComponentDataset.documents, set.documentIDs.contains(id), set.revision < Int.max else { throw Abort(.forbidden) }
                set.documentIDs.removeAll { $0 == id }
                set.revision += 1
                state.components.datasets[set.id] = set
            } else {
                guard case .deleteDocument = edit.change, try state.activeBinding(document.binding).kind == .connector else { throw Abort(.forbidden) }
            }
            state.documents?.removeAll { $0.id == id }
            deleted.append(file(id))
        case .importFiles(let selected, let token), .importCopies(let selected,let token):
            let binding: UUID
            if case .importCopies = edit.change {
                guard let set = state.components.datasets[selected] else { throw Abort(.notFound) }
                try state.requireArea(set.area)
                guard set.copiesVerified != false, set.definition == ComponentDataset.documents else { throw Abort(.forbidden) }
                binding = set.id
            } else {
                let active = try state.activeBinding(selected)
                guard active.kind == .connector, state.installed?[active.component]?.definition(active)?["resources"]?.list.contains(where:{ $0["type"]?.text == "documents" }) == true
                else { throw Abort(.forbidden) }
                if state.components.settings[selected]?["slots"] != nil {
                    _ = try state.grantedDocuments(active,slot:nil,permission:"manage")
                    binding = try state.grantedDataset(active,execution:.object(["action":.string("documents")])).id
                } else {
                    guard state.components.datasets[selected] == nil else { throw Abort(.forbidden) }
                    binding = selected
                }
            }
            let batch = try staged(token)
            try LocalImport.makeDirectory(data.appending(path: "Libraries"))
            var documents = state.documents ?? []
            var written = [URL]()
            do {
                for (name, bytes) in batch.files.sorted(by: { $0.key < $1.key }) {
                    guard !name.contains("/"), !name.contains("\\"), name.count <= 255,
                          LocalImport.formats.contains((name as NSString).pathExtension.lowercased()) else { throw Abort(.badRequest) }
                    let doc = LibraryDocument(binding: binding, name: name, digest: LocalImport.digest(bytes), version: edit.revision + 1)
                    try bytes.write(to: file(doc.id), options: .withoutOverwriting)
                    written.append(file(doc.id))
                    _ = try Passage.parse(doc, bytes: bytes)
                    for old in documents where old.binding == binding && old.name == name { deleted.append(file(old.id)) }
                    documents.removeAll { $0.binding == binding && $0.name == name }
                    documents.append(doc)
                }
                state.documents = documents
                if var set = state.components.datasets[binding] {
                    guard set.revision < Int.max else { throw Abort(.conflict) }
                    set.documentIDs = documents.filter { $0.binding == binding }.map(\.id)
                    set.revision += 1
                    state.components.datasets[binding] = set
                } else { try state.migrateDocumentCollections(registry:self) }
            } catch {
                for url in written { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        }
        state.revise()
        return deleted
    }
}

func registerComponentRoutes(_ api: RoutesBuilder, service: AidesService) {
    registerHostFileTransfer(api, service: service)
    #if DEBUG
    let testing = service.host.bind == "127.0.0.1" && ["AIDES_TEST_COMPONENT_ROOT", "AIDES_DATA_DIR"].allSatisfy {
        guard let path = ProcessInfo.processInfo.environment[$0], path.hasPrefix("/") else { return false }
        return URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path == service.host.directory.path
    }
    let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory, testImports: testing))
    #else
    let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
    #endif
    api.on(.POST,"components","manage",body:.collect(maxSize:"20mb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(CJ.self,request)
        do { return try await json(gateway.manage(input,device:device,service:service)) }
        catch let error as Abort { throw error }
        catch let error as ComponentAdapterError {
            throw Abort(error == .conflict ? .conflict : error == .denied ? .forbidden : .badRequest,reason:"Component operation: " + String(describing:error))
        }
        catch let error as StorageError { throw Abort(.badRequest,reason:error.localizedDescription) }
        catch { throw Abort(.badRequest,reason:"Component request could not be completed.") }
    }
    api.get("context", "components") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        return try json(gateway.inventory(state, device: device))
    }
    api.post("context", "components") { request in
        let device = try await service.authenticatedDevice(request)
        let edit = try decode(ComponentEdit.self, request)
        do {
            let (removed, cleanup, revoked) = try await service.store.update { state in
                // Only a desktop proven local can redeem a workspace-local
                // staging token. Paired devices submit explicit copies instead.
                switch edit.change {
                case .importFiles,.importCopies:
                    guard state.devices?.profiles.contains(where:{
                        $0.id == device && $0.verifiedHost == true
                    }) == true else { throw Abort(.forbidden) }
                default: break
                }
                return try gateway.applyComponentEdit(edit,device:device,state:&state)
            }
            if !revoked.isEmpty { await ServiceApprovals.shared.invalidate(service.store, operations: revoked) }
            try await service.finishUninstallCleanup(cleanup)
            for url in removed where url.deletingLastPathComponent().resolvingSymlinksInPath().path == url.deletingLastPathComponent().path {
                try? FileManager.default.removeItem(at: url)
                if UUID(uuidString: url.lastPathComponent) != nil {
                    try? FileManager.default.removeItem(at: url.appendingPathExtension("fts5"))
                }
            }
            let state = await service.store.snapshot()
            try state.requirePairedDevice(device)
            switch edit.change {
            case .importFiles,.importCopies:
                gateway.index((state.documents ?? []).filter { $0.version == edit.revision + 1 }, store: service.store)
            default: break
            }
            return try json(gateway.inventory(state, device: device))
        } catch let error as StorageError { throw Abort(.badRequest, reason: error.localizedDescription) }
        catch let error as Abort { throw error }
        catch { throw Abort(.badRequest, reason: "Could not import or update component data.") }
    }
}


extension OperationGateway {
    private func manageWidgetLayout(_ p: CJ, device: UUID, service: AidesService,
                                    state: ServerState, scope: OperationScope) async throws -> CJ {
        guard registry.workspace == service.host.directory else { throw Abort(.conflict) }
        let lookup = p["action"] == .string("widgetLayoutReceipt")
        guard lookup || p["layoutVersion"] == .int(3) else {
            throw Abort(.conflict, reason: "Update Aides to edit this dashboard without losing widget positions.")
        }
        let tx = try WidgetLayoutTransaction(p, device: device, state: state)
        if let result = try tx.receipt(in: state) { return result }
        guard !lookup else { throw Abort(.notFound) }

        let deadline = ContinuousClock.now + .seconds(30)
        do {
            try await service.store.checkedUpdate(check: { original, _ in
                guard try policy.page(device, in: original) == scope, ContinuousClock.now < deadline
                else { throw Abort(.conflict) }
            }) { current in
                let grant = ComponentAdministration(workspace: registry.workspace, identity: scope.workspace,
                                                    device: device, expiry: deadline)
                try grant.check(registry, in: current)
                if current.components.widgetLayoutReceipts?[tx.id] != nil { throw Abort(.conflict) }
                _ = try current.saveWidgetLayout(p, device: device)
            }
        } catch {
            // A competing identical request may have succeeded. Never commit
            // an empty update (or emit a second notification) on replay.
            let latest = await service.store.snapshot()
            guard try policy.page(device, in: latest) == scope else { throw Abort(.forbidden) }
            if let result = try WidgetLayoutTransaction(p, device: device, state: latest).receipt(in: latest) {
                return result
            }
            throw error
        }
        let latest = await service.store.snapshot()
        guard try policy.page(device, in: latest) == scope else { throw Abort(.forbidden) }
        guard let result = try WidgetLayoutTransaction(p, device: device, state: latest).receipt(in: latest)
        else { throw Abort(.conflict) }
        return result
    }

    private func manageActivation(_ p: CJ, device: UUID, service: AidesService,
                                  state: ServerState, scope: OperationScope) async throws -> CJ {
        try ActivationTransaction.validateEnvelope(p)
        guard registry.workspace == service.host.directory, p["workspaceID"]?.uuid == scope.workspace
        else { throw Abort(.conflict) }
        if p["action"] == .string("activationPreview") {
            return try state.activationPreview(p, registry:registry, device:device)
        }
        let tx = try ActivationTransaction(p, device:device, in:state)
        if let saved = try tx.receipt(in:state) { return saved }
        guard p["action"] == .string("activate") else { throw Abort(.notFound) }

        do {
            // Recheck the entire proposal before any external proof lookup.
            _ = try tx.review(in:state, registry:registry)
            let proof = try await activationSourceProof(p, state:state, device:device, service:service)
            let deadline = ContinuousClock.now + .seconds(30)
            let revoked = try await service.store.checkedUpdate(check: { original,_ in
                guard try policy.page(device, in:original) == scope, ContinuousClock.now < deadline,
                      let package = original.installed?[tx.installation.uuidString],
                      package.generation == tx.generation else { throw Abort(.conflict) }
                try registry.verifyContents(package)
                try ActivationTransaction.checkpoint("commit")
            }) { current in
                let grant = ComponentAdministration(workspace:registry.workspace, identity:scope.workspace,
                                                    device:device, expiry:deadline)
                try grant.check(registry, in:current)
                guard current.components.activationReceipts?[tx.id] == nil else { throw Abort(.conflict) }
                let plan = try tx.review(in:current, registry:registry)
                var cancelled = Set<UUID>()
                _ = try current.commitActivation(tx, preview:plan, registry:registry, proof:proof) {
                    cancelled.formUnion($0)
                }
                try grant.check(registry, in:current)
                return cancelled
            }
            if !revoked.isEmpty { await ServiceApprovals.shared.invalidate(service.store, operations: revoked) }
        } catch {
            // A racing request may already have consumed this revision or its
            // one-use ticket. Never repeat a write to find out who committed.
            let latest = await service.store.snapshot()
            guard try policy.page(device, in:latest) == scope else { throw Abort(.forbidden) }
            if let result = try tx.receipt(in:latest) { return result }
            throw error
        }
        let latest = await service.store.snapshot()
        guard try policy.page(device, in:latest) == scope, let result = try tx.receipt(in:latest)
        else { throw Abort(.conflict) }
        return result
    }
}

extension OperationGateway {
    /// The owner-chat worker and the paired settings route share this exact
    /// configuration transaction. No rule invocation or background event.
    /// The callback sees the stored rule and records the result before the
    /// single revision bump, so TaskLedger observes the same commit.
    func manage(_ pause: CJ, device: UUID, state: inout ServerState,
                didChange: (inout ServerState) throws -> Void = { _ in }) throws {
        let scope = try policy.page(device, in: state)
        guard pause["action"] == .string("pauseRule"),
              let revision = pause["revision"]?.intValue, revision == state.contextRevision,
              revision < Int.max else { throw Abort(.conflict) }
        let grant = ComponentAdministration(workspace: registry.workspace, identity: scope.workspace,
                                            device: device, expiry: .now + .seconds(30))
        try grant.check(registry, in: state)
        try state.editAutomation(pause, device: device)
        try didChange(&state)
        try state.editContext(revision, device: device)
    }

    func manage(_ p:CJ, device:UUID, service:AidesService, distribution:ComponentDistribution = .init()) async throws -> CJ {
        let action = try p.field("action")
        let state = await service.store.snapshot()
        let principal = try policy.page(device,in:state)
        switch action {
        case "areaEnabled", "componentEnabled":
            // Reject even stale retries after authentication, before any edit,
            // revision check, package verification or service dispatch.
            throw ServerState.retiredComponentSwitchError()
        case "widgetLayout", "widgetLayoutReceipt":
            return try await manageWidgetLayout(p, device: device, service: service, state: state, scope: principal)
        case "activationPreview", "activate", "activationReceipt":
            return try await manageActivation(p, device:device, service:service, state:state, scope:principal)
        case "githubRepositories":
            return try await gitHubRepositories(p,device:device,service:service)
        case "dropboxChoices":
            return try await dropboxChoices(p,device:device,service:service)
        case "googleDriveChoices":
            return try await googleDriveChoices(p,device:device,service:service)
        case "metImage":
            return try await metImage(p, device: device, service: service)
        case "appleSelect", "applePoll", "appleCancel", "appleGrants":
            return try await appleSelection(p, device: device, service: service)
        case "googleDrivePickerStart","googleDrivePickerFinish","googleDrivePickerCancel",
             "ecosystemPickerStart","ecosystemPickerFinish","ecosystemPickerCancel":
            return try await GoogleDrivePickerFlows.shared.manage(p,gateway:self,device:device,service:service)
        case "nextcloudBegin","nextcloudPoll","nextcloudCancel","nextcloudChoices":
            return try await NextcloudLoginWire.shared.manage(p,gateway:self,device:device,service:service)
        case "oauthProfiles","oauthBegin","oauthPoll","oauthCancel":
            return try await OAuthCoordinator.current.manage(p,gateway:self,device:device,service:service)
        case "googleDriveAgentPickerStart","googleDriveAgentPickerFinish","googleDriveAgentPickerCancel":
            return try await DriveAgentConsent.shared.manage(p,gateway:self,device:device,service:service)
        case "accountMetadata","accountReminders","claimAccountReminder":
            return try await accountMetadata(p,state:state,scope:principal,service:service)
        case "accounts":
            return try await accountDirectory(p,state:state,scope:principal,service:service)
        case "revision":
            return .object(["accountReminders":.int(1),"accountDirectory":.int(1),"workspaceAccounts":.bool(true),"remoteNotifications":.bool(true),"backgroundUpdates":.bool(true),
                            "componentRetirementVersion":.int(1),
                            "revision":.int(state.contextRevision ?? 0),"widgetRevision":.int(state.components.widgetRevision ?? 0)])
        case "updates":
            guard p["workspaceID"] == nil || p["workspaceID"]?.uuid == principal.workspace,
                  !(p["fresh"] == .bool(true) && p["cachedOnly"] == .bool(true)) else { throw Abort(.conflict) }
            return try await checkUpdates(device:device, service:service, distribution:distribution,
                fresh:p["fresh"] == .bool(true), cachedOnly:p["cachedOnly"] == .bool(true))
        case "catalog":
            // Verify inactive files only in the explicit installation manager.
            // Area dashboards, chat preparation and startup stay on the lazy path.
            if p["area"] == nil, p["project"] == nil {
                let invalid = try inventory(state,device:device).invalid
                return try state.componentCatalog(p,invalid:Set(invalid), iconRegistry: registry, device:device)
            }
            return try state.componentCatalog(p, iconRegistry: p["includeIcons"] == .bool(true) ? registry : nil, device:device)
        case "importDocuments": return try await importDocuments(p,device:device,service:service)
        case "share","unshare","shares": return try await manageShares(p,device:device,service:service)
        case "componentPending":
            try p.fields("action workspaceID area project", action)
            guard p["workspaceID"] == .id(principal.workspace) else { throw Abort(.conflict) }
            let area = try p.identifier("area")
            let project = p["project"] == nil ? nil : try p.identifier("project")
            return try state.componentPending(area: area, device: device, project: project)
        case "pageStatus":
            // A lost response permits a status check on the original request.
            // Checking never submits a decision or consumes the page result.
            try p.fields("action workspaceID area project binding version approval", action)
            guard p["workspaceID"] == .id(principal.workspace) else { throw Abort(.conflict) }
            let row = try state.pageReceipt(p.identifier("approval"), payload: p, device: device)
            guard row["device"] == .id(device) || row["approver"] == .id(device),
                  let status = row["status"]?.stringValue,
                  ["ok", "failed", "denied", "cancelled"].contains(status) else { throw Abort(.conflict) }
            return .object(["status": .string(status)])
        case "page":
            let page = try state.activeBinding(p.identifier("binding"))
            guard [.view,.widget].contains(page.kind), page.area == p["area"]?.uuid, page.version == p["version"]?.intValue,
                  page.kind != .widget || state.components.widgetLayout?[page.id]?["hidden"] != .bool(true),
                  let package = state.installed?[page.component], let definition = package.definition(page) else { throw Abort(.forbidden) }
            guard NativePresentation.accepts(definition, capability:p["presentationVersion"]) else {
                throw StorageError("This page requires a newer Aides client.")
            }
            try package.requireClient(p)
            try state.requirePageProject(page, payload:p)
            try state.checkPageDependencies(page,definition:definition)
            let claims = ["comparisonExport", "serviceLink", "contactInvitation"].filter { p[$0] != nil }
            if !claims.isEmpty {
                guard page.kind == .view, claims.count == 1 else { throw Abort(.forbidden) }
                let peers = p["contactInvitation"] != nil ? await AppleBroker.shared.devices(in: service.store) : []
                return try await service.store.update { current in
                    guard try policy.page(device, in: current) == principal,
                          try TaskBasis.fingerprint(current.activeBinding(page.id)) == TaskBasis.fingerprint(page) else { throw Abort(.forbidden) }
                    try current.checkPageDependencies(page, definition: definition)
                    if p["contactInvitation"] != nil {
                        return try current.authorizeContactInvitation(p, device: device, devices: peers)
                    }
                    if p["serviceLink"] != nil { return try current.authorizeServiceLink(p, device: device) }
                    return try current.authorizeComparisonExport(p, device: device)
                }
            }
            if p["checkMetric"] == .bool(true) {
                try WorkbookMetric.checkCurrent(page, in: state)
                return .object(["current":.bool(true)])
            }
            var assets = [String:CJ]()
            if definition["presentationVersion"] != nil, let connector = try? state.pageConnector(page),
               let operations = package.definition(connector)?["operations"]?.list {
                assets = state.pageDirectoryAssets(connector: connector.id, operations: operations, isView: page.kind == .view)
            }
            for path in package.hashes.keys where path.hasPrefix("assets/") {
                assets[path] = .string(try ComponentRead.entry(package,path:path,registry:registry).base64EncodedString())
            }
            return .object(["page":NativePresentation.livePage(definition),"assets":.object(assets)])
        case "healthReview": return try await healthReview(p,device:device,service:service)
        case "websiteComparison": return try await websiteComparison(p,device:device,service:service)
        case "invoke","approve": return try await service.invokePage(p,device:device)
        case "notices","noticeReceipt","openNotice","noticePermission":
            let now = Int(Date().timeIntervalSince1970)
            var snapshot = state
            if action == "openNotice" || (action == "notices" && !state.components.rules.values.contains(where: {
                ($0["recipient"]?.uuid ?? $0["device"]?.uuid) == device && $0["notification"]?["items"]?.list.contains(where: { $0["status"]?.text == "offline" }) == true
            })) { return try snapshot.notices(p,device:device,now:now) }
            return try await service.store.update { current in
                guard try policy.page(device,in:current) == principal else { throw Abort(.forbidden) }
                return try current.notices(p,device:device,now:now)
            }
        case "recoveryPreview","restoreBindings","reauthorizationImpact": return try await recoverBindings(p,device:device,service:service)
        case "pauseAccount": return try await pauseAccount(p, device: device, service: service)
        case "accountImpact","accountDisconnect","accountRemove","accountCleanup","accountReceipts":
            return try await accountRetirement(p, device:device, service:service)
        case "runRule","event": return try await service.triggerAutomation(p,device:device)
        case "center":
            return try await centerContent(p, service:service, scope:principal, distribution:distribution)
        case "index":
            return try await officialIndex(service, scope: principal, distribution: distribution, client: p)
        case "export","migrationPreview","copyDetail":
            var copy = state
            return try copy.editDataset(p,in:registry)
        default: break
        }
        guard let revision = p["revision"]?.intValue, revision == state.contextRevision else { throw Abort(.conflict) }
        if ["connect","rotateAccount","disconnect"].contains(action),
           let workspace = p["workspaceID"], workspace.uuid != principal.workspace { throw Abort(.conflict) }
        if action == "disconnect" {
            try p.fields("action revision workspaceID connection hostCapabilities","disconnect")
            let id = try p.identifier("connection")
            guard registry.workspace == service.host.directory, let row = state.components.connections[id],
                  row["id"]?.uuid == id else { throw ComponentAdapterError.denied }
            return try await OAuthCoordinator.current.legacyRetirement(row,device:device,service:service,revision:revision)
        }
        if action == "probeAccount" { return try await probeAccount(p,device:device,service:service) }
        if action == "accountStatus" {
            try p.fields("action revision workspaceID connection hostCapabilities","accountStatus")
            guard p["workspaceID"]?.uuid == principal.workspace else { throw Abort(.conflict) }
            let id = try p.identifier("connection")
            let provider: OAuthProvider?
            if let row = state.components.connections[id], row["method"] == .string("oauth") {
                let account = try HostAccount.decode(row)
                provider = await OAuthCoordinator.current.profile(for:account,in:state)
            } else { provider = nil }
            return try await service.store.inspect { current,_ in
                guard try policy.page(device,in:current) == principal, current.contextRevision == revision,
                      current.components.connections[id] == state.components.connections[id]
                else { throw Abort(.conflict) }
                return try current.accountStatus(id,host:service.host,device:device,provider:provider)
            }
        }
        if action == "rotateAccount" || action == "connect" {
            let legacy = action == "connect" ? p["declaration"] == nil && p["method"] == nil :
                p["connection"]?.uuid.flatMap { state.components.connections[$0] }?["generation"] == nil
            if legacy { return try await registerHTTPAccount(p,device:device,service:service,scope:principal,revision:revision) }
            return try await registerHostAccount(p,device:device,service:service)
        }
        if action == "bind", let ticket = p["binding"]?["appleTicket"]?.uuid {
            guard let choice = state.context.appleChoices[ticket], choice.invocation.origin == device,
                  choice.result?.value != nil else { throw Abort(.forbidden) }
            try choice.check(state)
            let devices = await AppleBroker.shared.devices(in: service.store)
            guard let target = devices.first(where: { $0.device == choice.invocation.target }),
                  (try? target.capabilities.permit(choice.invocation)) != nil else {
                throw Abort(.conflict, reason: "Device unavailable. Check access and reconnect.")
            }
        }
        let github = try await gitHubSelection(p,state:state,device:device,service:service)
        let source = action == "install" ? try await prepareInstallation(p, service: service, scope: principal,
            state: state, distribution: distribution) : nil
        let (result, revoked) = try await service.store.checkedUpdate(check: { current, tx in
            try source?.checkCommit(p, state: current, tx: tx)
        }) { current -> (CJ, Set<UUID>) in
            let grant = ComponentAdministration(workspace:registry.workspace,identity:principal.workspace,device:device,expiry:.now + .seconds(30))
            try grant.check(registry,in:current)
            if action == "pauseRule" {
                try manage(p, device: device, state: &current)
                return (.object([:]), [])
            }
            try current.beginContextEdit(revision, device: device)
            var revoked = Set<UUID>()
            var result = CJ.object([:])
            switch action {
            case "install":
                guard let source else { throw Abort(.badRequest) }
                // Resolve identity inside the installation transaction. A later catalog
                // may contain another installation with the same short manifest ID.
                let record = try registry.install(source.batch, state: &current, using: grant,
                                                  replacing: p["installation"]?.uuid, origin: source.origin,
                                                  advertised: p["hostCapabilities"])
                guard let instance = record.installation, let generation = record.generation else {
                    throw Abort(.conflict)
                }
                result = .object(["installation": .id(instance), "generation": .id(generation)])
            case "join", "leave":
                revoked = try current.editAreaComponents(p, registry: registry)
            case "policy":
                let key = try p.identifier("installation").uuidString
                let mode = try p.field("updatePolicy")
                guard current.installed?[key]?.github?.acceptsUpdates == true,
                      ["auto","manual","notify"].contains(mode) else { throw Abort(.badRequest) }
                current.installed?[key]?.updatePolicy = mode
            case "uninstall":
                let key = try p.identifier("installation").uuidString
                guard current.installed?[key] != nil else { throw Abort(.notFound) }
                let previous = current.components.connections
                revoked = current.uninstallComponent(key)
                if let id = try current.journalUninstall(key,previous:previous) {
                    result = .object(["cleanup":.id(id)])
                }
            case "bind":
                guard let raw = p["binding"] else { throw Abort(.badRequest) }
                try current.requireMember(raw.identifier("installation").uuidString, in: raw.identifier("area"))
                if raw["enabled"]?.boolValue != false, let key = raw["installation"]?.uuid,
                   let package = current.installed?[key.uuidString] {
                    try package.requireClient(p)
                    try registry.verifyContents(package)
                }
                if let id = raw["id"]?.uuid { revoked = current.suspendComponentWork([id]) }
                let id = try current.saveBinding(raw, registry: registry, device: device, github: github)
                if raw["id"] == nil { try current.initializeBoundWidget(id) }
            case "removeRSS":
                let generation = state.bindings?.first { $0.id == p["binding"]?.uuid }?.generation
                revoked = try current.removeRSS(p, originalGeneration: generation)
            case "remove":
                let id = try p.identifier("binding")
                revoked = current.detach([id])
                current.bindings?.removeAll { $0.id == id }
            case "automate","removeRule":
                if action == "automate" {
                    let binding = try current.activeBinding(p.identifier("binding"))
                    try current.installed?[binding.component]?.requireClient(p)
                }
                try current.editAutomation(p,device:device)
            default: result = try current.editDataset(p,in:registry)
            }
            current.revise()
            return (result, revoked)
        }
        // Never serialize host-only approval IDs in either management protocol.
        if !revoked.isEmpty { await ServiceApprovals.shared.invalidate(service.store, operations: revoked) }
        let response = action == "uninstall" ? try await service.finishUninstallCleanup(result["cleanup"]?.uuid) : result
        let latest = await service.store.snapshot()
        if action == "deleteDataset" {
            for doc in state.documents ?? [] where doc.binding == p["dataset"]?.uuid {
                try? FileManager.default.removeItem(at:registry.file(doc.id))
                try? FileManager.default.removeItem(at:registry.file(doc.id).appendingPathExtension("fts5"))
            }
        }
        if action == "bind" { index(latest.documents ?? [],store:service.store) }
        guard try policy.page(device, in: latest) == principal else { throw Abort(.forbidden) }
        return response
    }
}

extension OperationGateway {
    /// This operation can only replace an existing, opted-in installation with
    /// a newer entry. There is no host path to general component administration.
    func replaceOfficial(_ item: InstalledComponent, from entry: CJ, service: AidesService,
                         scope: OperationScope, distribution: ComponentDistribution) async throws -> InstalledComponent {
        let before = await service.store.snapshot()
        guard try policy.componentMaintenance(in: before) == scope, let installation = item.installation,
              let generation = item.generation, let revision = before.contextRevision,
              let live = before.installed?[item.storageKey], live.generation == generation,
              live.github?.acceptsUpdates == true, live.effectiveUpdatePolicy == "auto",
              CatalogSelection(entry: entry, in: before).status == "available"
        else { throw OfficialCatalog.changed }
        let (package, origin) = try await distribution.download(entry, advertised: HostCapability.advertisement)
        let catalog = try await currentCatalog(service, scope: scope, distribution: distribution)
        guard catalog.entries.contains(entry) else { throw OfficialCatalog.changed }
        let source = ComponentInstallSource(batch: package, origin: origin, catalog: catalog)
        let request = CJ.object(["workspaceID":.id(scope.workspace), "installation":.id(installation),
                                 "generation":.id(generation), "catalogEntry":entry])
        return try await service.store.checkedUpdate(check: { current, tx in
            try Task.checkCancellation()
            try source.checkCommit(request, state:current, tx:tx)
        }) { current in
            guard try policy.componentMaintenance(in: current) == scope, current.contextRevision == revision,
                  let target = current.installed?[item.storageKey], target.generation == generation,
                  target.effectiveUpdatePolicy == "auto", target.github?.acceptsUpdates == true
            else { throw OfficialCatalog.changed }
            return try observed("official_component_update", scope:scope, target:installation, key:origin.digest) {
                let grant = ComponentAdministration(workspace:registry.workspace, identity:scope.workspace,
                                                    device:nil, expiry:.now + .seconds(30))
                let result = try registry.install(package, state:&current, using:grant, replacing:installation,
                                                  origin:origin, automatic:true)
                current.contextRevision = revision + 1
                current.revise()
                return result
            }
        }
    }
}

extension OperationGateway {
    /// Preserve the old HTTP protocol but never overwrite a key in place.
    /// Rotation retires dependent grants and publishes a fresh identifier.
    private func registerHTTPAccount(_ p: CJ, device: UUID, service: AidesService,
                                     scope: OperationScope, revision: Int) async throws -> CJ {
        let rotating = p["action"] == .string("rotateAccount")
        try p.fields("action revision workspaceID hostCapabilities secret " +
                     (rotating ? "connection" : "installation entry name origin"),"connect")
        let old = rotating ? try p.identifier("connection") : nil
        let secret = try p.field("secret")
        try HostAccount.validate(secret,limit:8192)
        let id = UUID(), generation = UUID()
        let vault = HostAccountVault(host:service.host)
        let retired: [UUID:CJ]
        do {
            retired = try await service.store.update { current in
                guard try policy.page(device,in:current) == scope, registry.workspace == service.host.directory
                else { throw ComponentAdapterError.denied }
                try current.editContext(revision,device:device)
                let owner = try HostAccount.custodian(in:current)
                let source: CJ
                if let old {
                    guard let prior = current.components.connections[old], prior["generation"] == nil,
                          prior["method"] == nil, prior["id"]?.uuid == old else { throw Abort(.conflict) }
                    try current.requireActiveConnection(old)
                    try current.checkHTTPAccount(prior)
                    source = prior
                } else { source = p }
                let key = try source.identifier("installation")
                let name = try source.field("name")
                try HostAccount.validate(name,limit:160)
                let row = CJ.object(["installation":.id(key),"entry":.string(try source.field("entry")),
                    "id":.id(id),"origin":.string(try source.field("origin")),"name":.string(name),
                    "workspace":.id(scope.workspace),"owner":.id(owner),"authorizedBy":.id(device),
                    "httpGeneration":.id(generation)])
                try current.checkHTTPAccount(row)
                guard let package = current.installed?[key.uuidString] else { throw ComponentAdapterError.denied }
                try package.requireClient(p)
                try registry.verifyContents(package)
                if let old { current.retireAccount(old) }
                current.components.connections[id] = row
                try vault.stageHTTP(secret,row:row)
                return old.map { [$0:source] } ?? [:]
            }
        } catch {
            try? vault.remove(generation)
            throw error
        }
        try service.host.deleteComponentSecrets(retired)
        guard try policy.page(device,in:await service.store.snapshot()) == scope else { throw Abort(.forbidden) }
        return .object(["connection":.id(id)])
    }

    /// OAuth registration is only reachable from the verified callback. The
    /// public manage route always calls this method without an OAuth secret.
    func registerHostAccount(_ p: CJ, device: UUID, service: AidesService,
                             login: OAuthIdentityChoice? = nil, oauth: HostAccountSecret? = nil,
                             oauthGeneration: UUID? = nil,
                             recovery: AccountReauthorization? = nil,
                             oauthCommit: (@Sendable (ServerState) throws -> Void)? = nil) async throws -> CJ {
        let state = await service.store.snapshot()
        let scope = try policy.page(device,in:state)
        // Only the verified OAuth callback can supply a narrower transaction
        // check. Manual edits always need the exact revision the user reviewed.
        guard let revision = p["revision"]?.intValue,
              oauthCommit == nil ? revision == state.contextRevision : oauth != nil,
              p["workspaceID"] == nil || p["workspaceID"]?.uuid == scope.workspace
        else { throw Abort(.conflict) }
        let account: HostAccount
        let old: HostAccount?
        let generation = oauthGeneration ?? UUID()
        if p["action"] == .string("rotateAccount") {
            try p.fields("action revision workspaceID hostCapabilities connection secret scopes expiresAt","rotateAccount")
            let id = try p.identifier("connection")
            guard let row = state.components.connections[id], oauth == nil else { throw Abort(.notFound) }
            let current = try HostAccount.decode(row)
            guard current.id == id else { throw ComponentAdapterError.denied }
            account = try current.rotating(p,device:device,generation:generation,in:state)
            old = current
        } else {
            try p.fields("action revision workspaceID hostCapabilities installation entry name origin declaration method subject scopes endpoint privateNetwork secret expiresAt","connect")
            account = try HostAccount(registration:p,id:recovery?.prior.id ?? UUID(),generation:generation,
                                      owner:HostAccount.custodian(in:state),state:state,
                                      oauth:oauth != nil,authorizedBy:device)
            old = recovery?.live == true ? recovery?.prior : nil
        }
        let secret: HostAccountSecret
        let approvedProvider: OAuthProvider?
        if let oauth {
            guard let provider = await OAuthCoordinator.current.profile(for:account,in:state),
                  provider.accepts(oauth,for:account) else { throw ComponentAdapterError.denied }
            approvedProvider = provider
            secret = oauth
        } else {
            approvedProvider = nil
            guard p["expiresAt"] == nil || p["expiresAt"]?.intValue != nil else { throw ComponentAdapterError.invalid }
            let value = try p.field("secret")
            guard ManualConnectionPolicy.validSecret(value, declaration:account.declaration, subject:account.subject)
            else { throw ComponentAdapterError.invalid }
            if account.declaration == "youtubepublic" {
                try YouTubeSearchApproval.current().requireKey(value)
            }
            secret = try HostAccountSecret(access:value,expiresAt:p["expiresAt"]?.intValue)
        }
        let vault = HostAccountVault(host:service.host)
        let expiry = ContinuousClock.now + .seconds(30)
        do {
            try await service.store.update { current in
                let grant = ComponentAdministration(workspace:registry.workspace,identity:scope.workspace,device:device,expiry:expiry)
                try grant.check(registry,in:current)
                try account.validateOwner(in:current)
                try account.validateAuthorization(in:current)
                try approvedProvider?.requireCurrent(for:account,in:current)
                try oauthCommit?(current)
                try current.editContext(oauthCommit == nil ? revision : current.contextRevision ?? 0,device:device)
                let key = account.installation.uuidString
                guard let package = current.installed?[key], package.generation == state.installed?[key]?.generation,
                      current.components.connections[account.id] == (try old.map(CJ.encoding))
                else { throw Abort(.conflict) }
                try registry.verifyContents(package)
                if let recovery {
                    guard let approvedProvider, oauthCommit != nil else { throw ComponentAdapterError.denied }
                    let verified = try OAuthIdentityChoice.proof(account,secret:secret,provider:approvedProvider)
                    try recovery.commit(account,verified:verified,in:&current)
                } else if old != nil {
                    guard let link = current.accounts.links[account.id], !link.paused,
                          link.status != .disconnected, link.cleanup == nil,
                          current.accounts.identities[link.account]?.paused == false
                    else { throw ComponentAdapterError.denied }
                    current.retireAccount(account.id)
                    current.accounts.links[account.id]?.status = .active
                    current.accounts.links[account.id]?.generation = UUID()
                    current.accounts.links[account.id]?.recovery = nil
                }
                current.components.connections[account.id] = try .encoding(account)
                if recovery == nil, let login {
                    guard let approvedProvider, oauthCommit != nil else { throw ComponentAdapterError.denied }
                    try login.commit(account,secret:secret,provider:approvedProvider,in:&current)
                }
                try vault.stage(secret,for:account)
            }
        } catch {
            try? vault.remove(generation)
            throw error
        }
        // OAuth publication is now durable. A late cancellation or lost
        // pairing must not be reported to the coordinator as a failed commit.
        if oauthCommit != nil {
            // Publication switched the vault generation atomically. Interrupted
            // removal here is retried by HostAccountVault.reconcile on startup.
            if let old { try? vault.remove(old.generation) }
            return .object(["connection":.id(account.id)])
        }
        if let old { try vault.remove(old.generation) }
        let latest = await service.store.snapshot()
        guard try policy.page(device,in:latest) == scope else { throw Abort(.forbidden) }
        return .object(["connection":.id(account.id)])
    }
}

extension ServerState {
    /// Called after checking the page's pinned connector. Never surface the absolute path.
    func pageDirectoryAssets(connector: UUID, operations: [CJ], isView: Bool) -> [String:CJ] {
        guard let directory = components.directories[connector],
              let allowed = components.settings[connector]?["operations"]?.strings else { return [:] }
        let executions = operations.compactMap { op in
            allowed.contains(op["id"]?.text ?? "") ? op["execution"] : nil
        }
        let git = isView && executions.contains {
            $0["adapter"] == .string("host") && $0["version"]?.intValue == 1 &&
                $0["capability"] == .string("command") && $0["profile"]?["id"] == .string("git")
        }
        guard git || executions.contains(where: { $0["adapter"] == .string("cli") }) else { return [:] }
        var assets: [String:CJ] = ["$directoryName":.string(URL(fileURLWithPath: directory).lastPathComponent)]
        if let id = devices?.host, let profile = devices?.uniqueProfile(id) {
            assets["$workspaceHost"] = .string(profile.alias)
        }
        return assets
    }
}
