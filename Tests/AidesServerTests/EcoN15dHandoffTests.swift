#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil &&
    ProcessInfo.processInfo.environment["AIDES_TEST_TRAVEL_ARCHIVE"] != nil))
struct EcoN15dHandoffTests {
    private func activate(_ fixture: LegacyCalendarFixture, _ id:UUID, in area:UUID) async throws {
        let state = await fixture.f.service.store.snapshot()
        let package = try #require(state.installed?[id.uuidString])
        var input: [String:CJ] = [
            "activationVersion": .int(1), "area":.id(area), "workspaceID":.id(try #require(state.workspaceID)),
            "installation":.id(id), "generation":.id(try #require(package.generation)),
            "version":.string(package.manifest.version), "revision":.int(state.contextRevision ?? 0),
            "presentationVersions":.array(NativePresentation.supported.map(CJ.int)), "intent":.object([:])
        ]
        let preview = try await fixture.call("activationPreview", input)
        input["digest"] = .string(try #require(preview["digest"]?.stringValue))
        input["requestID"] = .id(UUID())
        try await fixture.call("activate",input)
    }

    @Test(arguments: [false,true])
    func declineThenApprove(reverse:Bool) async throws {
        let fixture = try await LegacyCalendarFixture(joined:false)
        defer { fixture.f.cleanup() }
        let f = fixture.f, service = f.service, store = service.store
        let sender = reverse ? f.peer : f.owner
        let reviewer = reverse ? f.owner : f.peer
        let travel = Area(name:"Travel",icon:.airplane,sortOrder:1)
        let chat = Chat(title:"Tokyo",role:.task,areaID:travel.id)
        try await store.update { state in
            state.app.areas.append(travel)
            state.app.chats.append(chat)
            state.app.settings.defaultModelID = f.model.id
            state.revise()
        }
        let archive = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_TRAVEL_ARCHIVE"])
        let bytes = try Data(contentsOf:URL(filePath:archive))
        let install = try await fixture.call("install",["zip":.string(bytes.base64EncodedString()),
            "hostCapabilities":HostCapability.advertisement])
        try await activate(fixture, try install.identifier("installation"), in:travel.id)
        try await activate(fixture, fixture.installation, in:fixture.area)
        // A second same-name calendar in Travel must never replace the owner.
        try await activate(fixture, fixture.installation, in:travel.id)
        let before = await store.snapshot()
        let binding = try #require(before.bindings?.first { $0.area == travel.id && $0.kind == .connector && $0.entry == "itinerary" })
        let plans = try #require(before.components.datasets.values.first {
            $0.area == travel.id && $0.definition["id"] == .string("itinerary")
        }?.id)
        let target = try #require(before.components.datasets.values.first { $0.area == fixture.area }?.id)
        let trip = UUID()
        let departure = CJ.object([
            "id":.id(UUID()),"trip":.id(trip),"version":.int(1),"kind":.string("booking"),
            "status":.string("confirmed"),"start":.string("2027-03-12T10:05:00+09:00"),
            "end":.string("2027-03-12T11:05:00+09:00"), "zone":.string("Asia/Tokyo"),
            "endZone":.string("Asia/Tokyo"),"title":.string("Private appointment"),
            "from":.string(""),"to":.string(""),"source":.string("Manual"),
            "code":.string("SECRET-410"),"file":.object([:])])
        let event = try #require(TravelEvent(item:departure,connector:binding.id))
        try await store.update { state in
            state.components.datasets[plans]?.records["trips"] = [
                .object(["id":.id(trip),"title":.string("Tokyo"),"version":.int(1),"archived":.bool(false)])]
            state.components.datasets[plans]?.records["items"] = [departure]
            state.revise()
        }
        let active = await store.snapshot()
        let page = try #require(active.bindings?.first { $0.area == travel.id && $0.kind == .view && $0.entry == "itinerary" })
        let local = try #require(active.bindings?.first { $0.area == travel.id && $0.kind == .connector && $0.entry == "calendar" })
        let foreign = try #require(active.bindings?.first { $0.area == fixture.area && $0.kind == .connector && $0.entry == "calendar" })
        let localSet = try #require(active.components.datasets.values.first {
            $0.area == travel.id && $0.definition["id"] == .string("calendar")
        })
        let proposal = CalendarHandoff(departure:event,revision:localSet.revision)
        func pin(_ state:ServerState, _ destination:ComponentBinding, _ input:CJ) throws -> String {
            try TravelCalendarHandoff.localPin(travel:binding,calendar:destination,page:page,input:input,state:state)
        }
        let grant = try pin(active,local,proposal.commit)
        #expect(!grant.isEmpty)
        #expect(throws: (any Error).self) { try pin(active,foreign,proposal.commit) }
        var tampered = try #require(event.record.objectValue)
        tampered["title"] = .string("SECRET-410")
        let edit = CJ.object(["revision":.int(localSet.revision),"records":.array([.object(tampered)])])
        #expect(throws: (any Error).self) { try pin(active,local,edit) }
        var lost = active
        lost.components.datasets[plans]?.records["items"] = []
        #expect(throws: (any Error).self) { try pin(lost,local,proposal.commit) }
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        func run(_ claim:ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),registry:fixture.registry).run()
        }
        for allow in [false,true] {
            let input = NewMessage(text:reverse ? "合成行程" : "Synthetic trip",modelID:f.model.id,
                approveCloud:false,cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,
                toolkitResourceID:nil,toolkitMailAccountID:nil,selection:.legacyLookup(f.model, in: await store.snapshot()),requestID:UUID())
            _ = try await service.message(in:chat.id,input:input,deviceID:sender)
            let source = try #require(try await store.claimQueuedReply())
            let pending = await store.snapshot()
            let operations = OperationGateway(registry: fixture.registry)
            let pin = try #require(pending.context.requests[source.run.id])
            let action = AreaHandoffAction.addTravelEvent(reference: event.reference)
            let draft = try TravelCalendarHandoff(reference: event.reference, target: fixture.area,
                                                  request: pin, state: pending)
            let handoffRequest = try operations.legacyProposal(claim: source, in: pending,
                                                               source: draft.source, action: action)
            _ = try await operations.deliverHandoff(handoffRequest, claim: source, store: store)
            let received = await store.snapshot()
            let handoff = try #require(received.handoffs?.records.values.first { $0.sourceTaskID == source.run.id })
            #expect(handoff.targetAreaID == fixture.area)
            #expect(received.agentReceipts(source.run.id).isEmpty)
            let owner = try #require(try await store.claimQueuedReply())
            try #require(owner.run.id == handoff.targetTaskID)
            try #require(await run(owner) == .waiting)
            let details = try await service.operationDetails(owner.run.id,device:reviewer)
            let review = try #require(details.componentReview)
            let visible = String(decoding:try JSONEncoder().encode(review),as:UTF8.self)
            #expect(!visible.contains("SECRET-410") && !visible.contains("Private appointment"))
            #expect(review["review"]?["operation"] == .string("commit"))
            let decision = OperationDecision(id:try review.identifier("operationID"), fingerprint:try review.field("digest"),
                sequence:try #require(details.sequence),approve:allow)
            _ = try await service.decide(owner.run.id,input:decision,device:reviewer)
            if allow {
                let resume = try #require(try await store.claimQueuedReply())
                try #require(await run(resume) == .completed)
            }
            let result = await store.snapshot()
            #expect(result.handoffs?.records[handoff.id]?.status == (allow ? .completed : .declined))
            #expect(result.components.datasets[plans]?.records["items"] == [departure])
            let events = result.components.datasets[target]?.records["events"] ?? []
            #expect(events.count == (allow ? 1 : 0))
            if allow { #expect(events.first?["id"] == event.record["id"]) }
            #expect(result.components.datasets[localSet.id]?.revision == localSet.revision)
            #expect(result.context.calls.isEmpty)
        }
    }
}
#endif
