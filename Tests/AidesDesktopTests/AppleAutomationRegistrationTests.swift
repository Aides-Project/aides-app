import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleAutomationRegistrationTests {
    private func selection(_ profile: String, actions: [String]) -> AppleInvocation {
        AppleInvocation(workspace: UUID(), origin: UUID(), host: UUID(), approver: nil,
                        target: UUID(), area: UUID(), project: nil, component: "synthetic",
                        installation: UUID(), binding: UUID(), generation: UUID(), resource: "",
                        profile: profile, operation: "selectSource",
                        input: .object(["actions": .array(actions.map(ComponentJSON.string))]),
                        mutation: false, authorization: true)
    }

    @Test func registeredPickersRespectRevocationBeforePrompting() async throws {
        let adapters = AppleDesktopAdapters.make()
        for target in AutomationTarget.allCases {
            let adapter = try #require(adapters.first { $0.profile == target.profile })
            let actions = AppleRoute.all.filter { $0.profile == target.profile }.map(\.operation)
            let call = selection(target.profile, actions: actions)
            let request = AppleSourceRequest(invocation: call, actions: actions, expires: .distantFuture) {
                throw AppleFailure.revoked
            }
            await #expect(throws: AppleFailure.revoked) { try await adapter.selectSource(request) }
        }
    }

    @Test func pickerUsesTheSelectedMacAndOnlyItsSupportedOperations() async throws {
        // Only the simulated execution Mac can grant access. The local test
        // process is not signed to automate iWork or Notes.
        let probes = AutomationTarget.allCases.map { target in
            let probe = AppleAdapterProbe(target.profile)
            probe.operations = AppleRoute.all.filter { $0.profile == target.profile }.map(\.operation)
            return probe
        }
        let registry = AppleServiceRegistry(probes, session: { .interactive }, permits: { _, _ in true })
        for probe in probes {
            let actions = probe.operations
            let call = selection(probe.profile, actions: actions)
            func problem(local: Bool = false) async throws -> AppleFailure? {
                let device = AppleDeviceStatus(device: call.target, capabilities: try await registry.capabilities())
                return AppleSourceAvailability.problem(device, profile: probe.profile, actions: actions, local: local)
            }
            probe.access = .unavailable
            #expect(try await problem() == .unavailable)
            probe.access = .denied
            #expect(try await problem() == .unauthorized)
            probe.access = .authorized
            probe.operations.removeLast()
            #expect(try await problem() == .unsupported)
            let unsupported = selection(probe.profile, actions: actions)
            let refused = await registry.invoke(unsupported, workspace: unsupported.workspace, device: unsupported.target,
                                                expires: .distantFuture) { Issue.record("Unexpected lease") }
            #expect(refused.failure == .unsupported)
            #expect(probe.selections.isEmpty)
            probe.operations = actions
            probe.access = probe.profile == "apple.shortcuts" ? .authorized : .unknown
            #expect(try await problem() == nil)
            if probe.profile != "apple.shortcuts" {
                #expect(try await problem(local: true) == .unavailable)
            }
            let selected = await registry.invoke(call, workspace: call.workspace, device: call.target,
                                                 expires: .distantFuture) {}
            #expect(selected.value?["resourceID"] == .string(probe.selection.resourceID))
            #expect(probe.selections == [actions])
            #expect(probe.calls.isEmpty)
        }
    }
}
