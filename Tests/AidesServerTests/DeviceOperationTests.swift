import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DeviceOperationTests {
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
        board.profiles = [.init(owner,alias:"SECRET_ALIAS",enabled:true),.init(other.id,alias:"SECRET_ALIAS",enabled:true)]
        f.state.devices = board
        let policy = Policy()
        let turn = try policy.resolveTurn(request,text:"List files on this Mac",selected:nil,cloud:false,in:f.state)
        #expect(turn.target == owner && turn.origin == owner && turn.host == other.id && !turn.clarify)
        #expect(try policy.resolveTurn(request,text:"List files on SECRET_ALIAS",selected:nil,cloud:false,in:f.state).clarify)
        #expect(try policy.resolveTurn(request,text:"这台电脑",selected:other.id,cloud:false,in:f.state).clarify)
        #expect(try policy.resolveTurn(request,text:"主机",selected:nil,cloud:false,in:f.state).target == other.id)
        request.deviceTurn = turn
        f.state.context.requests[request.taskID] = request
        let input = try ChatContextPreparation.prepare(work:f.work,model:f.model,snapshot:f.state)
        var session = try await TurnSession(request,latest:fixedState(f.state),work:f.work,model:f.model,registry:f.registry,base:input)
        let plan = try session.plan(.reply,model:f.model)
        let text = plan.input.blocks.map(\.text).joined()
        #expect(text.contains("Target: initiator") && !text.contains("SECRET_") && !text.contains(owner.uuidString))
        #expect(session.reads == 0)
    }

    @Test func competingOwnerDecisionsAndStaleScope() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let id = try #require(await service.store.snapshot().workspaceID)
        func register(_ area:UUID?,online:Bool) async throws -> FolderGrant {
            let grant = FolderGrant(workspace:id,device:f.peer,area:area,project:f.project.id,label:"Selected",listing:[])
            var call = DeviceCall(.register,workspace:id)
            call.profile = DeviceProfile(f.peer,alias:"Peer",enabled:true,grant:grant)
            _ = try await service.deviceCall(call,device:f.peer)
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
        heartbeat.profile = DeviceProfile(f.owner,alias:"Studio",enabled:false)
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
