import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct DeviceFilePlanPresentationTests {
    let target = UUID(), caller = UUID(), workspace = UUID()
    var grant: FolderGrant {
        .init(workspace: workspace, device: target, area: nil, project: nil, label: "Folder", listing: [])
    }
    func ticket(_ grant: FolderGrant, steps: [FileStep] = [.init(name: "One")]) -> FileTicket {
        let basis = FileBasis(run: UUID(), caller: caller, origin: caller, grant: grant, policy: nil,
                              action: .read, steps: steps)
        return FileTicket(basis, fingerprint: "fixture")
    }

    @Test func liveGrantExpiryReplacementAndSingleViewer() {
        let folder = grant
        var plan = ticket(folder)
        var profile = DeviceProfile(target, alias: "", enabled: true, grant: folder)
        func review(failed: Bool = false, now: Date = .now) -> DeviceFilePlanPresentation {
            .init(plan, profile: profile, readFailed: failed, now: now)
        }
        #expect(review().canApprove && !review().canView(on: caller))
        #expect(!review(failed: true).canApprove && review(failed: true).canCancel)
        #expect(!review(now: plan.basis.expires).canApprove)
        plan.status = .verified
        plan.outcomes = [.done]
        #expect(review().canView(on: caller) && !review().canView(on: target))
        #expect(!review(failed: true).canView(on: caller))
        #expect(!review(now: plan.basis.expires).canView(on: caller))
        profile.grant = grant
        #expect(!review().canView(on: caller))
        profile.grant = FolderGrant(version: folder.version, workspace: workspace, device: target,
                                    area: nil, project: nil, label: folder.label, listing: [])
        #expect(!review().canView(on: caller))
    }

    @Test func skippedConflictAndMissingOutcomeCannotClaimSuccess() {
        let folder = grant
        let profile = DeviceProfile(target, alias: "", enabled: true, grant: folder)
        var plan = ticket(folder, steps: [.init(name: "One"), .init(name: "Two", conflict: true)])
        func review() -> DeviceFilePlanPresentation { .init(plan, profile: profile, readFailed: false) }
        #expect(review().canApprove)
        plan.outcomes = [.ready]
        #expect(!review().canApprove && review().uncertain)
        plan.outcomes = [.done, .skipped]
        plan.status = .verified
        #expect(review().label != L10n.text("Completed"))
        plan.outcomes = [.skipped, .skipped]
        #expect(review().label == L10n.text("Skipped"))
        plan.status = .unknown
        #expect(!review().canApprove && !review().canCancel)
        #expect(DeviceFilePlanPresentation.blocksNewPlan(plan, run: plan.basis.run))
        #expect(!DeviceFilePlanPresentation.blocksNewPlan(plan, run: UUID()))
    }

    @Test func exactReadPathAndMarkdownGuard() {
        let source = FileEntry("Doc · 1.md", stamp: "fixture")
        #expect(DeviceFilePlanPresentation.path(.init(source: source, name: source.name)) == source.name)
        #expect(DeviceFilePlanPresentation.path(.init(source: source, name: "New")) == source.name + " → New")
        #expect(DeviceFilePlanPresentation.validDestination("Test.MD", for: .save))
        #expect(!DeviceFilePlanPresentation.validDestination("Test", for: .save))
        #expect(!DeviceFilePlanPresentation.validDestination("../Test.md", for: .save))
    }
}
