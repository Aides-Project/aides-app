import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct CalendarHandoffTests {
    func event(day: String = "2040-02-29", time: String = "23:45", zone: String = "Asia/Shanghai") -> CJ {
        .object(["id": .string("real-id"), "version": .int(7), "title": .string("项目例会"),
                 "date": .string(day), "time": .string(time), "timeZone": .string(zone)])
    }

    @Test func civilDatesAndStableFields() throws {
        let move = try CalendarHandoff(event: event(), revision: 15, minutes: 30)
        #expect(move.schedule == event(day: "2040-03-01", time: "00:15"))
        #expect(move.commit == .object(["revision": .int(15), "records": .array([move.schedule])]))
        #expect(move.preview == "2040-02-29 23:45 → 2040-03-01 00:15 Asia/Shanghai")
        let reverse = try CalendarHandoff(event: move.schedule, revision: 16, minutes: -30)
        #expect(reverse.schedule == event())
    }

    @Test func invalidAndAmbiguousTimesReject() throws {
        for input in [event(time: "", zone: ""), event(day: "2041-02-29"), event(time: "25:00"),
                      event(day: "2026-03-08", time: "01:45", zone: "America/New_York"),
                      event(day: "2026-11-01", time: "01:00", zone: "America/New_York"),
                      event(day: "2026-11-01", time: "00:45", zone: "America/New_York")] {
            #expect(throws: (any Error).self) { try CalendarHandoff(event: input, revision: 1, minutes: 30) }
        }
        for delta in [Int.min, -721, 0, 721, Int.max] {
            #expect(throws: (any Error).self) { try CalendarHandoff(event: event(), revision: 15, minutes: delta) }
        }
    }

    @Test func proposalCannotWidenAuthority() throws {
        let move = try CalendarHandoff(event: event(), revision: 15, minutes: 30)
        try move.check(operation: "list", input: move.lookup)
        try move.check(operation: "schedule", input: move.schedule)
        try move.check(operation: "commit", input: move.commit)
        #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "list", input: .object([:])) }
        #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "delete", input: move.commit) }
        for key in ["title", "time", "date", "timeZone", "id", "version", "extra"] {
            var row = try #require(move.schedule.objectValue)
            row[key] = .string("overridden")
            let changed = CJ.object(["revision": .int(15), "records": .array([.object(row)])])
            #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "commit", input: changed) }
        }
        for input in [CJ.object(["revision": .int(16), "records": .array([move.schedule])]),
                      .object(["revision": .int(15), "records": .array([move.schedule, move.original])])] {
            #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "commit", input: input) }
        }
    }
}

#if DEBUG
private final class CalendarHandoffBundle {}

