#if DEBUG && !canImport(MLX)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Plain chat, with only the test's ten in-memory storage connectors installed.
/// The transport hands off the real Responses request body after host dispatch.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_OPERATION_DIRECTORY"] == "synthetic-v4"))
struct AgentDirectoryReplayTests {
    private struct DirectoryReport: Encodable {
        let policy: Int
        let mode: String
        let hints: [Int]
        let defaultTools: Bool
        let event: String
        let invocations: Int
        let returned: Int
        let available: Int
        let deliveredOperations: [String]
    }

    @Test func handoff() async throws {
        let env = ProcessInfo.processInfo.environment
        let session = try OfflineSubagentSession()
        let root = URL(fileURLWithPath: try #require(env["AIDES_SUBAGENT_ROOT"]), isDirectory: true)
        let selected = try JSONDecoder().decode([Int].self, from: Data(try #require(env["AIDES_CATALOGS"]).utf8))
        try #require(selected == Set(selected).sorted() && selected.allSatisfy { (0..<10).contains($0) })
        try #require(session.route == .openai && session.solo && session.scope == nil)
        let mode = try #require(env["AIDES_DIRECTORY_MODE"])
        let event = try #require(env["AIDES_DIRECTORY_EVENT"])
        let messageOnly = mode == "message-only"
        try #require(["nil", "hints", "message-only"].contains(mode))
        try #require(mode == "hints" || selected.isEmpty)
        try #require(event == "none" || (mode == "nil" && ["revoke", "disable"].contains(event)))
        try #require(session.grants == "none" && session.noLookup)

        let home = root.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let host = try AidesServer.Host(environment: [
            "AIDES_DATA_DIR": home.appending(path: "data").path,
            "AIDES_MODEL_CACHE_DIR": home.appending(path: "cache").path
        ], deviceDescription: .init(family: .mini))
        let service = try await SubagentAPI.service(host)
        let owner = try await service.pair(code: host.createInvite(), name: "Owner").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let area = UUID(), chat = UUID()
        _ = try await service.createArea(.init(id: area, name: "Demo", icon: .folder, tint: .blue), deviceID: owner)
        _ = try await service.createChat(.init(title: "Directory", role: .task, projectID: nil, areaID: area, id: chat),
                                         deviceID: owner)
        let saved = try await service.saveCloudKey(.init(apiKey: "offline-subagent-placeholder", replace: false),
                                                   method: .openAIKey, deviceID: owner)
        let connection = try #require(saved.cloudConnections?.first { $0.method == .openAIKey })
        let active = try await service.enableCloudConnection(connection.id, deviceID: owner)
        let model = try #require(active.chatModels.first { $0.connectionID == connection.id && $0.kind == .openAI })
        let route = try #require(ChatModelRoute(model, in: active))
        try await AgentScaleTests().install(10, enabled: 10, perPackage: 100, service: service, area: area,
                                            paged: true, offset: true, titled: true)
        let store = service.store
        let catalogIDs = try await store.update { state -> [UUID] in
            var ids = [UUID]()
            for i in 0..<10 {
                let key = try #require(state.installed?.values.first { $0.manifest.id == "synthetic\(i)" }?.storageKey)
                let index = try #require(state.bindings?.firstIndex { $0.component == key && $0.kind == .connector })
                let binding = try #require(state.bindings?[index])
                let data = try #require(state.components.settings[binding.id]?["dataset"]?.uuid)
                state.bindings?[index].eligible = true
                state.components.datasets[data]?.records["rows"] = (1...3).map {
                    .object(["id": .string("internal-\(i)-\($0)"), "title": .string("Badge-\(i)-\($0)")])
                }
                ids.append(binding.id)
            }
            state.revise()
            return ids
        }
        let before = await store.snapshot()
        let approved = selected.map { catalogIDs[$0] }
        var choice = TurnSelection(revision: before.contextRevision ?? 0)
        choice.modelID = route.modelID
        choice.connectionID = route.connectionID
        choice.credentialRevision = route.credentialRevision
        choice.preferenceRevision = before.app.settings.preferenceRevision
        choice.lookup = false
        if messageOnly { choice.messageOnly = true }
        choice.approved = approved
        let input = NewMessage(inputPolicyVersion: AppState.currentInputPolicy, text: session.question, modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: mode == "nil" ? nil : choice,
            expectedRoute: route, requestID: UUID())
        do {
            _ = try await service.message(in: chat, input: input, deviceID: peer)
        } catch {
            let stopped = await store.snapshot()
            try #require(stopped.runs.isEmpty && stopped.context.calls.isEmpty)
            try session.rejected(.notAdmitted)
            return
        }
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[task])
        try #require(claim.chatID == chat && pin.selection?.agentTools == nil && !pin.permitsSubagents)
        try #require(pin.projectWork == nil && pin.selection?.chatBrowse == nil && pin.deviceID == peer)
        let basis = try #require(pin.basis)
        try #require(basis.selectionPolicy == AppState.currentInputPolicy && basis.defaultTools == !messageOnly)
        try #require(pin.permitsContinuedPlanning == !messageOnly)
        try #require(basis.hostToolOffer == nil && (pin.selection == nil) == (mode == "nil"))
        try #require(pin.selection?.lookup != true && (pin.selection?.messageOnly == true) == messageOnly)
        try #require(Set(basis.selectedConnectors ?? []) == Set(approved))
        try #require(Set(pin.selection?.approved ?? []) == Set(approved))
        let registry = ComponentRegistry(workspace: host.directory)
        let (_, catalog) = try OperationGateway(registry: registry).runCatalog(for: pin, in: state,
                                                                              local: false, checking: nil)
        try #require(catalog.operations.count == (messageOnly ? 0 : 1000))
        try #require(catalogIDs.allSatisfy { basis.permitsAreaTool($0) == !messageOnly })
        try #require(catalog.operations.allSatisfy {
            catalogIDs.contains($0.binding.id) && $0.explicit == approved.contains($0.binding.id) &&
                $0.effects == "read" && !$0.mutatingAction &&
                ReadConditions.pagedList($0) && $0.listFieldNames == ["title"]
        })
        let observed = Mutex([UUID: CJ]())
        let changed = Mutex(false)
        let counts = Mutex((attempted: 0, returned: 0))
        let client = ModelClient(exchange: { request in
            let body = try SubagentAPI.body(request)
            let current = await store.snapshot()
            let rows = current.agentReceipts(task)
            observed.withLock { seen in for (id, row) in rows { seen[id] = row } }
            let progress = try await service.taskProgress(task, after: 0, deviceID: peer)
            let reply = try await session.handoff(body, progress: progress)
            try Task.checkCancellation()
            // Revoke only after the real third menu and its valid read proposal.
            // Return the original reply; validation belongs to the running host.
            if event != "none", case let .text(text) = reply {
                let items = try Lookup.parse(text)
                if let item = items.first, item.op == .read_operation {
                    let frame = try Flagship.Frame(request, expectsStream: false)
                    try #require(items.count == 1 && item.column == "title")
                    try #require(frame.reads.contains {
                        $0.name.hasPrefix("Catalog 7 · Item 0764 ") && $0.handle == item.handle
                    })
                    let priorChange = changed.withLock { $0 }
                    try #require(!priorChange)
                    try await store.update { state in
                        var binding = try #require(state.bindings?.first { $0.id == catalogIDs[7] })
                        try #require(binding.eligible && binding.enabled)
                        if event == "revoke" { binding.eligible = false }
                        else { binding.enabled = false }
                        try state.bind(binding)
                        state.revise()
                    }
                    changed.withLock { $0 = true }
                }
            }
            return try reply.payload()
        }, exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
        let gateway = ModelGateway(host: host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await ListReadProbe.$observe.withValue({ id, step in
            guard task == id else { return }
            switch step {
            case .invoking: counts.withLock { $0.attempted += 1 }
            case .returned: counts.withLock { $0.returned += 1 }
            default: break
            }
        }) {
            await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                               registry: registry, clock: session.clock, useLoop: true).run()
        }
        let end = await store.snapshot()
        let calls = end.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
            .sorted { $0.reservedAt < $1.reservedAt }
        try #require(calls.allSatisfy {
            $0.attemptID == claim.owner.attemptID && $0.modelID == model.id && $0.subagent == nil &&
                ($0.purpose == .lookup || $0.purpose == .reply)
        })
        let plans = calls.filter { $0.purpose == .lookup }.count
        try #require(plans == end.consumedLookups(for: task))
        if messageOnly { try #require(plans == 0) }
        try #require(calls.filter { $0.purpose == .reply }.count <= 1)
        let rows = observed.withLock { seen in
            for (id, row) in end.agentReceipts(task) { seen[id] = row }
            return seen
        }
        let receipts = try rows.map { id, row in
            let binding = try #require(row["binding"]?.uuid)
            let index = try #require(catalogIDs.firstIndex(of: binding))
            try #require(basis.permitsAreaTool(binding) && row["status"] == .string("excerpt"))
            let preview = try #require(row["preview"]?.text)
            try #require(row["resultDigest"] == .string(LocalImport.digest(Data(preview.utf8))))
            return SubagentFixture.Receipt(id: id, package: "Catalog \(index)", status: "excerpt")
        }
        for (key, original) in before.components.datasets {
            let data = try #require(end.components.datasets[key])
            try #require(data.records == original.records && data.revision == original.revision)
        }
        let final = end.chatState(for: peer).chats.first { $0.id == chat }
        let answer = final?.messages.first { $0.id == task && $0.role == .assistant }?.text
        try #require(status != .completed || answer != nil)
        let delivered = try (end.context.traces[task]?.sources ?? []).compactMap { citation -> String? in
            let location = citation.location
            guard location.position.hasPrefix("operation/") else { return nil }
            let op = try #require(catalog.operations.first {
                $0.binding.id == location.id && location.position.hasPrefix("operation/" + $0.id + "/")
            })
            return op.id
        }
        let reads = counts.withLock { $0 }
        try #require(receipts.count <= reads.returned && reads.returned <= reads.attempted)
        try #require(reads.attempted <= plans * LookupLimits.batchSize.upperBound)
        if event != "none" {
            let binding = try #require(end.bindings?.first { $0.id == catalogIDs[7] })
            let applied = changed.withLock { $0 }
            try #require(applied)
            let package = try #require(end.installed?[binding.component])
            try #require(!basis.allows(binding, package: package))
            try #require(binding.eligible == (event != "revoke") && binding.enabled == (event != "disable"))
            try #require(calls.count == 3 && calls.allSatisfy { $0.purpose == .lookup })
            try #require(status != .completed)
        }
        if messageOnly || event != "none" {
            try #require(reads.attempted == 0 && reads.returned == 0)
            try #require(receipts.isEmpty && delivered.isEmpty)
        }
        let directory = DirectoryReport(policy: AppState.currentInputPolicy, mode: mode, hints: selected, defaultTools: basis.defaultTools,
                                        event: event, invocations: reads.attempted, returned: reads.returned,
                                        available: catalog.operations.count, deliveredOperations: delivered)
        try JSONEncoder().encode(directory).write(to: root.appending(path: "directory.json"), options: .withoutOverwriting)
        let progress = try await service.taskProgress(task, after: 0, deviceID: peer)
        try session.finish(.init(taskID: task, status: status, answer: answer, calls: calls, receipts: receipts,
                                 events: progress.events, snapshot: end))
    }
}
#endif
