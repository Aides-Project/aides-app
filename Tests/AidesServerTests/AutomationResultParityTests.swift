import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AutomationResultParityTests {
    typealias Fixture = AutomationAuthorizationTests.Fixture

    @Test(arguments: [false, true])
    func savedBusinessResultAndSummarySurviveHandoff(reverse: Bool) async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let creator = reverse ? f.creator.id : f.host.id
        let operatorID = reverse ? f.host.id : f.creator.id
        let reader = f.manager.id
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
        try await f.service.store.update { $0.app.models.append(model) }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        func manage(_ fields: [String:CJ], as actor: UUID) async throws -> CJ {
            var payload = fields
            payload["workspaceID"] = .id(f.workspace)
            payload["hostCapabilities"] = HostCapability.advertisement
            let stamp = try await gateway.manage(.object(["action":.string("revision")]), device: actor, service: f.service)
            payload["revision"] = stamp["revision"]
            return try await gateway.manage(.object(payload), device: actor, service: f.service)
        }
        let catalog: [String:CJ] = ["action":.string("catalog"), "area":.id(f.binding.area)]
        let runtime = ModelGateway(host:f.service.host, store:f.service.store, chatGPT:f.service.chatGPT,
                                   localModels:f.service.localModels, client:ModelClient())
        for summarize in [false, true] {
            var body = f.request
            body["trigger"] = .string("manual")
            if summarize { body["model"] = .id(model.id) }
            _ = try await manage(body, as: creator)
            let id = try #require(await f.service.store.snapshot().components.rules.keys.first)
            let run: [String:CJ] = ["action":.string("runRule"), "rule":.id(id), "requestID":.id(UUID())]
            // No creator process or heartbeat is present. The host dispatcher
            // executes once, and a third paired reader can reconcile the request.
            #expect(try await manage(run, as: operatorID)["status"] == .string("queued"))
            #expect(try await manage(run, as: reader)["status"] == .string("duplicate"))
            try await f.service.automationTick(gateway: runtime)
            let state = await f.service.store.snapshot()
            let raw = try #require(state.components.rules[id])
            let value = try #require(raw["result"])
            #expect(raw["status"] == .string("completed"))
            #expect(raw["spent"] == .int(1) && raw["executor"] == .id(f.host.id))
            #expect(raw["events"]?.list.first?["requestedBy"] == .id(operatorID))
            #expect(raw["modelCalls"] == .int(summarize ? 1 : 0))
            #expect(summarize ? value.stringValue != nil : value.objectValue != nil)
            #expect(state.automationProjection(raw)?["result"] == nil)
            #expect(state.automationProjection(raw, device: UUID())?["result"] == nil)
            for actor in [reader, operatorID, creator] {
                let row = try #require(try await manage(catalog, as: actor)["rules"]?.list.first)
                #expect(row["result"] == value)
                #expect(row["lock"] == nil && row["workspaceResultPin"] == nil && row["events"] == nil)
            }
            let restored = try await AidesService(host: f.service.host)
            let after = await restored.store.snapshot()
            let saved = try #require(after.components.rules[id])
            #expect(after.automationProjection(saved, device: reader)?["result"] == value)
            #expect(after.app.metrics.requests == (summarize ? 1 : 0))
            #expect(after.components.datasets[f.dataset]?.revision == state.components.datasets[f.dataset]?.revision)
            #expect(saved["spent"] == .int(1))
            let pause: [String:CJ] = ["action":.string("pauseRule"), "rule":.id(id), "enabled":.bool(false)]
            _ = try await manage(pause, as: reader)
            #expect(try await manage(catalog, as: operatorID)["rules"]?.list.first?["result"] == nil)
            var resume = pause
            resume["enabled"] = .bool(true)
            _ = try await manage(resume, as: operatorID)
            let resumed = try #require(try await manage(catalog, as: creator)["rules"]?.list.first)
            #expect(resumed["enabled"] == .bool(true) && resumed["result"] == nil)
            #expect(resumed["approvedBy"] == .id(operatorID))
            _ = try await manage(["action":.string("removeRule"), "rule":.id(id)], as: reader)
            #expect(try await manage(catalog, as: creator)["rules"]?.list.isEmpty == true)
            #expect(await f.service.store.snapshot().automationProjection(raw, device: reader)?["result"] == nil)
        }
    }

    @Test func oldResultsAndChangedAuthorizationFailClosed() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        var body = f.request
        body["trigger"] = .string("manual")
        try state.editAutomation(.object(body), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        let run = CJ.object(["action":.string("runRule"), "rule":.id(id), "requestID":.id(UUID())])
        _ = try state.enqueueAutomation(run, device: f.host.id, now: .now)
        let event = try #require(try state.claimAutomation(id, now: .now)?.current)
        let value = CJ.object(["count":.int(3)])
        try state.finishAutomation(id, event: event, result: value)
        let raw = try #require(state.components.rules[id])
        let reader = f.manager.id
        #expect(state.automationProjection(raw, device: reader)?["result"] == value)
        var legacy = state
        var original = try #require(raw.objectValue)
        original["workspaceResultPin"] = nil
        let old = CJ.object(original)
        legacy.components.rules[id] = old
        #expect(legacy.automationProjection(old, device: f.creator.id)?["result"] == value)
        #expect(legacy.automationProjection(old, device: reader)?["result"] == nil)
        #expect(legacy.automationProjection(raw, device: reader)?["result"] == nil)
        func denied(_ change: (inout ServerState) -> Void) {
            var revoked = state
            change(&revoked)
            #expect(revoked.automationProjection(raw, device: reader)?["result"] == nil)
        }
        denied { $0.workspaceID = UUID() }
        denied { $0.app.devices.removeAll { $0.id == reader } }
        denied { $0.components.pausedAreas = [f.binding.area] }
        denied { $0.components.datasets[f.dataset] = nil }
        denied { $0.components.settings[f.binding.id] = nil }
        denied { $0.bindings?[0].version += 1 }
        denied { $0.bindings?[0].generation = UUID() }
        denied { $0.bindings?[0].enabled = false }
        denied { $0.uninstallComponent(f.binding.component) }
    }
}
