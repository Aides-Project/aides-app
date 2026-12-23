import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct IWorkUnstagedGrantTests {
    @Test func templatesRequireLiveDeviceGrantBeforeAutomation() async throws {
        let adapters = AppleDesktopAdapters.make()
        let sample = FileDeviceSample()
        for target in [AutomationTarget.pages, .numbers, .keynote] {
            let adapter = try #require(adapters.first { $0.profile == target.profile })
            let call = sample.work("templates", UUID().uuidString, profile: target.profile)
            let request = AppleServiceRequest(invocation: call, expires: .distantFuture, validate: {})
            await #expect(throws: AppleFailure.revoked) { try await adapter.execute(request) }
        }
    }

    @Test func cannotBindDocumentEditingWithoutInspection() async throws {
        let adapters = AppleDesktopAdapters.make()
        for target in [AutomationTarget.pages, .numbers, .keynote] {
            let adapter = try #require(adapters.first { $0.profile == target.profile })
            let source = FileDeviceSample().sourceRequest(target, actions: ["create", "savecopy"])
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.selectSource(source) }
        }
    }

    @Test func verifiedTemplateLeaseCannotSurviveRevocationOrWorkspaceSwitch() async throws {
        for target in [AutomationTarget.pages, .numbers, .keynote] {
            let sample = FileDeviceSample()
            let vault = sample.vault()
            let roots = AppleFileRoots(vault: vault) { _ in throw AppleFailure.invalid }
            roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
            defer { roots.stop() }
            let source = sample.sourceRequest(target, actions: ["templates"])
            let access = try roots.iWorkAccess(source.invocation)
            let record = try await IWorkBookmark.create(.init(document: nil, image: nil, folder: nil),
                                                        request: source, target: target, access: access)
            let request = sample.invoke("templates", record)
            let check = try await IWorkAccess.grantCheck(request, roots: roots)
            try await check()
            await #expect(throws: AppleFailure.revoked) {
                try await IWorkAccess.grantCheck(sample.invoke("inspect", record), roots: roots)
            }
            roots.stop()
            await #expect(throws: AppleFailure.revoked) { try await check() }
            roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
            await #expect(throws: AppleFailure.revoked) { try await check() }
            let fresh = try await IWorkAccess.grantCheck(request, roots: roots)
            try await vault.discard(record.grant, device: sample.device)
            await #expect(throws: AppleFailure.revoked) { try await fresh() }
        }
    }
}
