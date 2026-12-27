#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ActivationPendingRunTests {
    enum Change: CaseIterable, Sendable {
        case wholeArea, member, lastOperation, narrow, leave, uninstall, remove, bind
        case legacyUninstall, legacyRemove
    }

    private func change(_ mode: Change, _ f: ActionFixture) async throws {
        let state = await f.latest()
        let package = try #require(state.installed?[f.binding.component])
        let gateway = OperationGateway(registry: .init(workspace: f.service.host.directory, testImports: true))
        var fields: [String:CJ] = [
            "workspaceID": .id(try #require(state.workspaceID)), "area": .id(f.binding.area),
            "revision": .int(try #require(state.contextRevision))
        ]
        if mode != .wholeArea {
            fields["installation"] = .string(package.storageKey)
            fields["generation"] = .id(try #require(package.generation))
        }
        switch mode {
        case .wholeArea, .member:
            // Exercise the same revocation and post-commit prompt invalidation
            // as host startup without storing obsolete switches in the live schema.
            let revoked = try await f.service.store.update { current -> Set<UUID> in
                if mode == .member {
                    current.components.memberPauses = [f.binding.area:[
                        package.storageKey:.init(paused:true,epoch:UUID())]]
                } else {
                    current.components.pausedAreas = [f.binding.area]
                }
                var operations = Set<UUID>()
                try current.migratePausedComponents(registry: gateway.registry, revoke: { operations = $0 })
                current.contextRevision = (current.contextRevision ?? 0) + 1
                current.context.replyRevision = nil
                current.revise()
                return operations
            }
            if !revoked.isEmpty { await ServiceApprovals.shared.invalidate(f.service.store, operations: revoked) }
            return
        case .leave, .uninstall:
            fields["action"] = .string(mode == .leave ? "leave" : "uninstall")
        case .legacyUninstall, .legacyRemove:
            let edit = ComponentEdit(try #require(state.contextRevision), mode == .legacyUninstall
                ? .uninstall(package.storageKey, [f.binding.area]) : .remove(f.binding.id))
            let (_, cleanup, revoked) = try await f.service.store.update {
                try gateway.applyComponentEdit(edit, device: f.base.peer, state: &$0)
            }
            if !revoked.isEmpty { await ServiceApprovals.shared.invalidate(f.service.store, operations: revoked) }
            try await f.service.finishUninstallCleanup(cleanup)
            return
        case .remove:
            fields["action"] = .string("remove")
            fields["binding"] = .id(f.binding.id)
        case .bind:
            fields["action"] = .string("bind")
            fields["hostCapabilities"] = HostCapability.advertisement
            var raw = try #require(state.components.settings[f.binding.id]?.objectValue)
            raw["id"] = .id(f.binding.id)
            raw["version"] = .int(f.binding.version)
            raw["installation"] = .string(package.storageKey)
            raw["area"] = .id(f.binding.area)
            raw["kind"] = .string("connector")
            raw["entry"] = .string(f.binding.entry)
            raw["operations"] = .array([.string("list")])
            raw["eligible"] = .bool(true)
            fields["binding"] = .object(raw)
        case .lastOperation, .narrow:
            fields["action"] = .string("activationPreview")
            fields["version"] = .string(package.manifest.version)
            fields["activationVersion"] = .int(1)
            fields["hostCapabilities"] = HostCapability.advertisement
            fields["presentationVersions"] = .array(NativePresentation.supported.map(CJ.int))
            fields["intent"] = .object([
                "repair": .bool(true),
                "operations": .object(["work": .array(mode == .narrow ? [.string("list")] : [])])
            ])
            let preview = try await gateway.manage(.object(fields), device: f.base.peer, service: f.service)
            let row = try #require(preview["entries"]?.list.first)
            if mode == .narrow {
                #expect(row["status"] == .string("ready"))
                #expect(row["operations"]?.strings == ["list"])
            } else { #expect(row["shouldDisable"] == .bool(true)) }
            fields["action"] = .string("activate")
            fields["requestID"] = .id(UUID())
            fields["digest"] = preview["digest"]
        }
        _ = try await gateway.manage(.object(fields), device: f.base.peer, service: f.service)
    }

    @Test(arguments: Change.allCases, [true, false])
    func peerRevokesReviewInOneJournalEntry(_ mode: Change, _ approved: Bool) async throws {
        let f = try await ActionFixture(cloud: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let decision = try await f.review(allow: true)
        let task = f.request.taskID
        if approved {
            _ = try await f.service.decide(task, input: decision, device: f.base.owner)
        }
        let before = await f.latest()
        #expect(before.runs.first?.status == (approved ? .queued : .waiting))
        let (start, prior) = try await f.service.store.inspect { _, tx in
            let ledger = TaskLedger(tx)
            return (try ledger.head(), try ledger.summary(task)?.display.sequence)
        }
        try await change(mode, f)
        let after = await f.latest()
        #expect(after.app.revision == before.app.revision + 1)
        #expect(after.context.transitions?.revision == after.app.revision)
        #expect(after.context.replyRevision != after.app.revision)
        #expect(after.runs.first?.status == .cancelled)
        #expect(after.runs.first?.approvedCloud == false)
        #expect(after.components.receipts[decision.id]?["status"] == .string("denied"))
        #expect(after.components.receipts[decision.id]?["payload"] == nil)
        #expect(after.components.receipts[decision.id]?["approved"] == nil)
        #expect(after.components.datasets[f.data]?.revision == 0)
        switch mode {
        case .leave:
            #expect(after.installed?[f.binding.component] != nil)
            #expect(after.componentMembership[f.binding.area]?.contains(f.binding.component) != true)
        case .uninstall, .legacyUninstall:
            #expect(after.installed?[f.binding.component] == nil)
            #expect(after.components.datasets[f.data]?.manager == nil)
        case .remove, .legacyRemove:
            #expect(after.bindings?.contains { $0.id == f.binding.id } != true)
            #expect(after.componentMembership[f.binding.area]?.contains(f.binding.component) == true)
        case .bind:
            #expect(after.components.settings[f.binding.id]?["operations"]?.strings == ["list"])
        default: break
        }
        let (end, event) = try await f.service.store.inspect { _, tx in
            let ledger = TaskLedger(tx)
            return (try ledger.head(), try ledger.summary(task)?.display)
        }
        let previousSequence = try #require(prior)
        #expect(end.generation == start.generation)
        #expect(end.position == start.position + 1)
        #expect(event?.status == .cancelled)
        #expect(event?.sequence == previousSequence + 1)
        await #expect(throws: (any Error).self) {
            try await f.service.decide(task, input: decision, device: f.base.owner)
        }
        let disk = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        #expect(disk.runs.first?.status == .cancelled)
        #expect(disk.components.datasets[f.data]?.revision == 0)
    }

    @Test(arguments: [Change.wholeArea, .member])
    func uncertainDispatchDoesNotRequireASecondWaitingReceipt(_ mode: Change) async throws {
        let f = try await ActionFixture(cloud:true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let decision = try await f.review(allow:true)
        let task = f.request.taskID
        _ = try await f.service.decide(task, input:decision, device:f.base.owner)
        // The remote response was never received. The server still has
        // only its dispatch marker when it migrates the queued task.
        try await f.service.store.update { state in
            var row = try #require(state.components.receipts[decision.id]?.objectValue)
            row["status"] = .string("dispatching")
            row["approved"] = nil
            state.components.receipts[decision.id] = .object(row)
        }
        try await change(mode, f)
        let after = await f.latest()
        #expect(after.runs.first?.status == .waiting && after.runs.first?.error == "componentUnknown")
        #expect(after.components.receipts[decision.id]?["status"] == .string("unknown"))
        #expect(after.components.receipts[decision.id]?["payload"] == nil)
        let detail = try await f.service.operationDetails(task, device:f.base.peer)
        #expect(detail.decisionStatus == "unknown" && detail.componentReview?["operationID"] == .id(decision.id))
        await #expect(throws:(any Error).self) { try await f.service.decide(task, input:decision, device:f.base.peer) }
        let claimed = try await f.service.store.claimQueuedReply()
        #expect(claimed == nil)
        #expect(after.components.datasets[f.data]?.revision == 0)
    }

    @Test(arguments: Change.allCases)
    func changedBindingPreservesUncertainDispatchAndOtherReviews(_ mode: Change) async throws {
        let f = try await ActionFixture(cloud: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let decision = try await f.review(allow: true)
        let sent = UUID(), uncertain = UUID(), other = UUID(), serviceTask = UUID()
        let sibling = try await f.service.store.update { state in
            // An independent installation of the same descriptor in another Area.
            let area = Area(name: "Other", icon: .book, sortOrder: 2)
            state.app.areas.append(area)
            try f.registry.install(ActionFixture.archive(), state: &state)
            let key = try #require(state.installed?.keys.first { $0 != f.binding.component })
            state.components.areaMembers?[area.id] = [key]
            let sibling = ComponentBinding(area: area.id, component: key, kind: .connector, entry: f.binding.entry)
            try state.bind(sibling)
            for (id, status) in [(sent,"dispatching"), (uncertain,"unknown"), (other,"waiting")] {
                var row: [String:CJ] = [
                    "binding": .id(id == other ? sibling.id : f.binding.id),
                    "status": .string(status), "payload": .string("synthetic")
                ]
                if id == sent { row["task"] = .id(serviceTask) }
                state.components.receipts[id] = .object(row)
            }
            return sibling.id
        }
        let address = ServiceApprovals.Address(f.service.store, task: serviceTask, device: f.base.owner)
        let prompt = ServiceApprovalPrompt(id: UUID(), operationID: sent, provider: "Synthetic", account: "Test",
            tool: "read", message: "Preview", question: "Proceed?", choices: [
                .init(id: "allow", label: "Once", persistent: false, denies: false)
            ], expiresAt: .now.addingTimeInterval(30))
        let pending = Task { try await ServiceApprovals.shared.ask(prompt, at: address, check: {}) }
        defer { pending.cancel() }
        for _ in 0..<200 {
            if await ServiceApprovals.shared.prompt(at: address) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await ServiceApprovals.shared.prompt(at: address) == prompt)
        try await change(mode, f)
        try #require(await ServiceApprovals.shared.prompt(at: address) == nil)
        #expect(try await pending.value == nil)
        let after = await f.latest()
        #expect(after.bindings?.contains { $0.id == sibling } == true)
        #expect(after.components.receipts[decision.id]?["status"] == .string("denied"))
        #expect(after.components.receipts[other]?["status"] == .string("waiting"))
        #expect(after.components.receipts[other]?["payload"] == .string("synthetic"))
        for id in [sent, uncertain] {
            #expect(after.components.receipts[id]?["status"] == .string("unknown"))
            #expect(after.components.receipts[id]?["payload"] == nil)
        }
    }
}
#endif
