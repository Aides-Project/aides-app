import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleDeviceCapabilityTests {
    private let target = UUID()

    private func selection(_ profile: String, _ actions: [String]) -> AppleInvocation {
        AppleInvocation(workspace: UUID(), origin: UUID(), host: UUID(), approver: nil,
                        target: target, area: UUID(), project: nil, component: "sample",
                        installation: UUID(), binding: UUID(), generation: UUID(), resource: "",
                        profile: profile, operation: "selectSource",
                        input: .object(["actions": .array(actions.map(ComponentJSON.string))]),
                        mutation: false, authorization: true)
    }

    @Test func pairedPickerRequiresEverySelectedOperationOnThatMac() async throws {
        // A Mac without library or location access can still offer single
        // photos and manual maps. Grapher and Music need their own checks.
        let cases: [(String, [String], String)] = [
            ("apple.photos", PhotosAccess(albums: .denied, adding: .restricted).operations, "list"),
            ("apple.maps", ["search", "geocode", "route"], "locate"),
            ("apple.music", ["list", "search", "get"], "append"),
            ("apple.files", ["browse", "details", "reveal", "preview", "open"], "grapher")
        ]
        for (profile, available, missing) in cases {
            let probe = AppleAdapterProbe(profile)
            probe.operations = available
            probe.access = .limited
            let registry = AppleServiceRegistry([probe], session: { .interactive }, permits: { _, _ in true })
            let expanded = available + [missing]
            func problem(_ actions: [String], local: Bool = false) async throws -> AppleFailure? {
                let status = AppleDeviceStatus(device: target, capabilities: try await registry.capabilities())
                return AppleSourceAvailability.problem(status, profile: profile, actions: actions, local: local)
            }
            func request(_ actions: [String]) async -> AppleResult {
                let call = selection(profile, actions)
                return await registry.invoke(call, workspace: call.workspace, device: target, expires: .distantFuture) {}
            }
            #expect(try await problem(available) == nil)
            #expect(try await problem(expanded) == .unsupported)
            #expect(await request(expanded).failure == .unsupported)
            #expect(probe.selections.isEmpty)
            #expect(await request(available).value?["resourceID"] == .string(probe.selection.resourceID))

            probe.operations = expanded
            #expect(try await problem(expanded) == nil)
            if profile != "apple.files" {
                // An unbundled initiating process is not itself a supported
                // target for album, location or Music access.
                #expect(try await problem(expanded, local: true) == .unavailable)
            }
            #expect(await request(expanded).failure == nil)
            probe.access = .denied
            #expect(try await problem(expanded) == .unauthorized)
            #expect(await request(expanded).failure == .unauthorized)
            #expect(probe.selections == [available, expanded])
            #expect(probe.calls.isEmpty)
        }
    }

    @Test func actualFilePresenterReportsGrapherOnlyIfTrusted() async throws {
        let services = AppleDesktopAdapters.make().filter { $0.profile == "apple.files" }
        let registry = AppleServiceRegistry(services, session: { .interactive })
        let supported = await DevicePresentationApp.hasGrapher()
        let state = try await registry.capabilities()
        let files = try #require(state.services.first)
        #expect(files.operations.contains("grapher") == supported)
        #expect(files.operations.contains("browse"))
        #expect(files.operations.contains("open"))
    }
}
