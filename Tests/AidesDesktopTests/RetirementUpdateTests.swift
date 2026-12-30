import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor private final class RetirementHost {
    let id = UUID()
    let device = UUID()
    let installation = UUID().uuidString
    let generation = UUID().uuidString
    var updated = false
    var retiredOnly = false
    var stale = false
    var calls = [String]()
    var host: ComponentUpdateHost { .init(workspace: id, device: device, address: "https://host.invalid", reset: 0) }

    func client() -> ComponentClient {
        ComponentClient(area: nil) { [self] request in
            let action = request["action"]?.stringValue ?? ""
            calls.append(action)
            var values: ComponentClient.Payload = ["revision": .number(4), "workspaceID": .string(id.uuidString),
                                                   "backgroundUpdates": .bool(true)]
            if updated { values["componentRetirementVersion"] = .number(1) }
            switch action {
            case "revision": break
            case "catalog":
                let old = ComponentJSON.object(["id": .string(UUID().uuidString), "source": .string("github"),
                    "official": .bool(true), "ownerID": .number(368857922), "repositoryID": .number(1499018457),
                    "generation": .string(UUID().uuidString), "updatePolicy": .string("auto"),
                    "manifest": .object(["id": .string("terminal"), "version": .string("1.3.0")])])
                let active = ComponentJSON.object(["id": .string(installation), "source": .string("github"),
                    "official": .bool(true), "ownerID": .number(368857922), "repositoryID": .number(27),
                    "generation": .string(generation), "updatePolicy": .string("auto"),
                    "manifest": .object(["id": .string("notes"), "name": .string("Notes")])])
                values["installations"] = .array(retiredOnly ? [old] : [old, active])
            case "index":
                values["schemaVersion"] = .number(1)
                values["registryVersion"] = .number(2)
                values["deviceID"] = .string(device.uuidString)
                values["catalogRevision"] = .number(9)
                values["cached"] = .bool(false)
                if stale { values["revision"] = .number(5) }
                values["entries"] = .array([.object(["id": .string("notes"), "ownerID": .number(368857922),
                    "repository": .string("Aides-Project/comp-notes"), "repositoryID": .number(27),
                    "digest": .string(String(repeating: "a", count: 64)), "version": .string("2.0.0")])])
                values["selections"] = .object(["notes": .object(["status": .string("available"),
                    "installation": .string(installation), "generation": .string(generation)])])
            case "updates":
                guard updated else { Issue.record("Legacy automatic replacement requested"); throw CancellationError() }
                values["updates"] = .array([.object(["installation": .string(installation), "status": .string("installed")])])
            default: Issue.record("Unexpected action \(action)"); throw CancellationError()
            }
            return .object(values)
        }
    }
}

@MainActor struct RetirementUpdateTests {
    @Test func applicationUpdateAndCenterKeepOtherItemsReadOnlyOnLegacyHost() async throws {
        let fixture = RetirementHost()
        let updates = DesktopUpdates()
        updates.check(currentHost: { fixture.host }, client: fixture.client()) { updates.finishAppCheck(.current) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while updates.componentResult(for: fixture.host) == .checking && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case .checked(let rows) = updates.componentResult(for: fixture.host) else {
            Issue.record("No manual result"); return
        }
        #expect(fixture.calls == ["revision", "catalog", "index"])
        #expect(rows.map { $0.text("installation") } == [fixture.installation])
        #expect(rows.first?.text("status") == "available")
        let client = fixture.client()
        await client.refresh(force: true)
        fixture.calls = []
        let cached = try await ComponentUpdateResult.cached(client, includeManual: true)
        #expect(cached.isEmpty && fixture.calls.isEmpty)
        let result = await ComponentUpdateResult.fresh(fixture.host, client: client)
        #expect(result == .checked(rows))
        #expect(fixture.calls == ["revision", "catalog", "index"])
        fixture.stale = true
        let stale = await ComponentUpdateResult.fresh(fixture.host, client: client)
        #expect(stale == .failed)
        fixture.retiredOnly = true
        fixture.calls = []
        let last = await ComponentUpdateResult.fresh(fixture.host, client: client)
        #expect(last == .checked([]))
        #expect(fixture.calls == ["revision", "catalog"])
    }

    @Test func updatedHostScansEligibleInstallationsItself() async throws {
        let fixture = RetirementHost()
        fixture.updated = true
        let client = fixture.client()
        await client.refresh(force: true)
        let result = await ComponentUpdateResult.fresh(fixture.host, client: client)
        #expect(fixture.calls == ["catalog", "revision", "updates"])
        guard case .checked(let rows) = result else { Issue.record("Expected host result"); return }
        #expect(rows.map { $0.text("installation") } == [fixture.installation])
    }
}
