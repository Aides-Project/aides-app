import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DeviceOperationTests {
    @Test func plainReplyRetainsPrivateRoutingFactsWithoutRequestingAReport() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let text = "Give a two-line welcome for a garden tour. Output only those lines."
        let input = NewMessage(text:text,modelID:f.model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil)
        _ = try await service.message(in:f.chat.id,input:input,deviceID:f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run,model:f.model,snapshot:state)
        var session = try await TurnSession(pin,latest:fixedState(state),work:claim.run,model:f.model,
            registry:ComponentRegistry(workspace:service.host.directory),base:base)
        var plan = try session.plan(.reply,model:f.model)
        while try plan.trimOptional() {}
        let facts = try #require(plan.input.blocks.first { $0.citation == DeviceTurn.citation })
        #expect(facts.text.contains("Initiator D1") && facts.text.contains("Workspace host"))
        #expect(plan.input.currentMessage.text == text)
        let rules = plan.input.applicationInstructions
        #expect(rules.contains(ChatContextPreparation.authority) && rules.contains(DeviceTurn.instructions))
        #expect(!rules.contains("failed test") && !rules.contains("label assumptions"))
        #expect(rules.contains("exact formats") && rules.contains("implicit unless"))
        #expect(session.reads == 0)
    }

    @Test(arguments:[false,true]) func ordinaryMessageBeforeRegistration(existingBoard:Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        #expect(await service.store.snapshot().devices == nil)
        if existingBoard { try await service.store.update { $0.devices = DeviceBoard() } }
        let input = NewMessage(text:"哈喽，我现在另外一台设备上和你聊天。你知道我现在是什么设备吗？",modelID:f.model.id,
            approveCloud:false,cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil)
        _ = try await service.message(in:f.chat.id,input:input,deviceID:f.peer)
        var state = await service.store.snapshot()
        state.runs[0].status = .running
        let run = try #require(state.runs.last)
        state.context.requests[run.id]?.attemptID = UUID()
        let pin = try #require(state.context.requests[run.id])
        #expect(pin.deviceTurn?.origin == f.peer)
        #expect(pin.deviceTurn?.action == nil && pin.deviceTurn?.target == nil)
        let base = try ChatContextPreparation.prepare(work:run,model:f.model,snapshot:state)
        var session = try await TurnSession(pin,latest:fixedState(state),work:run,model:f.model,registry:ComponentRegistry(workspace:service.host.directory),base:base)
        let plan = try session.plan(.reply,model:f.model)
        #expect(plan.input.blocks.contains { $0.text.contains("Initiator D1") })
        #expect(session.reads == 0)
    }

    @Test func turnHasOpaqueRolesAndNoDirectoryOrDeviceNames() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        var f = try LookupFixture(root,question:"List files on this Mac")
        var request = f.pin
        let owner = request.deviceID
        let other = PairedDevice(name:"SECRET_DEVICE")
        f.state.app.devices.append(other)
        var board = DeviceBoard()
        board.host = other.id
        board.profiles = [.init(owner,alias:"SECRET_ALIAS"),.init(other.id,alias:"SECRET_ALIAS")]
        f.state.devices = board
        let policy = Policy()
        let turn = try policy.resolveTurn(request, text: "List files on this Mac", selected: owner, cloud: false, in: f.state)
        #expect(turn.target == owner && turn.origin == owner && turn.host == other.id && !turn.clarify)
        #expect(turn.action == nil)
        for text in ["List files on SECRET_ALIAS", "这台电脑", "列出文件，主机", "How much will I save each month?"] {
            let unselected = try policy.resolveTurn(request, text: text, selected: nil, cloud: false, in: f.state)
            #expect(unselected.target == nil && unselected.action == nil && !unselected.clarify)
            #expect(try policy.resolveTurn(request, text: text, selected: owner, cloud: false, in: f.state) == turn)
        }
        #expect(throws: (any Error).self) {
            try policy.resolveTurn(request, text: "this Mac", selected: UUID(), cloud: false, in: f.state)
        }
        // A pre-upgrade task with no turn must not adopt the latest chat entry.
        f.state.devices?.turns = [turn]
        let legacy = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(request))
        #expect(legacy.deviceTurn == nil)
        let oldInput = try ChatContextPreparation.prepare(work:f.work,model:f.model,snapshot:f.state)
        var old = try await TurnSession(legacy,latest:fixedState(f.state),work:f.work,model:f.model,registry:f.registry,base:oldInput)
        let oldPlan = try old.plan(.reply,model:f.model)
        #expect(!oldPlan.input.blocks.contains { $0.citation == DeviceTurn.citation })
        request.deviceTurn = turn
        f.state.context.requests[request.taskID] = request
        let input = try ChatContextPreparation.prepare(work:f.work,model:f.model,snapshot:f.state)
        var session = try await TurnSession(request,latest:fixedState(f.state),work:f.work,model:f.model,registry:f.registry,base:input)
        let plan = try session.plan(.reply,model:f.model)
        let text = plan.input.blocks.map(\.text).joined()
        #expect(plan.trace.restricted == true)
        #expect(text.contains("Target: initiator") && !text.contains("SECRET_") && !text.contains(owner.uuidString))
        #expect(session.reads == 0)
    }

    @Test func competingOwnerDecisionsAndStaleScope() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let id = try #require(await service.store.snapshot().workspaceID)
        func register(_ area:UUID?,online:Bool) async throws -> FolderGrant {
            var call = DeviceCall(.register,workspace:id)
            call.profile = DeviceProfile(f.peer,alias:"Peer")
            let board = try await service.deviceCall(call,device:f.peer).board
            let current = try #require(board.profiles.first { $0.id == f.peer })
            let grant = FolderGrant(version:current.folderRevision,workspace:id,device:f.peer,area:area,
                                    project:f.project.id,label:"Selected",listing:[])
            _ = try await f.editFolder(.publishFolder, current, by: f.peer, chat: f.chat, folder: grant)
            if !online {
                try await service.store.update { state in state.devices?.profiles[0].lastSeen = .distantPast }
            }
            return grant
        }
        await #expect(throws:(any Error).self) { try await register(UUID(),online:true) }
        let grant = try await register(f.chat.areaID,online:false)
        let request = NewMessage(text:"Create folder on this Mac",modelID:f.model.id,approveCloud:false,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil)
        _ = try await service.message(in:f.chat.id,input:request,deviceID:f.peer)
        var plan = DeviceCall(.plan,workspace:id)
        plan.run = await service.store.snapshot().runs.last?.id
        plan.target = f.peer
        plan.grant = grant.version
        plan.name = "Test"
        plan.operation = .folder
        let proposed = try await service.deviceCall(plan,device:f.owner)
        let ticket = try #require(proposed.board.tickets.last)
        let decision = OperationDecision(id:ticket.id,fingerprint:ticket.fingerprint,sequence:ticket.sequence,approve:true)
        var heartbeat = DeviceCall(.register,workspace:id)
        heartbeat.profile = DeviceProfile(f.owner,alias:"Studio")
        for _ in 0..<2 {
            let pulse = try await service.deviceCall(heartbeat,device:f.owner)
            #expect(pulse.board.tickets.last == ticket)
        }
        let wins = await withTaskGroup(of:Int.self) { group in
            for device in [f.peer,f.owner] {
                group.addTask {
                    var call = DeviceCall(.decide,workspace:id)
                    call.decision = decision
                    return (try? await service.deviceCall(call,device:device)) == nil ? 0 : 1
                }
            }
            var total = 0
            for await n in group { total += n }
            return total
        }
        #expect(wins == 1)
        let refreshed = try await service.deviceCall(heartbeat,device:f.owner)
        #expect(refreshed.board.tickets.last?.status == .approved)
        var claim = DeviceCall(.claim,workspace:id)
        claim.decision = .init(id:ticket.id,fingerprint:ticket.fingerprint,sequence:2,approve:true)
        await #expect(throws:(any Error).self) { try await service.deviceCall(claim,device:f.peer) }
        _ = try await register(f.chat.areaID,online:true)
        await #expect(throws:(any Error).self) { try await service.deviceCall(claim,device:f.peer) }
        _ = try await service.revoke(f.peer)
        let replacement = try await service.pair(code:service.host.createInvite(),name:"Peer")
        await #expect(throws:(any Error).self) { try await service.deviceCall(claim,device:replacement.deviceID) }
    }
}

