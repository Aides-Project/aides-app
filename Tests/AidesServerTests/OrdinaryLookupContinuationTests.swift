#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Use real dispatch, copied documents and durable calls. The synthetic
/// subscription transport replies only with handles visible on its current frame.
@Suite(.serialized)
struct OrdinaryLookupContinuationTests {
    enum Scenario: CaseIterable, Sendable {
        case uninterrupted, restart, repeatRead, sameHit, changedSearch
        var window: Int { self == .restart ? 32768 : 16384 }
        var documents: Int {
            switch self {
            case .uninterrupted, .restart: 20
            case .repeatRead, .sameHit, .changedSearch: 1
            }
        }
        var plans: Int {
            switch self {
            case .uninterrupted: 22
            case .restart: 23
            case .repeatRead: 4
            case .sameHit: 4
            case .changedSearch: 4
            }
        }
    }

    private static let question = "Check the numbered bulletins for the latest decision."
    private static func filename(_ number: Int) -> String {
        (number <= 12 ? "Bulletin-" : "Supplement-") + String(number) + ".md"
    }

    private static func content(_ number: Int) -> String {
        "Quartz decision \(number): \(number * 37)."
    }

    private actor Receiver {
        var planning = 0
        var issued = 0
        var lastHandle: String?
        var finalBlocks: [ContextBlock] = []

        func respond(_ request: URLRequest, scenario: Scenario) throws -> String {
            let frame = try Flagship.Frame(request)
            let bytes = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let instructions = try #require(body["instructions"] as? String)
            let wire = String(decoding: bytes, as: UTF8.self)
            #expect(wire.contains(question))
            #expect(!wire.contains("Outside collection"))
            // Check the actual subscription frame, including the final reply.
            let marker = "Frame input ~"
            let end = try #require(instructions.range(of: marker)?.upperBound)
            let fields = instructions[end...].prefix(while: { $0.isNumber || $0 == "/" }).split(separator: "/")
            try #require(fields.count == 2)
            let occupied = try #require(Int(fields[0]))
            let capacity = try #require(Int(fields[1]))
            #expect(occupied > 0 && occupied < capacity && capacity <= scenario.window)
            #expect(instructions.contains("Pre-review snapshot. Elapsed ") && instructions.contains("subscription cost unknown"))
            #expect(instructions.components(separatedBy: marker).count == 2)
            if !Flagship.Frame.isLookup(instructions) {
                try #require(finalBlocks.isEmpty)
                finalBlocks = frame.blocks.filter { $0.kind == .reference }
                let last = try #require(finalBlocks.first { $0.text == content(scenario.documents) })
                return last.text + " [" + last.citation + "]"
            }
            planning += 1
            // Fail a spinning planner explicitly, even if the loop ignores answer.
            try #require(planning <= scenario.plans)
            if planning == 1 {
                #expect(!wire.contains("Quartz"))
                #expect(!frame.offers.contains { $0.name == filename(20) })
                #expect(!instructions.contains("Task usage before this call:"))
                #expect(instructions.contains("Task: 0 prior calls."))
            }
            if planning == 2 || (scenario == .restart && planning == 22) {
                let meter = planning == 2
                    ? "Task usage before this call: 1 sent, 41 input + 12 output tokens reported, 0 pending."
                    : "Task usage before this call: 21 sent, 820 input + 240 output tokens reported, 1 pending."
                #expect(instructions.contains(meter))
                let available = capacity - occupied
                #expect(available > 0 && available < scenario.window)
            }
            if scenario == .changedSearch, planning <= 3 {
                #expect(!wire.contains("Quartz"))
                #expect(wire.components(separatedBy: "list_resources: noMatch").count == planning)
                if planning <= 2 {
                    let topic = planning == 1 ? "Harbor" : "Coastline"
                    return #"{"requests":[{"op":"list_resources","query":"\#(topic)"}]}"#
                }
            }
            let repeatDocument = scenario == .repeatRead || scenario == .sameHit
            if repeatDocument {
                if planning > 1 { #expect(wire.contains(content(issued))) }
                if scenario == .repeatRead && planning > 2 { #expect(wire.contains("No new operation")) }
                if planning == scenario.plans { return #"{"action":"answer"}"# }
            } else {
                if issued == 12 && planning == 13 {
                    try #require(wire.contains("list_resources"))
                    return #"{"requests":[{"op":"list_resources","query":"Supplement"}]}"#
                }
                if issued == scenario.documents {
                    #expect(wire.contains(content(issued)))
                    return #"{"action":"answer"}"#
                }
            }
            let next = repeatDocument ? 1 : issued + 1
            let offer = try #require(frame.offers.first { $0.op == "search_resources" && $0.name == filename(next) })
            if scenario == .restart && next == 20 {
                guard let lastHandle else {
                    self.lastHandle = offer.handle
                    throw ModelExecutionError.unavailable
                }
                #expect(offer.handle != lastHandle)
                #expect(!frame.offers.contains { $0.handle == lastHandle })
            }
            issued = next
            let term = scenario == .sameHit ? ["Quartz", "decision", "Quartz decision"][planning - 1] : "Quartz"
            return #"{"requests":[{"op":"search_resources","handle":"\#(offer.handle)","query":"\#(term)"}]}"#
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: Scenario.allCases)
    func eachNewDocumentCanAdvanceTheSameTask(_ scenario: Scenario) async throws {
        try await exercise(scenario, wallClock: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MEASURE_LOOKUP_CONTINUATION"] == "1"),
          .timeLimit(.minutes(2)))
    func aSingleLiveTurnCanKeepMakingProgressBeyondThirtyFiveSeconds() async throws {
        try await exercise(.uninterrupted, wallClock: true)
    }

    private func exercise(_ scenario: Scenario, wallClock: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                       "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let receiver = Receiver()
        let started = ContinuousClock.now
        let elapsed = Mutex(Duration.zero)
        let clock = wallClock ? LookupClock() : LookupClock(now: { started + elapsed.withLock { $0 } })
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable }, exchangeLines: { request, receive in
            let answer = try await receiver.respond(request, scenario: scenario)
            // Delay the current planning response only. Use the unchanged
            // production clock in the opt-in measurement. A valid provider
            // response can arrive later than the historic 12-second timer.
            if await receiver.finalBlocks.isEmpty {
                if wallClock { try await Task.sleep(for: .seconds(2)) }
                else { elapsed.withLock { $0 += .seconds(scenario == .repeatRead ? 17 : 2) } }
            }
            var bytes = 0
            for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: answer) {
                try await receive(line)
                bytes += line.count
            }
            return bytes
        })
        func open() async throws -> AidesService {
            try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) {
                #","context_window":\#(scenario.window)"#
            }
        }
        let service = try await open()
        let owner = try await service.pair(code: host.createInvite(), name: "Host").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let profile = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(profile.connectionID)
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        let model = try #require(app.chatModels.first { $0.id == profile.id })
        #expect(model.contextLength == scenario.window)
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Check", role: .task, areaID: area.id)
        let audit = ReadAudit(.init(workspace: host.directory))
        let registry = audit.registry
        let ids = try await service.store.update { state -> [UUID] in
            state.app.areas = [area]
            state.app.chats = [chat]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            var binding = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first),
                                           kind: .connector, entry: "documents")
            binding.eligible = true
            try state.bind(binding)
            let docs = try (1...21).map { number in
                let bytes = Data(Self.content(number).utf8)
                let name = number == 21 ? "Outside collection.md" : Self.filename(number)
                let doc = LibraryDocument(binding: binding.id, name: name, digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                return doc
            }
            state.documents = docs
            try state.migrateDocumentCollections(registry: registry)
            state.revise()
            return docs.map(\.id)
        }
        let state = await service.store.snapshot()
        var selection = TurnSelection(revision: try #require(state.contextRevision))
        selection.approved = Array(ids.prefix(20))
        selection.modelID = model.id
        selection.connectionID = connection
        selection.credentialRevision = app.cloudConnection(for: model)?.credentialRevision
        let input = NewMessage(text: Self.question, modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection)
        _ = try await service.message(in: chat.id, input: input, deviceID: peer)
        let first = try #require(try await service.store.claimQueuedReply())
        let id = first.run.id
        let admitted = try #require(await service.store.snapshot().context.requests[id])
        #expect(admitted.basis?.ordinaryToolsVersion == 2 && admitted.permitsContinuedPlanning)
        #expect(admitted.selection?.lookup == false)
        func run(_ claim: ClaimedReply, on current: AidesService) async -> WorkStatus {
            let gateway = ModelGateway(host: host, store: current.store, chatGPT: current.chatGPT,
                                       localModels: current.localModels, client: client)
            return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                      registry: registry, clock: clock, useLoop: true).run()
        }
        var current = service
        var claim = first
        if scenario == .restart {
            try #require(await run(first, on: service) == .waiting)
            try #require(audit.opened == Array(ids.prefix(19)))
            let reopened = try await open()
            let saved = try await reopened.store.inspect { state, tx in
                try TaskLedger(tx).resumeCheckpoint(first, in: state)
            }
            let checkpoint = try #require(saved)
            let pin = try #require(await reopened.store.snapshot().context.requests[id])
            let evidence = try #require(checkpoint.evidence)
            let records = try evidence.checked(for: pin).operations
            #expect(records.count == 20)
            #expect(records.filter { $0.outcome == .hit }.count == 19)
            #expect(!String(decoding: try AppJSON.encoder().encode(checkpoint), as: UTF8.self).contains("Quartz"))
            let page = try await reopened.taskProgress(id, after: 0, deviceID: peer)
            _ = try await reopened.resumeTask(id, after: page.summary?.sequence, deviceID: peer)
            claim = try #require(try await reopened.store.claimQueuedReply())
            #expect(claim.run.id == id && claim.owner.attemptID != first.owner.attemptID)
            current = reopened
        }
        let runStart = ContinuousClock.now
        let status = await run(claim, on: current)
        let duration = runStart.duration(to: .now)
        let final = await current.store.snapshot()
        try #require(status == .completed, "\(final.runs.first?.error ?? "No reply")")
        let plans = await receiver.planning
        #expect(plans == scenario.plans)
        if wallClock {
            #expect(duration > .seconds(35))
            print("ordinaryLookup plans=\(plans) reads=\(audit.opened.count) wallTime=\(duration)")
        } else if scenario == .repeatRead {
            #expect(elapsed.withLock { $0 } == .seconds(17 * scenario.plans))
        } else if scenario.documents == 20 {
            #expect(elapsed.withLock { $0 } > .seconds(35))
        }
        let calls = final.context.calls.values.filter { $0.taskID == id }
        let paid = calls.filter { $0.receivedAt != nil }
        #expect(calls.count == plans + 1 && calls.allSatisfy { $0.dispatchedAt != nil })
        #expect(calls.filter { $0.purpose == .reply }.count == 1)
        #expect(paid.count == plans + 1 - (scenario == .restart ? 1 : 0))
        #expect(final.consumedLookups(for: id) == plans)
        #expect(final.app.metrics.inputTokens == 41 * paid.count)
        #expect(final.app.metrics.outputTokens == 12 * paid.count)
        let refs = await receiver.finalBlocks
        let trace = try #require(final.context.traces[id])
        let expectedIDs = Set(ids.prefix(scenario.documents))
        #expect(Set(trace.sources.filter { $0.kind == .reference }.map(\.location.id)) == expectedIDs)
        #expect(Set(refs.map(\.text)) == Set((1...scenario.documents).map(Self.content)))
        #expect(refs.count == scenario.documents)
        #expect(Set(audit.opened) == expectedIDs)
        #expect(!audit.physicalReads.contains(ids[20]))
        if scenario != .restart {
            #expect(audit.opened.count == (scenario == .sameHit ? 3 : scenario.documents))
        }
        let last = try #require(trace.sources.first { $0.location.id == ids[scenario.documents - 1] })
        let answer = Self.content(scenario.documents) + " [" + last.id + "]"
        #expect(final.app.chats.first?.messages.map(\.text) == [Self.question, answer])
    }
}
#endif
