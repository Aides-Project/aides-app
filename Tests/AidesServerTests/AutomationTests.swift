import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AutomationTests {
    private struct Fixture {
        let host: AidesServer.Host
        let service: AidesService
        let device = PairedDevice(name: "Scheduler")
        let area = Area(name: "Test", icon: .book, sortOrder: 1)
        let model = ModelProfile(name: "Local test", kind: .mock, endpoint: "", model: "context-fixture")
        let binding: ComponentBinding
        let dataset: UUID

        init() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
            service = try await AidesService(host: host)
            let registry = ComponentRegistry(workspace: host.directory)
            let folder = root.appending(path: "package")
            try FileManager.default.createDirectory(at: folder.appending(path: "connector"), withIntermediateDirectories: true)
            try Data(#"{"schemaVersion":1,"minAidesVersion":"0.5.0","id":"test","name":"Test","version":"1.0.0","connectors":[{"id":"ledger","name":"Ledger","entry":"connector/ledger.json"}]}"#.utf8)
                .write(to: folder.appending(path: "component.json"))
            try Data(#"""
            {"datasets":[{"id":"ledger","name":"Ledger","version":1,"collections":[{"id":"records","schema":{"type":"object","properties":{"id":{"type":"string"}}}}]}],
             "operations":[{"id":"list","name":"List","availability":["automation"],"effects":["read"],
             "input":{"type":"object"},"output":{"type":"object"},"execution":{"adapter":"storage","action":"list","collection":"records"}}]}
            """#.utf8).write(to: folder.appending(path: "connector/ledger.json"))
            let installed = try await service.store.update { [device, area, model] state in
                state.app.devices.append(device)
                state.app.areas.append(area)
                state.app.models.append(model)
                try registry.install(LocalImport(at: folder), state: &state)
                let installation = try #require(state.installed?.keys.first)
                _ = try state.editDataset(.object(["action": .string("createDataset"), "installation": .string(installation),
                    "area": .id(area.id), "entry": .string("ledger"), "name": .string("Synthetic")]), in: registry)
                let dataset = try #require(state.components.datasets.keys.first)
                state.components.datasets[dataset]?.records["records"] = [.object(["id": .string("synthetic-55")])]
                let grant = CJ.object(["installation": .string(installation), "kind": .string("connector"),
                    "entry": .string("ledger"), "area": .id(area.id), "dataset": .id(dataset), "operations": .array([.string("list")])])
                try state.saveBinding(grant, registry: registry)
                return (try #require(state.bindings?.first), dataset)
            }
            binding = installed.0
            dataset = installed.1
        }

        func dispose() { try? FileManager.default.removeItem(at: host.directory.deletingLastPathComponent()) }

        func create(_ trigger: String, summarize: Bool = false, budget: Int = 1) async throws -> UUID {
            var body = ["action": CJ.string("automate"), "name": .string("Synthetic"),
                        "operation": .string("list"), "trigger": .string(trigger), "binding": .id(binding.id),
                        "input": .object([:]), "budget": .int(budget), "timeZone": .string("Australia/Melbourne")]
            if trigger == "schedule" { body["schedule"] = .string("08:00") }
            if summarize { body["model"] = .id(model.id) }
            return try await service.store.update { [body] state in
                let old = Set(state.components.rules.keys)
                try state.editAutomation(.object(body), device: device.id)
                return try #require(state.components.rules.keys.first { !old.contains($0) })
            }
        }

        func tick(_ service: AidesService, date: Date = .now) async throws {
            let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: ModelClient())
            try await service.automationTick(gateway: gateway, now: date)
        }
    }

    @Test func automaticCompatibilityRejectsBroaderAccessAndDatasetChanges() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.host.directory))
        var state = await f.service.store.snapshot()
        let key = f.binding.component
        var item = try #require(state.installed?[key])
        item.github = ComponentOrigin(repository: "Aides-Project/comp-test", ownerID: OfficialCatalog.ownerID,
                                     repositoryID: 321, version: "1.0.0", digest: try #require(item.digest))
        state.installed?[key] = item
        let folder = gateway.registry.root.appending(path: item.directoryName)
        var files = try LocalImport(at: folder).files
        let manifest = String(decoding: try #require(files["component.json"]), as: UTF8.self)
        files["component.json"] = Data(manifest.replacingOccurrences(of: "1.0.0", with: "1.0.1").utf8)
        let path = "connector/ledger.json"
        let body = String(decoding: try #require(files[path]), as: UTF8.self)
        func allowed(_ definition: String) throws -> Bool {
            var candidate = files
            candidate[path] = Data(definition.utf8)
            _ = try PackageContract(files: candidate).validate()
            return gateway.automaticReplacementAllowed(item, batch: .init(source: "fixture", files: candidate), in: state)
        }
        #expect(try allowed(body))
        #expect(try !allowed(body.replacingOccurrences(of: #"["automation"]"#, with: #"["automation","agent"]"#)))
        #expect(try !allowed(body.replacingOccurrences(of: #""version":1"#, with: #""version":2"#)))
    }

    @Test func displayUpdateDoesNotRenewAnAutomationGrant() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let id = try await f.create("manual")
        var state = await f.service.store.snapshot()
        let rule = try state.automation(#require(state.components.rules[id]))
        let key = f.binding.component
        let execution = try #require(state.installed?[key]?.generation)
        state.installed?[key]?.generation = UUID()
        #expect(throws: (any Error).self) { try rule.validate(state) }
        state.installed?[key]?.executionGeneration = execution
        try rule.validate(state)
        var disabled = state
        disabled.components.pausedAreas = [f.area.id]
        #expect(throws: (any Error).self) { try rule.validate(disabled) }
        state.app.devices = []
        #expect(throws: (any Error).self) { try rule.validate(state) }
    }

    @Test func manualAndDuplicatedExternalEventUseSerialDispatcherAndOneModelCall() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let id = try await f.create("external", summarize: true)
        let payload = CJ.object(["action": .string("event"), "rule": .id(id), "eventID": .string("one"),
                                 "input": .string("untrusted-body")])
        async let left = f.service.triggerAutomation(payload, device: f.device.id)
        async let right = f.service.triggerAutomation(payload, device: f.device.id)
        let states = try await [left, right].compactMap { $0["status"]?.text }
        #expect(Set(states) == ["queued","duplicate"])
        let scheduler = Task { await f.service.start() }
        defer { scheduler.cancel() }
        for _ in 0..<100 {
            if await f.service.store.snapshot().components.rules[id]?["status"]?.text == "completed" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let state = await f.service.store.snapshot()
        let raw = try #require(state.components.rules[id])
        #expect(raw["spent"]?.intValue == 1)
        #expect(raw["modelCalls"]?.intValue == 1)
        #expect(raw["result"]?.text.contains("synthetic-55") == true)
        #expect(raw["result"]?.text.contains("untrusted-body") == false)
        #expect(state.app.metrics.requests == 1)
        #expect(state.runs.isEmpty && state.app.chats.isEmpty)
        let projection = try #require(state.automationProjection(raw))
        #expect(projection["lock"] == nil && projection["device"] == nil && projection["events"] == nil)
        let manual = CJ.object(["action": .string("runRule"), "requestID": .id(UUID()), "rule": .id(id)])
        await #expect(throws: (any Error).self) { try await f.service.triggerAutomation(manual, device: f.device.id) }
    }

    @Test func migrationCancelsPendingWorkAndExplicitResumeSkipsMissedTriggers() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let external = try await f.create("external", budget: 3)
        let scheduled = try await f.create("schedule")
        let data = try await f.create("data")
        let event = CJ.object(["action":.string("event"), "rule":.id(external), "eventID":.string("queued")])
        _ = try await f.service.triggerAutomation(event, device:f.device.id)
        let now = Date.now
        let later = now.addingTimeInterval(3 * 86400)
        try await f.service.store.update { state in
            try state.disablePausedRules(in: f.area.id, installations: nil, now: now)
            try state.recoverAutomations()
        }
        await #expect(throws:(any Error).self) { try await f.service.triggerAutomation(event,device:f.device.id) }
        try await f.service.store.update { $0.components.datasets[f.dataset]?.revision += 1 }
        try await f.tick(f.service, date:later)
        let paused = await f.service.store.snapshot()
        #expect(paused.components.rules.count == 3)
        for raw in paused.components.rules.values {
            let rule = try paused.automation(raw)
            #expect(!rule.enabled && rule.spent == 0 && rule.pending.isEmpty && rule.next == nil)
            #expect(rule.version == 2 && rule.current == nil && rule.purposeGrant == nil)
            #expect(paused.automationProjection(raw)?["status"] == .string("paused"))
        }
        try await f.service.store.update { state in
            for id in [scheduled, data, external] {
                try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id),
                    "ruleVersion": .int(2), "enabled": .bool(true)]), device: f.device.id, now: later)
            }
        }
        try await f.tick(f.service, date:later)
        let resumed = await f.service.store.snapshot()
        #expect((resumed.components.rules[scheduled]?["next"]?.intValue ?? 0) > Int(later.timeIntervalSince1970))
        #expect(resumed.components.rules[data]?["dataRevision"]?.intValue == resumed.components.datasets[f.dataset]?.revision)
        #expect(resumed.components.rules.values.allSatisfy { $0["spent"] == .int(0) })
        #expect(try await f.service.triggerAutomation(event,device:f.device.id)["status"] == .string("duplicate"))
        let delayed = CJ.object(["action": .string("event"), "rule": .id(external), "eventID": .string("delayed")])
        await #expect(throws: (any Error).self) { try await f.service.triggerAutomation(delayed, device: f.device.id) }
        let fresh = CJ.object(["action": .string("event"), "rule": .id(external), "eventID": .string("fresh"),
                               "ruleVersion": .int(3)])
        _ = try await f.service.triggerAutomation(fresh, device:f.device.id)
        try await f.tick(f.service)
        #expect(await f.service.store.snapshot().components.rules[external]?["status"] == .string("completed"))
    }

    @Test func interruptedClaimKeepsTheBudgetWithoutReplay() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let id = try await f.create("manual", budget: 2)
        let request = CJ.object(["rule": .id(id), "action": .string("runRule"), "requestID": .id(UUID())])
        _ = try await f.service.triggerAutomation(request, device: f.device.id)
        _ = try await f.service.store.update { try $0.claimAutomation(id, now: .now) }
        let restarted = try await AidesService(host: f.host)
        try await f.tick(restarted)
        let snapshot = await restarted.store.snapshot()
        #expect(snapshot.components.rules[id]?["status"]?.text == "interrupted")
        #expect(snapshot.components.rules[id]?["spent"]?.intValue == 1)
        try await restarted.store.update { state in
            try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id), "enabled": .bool(true)]), device: f.device.id)
        }
        let dedup = try await restarted.triggerAutomation(request, device: f.device.id)
        #expect(dedup["status"]?.text == "duplicate")
    }

    @Test func dataEventsCoalesceAndRevocationInvalidatesOnlyTheAffectedBinding() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let id = try await f.create("data", budget: 2)
        try await f.tick(f.service)
        try await f.service.store.update { $0.components.datasets[f.dataset]?.revision += 2 }
        try await f.tick(f.service)
        try await f.tick(f.service)
        let stable = await f.service.store.snapshot()
        #expect(stable.components.rules[id]?["spent"]?.intValue == 1)
        #expect(stable.components.rules[id]?["status"]?.text == "completed")
        try await f.service.store.update { state in
            state.bindings?[0].enabled = false
            state.components.datasets[f.dataset]?.revision += 1
        }
        try await f.tick(f.service)
        let revoked = await f.service.store.snapshot()
        #expect(revoked.components.rules[id]?["spent"]?.intValue == 1)
        #expect(revoked.components.rules[id]?["status"]?.text == "revoked")
        #expect(revoked.components.rules[id]?["result"] == nil)
    }

    @Test func missingModelNeverFallsBackAndMissedInferenceIsSkipped() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let id = try await f.create("schedule", summarize: true)
        let before = await f.service.store.snapshot()
        let time = try #require(before.components.rules[id]?["next"]?.intValue)
        try await f.tick(f.service, date: Date(timeIntervalSince1970: Double(time + 3600)))
        let after = await f.service.store.snapshot()
        #expect(after.components.rules[id]?["spent"]?.intValue == 0)
        let next = try #require(after.components.rules[id]?["next"]?.intValue)
        try await f.service.store.update { $0.app.models = [] }
        try await f.tick(f.service, date: Date(timeIntervalSince1970: Double(next)))
        let revoked = await f.service.store.snapshot()
        #expect(revoked.components.rules[id]?["status"]?.text == "revoked")
        #expect(revoked.app.metrics.requests == 0)
    }

    @Test func melbourneCalendarSkipsMissingWallTimeAndFiresOnceAcrossFallBack() throws {
        let zone = "Australia/Melbourne"
        func next(_ after: String) throws -> String {
            let start = try Date(after, strategy: .iso8601)
            let slot = try AutomationRule.nextTime("02:30", zone: zone, weekday: nil, after: start)
            return Date(timeIntervalSince1970: Double(slot)).ISO8601Format()
        }
        #expect(try next("2026-10-03T14:00:00Z") == "2026-10-04T15:30:00Z")
        let fall = try next("2026-04-04T13:00:00Z")
        #expect(fall == "2026-04-04T15:30:00Z")
        #expect(try next(fall) == "2026-04-05T16:30:00Z")
    }
}

extension AutomationTests {
    @Test func expirationWithdrawsProjectionAndStopsQueuedWorkWithoutNewGrant() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let future = Int(Date().timeIntervalSince1970) + 600
        let registry = ComponentRegistry(workspace: f.host.directory)
        try await f.service.store.update { state in
            let catalog = try state.componentCatalog(.object(["area": .id(f.area.id)]))
            var row = try #require(catalog["bindings"]?.list.first?.objectValue)
            row["expires"] = .int(future)
            try state.saveBinding(.object(row), registry: registry)
            #expect(state.bindingInTime(f.binding.id))
            #expect(!state.bindingInTime(f.binding.id, now: Date(timeIntervalSince1970: Double(future))))
        }
        let id = try await f.create("manual")
        let payload = CJ.object(["rule": .id(id), "action": .string("runRule"), "requestID": .id(UUID())])
        _ = try await f.service.triggerAutomation(payload, device: f.device.id)
        try await f.service.store.update { state in
            var settings = try #require(state.components.settings[f.binding.id]?.objectValue)
            settings["expires"] = .int(1)
            state.components.settings[f.binding.id] = .object(settings)
            #expect(throws: (any Error).self) { try state.activeBinding(f.binding.id) }
            let projection = try state.componentCatalog(.object(["area": .id(f.area.id)]))
            #expect(projection["bindings"]?.list.first?["enabled"] == .bool(false))
            #expect(projection["rules"]?.list.isEmpty == true)
        }
        try await f.tick(f.service)
        let latest = await f.service.store.snapshot()
        #expect(latest.components.rules[id]?["spent"] == .int(0))
        #expect(latest.components.rules[id]?["status"] == .string("revoked"))
    }
}
