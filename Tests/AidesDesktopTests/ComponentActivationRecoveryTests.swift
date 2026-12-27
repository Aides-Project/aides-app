import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentActivationRecoveryTests {
    @MainActor private final class Session {
        typealias JSON = ComponentJSON
        let area = UUID(), workspace = UUID(), installation = UUID(), generation = UUID(), device = UUID()
        var api: JSON?
        var online = true
        var member = false
        var revision = 1
        var actions = [String]()
        var saved: JSON?

        var item: JSON {
            .object(["id": .string(installation.uuidString), "generation": .string(generation.uuidString),
                     "manifest": .object(["version": .string("1.0.0"), "name": .string("Example"),
                         "skills": .array([.object(["id": .string("example")])])]),
                     "memberAreas": .array(member ? [.string(area.uuidString)] : [])])
        }

        func connect() -> ComponentClient {
            ComponentClient(area: area) { [self] request in
                let input = JSON.object(request)
                let action = input.text("action")
                actions.append(action)
                guard online else { throw URLError(.notConnectedToInternet) }
                let scoped = JSON.object(request.filter {
                    ["area","installation","generation","workspaceID","activationVersion","requestID","revision"].contains($0.key)
                })
                switch action {
                case "catalog":
                    return JSON.object(["workspaceID": .string(workspace.uuidString), "memberships": .bool(true),
                                        "areaEnabled": .bool(true), "revision": .number(Double(revision)),
                                        "installations": .array([item]), "bindings": .array([])])
                        .updating("activationVersion", api).updating("featureSwitchVersion", api)
                case "join":
                    #expect(api != .number(1))
                    #expect(input["workspaceID"] == .string(workspace.uuidString))
                    #expect(input["generation"] == .string(generation.uuidString))
                    #expect(input["intent"] == nil && input["operations"] == nil)
                    member = true
                    revision += 1
                    return .object([:])
                case "activationPreview":
                    let row = JSON.object(["kind": .string("skill"), "entry": .string("example"), "status": .string("disabled")])
                    return scoped.updating("featureSwitchVersion", api).updating("entries", .array([row])).updating("digest", .string(String(repeating: "e", count: 64)))
                case "activate":
                    #expect(input["intent"]?["enabled"]?["skill:example"] == .bool(false))
                    member = true
                    revision += 1
                    saved = scoped.updating("revision", .number(Double(revision))).updating("bindings", .array([]))
                        .updating("datasets", .array([])).updating("pending", .array([]))
                    online = false
                    throw URLError(.networkConnectionLost)
                case "activationReceipt":
                    guard let saved, saved["requestID"] == input["requestID"] else { throw ServerError.invalidResponse }
                    #expect(input["intent"] == nil)
                    return saved
                default:
                    throw ServerError.invalidResponse
                }
            }
        }
    }

    @Test func legacyServerSupportsManualMembershipWithoutActivation() async throws {
        let host = Session()
        let client = host.connect()
        await client.refresh()
        #expect(client.supportsMembership && !client.supportsActivation)
        let package = try #require(client.installations.first)
        let target = try #require(ComponentSetupTarget(package, device: host.device, reset: 0))
        await #expect(throws: ComponentActivationError.self) {
            try await ComponentActivationReview.preview(client, target: target, intent: .object([:]))
        }
        try await client.setMembership(package, joined: true, at: 1)
        #expect(host.actions == ["catalog", "join", "catalog"])
        #expect(client.members.count == 1 && client.bindings.isEmpty && client.datasets.isEmpty)
    }

    @Test func disconnectThenOlderHostThenReconnectRecoversWithoutNewAuthorization() async throws {
        let host = Session()
        host.api = .number(1)
        let initial = host.connect()
        await initial.refresh()
        let target = try #require(ComponentSetupTarget(host.item, device: host.device, reset: 0))
        let suite = "ActivationRecovery." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let journal = ComponentActivationJournal(client: initial, target: target, store: store)
        let plan = try await ComponentActivationReview.preview(initial, target: target,
            intent: .object(["enabled": .object(["skill:example": .bool(false)])]))
        await #expect(throws: ComponentActivationError.self) { try await plan.commit(initial, journal: journal) }
        #expect(initial.catalog == nil && journal.hasPending)

        host.online = true
        host.api = nil
        let older = host.connect()
        await older.refresh()
        let legacy = ComponentActivationJournal(client: older, target: target, store: store)
        await #expect(throws: ComponentActivationError.self) { try await legacy.recover(older, target: target) }
        #expect(legacy.hasPending && host.actions.last == "catalog")

        host.api = .number(1)
        let restored = host.connect()
        await restored.refresh()
        let resumed = ComponentActivationJournal(client: restored, target: target, store: store)
        let result = try await resumed.recover(restored, target: target)
        #expect(result == host.saved && !resumed.hasPending)
        #expect(host.actions.suffix(2) == ["activationReceipt", "catalog"])
        #expect(host.actions.filter { $0 == "activate" || $0 == "join" || $0 == "bind" } == ["activate"])
        #expect(restored.members.count == 1 && restored.bindings.isEmpty)
    }
}
