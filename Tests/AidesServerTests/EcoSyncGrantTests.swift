#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoSyncGrantTests {
    private enum Stop: Error { case recheck, unexpectedCredentialRead, unexpectedResult }
    private enum Outcome { case denied, widgetOffline, leaseCheck }

    /// Start at the adapter boundary with a synthetic server-side principal.
    /// Granted widgets must stop before the lease check that other callers reach.
    @Test func refreshAndConsumptionAreIndependent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let store = try await AidesService(host: host).store
        let all = Set(DataPurpose.allCases)
        let cases: [(any ServiceAdapter.Type, String, String, Set<DataPurpose>)] = [
            (EcoE01a.self, "refresh", "automation", [.storage, .automation]),
            (EcoE01b.self, "refresh", "automation", [.storage, .automation]),
            (EcoN09.self, "refresh", "automation", [.storage, .automation]),
            (EcoE01a.self, "cached", "view", [.display]),
            (EcoE01b.self, "cached", "view", [.display]),
            (EcoN09.self, "recent", "view", [.display]),
            (EcoN09.self, "recent", "widget", [.display]),
            (EcoN09.self, "download", "view", [.display, .storage])
        ]
        for (adapter, operation, caller, required) in cases {
            let route = try #require(adapter.routes.first { $0.operation == operation && $0.callers.contains(caller) })
            guard case .official(let base) = route.endpoint else {
                Issue.record("Unexpected endpoint for \(route.profile)")
                continue
            }
            #expect(route.uses == required.union([.display]))
            let profile = CJ.string(route.profile)
            let subject = route.profile == "dropbox" ? "dbid:test" : "00000000-0000-0000-0000-000000000001:test"
            let account = try HostAccount.decode(.object([
                "id": .id(UUID()), "generation": .id(UUID()), "installation": .id(UUID()),
                "workspace": .id(UUID()), "owner": .id(UUID()), "entry": profile, "declaration": profile,
                "origin": .string(route.origin), "name": .string("Test"), "subject": .string(subject),
                "method": .string("oauth"), "privateNetwork": .bool(false),
                "permissions": .array(route.scopes.map(CJ.string))
            ]))
            let binding = ComponentBinding(area: UUID(), component: account.installation.uuidString,
                                           kind: .connector, entry: route.profile)
            let resource = switch route.profile {
            case "googlecalendar": "day@example.org"
            case "dropbox": "dbid:test/42/id:team"
            default: "Calendar1"
            }
            var input: [String:CJ] = ["resource": .string(resource)]
            if route.profile == "outlookcalendar" {
                input["start"] = .string("2027-01-01")
                input["end"] = .string("2027-01-02")
            }
            let request = HostRequest(input: .object(input),
                operation: .object(["id": .string(operation), "connection": profile]), execution: .null,
                settings: .object(["resources": .array([.string(resource)])]), action: route.action,
                capability: caller == "automation" ? "sync" : "service", caller: caller, profile: route.profile,
                binding: binding, device: UUID(), id: UUID(), target: nil, directory: nil, host: host, store: store,
                selector: resource, localModel: nil, conditional: nil, check: { throw Stop.recheck },
                credential: { throw Stop.unexpectedCredentialRead })
            let endpoint = try ServiceEndpoint(official: base)
            func outcome(_ grant: DataPurposeGrant?) async throws -> Outcome {
                var invocation = request
                invocation.purposeGrant = grant
                let session = ServiceSession(invocation, route: route, transport: .init(), account: account, endpoint: endpoint)
                do {
                    _ = try await adapter.execute(session)
                    throw Stop.unexpectedResult
                } catch Stop.recheck { return .leaseCheck }
                catch ComponentAdapterError.denied { return .denied }
                catch ComponentAdapterError.unavailable where caller == "widget" { return .widgetOffline }
            }
            func grant(_ purposes: Set<DataPurpose>, expires: Date = .distantFuture) -> DataPurposeGrant {
                DataPurposeGrant(source: "fixture", expiresAt: expires, platform: route.uses,
                                 user: all, resource: purposes, selection: all, sensitivity: all)
            }
            #expect(try await outcome(nil) == .denied)
            #expect(try await outcome(grant(all, expires: .distantPast)) == .denied)
            let granted: Outcome = caller == "widget" ? .widgetOffline : .leaseCheck
            for mask in 0..<(1 << DataPurpose.allCases.count) {
                let purposes = Set(DataPurpose.allCases.enumerated().compactMap {
                    mask & (1 << $0.offset) == 0 ? nil : $0.element
                })
                let actual = try await outcome(grant(purposes))
                let expected: Outcome = required.isSubset(of: purposes) ? granted : .denied
                #expect(actual == expected, "\(route.profile).\(operation) \(caller) \(purposes)")
            }
        }
    }
}
#endif