extension DeviceOperationTests {
    @Test func hostProofIsBoundExpiringAndSingleUse() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let id = try #require(await service.store.snapshot().workspaceID)
        let host = service.host
        func register(_ device:UUID, _ proof:String?, as claimed:UUID? = nil) async throws -> DeviceBoard {
            var call = DeviceCall(.register,workspace:id)
            call.profile = .init(claimed ?? device,alias:"Studio",description:.init(family:.book))
            call.profile?.verifiedHost = true // untrusted wire value
            call.localProof = proof
            return try await service.deviceCall(call,device:device).board
        }
        let remote = try await register(f.peer,nil)
        #expect(remote.host == nil && remote.profiles.first?.verifiedHost == false)
        let expired = try host.createDesktopProof(workspace:id,device:f.owner)
        #expect(!host.consumeDesktopProof(expired,workspace:id,device:f.owner,now:.now.addingTimeInterval(65)))
        await #expect(throws:(any Error).self) { try await register(f.owner,expired) }
        let wrong = try host.createDesktopProof(workspace:UUID(),device:f.owner)
        await #expect(throws:(any Error).self) { try await register(f.owner,wrong) }
        await #expect(throws:(any Error).self) { try await register(f.owner,Host.token()) }
        let valid = try host.createDesktopProof(workspace:id,device:f.owner)
        await #expect(throws:(any Error).self) { try await register(f.peer,valid) }
        await #expect(throws:(any Error).self) { try await register(f.peer,valid,as:f.owner) }
        let board = try await register(f.owner,valid)
        #expect(board.host == f.owner)
        await #expect(throws:(any Error).self) { try await register(f.owner,valid) }
        let heartbeat = try await register(f.owner,nil)
        #expect(heartbeat.host == f.owner && heartbeat.profiles.last?.verifiedHost == true)
        let reconnected = try await AidesService(host:host)
        #expect(await reconnected.store.snapshot().devices?.host == f.owner)
        _ = try await service.revoke(f.owner)
        let next = try await service.pair(code:host.createInvite(),name:"Host")
        let rePaired = try await register(next.deviceID,nil)
        #expect(rePaired.host == nil && !rePaired.profiles.contains { $0.id == f.owner })
    }

    @Test func hardwareWhitelistAndLegacyDecode() throws {
        #expect(DeviceDescription.normalize("MacBookPro18,3") == .book)
        #expect(DeviceDescription.normalize("Mac Studio (fixture)") == .studio)
        #expect(DeviceDescription.normalize("Mac99,8") == .mac)
        #expect(DeviceDescription.current.platform == .macOS)
        let future = try JSONDecoder().decode(DeviceDescription.self,
            from:Data(#"{"family":"SECRET_model","platform":"macOS","address":"SECRET_host"}"#.utf8))
        #expect(future.family == nil && future.platform == .macOS)
        let old = DeviceProfile(UUID(),alias:"Mac Studio")
        let decoded = try JSONDecoder().decode(DeviceProfile.self,from:JSONEncoder().encode(old))
        #expect(decoded.description == nil && decoded.verifiedHost == nil)
        let turn = DeviceTurn(id:UUID(),chat:UUID(),origin:old.id,host:nil,target:nil,action:nil,clarify:false,cloud:false)
        let legacy = try JSONDecoder().decode(DeviceTurn.self,from:JSONEncoder().encode(turn))
        #expect(legacy.initiatorInfo == nil && legacy.hostInfo == nil)
        #expect(!legacy.modelFacts(available:false).contains("Mac Studio"))
    }

    @Test func targetRoleAndAvailabilityStayWithinOriginalGrant() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let id = try #require(await service.store.snapshot().workspaceID)
        var reg = DeviceCall(.register,workspace:id)
        reg.localProof = try service.host.createDesktopProof(workspace:id,device:f.owner)
        reg.profile = .init(f.owner,alias:"SECRET_HOST",description:.init(family:.book))
        let profile = try #require(try await service.deviceCall(reg,device:f.owner).board.profiles.first)
        let grant = try await f.selection(profile, name: "SECRET_INBOX")
        let selectedFolder = try await f.editFolder(.publishFolder, profile, by: f.owner, chat: f.chat, folder: grant)
        let input = NewMessage(text:"List files",modelID:f.model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,
            targetDevice:f.owner,senderDescription:.init(family:.book))
        _ = try await service.message(in:f.chat.id,input:input,deviceID:f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let snapshot = await service.store.snapshot()
        let pin = try #require(snapshot.context.requests[claim.run.id])
        let turn = try #require(pin.deviceTurn)
        #expect(turn.origin == f.peer && turn.target == f.owner && turn.host == f.owner)
        let policy = Policy()
        let same = try policy.resolveTurn(pin,text:"Save report",selected:f.owner,cloud:true,
                                         sender:.init(family:.book),hostInfo:.init(family:.book),in:snapshot)
        let facts = same.modelFacts(available:false)
        #expect(facts.contains("D1 (MacBook, macOS)") && facts.contains("host D2 (MacBook, macOS)"))
        #expect(facts.contains("relationship unknown") && facts.contains("Target: workspace host D2"))
        let selected = try policy.resolveTurn(pin, text: "这台电脑", selected: f.owner, cloud: true,
                                               sender: .init(family: .book), hostInfo: .init(family: .book), in: snapshot)
        #expect(selected == same && selected.action == nil)
        let registry = ComponentRegistry(workspace:service.host.directory)
        let base = try ChatContextPreparation.prepare(work:claim.run,model:f.model,snapshot:snapshot)
        var session = try await TurnSession(pin,latest:fixedState(snapshot),work:claim.run,model:f.model,registry:registry,base:base)
        let plan = try session.plan(.reply,model:f.model)
        #expect(try plan.input.reviewableText().contains("available for preview"))
        #expect(try !plan.input.reviewableText().contains("SECRET_"))
        let check = DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:registry)
        try check.validate(snapshot)
        var offline = snapshot
        offline.devices?.profiles[0].lastSeen = .distantPast
        #expect(throws:ApprovalExpired.self) { try check.validate(offline) }
        session.recheckTarget(in:offline)
        session.recheckTarget(in:snapshot)
        let reduced = try session.plan(.reply,model:f.model)
        #expect(try reduced.input.reviewableText().contains("Access unavailable or unknown"))
        reg.localProof = nil
        let heartbeat = try await service.deviceCall(reg,device:f.owner)
        #expect(heartbeat.board.profiles.first?.grant == grant)
        _ = try await f.editFolder(.clearFolder, selectedFolder, by: f.peer)
        let latest = await service.store.snapshot()
        #expect(!turn.hasFileAccess(in:latest,scope:pin.scope))
        var changed = pin
        changed.deviceTurn?.initiatorInfo = .init(family:.mini)
        #expect(throws:StorageError.self) { try changed.validateFormat() }
        #expect(latest.context.requests[claim.run.id]?.deviceTurn == turn)
    }
}
