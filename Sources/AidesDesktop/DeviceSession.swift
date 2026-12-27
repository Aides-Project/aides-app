import AidesCore
import AppKit
import Observation

@MainActor @Observable
final class DeviceSession {
    private struct Bookmark: Codable {
        let bookmark: Data
        let stamp: String
        let generation: UUID
    }

    var board = DeviceBoard()
    private(set) var registration = DeviceRegistration()
    var targets: [UUID:UUID] = [:]
    var warning: String?
    private(set) var folder: DeviceFolder?
    private(set) var enabled = false
    private(set) var systemGrant: UUID?
    private(set) var changingAccess = false
    @ObservationIgnored private var projectEdits: RemoteProjectEditBridge?
    @ObservationIgnored private var apple: AppleDesktopBridge?
    @ObservationIgnored private var fileRootsStarted = false
    private let sampler = SystemSampler()
    private var systemKey: String { "aides.systemMonitor." + key }
    private var epoch = UUID()
    private var waitingForHostProof = false
    private var workspaceID = UUID()
    private var device = UUID()
    @ObservationIgnored private weak var workspace: Workspace?
    @ObservationIgnored private var worker: Task<Void,Never>?
    @ObservationIgnored private var scopedURL: URL?
    @ObservationIgnored private weak var folderPanel: NSOpenPanel?
    private let keys = LocalKeychain(service:"org.typogalaxy.aides.device-folders")
    private var key: String { workspaceID.uuidString + "/" + device.uuidString }
    private var support: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path:"Library/Application Support") }
    var protected: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let workspaces = (workspace?.protectedWorkspaces ?? []).flatMap { [$0, $0 + ".model-cache"] }
        return workspaces + ["Aides","Aides Model Cache","Aides Local Workspaces","Aides Desktop","Aides Server Control"]
            .map { support.appending(path:$0).path } + ["Library/Keychains",".ssh",".aws",".gnupg",".config"]
            .map { home.appending(path:$0).path }
    }
    private var ledger: URL { support.appending(path:"Aides Desktop/Receipts/" + key) }

    func stop() {
        projectEdits?.stop()
        projectEdits = nil
        apple?.stop()
        apple = nil
        worker?.cancel()
        worker = nil
        registration.stop()
        registration = DeviceRegistration()
        epoch = UUID()
        folderPanel?.cancel(nil)
        folderPanel = nil
        waitingForHostProof = false
        workspace = nil
        board = DeviceBoard()
        targets.removeAll()
        warning = nil
        folder = nil
        enabled = false
        systemGrant = nil
        changingAccess = false
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        if fileRootsStarted {
            AppleFileRoots.shared.stop()
            fileRootsStarted = false
        }
    }

    func start(_ workspace:Workspace,id:UUID,device:UUID) {
        stop()
        self.workspace = workspace
        self.workspaceID = id
        self.device = device
        startAppleServices(workspace, id: id, device: device)
        #if DEBUG
        // A bridge fixture must not touch saved preferences, folder bookmarks,
        // local proof helpers or native Apple adapters.
        if workspace.testingAppleRegistry != nil { return }
        #endif
        startRemoteProjectEdits(workspace)
        systemGrant = UserDefaults.standard.string(forKey:systemKey).flatMap(UUID.init(uuidString:))
        waitingForHostProof = workspace.isLocalMode
        let generation = epoch
        let registration = self.registration
        worker = Task { [weak self] in
            var first = true
            while !Task.isCancelled, let self, let workspace = self.workspace, generation == self.epoch {
                if workspace.isConnectionBusy {
                    try? await Task.sleep(for:.milliseconds(80))
                    continue
                }
                let poll = await registration.refresh(device: device, local: workspace.isLocalMode) {
                    let reply = try await self.call(.init(.poll, workspace: id))
                    if first {
                        if let profile = self.ownProfile {
                            self.enabled = profile.enabled
                            if let grant = profile.grant { self.restore(grant) }
                        }
                        first = false
                    }
                    return reply
                } register: { prove in
                    try await self.register(prove: prove)
                    return self.board
                }
                guard generation == self.epoch, !Task.isCancelled else { return }
                self.waitingForHostProof = false
                if let poll {
                    do {
                        if let probe = poll.systemProbe { try await self.answer(probe) }
                        guard generation == self.epoch, !Task.isCancelled else { return }
                        if self.enabled, !self.changingAccess {
                            if self.folder != nil {
                                for probe in poll.pageProbes ?? [] {
                                    guard generation == self.epoch, !Task.isCancelled else { return }
                                    // A failed page must not starve approved file plans.
                                    try? await self.answer(probe)
                                }
                                guard generation == self.epoch, !Task.isCancelled else { return }
                                try await self.executeNext()
                            } else if let own = self.ownProfile, own.access?.managed == true, own.grant != nil {
                                // The original bookmark could not be reopened on this Mac.
                                try await self.edit(.clearFolder, profile:own)
                                self.warning = "Select this folder again."
                            }
                        }
                    } catch is CancellationError { }
                    catch {
                        if generation == self.epoch { self.warning = "Device unavailable. Check access and reconnect." }
                    }
                }
                await registration.waitForNextPoll()
            }
        }
        fileRootsStarted = true
        AppleFileRoots.shared.start(workspace: id, device: device, protected: { [weak self] in self?.protected }) {
            [weak self, weak workspace] in
            guard let self, let workspace, self.epoch == generation, !workspace.isConnectionBusy,
                  workspace.currentWorkspaceID == id, workspace.deviceID == device else {
                throw CancellationError()
            }
            let payload = ComponentJSON.object(["action": .string("appleGrants"), "workspaceID": .string(id.uuidString),
                                                "profiles": .array(AppleFileVault.profiles.map(ComponentJSON.string))])
            return try await workspace.authenticated().post(["components", "manage"], body: payload)
        }
    }

    private func startRemoteProjectEdits(_ workspace: Workspace) {
        guard !workspace.isLocalMode, !workspace.isPreview, let client = try? workspace.authenticated(),
              client.requests != nil, client.credential?.deviceID == device,
              client.endpoint.url.scheme == "https", !client.endpoint.isLoopback else { return }
        let generation = epoch
        projectEdits = RemoteProjectEditBridge(current: { [weak self] in
            guard let self, self.epoch == generation, self.pairedEditor(client), !self.changingAccess,
                  let revision = self.ownProfile?.access?.fileVersion else { return nil }
            return .init(scope: self.remoteEditScope, revision: revision,
                         enabled: self.workspace?.canChooseEditFolderHere == true)
        }, send: { request in
            try await client.post(["project-edit-device"], body: request)
        })
        projectEdits?.start()
    }

    private var remoteEditScope: RemoteProjectEditVault.Scope {
        .init(workspace: workspaceID, target: device, support: support, protected: protected)
    }

    private func pairedEditor(_ client: ServerClient) -> Bool {
        guard let workspace, !workspace.isLocalMode, !workspace.isPreview,
              ChatSession(workspace) != nil, workspace.currentWorkspaceID == workspaceID,
              workspace.deviceID == device, client.credential?.deviceID == device,
              client.endpoint.url.scheme == "https", !client.endpoint.isLoopback,
              let active = try? workspace.authenticated(), client.belongsToSameLease(as: active),
              let host = board.host, host != device, let profile = ownProfile,
              profile.online, profile.verifiedHost != true, profile.access?.managed == true
        else { return false }
        return true
    }

    func saveRemoteEditFolder(_ url: URL, for prompt: ResourcePrompt, expected: ComponentFilePin) async throws -> String {
        let generation = epoch
        guard let client = try workspace?.authenticated(), pairedEditor(client),
              workspace?.canChooseEditFolderHere == true, prompt.target == device,
              let revision = ownProfile?.access?.fileVersion else { throw CancellationError() }
        let name = try await RemoteProjectEditVault.shared.save(url, prompt: prompt, expected: expected,
                                                               scope: remoteEditScope)
        try Task.checkCancellation()
        guard generation == epoch, pairedEditor(client), workspace?.canChooseEditFolderHere == true,
              revision == ownProfile?.access?.fileVersion else { throw CancellationError() }
        return name
    }

    private func startAppleServices(_ workspace: Workspace, id: UUID, device: UUID) {
        guard let client = try? workspace.authenticated(), client.credential?.deviceID == device,
              client.requests != nil else { return }
        let registry: AppleServiceRegistry
        #if DEBUG
        registry = workspace.testingAppleRegistry?() ?? AppleServiceRegistry(AppleDesktopAdapters.make())
        #else
        registry = AppleServiceRegistry(AppleDesktopAdapters.make())
        #endif
        apple = AppleDesktopBridge(workspace: id, device: device, registry: registry,
            connected: { [weak workspace] in
                guard let workspace, !workspace.isConnectionBusy, workspace.currentWorkspaceID == id,
                      workspace.deviceID == device, let active = try? workspace.authenticated() else { return false }
                return client.belongsToSameLease(as: active)
            }, send: { request in
                do { return try await client.post(["apple-bridge"], body: request) }
                catch ServerError.response(404, _), ServerError.response(426, _) {
                    throw AppleDesktopBridge.TransportFailure.incompatible
                } catch ServerError.response(409, _) {
                    throw AppleDesktopBridge.TransportFailure.staleSession
                }
            })
        apple?.start()
    }

    // Give a cold local registration a bounded head start. The message itself carries
    // the sender description even when registration is delayed or unsupported.
    func prepareMessage() async throws {
        let generation = epoch
        for _ in 0..<20 where waitingForHostProof && board.host != device {
            try await Task.sleep(for:.milliseconds(40))
            guard generation == epoch else { throw CancellationError() }
        }
        waitingForHostProof = false
    }

    private func restore(_ grant:FolderGrant) {
        do {
            guard let bytes = try keys.read(account:key) else { throw DeviceFolder.Failure.changed }
            let old = try JSONDecoder().decode(Bookmark.self,from:bytes)
            guard grant.device == device, grant.workspace == workspaceID, old.generation == grant.version else {
                throw DeviceFolder.Failure.changed
            }
            var stale = false
            let url = try URL(resolvingBookmarkData:old.bookmark,options:[.withoutUI,.withoutMounting],relativeTo:nil,
                              bookmarkDataIsStale:&stale)
            guard !stale else { throw DeviceFolder.Failure.changed }
            if url.startAccessingSecurityScopedResource() { scopedURL = url }
            folder = try DeviceFolder(restoring:url,stamp:old.stamp,grant:grant,protected:protected)
        } catch {
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = nil
            warning = "Select this folder again."
        }
    }

    private func call(_ request:DeviceCall) async throws -> DeviceReply {
        guard let workspace, workspace.currentWorkspaceID == workspaceID, workspace.deviceID == device,
              !workspace.isConnectionBusy || request.action == .poll else { throw CancellationError() }
        let expected = epoch
        let reply:DeviceReply = try await workspace.authenticated().post(["device-files"],body:request)
        guard expected == epoch, !Task.isCancelled else { throw CancellationError() }
        guard (reply.board.accessSequence ?? 0) >= (board.accessSequence ?? 0) else {
            // An unrelated edit on a peer may advance the board while a folder
            // publication is returning. Keep the newer snapshot and compare
            // the exact published grant before saving our bookmark.
            if request.action == .access || request.action == .setAlias { return DeviceReply(board) }
            throw CancellationError()
        }
        board = reply.board
        if let own = ownProfile, own.access?.managed == true {
            if own.systemGrant != systemGrant {
                systemGrant = own.systemGrant
                UserDefaults.standard.set(systemGrant?.uuidString, forKey:systemKey)
            }
            enabled = own.enabled
            if let folder, folder.grant != own.grant { releaseFolder() }
        }
        return reply
    }

    private func register(prove:Bool = false) async throws {
        var request = DeviceCall(.register,workspace:workspaceID)
        let expected = epoch
        if prove {
            guard let workspace, workspace.isLocalMode, try workspace.authenticated().endpoint.isLoopback else {
                throw ServerError.invalidAddress
            }
            let proof = try await LocalService.run("desktop-proof",arguments:[workspaceID.uuidString,device.uuidString])
            guard proof.utf8.count == 64, proof.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw ServerError.invalidResponse }
            request.localProof = proof
            request.conditionalHostProof = true
        }
        guard expected == epoch, !Task.isCancelled else { throw CancellationError() }
        request.accessVersion = 1
        let managed = ownProfile?.access?.managed == true
        request.profile = DeviceProfile(device,alias:ownProfile?.alias ?? "",enabled:enabled,
                                        grant:managed ? nil : folder?.grant,description:.current)
        request.profile?.folderPaging = true
        if !managed { request.profile?.systemGrant = systemGrant }
        _ = try await call(request)
    }

    private func answer(_ probe: SystemProbe) async throws {
        // Answer only the current workspace grant for this exact device.
        guard probe.grant == systemGrant, (1...16).contains(probe.tickets.count),
              board.profiles.first(where:{ $0.id == device })?.systemGrant == probe.grant else { return }
        let expected = epoch
        let sample = await sampler.read(grant:probe.grant)
        guard expected == epoch, probe.grant == systemGrant, !Task.isCancelled else { return }
        var reply = DeviceCall(.poll, workspace:workspaceID)
        reply.systemDelivery = SystemDelivery(probe:probe, sample:sample)
        _ = try await call(reply)
    }

    private func answer(_ probe: FolderPageProbe) async throws {
        guard enabled, !changingAccess, let folder, folder.grant == ownProfile?.grant,
              probe.query.target == device, probe.query.workspace == workspaceID,
              probe.query.matches(folder.grant), workspace?.isConnectionBusy == false else { return }
        let generation = epoch
        let protected = protected, ledger = ledger
        let page = try? await Task.detached(priority: .userInitiated) {
            try folder.page(probe, protected: protected, ledger: ledger)
        }.value
        guard generation == epoch, !Task.isCancelled, enabled, !changingAccess,
              self.folder?.grant == folder.grant, ownProfile?.grant == folder.grant else { return }
        var delivery = DeviceCall(.deliverFolderPage, workspace: workspaceID)
        delivery.pageID = probe.id
        delivery.page = page
        _ = try await call(delivery)
    }

    func browse(_ query: FolderPageQuery) async throws -> FolderPage {
        guard query.workspace == workspaceID, let profile = board.profiles.first(where: { $0.id == query.target }),
              profile.available, profile.folderPaging == true, let grant = profile.grant, query.matches(grant)
        else { throw DeviceFolder.Failure.changed }
        var request = DeviceCall(.browseFolder, workspace: workspaceID)
        request.pageQuery = query
        let reply = try await call(request)
        guard let page = reply.page, page.probe.requester == device, page.probe.query == query,
              page.probe.rechecking == nil, page.entries.count <= 64,
              board.profiles.contains(where: { $0.id == query.target && $0.available && $0.grant == grant })
        else { throw DeviceFolder.Failure.changed }
        return page
    }

    private var ownProfile: DeviceProfile? { board.profiles.first { $0.id == device } }

    private func releaseFolder() {
        folder = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        try? keys.delete(account:key)
    }

    private func edit(_ action: DeviceAccessEdit.Action, profile: DeviceProfile,
                      chat: Chat? = nil, folder: FolderGrant? = nil) async throws {
        guard let access = profile.access else { throw ServerError.invalidResponse }
        var request = DeviceCall(.access, workspace:workspaceID)
        request.edit = .init(action, target:profile.id,
            revision:action.monitoring ? access.monitorVersion : access.fileVersion, chat:chat, folder:folder)
        _ = try await call(request)
    }

    func allowSystemSampling(_ enabled: Bool, on profile: DeviceProfile) async {
        await change(enabled ? .monitorOn : .monitorOff, on:profile)
    }

    func change(_ action: DeviceAccessEdit.Action, on profile: DeviceProfile, chat: Chat? = nil) async {
        guard workspace != nil, !changingAccess else { return }
        let generation = epoch
        changingAccess = true
        defer { if generation == epoch { changingAccess = false } }
        do {
            if profile.access == nil && profile.id == device {
                // Local controls on earlier servers still use self-registration.
                switch action {
                case .monitorOn, .monitorOff:
                    systemGrant = action == .monitorOn ? UUID() : nil
                    UserDefaults.standard.set(systemGrant?.uuidString, forKey:systemKey)
                case .filesOn: enabled = true
                case .filesOff: enabled = false; releaseFolder()
                case .clearFolder: releaseFolder()
                default: throw ServerError.invalidResponse
                }
                try await register()
            } else {
                try await edit(action, profile:profile, chat:chat)
            }
            warning = nil
        } catch {
            guard generation == epoch else { return }
            switch error {
            case ServerError.response(409,_): warning = "Access changed or expired. Check the target device and try again."
            case ServerError.response(426,_): warning = "Update Aides on the target Mac to manage its access."
            case ServerError.response(503,_):
                registration.retry()
                warning = "Device unavailable. Check access and reconnect."
            default: warning = "Device unavailable. Check access and reconnect."
            }
        }
    }

    func saveAlias(_ draft: DeviceAliasDraft) async -> Bool {
        guard workspace != nil,
              let request = draft.request(workspace: workspaceID, board: board) else { return false }
        let generation = epoch
        do {
            let reply = try await call(request)
            guard let result = reply.board.aliases?.first(where: { $0.id == draft.original.id }),
                  result.revision != draft.original.revision, result.value == draft.value.trimmed,
                  result.editor == device else { throw ServerError.invalidResponse }
            return true
        } catch {
            // Never replay an unconfirmed write. Read the latest revision through
            // the normal poller, without intercepting file or monitoring probes.
            if generation == epoch { registration.retry() }
            return false
        }
    }

    static func folderPanel(scope: String, replacing: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = L10n.text("Share file names")
        panel.message = [scope,
            L10n.text("Share file names in this chat’s area and project. Reading or changing files requires a separate plan."),
            replacing ? L10n.text("Choosing another folder replaces the shared folder on this device and cancels its unfinished plans.") : nil
        ].compactMap { $0 }.joined(separator: "\n")
        return panel
    }

    static func canChoose(_ chat: Chat, current: Chat?, profile: DeviceProfile?, request: UUID?,
                          now: Date = .now) -> Bool {
        guard let current, current.id == chat.id, current.archivedAt == nil,
              current.areaID == chat.areaID, current.projectID == chat.projectID,
              let profile, profile.access == nil || profile.access?.managed == true else { return false }
        guard let pending = profile.access?.pending else { return request == nil }
        return pending.matches(current) && pending.expires > now && request == profile.access?.fileVersion
    }

    func choose(_ chat: Chat, request: UUID?, owner: WorkspacePresentation) async {
        guard !changingAccess, let parent = owner.window, parent.attachedSheet == nil else { return }
        guard let workspace, let session = ChatSession(workspace), let own = ownProfile,
              Self.canChoose(chat, current: workspace.state.chats.first { $0.id == chat.id },
                             profile: own, request: request) else {
            warning = "Access changed or expired. Check the target device and try again."
            return
        }
        let generation = epoch
        changingAccess = true
        defer {
            if generation == epoch { changingAccess = false; folderPanel = nil }
        }
        let path = [workspace.state.areas.first { $0.id == chat.areaID }?.name,
                    workspace.state.projects.first { $0.id == chat.projectID }?.name, chat.title]
            .compactMap { $0 }.joined(separator: " → ")
        let scope = workspace.deviceLabel(device) + "\n" + path
        let panel = Self.folderPanel(scope: scope, replacing: own.grant != nil)
        folderPanel = panel
        guard await panel.beginSheetModal(for: parent) == .OK, let url = panel.url,
              generation == epoch, owner.window === parent, !Task.isCancelled else { return }
        do {
            guard ChatSession(workspace) == session,
                  ownProfile?.access?.fileVersion == own.access?.fileVersion, ownProfile?.grant == own.grant,
                  Self.canChoose(chat, current: workspace.state.chats.first { $0.id == chat.id },
                                 profile: ownProfile, request: request) else {
                throw ServerError.response(status:409,message:"")
            }
            let next = try DeviceFolder(url:url,workspace:workspaceID,device:device,chat:chat,protected:protected,
                                        version:own.access?.fileVersion ?? UUID())
            let record = Bookmark(bookmark:try url.bookmarkData(),stamp:next.rootStamp,generation:next.grant.version)
            if own.access != nil {
                try await edit(.publishFolder, profile:own, chat:chat, folder:next.grant)
                guard generation == epoch, ChatSession(workspace) == session,
                      ownProfile?.grant == next.grant else { throw CancellationError() }
            }
            try keys.save(JSONEncoder().encode(record),account:key)
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = url.startAccessingSecurityScopedResource() ? url : nil
            folder = next
            enabled = true
            if own.access == nil { try await register() }
            if generation == epoch { warning = nil }
        } catch {
            guard generation == epoch else { return }
            if error is ServerError || error is CancellationError {
                warning = "Access changed or expired. Check the target device and try again."
            } else {
                warning = "Select a private folder outside Aides data."
            }
        }
    }

    func propose(_ turn: DeviceTurn, grant: FolderGrant, action: FileAction, source: String,
                 name: String, artifact: UUID?, page: FolderPage?) async -> Bool {
        guard grant.workspace == workspaceID, !registration.readFailed,
              !board.tickets.contains(where: { DeviceFilePlanPresentation.blocksNewPlan($0, run: turn.id) }),
              let target = board.profiles.first(where: { $0.id == grant.device }),
              target.grant == grant, target.available else { return false }
        let usesPage = target.folderPaging == true && [.read, .rename, .organize].contains(action)
        var request = DeviceCall(usesPage ? .planFromPage : .plan, workspace: workspaceID)
        if usesPage {
            guard let probe = page?.probe, probe.requester == device, probe.query.chat == turn.chat,
                  probe.query.matches(grant) else { return false }
            request.pageID = probe.id
        }
        request.run = turn.id
        request.target = grant.device
        request.grant = grant.version
        request.operation = action
        request.source = source
        request.name = name
        request.artifact = artifact
        return await submit(request)
    }

    private func request(_ action:DeviceCall.Action,_ t:FileTicket, approve:Bool = true) -> DeviceCall {
        var call = DeviceCall(action,workspace:workspaceID)
        call.decision = OperationDecision(id:t.id,fingerprint:t.fingerprint,sequence:t.sequence,approve:approve)
        call.dispatch = t.dispatch
        return call
    }

    func decide(_ t:FileTicket,_ action:DeviceCall.Action,approve:Bool = true) async {
        await submit(request(action,t,approve:approve))
    }

    func readOnce(_ ticket:FileTicket) async -> String? {
        do {
            let reply = try await call(request(.view,ticket))
            guard let data = reply.data, reply.board.tickets.contains(ticket) else { throw DeviceFolder.Failure.changed }
            warning = nil
            return String(decoding:data,as:UTF8.self)
        } catch is CancellationError { return nil }
        catch {
            warning = "The plan changed or access expired. Review the device and folder."
            return nil
        }
    }

    @discardableResult private func submit(_ request:DeviceCall) async -> Bool {
        do {
            _ = try await call(request)
            warning = nil
            return true
        } catch is CancellationError { }
        catch {
            warning = request.action == .planFromPage
                ? "Couldn’t preview this selection. Check the folder and select the files again."
                : "The plan changed or access expired. Review the device and folder."
        }
        return false
    }

    private func executeNext() async throws {
        guard let folder, var ticket = board.tickets.first(where:{
            $0.basis.target == device && $0.basis.generation == folder.grant.version && [.approved,.dispatched].contains($0.status)
        }) else { return }
        let generation = epoch
        if ticket.status == .approved {
            let result = try await call(request(.claim,ticket))
            guard let current = result.board.tickets.first(where:{ $0.id == ticket.id }) else { return }
            ticket = current
        }
        guard let i = ticket.outcomes.firstIndex(of:.ready) else { return }
        var check = request(.check,ticket)
        check.index = i
        let result = try await call(check)
        guard generation == epoch, enabled, self.folder?.grant == folder.grant,
              workspace?.isConnectionBusy == false, result.board.tickets.contains(ticket),
              ticket.status == .dispatched, ticket.dispatch != nil else { return }
        var receipt = request(.receipt,ticket)
        receipt.index = i
        do {
            let (outcome,data) = try folder.execute(ticket,index:i,payload:result.data,protected:protected,ledger:ledger)
            receipt.outcome = outcome.result
            receipt.digest = outcome.digest
            receipt.data = data
        } catch { receipt.outcome = .unknown }
        _ = try await call(receipt)
    }
}
