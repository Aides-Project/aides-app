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
    var targets: [UUID:UUID] = [:]
    var warning: String?
    private(set) var folder: DeviceFolder?
    private(set) var enabled = false
    private(set) var systemGrant: UUID?
    private(set) var updatingSystemGrant = false
    private let sampler = SystemSampler()
    private var systemKey: String { "aides.systemMonitor." + key }
    private(set) var alias = ""
    private var epoch = UUID()
    private var waitingForHostProof = false
    private var workspaceID = UUID()
    private var device = UUID()
    @ObservationIgnored private weak var workspace: Workspace?
    @ObservationIgnored private var worker: Task<Void,Never>?
    @ObservationIgnored private var scopedURL: URL?
    private let keys = LocalKeychain(service:"org.typogalaxy.aides.device-folders")
    private var key: String { workspaceID.uuidString + "/" + device.uuidString }
    private var support: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path:"Library/Application Support") }
    private var protected: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let workspaces = (workspace?.protectedWorkspaces ?? []).flatMap { [$0, $0 + ".model-cache"] }
        return workspaces + ["Aides","Aides Model Cache","Aides Local Workspaces","Aides Desktop","Aides Server Control"]
            .map { support.appending(path:$0).path } + ["Library/Keychains",".ssh",".aws",".gnupg",".config"]
            .map { home.appending(path:$0).path }
    }
    private var ledger: URL { support.appending(path:"Aides Desktop/Receipts/" + key) }

    func stop() {
        worker?.cancel()
        worker = nil
        epoch = UUID()
        waitingForHostProof = false
        workspace = nil
        board = DeviceBoard()
        targets.removeAll()
        alias = ""
        warning = nil
        folder = nil
        enabled = false
        systemGrant = nil
        updatingSystemGrant = false
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }

    func start(_ workspace:Workspace,id:UUID,device:UUID) {
        stop()
        self.workspace = workspace
        self.workspaceID = id
        self.device = device
        systemGrant = UserDefaults.standard.string(forKey:systemKey).flatMap(UUID.init(uuidString:))
        waitingForHostProof = workspace.isLocalMode
        let generation = epoch
        worker = Task { [weak self] in
            var first = true
            var last = Date.distantPast
            while !Task.isCancelled, let self, let workspace = self.workspace, generation == self.epoch {
                if workspace.isConnectionBusy {
                    try? await Task.sleep(for:.milliseconds(80))
                    continue
                }
                do {
                    let poll = try await self.call(.init(.poll,workspace:id))
                    if let probe = poll.systemProbe {
                        try await self.answer(probe)
                    }
                    if first {
                        if let p = self.board.profiles.first(where:{ $0.id == device }) {
                            self.alias = p.alias
                            self.enabled = p.enabled
                            if let grant = p.grant { self.restore(grant) }
                        }
                        first = false
                    }
                    if Date.now.timeIntervalSince(last) >= 15 {
                        let needsProof = workspace.isLocalMode && self.board.host != device &&
                            !self.board.profiles.contains { $0.id == device && $0.verifiedHost == true }
                        if needsProof {
                            // Missing local helper or stale proof must not disable the paired session.
                            do { try await self.register(prove:true) }
                            catch {
                                guard generation == self.epoch, !Task.isCancelled else { return }
                                try await self.register()
                            }
                        } else {
                            try await self.register()
                        }
                        guard generation == self.epoch else { return }
                        self.waitingForHostProof = false
                        last = .now
                    }
                    if self.enabled, self.folder != nil { try await self.executeNext() }
                } catch ServerError.response(404,_) { break }
                catch { if self.epoch == generation && self.enabled { self.warning = "Device unavailable. Check access and reconnect." } }
                try? await Task.sleep(for:.seconds(4))
            }
        }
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
        } catch { warning = "Select this folder again." }
    }

    private func call(_ request:DeviceCall) async throws -> DeviceReply {
        guard let workspace, workspace.currentWorkspaceID == workspaceID, workspace.deviceID == device,
              !workspace.isConnectionBusy || request.action == .poll else { throw CancellationError() }
        let expected = epoch
        let reply:DeviceReply = try await workspace.authenticated().post(["device-files"],body:request)
        guard expected == epoch, !Task.isCancelled else { throw CancellationError() }
        board = reply.board
        return reply
    }

    private func register(prove:Bool = false) async throws {
        var request = DeviceCall(.register,workspace:workspaceID)
        let expected = epoch
        if prove { request.localProof = try await LocalService.run("desktop-proof",arguments:[workspaceID.uuidString,device.uuidString]) }
        guard expected == epoch else { throw CancellationError() }
        request.profile = DeviceProfile(device,alias:alias,enabled:enabled,grant:folder?.grant,description:.current)
        request.profile?.systemGrant = systemGrant
        _ = try await call(request)
    }

    private func answer(_ probe: SystemProbe) async throws {
        // A remote registration cannot turn on this Mac's local permission.
        guard probe.grant == systemGrant, (1...16).contains(probe.tickets.count),
              board.profiles.first(where:{ $0.id == device })?.systemGrant == probe.grant else { return }
        let expected = epoch
        let sample = await sampler.read(grant:probe.grant)
        guard expected == epoch, probe.grant == systemGrant, !Task.isCancelled else { return }
        var reply = DeviceCall(.poll, workspace:workspaceID)
        reply.systemDelivery = SystemDelivery(probe:probe, sample:sample)
        _ = try await call(reply)
    }

    func allowSystemSampling(_ enabled: Bool) async {
        guard workspace != nil, !updatingSystemGrant, enabled != (systemGrant != nil) else { return }
        let generation = epoch
        updatingSystemGrant = true
        systemGrant = enabled ? UUID() : nil
        UserDefaults.standard.set(systemGrant?.uuidString, forKey:systemKey)
        defer { if generation == epoch { updatingSystemGrant = false } }
        do { try await register(); warning = nil }
        catch {
            guard generation == epoch else { return }
            warning = "Device unavailable. Check access and reconnect."
        }
    }

    func configure(alias:String,enabled:Bool,clear:Bool = false) async {
        let previous = self.alias
        let generation = epoch
        self.alias = alias.trimmed
        self.enabled = enabled
        if !enabled || clear {
            folder = nil
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = nil
            try? keys.delete(account:key)
        }
        do { try await register(); warning = nil }
        catch {
            guard generation == epoch else { return }
            self.alias = previous
            warning = "Device unavailable. Check access and reconnect."
        }
    }

    func choose(_ chat:Chat, offset:Int? = nil) async {
        let generation = epoch
        let url:URL
        if offset != nil, let existing = folder?.url { url = existing }
        else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.message = L10n.text("Share file names in this chat’s area and project. Reading or changing files requires a separate plan.")
            guard await panel.begin() == .OK, let chosen = panel.url, generation == epoch else { return }
            url = chosen
        }
        do {
            let next = try DeviceFolder(url:url,workspace:workspaceID,device:device,chat:chat,protected:protected,offset:offset ?? 0)
            let record = Bookmark(bookmark:try url.bookmarkData(),stamp:next.rootStamp,generation:next.grant.version)
            try keys.save(JSONEncoder().encode(record),account:key)
            folder = next
            enabled = true
            try await register()
            warning = nil
        } catch { warning = "Select a private folder outside Aides data." }
    }

    func propose(_ turn:DeviceTurn, target:UUID, action:FileAction, source:String, name:String, artifact:UUID?) async {
        var request = DeviceCall(.plan,workspace:workspaceID)
        request.run = turn.id
        request.target = target
        request.grant = board.profiles.first { $0.id == target }?.grant?.version
        request.operation = action
        request.source = source
        request.name = name
        request.artifact = artifact
        await submit(request)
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

    private func submit(_ request:DeviceCall) async {
        do {
            _ = try await call(request)
            warning = nil
        } catch is CancellationError { }
        catch { warning = "The plan changed or access expired. Review the device and folder." }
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