extension CalendarHandoffTests {
    /// Real archived 1.3.0 script, QuickJS helper, paired principals and
    /// durable store. The only synthetic data are the event and conversations.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil),
          arguments: ["approve", "reject", "stale", "revoke", "replace", "expire", "tamper", "missing"])
    func owningCalendarOnly(_ mode: String) async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let service = w.f.service, store = service.store
        let connector = try #require(w.connector)
        let dataset = try await w.call("createDataset", ["area": .id(w.area), "name": .string("Synthetic"),
            "entry": .string("calendar"), "installation": .id(w.installation)]).identifier("dataset")
        let grant = CJ.object(["dataset": .id(dataset), "permissions": .array([.string("read"), .string("manage")])])
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("connector"),
            "entry": .string("calendar"), "id": .id(connector.id), "version": .int(connector.version),
            "operations": .array(["list", "commit", "agenda", "schedule"].map(CJ.string)),
            "slots": .object(["calendar": grant]), "timeZone": .string("UTC")
        ])])
        let travel = Area(name: "旅行", icon: .airplane, sortOrder: 1)
        let chat = Chat(title: "旅行日程", role: .task, areaID: travel.id)
        let row = event(time: "14:00")
        try await store.update { state in
            state.app.areas.append(travel)
            state.app.chats.append(chat)
            state.app.settings.defaultModelID = w.f.model.id
            state.components.datasets[dataset]?.records["events"] = [row]
            state.revise()
        }
        let message = NewMessage(text: "把Coding日历里的项目例会推迟半小时",
                                 modelID: w.f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
                                 computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                                 selection: .legacyLookup(w.f.model, in: await store.snapshot()))
        _ = try await service.message(in: chat.id, input: message, deviceID: w.f.peer)
        let source = try #require(try await store.claimQueuedReply())
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        let operations = OperationGateway(registry: w.registry)
        let proposal = try await operations.calendarHandoff(claim: source, in: store.snapshot(), dataset: dataset)
        _ = try await operations.deliverHandoff(proposal, claim: source, store: store)
        let delivered = await store.snapshot()
        let record = try #require(delivered.handoffs?.records.values.first)
        let task = record.targetTaskID
        #expect(record.status == .delivered && record.sourceTaskID == source.run.id && task != source.run.id)
        #expect(delivered.agentReceipts(source.run.id).isEmpty)
        #expect(delivered.components.datasets[dataset]?.records["events"] == [row])
        let target = try #require(try await store.claimQueuedReply())
        #expect(target.run.id == task && target.chatID != source.chatID)
        let runner = Bundle(for: CalendarHandoffBundle.self).bundleURL.deletingLastPathComponent().appending(path: "AidesComponentRunner")
        let io = ComponentDelivery(testRunnerURL: runner)
        if mode == "missing" {
            try await store.update { state in
                state.handoffs?.records[record.id] = nil
                state.revise()
            }
            #expect(try await AreaHandoffExecution.run(target, gateway: gateway, registry: w.registry, delivery: io) == .failed)
            let result = await store.snapshot()
            #expect(result.components.datasets[dataset]?.records["events"] == [row])
            #expect(result.agentReceipts(task).isEmpty)
            return
        }
        let waiting = try await AreaHandoffExecution.run(target, gateway: gateway, registry: w.registry, delivery: io)
        try #require(waiting == .waiting)
        let pending = await store.snapshot()
        #expect(pending.handoffs?.records[record.id]?.status == .awaitingApproval)
        #expect(pending.agentReceipts(task).count == 1)
        #expect(pending.context.calls.isEmpty)
        let detail = try await service.operationDetails(task, device: w.f.owner)
        let review = try #require(detail.componentReview)
        #expect(review["review"]?["operation"] == .string("commit"))
        #expect(review["review"]?["target"]?.text.contains("14:00 → 2040-02-29 14:30 Asia/Shanghai") == true)
        let vote = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                     sequence: try #require(detail.sequence), approve: mode != "reject")
        if mode == "stale" {
            try await store.update { state in
                state.components.datasets[dataset]?.revision += 1
                state.revise()
            }
            await #expect(throws: (any Error).self) { try await service.decide(task, input: vote, device: w.f.owner) }
        } else {
            _ = try await service.decide(task, input: vote, device: w.f.owner)
            await #expect(throws: (any Error).self) { try await service.decide(task, input: vote, device: w.f.peer) }
            if mode != "reject" {
                let resume = try #require(try await store.claimQueuedReply())
                #expect(resume.run.id == task && resume.owner != target.owner)
                if mode != "approve" {
                    try await store.update { state in
                        switch mode {
                        case "replace":
                            let index = try #require(state.bindings?.firstIndex { $0.id == connector.id })
                            state.bindings?[index].generation = UUID()
                        case "revoke": state.app.devices.removeAll { $0.id == w.f.owner }
                        case "expire", "tamper":
                            var fields = try #require(state.components.receipts[vote.id]?.objectValue)
                            if mode == "expire" { fields["timestamp"] = .int(1) }
                            else {
                                var payload = try #require(fields["payload"]?.objectValue)
                                payload["input"] = .object(["revision": .int(0), "records": .array([row])])
                                fields["payload"] = .object(payload)
                                fields["digest"] = .string(try TaskBasis.fingerprint(CJ.object(payload)))
                            }
                            state.components.receipts[vote.id] = .object(fields)
                        default: break
                        }
                        state.revise()
                    }
                }
                let result = try await AreaHandoffExecution.run(resume, gateway: gateway, registry: w.registry, delivery: io)
                #expect(result == (mode == "approve" ? .completed : .failed))
            }
        }
        let final = await store.snapshot()
        let rows = try #require(final.components.datasets[dataset]?.records["events"])
        #expect(rows.count == 1 && final.agentReceipts(source.run.id).isEmpty)
        #expect(final.agentReceipts(task).count == 1 && final.context.calls.isEmpty)
        #expect(final.handoffs?.records.count == 1)
        if mode == "approve" {
            #expect(rows.first?["version"] == .int(8) && rows.first?["time"] == .string("14:30"))
            #expect(final.handoffs?.records[record.id]?.status == .completed)
            #expect(final.handoffs?.records[record.id]?.receipt == vote.id)
            #expect(final.components.receipts[vote.id]?["status"] == .string("ok"))
            #expect(final.components.receipts[vote.id]?["payload"] == nil)
            #expect(final.app.chats.first { $0.id == target.chatID }?.messages.count == 2)
            #expect(try await store.claimQueuedReply() == nil)
        } else {
            #expect(rows == [row])
            #expect(final.handoffs?.records[record.id]?.status != .completed)
        }
    }
}
#endif
