import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleDesktopAdaptersTests {
    @Test func registersEachTrustedAdapterOnce() throws {
        let services = AppleDesktopAdapters.make()
        let profiles = services.map(\.profile)
        #expect(profiles.count == Set(profiles).count)
        #expect(Set(profiles) == Set(AppleRoute.all.map(\.profile)))
        let expected: [String: any AppleServiceAdapter.Type] = [
            "apple.calendar": AppleCalendarAdapter.self,
            "apple.reminders": AppleRemindersAdapter.self,
            "apple.contacts": AppleContactsAdapter.self,
            "apple.dictionary": AppleDictionaryAdapter.self,
            "apple.translation": AppleTranslationAdapter.self,
            "apple.weather": AppleWeatherAdapter.self,
            "apple.pages": ApplePagesAdapter.self,
            "apple.numbers": AppleNumbersAdapter.self,
            "apple.keynote": AppleKeynoteAdapter.self,
            "apple.notes": AppleNotesAdapter.self,
            "apple.shortcuts": AppleShortcutsAdapter.self,
            "apple.photos": ApplePhotosAdapter.self,
            "apple.maps": AppleMapsAdapter.self,
            "apple.music": AppleMusicAdapter.self,
            "apple.files": AppleFilesAdapter.self
        ]
        #expect(Set(expected.keys) == Set(profiles))
        #expect(Set(reads.keys) == Set(profiles))
        for (profile, adapter) in expected {
            let service = try #require(services.first { $0.profile == profile })
            #expect(type(of: service) == adapter)
        }
    }

    private let reads = [
        "apple.calendar": "list", "apple.reminders": "list", "apple.contacts": "search",
        "apple.dictionary": "lookup", "apple.translation": "availability",
        "apple.weather": "forecast", "apple.files": "browse",
        "apple.pages": "inspect", "apple.numbers": "inspect", "apple.keynote": "inspect",
        "apple.notes": "list", "apple.shortcuts": "inspect",
        "apple.photos": "pick", "apple.maps": "search", "apple.music": "list"
    ]

    private func invocation(_ profile: String, _ operation: String, selecting: Bool) -> AppleInvocation {
        // iWork inspection opens a controlled copy, so even a read needs approval.
        let approved = !selecting && AppleRoute.resolve(profile: profile, operation: operation)?.requiresApproval == true
        return .init(workspace: UUID(), origin: UUID(), host: nil, approver: approved ? UUID() : nil,
              target: UUID(), area: UUID(),
              project: nil, component: "sample", installation: UUID(), binding: UUID(), generation: UUID(),
              resource: selecting ? "" : "synthetic", profile: profile,
              operation: selecting ? "selectSource" : operation,
              input: selecting ? .object(["actions": .array([.string(operation)])]) : .object([:]),
              mutation: approved, authorization: selecting)
    }

    private func expectRefusal(_ registry: AppleServiceRegistry, _ call: AppleInvocation,
                               _ failure: AppleFailure) async {
        let result = await registry.invoke(call, workspace: call.workspace, device: call.target,
                                           expires: .now.addingTimeInterval(30)) {
            Issue.record("A rejected request must not start a lease")
            throw AppleFailure.revoked
        }
        #expect(result.failure == failure)
        #expect(result.value == nil)
    }

    @Test func reportsActualProcessCapabilitiesOnRegistration() async throws {
        let registry = AppleServiceRegistry(AppleDesktopAdapters.make())
        var calls = [AppleBridgeCall]()
        let bridge = AppleDesktopBridge(workspace: UUID(), device: UUID(), registry: registry,
                                       connected: { true }, send: { request in
            calls.append(request)
            return .init()
        })
        defer { bridge.stop() }
        #expect(try await !bridge.poll())
        #expect(calls.map(\.action) == [.register, .poll])
        let report = try #require(calls.first?.capabilities)
        #expect(report.session == AppleDesktopSession.current)
        for (profile, read) in reads {
            let status = try #require(report.services.first { $0.profile == profile })
            // An unbundled test process cannot ask for personal data or WeatherKit.
            switch profile {
            case "apple.dictionary", "apple.translation":
                #expect(status.access == .authorized)
                #expect(Set(status.operations) == Set(AppleRoute.all.filter { $0.profile == profile }.map(\.operation)))
            case "apple.shortcuts":
                // Discovery validates public application metadata only. A missing or
                // untrusted CLI must not disable unrelated services.
                if status.access == .unavailable {
                    #expect(status.operations.isEmpty)
                } else {
                    #expect(status.access == .authorized)
                    #expect(status.version?.isEmpty == false)
                    #expect(Set(status.operations) == ["inspect", "run"])
                }
            case "apple.photos":
                #expect(status.access == .limited)
                #expect(status.operations == ["pick"])
            case "apple.maps":
                #expect(status.access == .limited)
                var available: Set<String> = ["search", "geocode", "route"]
                if AppleMapKit().canOpen { available.insert("open") }
                #expect(Set(status.operations) == available)
            case "apple.files":
                #expect(status.access == .limited)
                #expect(Set(status.operations).isSuperset(of: ["browse", "details", "download", "read", "create", "open", "preview", "reveal"]))
            default:
                #expect(status.access == .unavailable)
                #expect(status.operations.isEmpty)
            }
            #expect(status.operations.contains(read) == (status.access != .unavailable))
        }
    }

    @Test func lockedOrHeadlessSessionsRefuseBothPickingAndReading() async {
        for (session, failure) in [(AppleSession.locked, AppleFailure.locked), (.headless, .headless)] {
            let registry = AppleServiceRegistry(AppleDesktopAdapters.make(), session: { session })
            for (profile, read) in reads {
                for selecting in [true, false] {
                    await expectRefusal(registry, invocation(profile, read, selecting: selecting), failure)
                }
            }
        }
    }

    @Test func interactiveSessionStillNeedsEligibleProcessAndSupportedActions() async throws {
        let registry = AppleServiceRegistry(AppleDesktopAdapters.make(), session: { .interactive })
        for profile in ["apple.calendar", "apple.reminders", "apple.contacts", "apple.weather",
                        "apple.pages", "apple.numbers", "apple.keynote", "apple.notes", "apple.music"] {
            let read = try #require(reads[profile])
            for selecting in [true, false] {
                await expectRefusal(registry, invocation(profile, read, selecting: selecting), .unavailable)
            }
        }
        for (profile, operation) in [("apple.maps", "locate"), ("apple.photos", "list")] {
            for selecting in [true, false] {
                await expectRefusal(registry, invocation(profile, operation, selecting: selecting), .unsupported)
            }
        }
        // A deliberately headless file adapter cannot offer presentation actions.
        let files = AppleServiceRegistry([AppleFilesAdapter(presentation: nil)], session: { .interactive })
        for operation in ["preview", "open", "reveal", "grapher"] {
            await expectRefusal(files, invocation("apple.files", operation, selecting: true), .unsupported)
        }
        // A system dictionary selector needs no prompt and reads no dictionary content.
        let select = invocation("apple.dictionary", "lookup", selecting: true)
        let result = await registry.invoke(select, workspace: select.workspace, device: select.target,
                                           expires: .now.addingTimeInterval(30)) {}
        #expect(result.failure == nil)
        #expect(result.value?["resourceID"]?.stringValue?.isEmpty == false)
    }

    @Test func discoveryAndOrdinaryRequestsNeverAcquireAccess() async throws {
        let probes = reads.map { profile, read in
            let probe = AppleAdapterProbe(profile)
            probe.operations = [read]
            probe.access = .notDetermined
            return probe
        }
        let registry = AppleServiceRegistry(probes, session: { .interactive }, permits: { _, _ in true })
        for access in [AppleAccess.notDetermined, .restricted, .denied] {
            for probe in probes { probe.access = access }
            let report = try await registry.capabilities()
            #expect(report.services.count == probes.count)
            #expect(report.services.allSatisfy { $0.access == access })
            for (profile, read) in reads {
                await expectRefusal(registry, invocation(profile, read, selecting: false), .unauthorized)
                if access != .notDetermined {
                    await expectRefusal(registry, invocation(profile, read, selecting: true), .unauthorized)
                }
            }
        }
        #expect(probes.allSatisfy { $0.calls.isEmpty && $0.selections.isEmpty })
    }
}
