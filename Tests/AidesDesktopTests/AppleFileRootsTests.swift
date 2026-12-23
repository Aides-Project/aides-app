import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

@MainActor
struct AppleFileRootsTests {
    @Test func onlyTheRequestedDeviceMaySelectAndUseTheFile() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        var prompts = 0
        let roots = AppleFileRoots(vault: sample.vault()) { _ in
            prompts += 1
            return .init(url: sample.root, syncFolder: true)
        }
        roots.start(workspace: sample.workspace, device: sample.origin, protected: { [] })
        await #expect(throws: AppleFailure.revoked) { try await roots.selectSource(sample.request()) }
        #expect(prompts == 0)
        roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        let selection = try await roots.selectSource(sample.request())
        #expect(prompts == 1)
        #expect(UUID(uuidString: selection.resourceID) != nil)
        #expect(!selection.label.contains("/"))
        let request = AppleServiceRequest(invocation: sample.call("browse", selection.resourceID),
                                          expires: .distantFuture, validate: {})
        let id = try await roots.withRoot(request) { root in
            #expect(root.location == .synced)
            return .string(roots.issue(root))
        }
        roots.stop()
        await #expect(throws: AppleFailure.revoked) {
            try await roots.withRoot(request) { _ in Issue.record("Revoked"); return .null }
        }
        roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        _ = try await roots.withRoot(request) { root in
            #expect(throws: AppleFailure.revoked) { try roots.resolve(id.stringValue ?? "", in: root) }
            return .null
        }
        let confirmed = try await sample.vault().index(sample.device).map(\.grant)
        await roots.reconcile { .init(workspaceID: sample.workspace, grants: confirmed) }
        await roots.reconcile { throw AppleFailure.offline }
        #expect(try await sample.vault().index(sample.device).count == 1)
        await roots.reconcile { .init(workspaceID: sample.workspace, grants: []) }
        await #expect(throws: AppleFailure.revoked) {
            try await roots.withRoot(request) { _ in Issue.record("Deleted grant"); return .null }
        }
    }

    @Test func pickerCancellationOrLateRevocationNeverPersists() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let revoked = Mutex<Bool>(false)
        let picker = AppleFileRoots(vault: sample.vault()) { _ in
            revoked.withLock { $0 = true }
            return .init(url: sample.root, syncFolder: false)
        }
        picker.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        let request = AppleSourceRequest(invocation: sample.call("selectSource"), actions: ["browse"],
                                         expires: .distantFuture) {
            if revoked.withLock({ $0 }) { throw AppleFailure.revoked }
        }
        await #expect(throws: AppleFailure.revoked) { try await picker.selectSource(request) }
        let cancelled = AppleFileRoots(vault: sample.vault()) { _ in throw AppleFailure.cancelled }
        cancelled.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        await #expect(throws: AppleFailure.cancelled) { try await cancelled.selectSource(sample.request()) }
        #expect(sample.storage.withLock { $0.isEmpty })
    }
}
