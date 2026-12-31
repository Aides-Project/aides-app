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
        var profile = DeviceProfile(target, alias: "", grant: folder)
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

    @Test func approvalAndReadRequireOnlineTargetAndCurrentFolder() {
        let folder = grant
        let replacement = FolderGrant(id: folder.id, workspace: workspace, device: target,
                                      area: nil, project: nil, label: folder.label, listing: [])
        let invalid: [DeviceProfile] = [
            .init(target, alias: "", now: .distantPast, grant: folder),
            .init(target, alias: "", version: 0, grant: folder),
            .init(caller, alias: "", grant: folder),
            .init(target, alias: ""),
            .init(target, alias: "", grant: replacement)
        ]
        let pending = ticket(folder)
        var finished = pending
        finished.status = .verified
        finished.outcomes = [.done]
        for profile in invalid {
            let review = DeviceFilePlanPresentation(pending, profile: profile, readFailed: false)
            #expect(!review.canApprove && review.canCancel)
            #expect(!DeviceFilePlanPresentation(finished, profile: profile, readFailed: false).canView(on: caller))
        }
    }

    @Test func skippedConflictAndMissingOutcomeCannotClaimSuccess() {
        let folder = grant
        let profile = DeviceProfile(target, alias: "", grant: folder)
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

    @Test func failedBatchUsesConfirmedPerFileOutcomes() {
        let folder = grant
        let steps = ["Draft.pdf", "Research.pdf", "Guide.pdf"].map {
            FileStep(name: $0, folder: "PDF", conflict: $0 == "Draft.pdf")
        }
        let basis = FileBasis(run: UUID(), caller: caller, origin: caller, grant: folder, policy: nil,
                              action: .organize, steps: steps)
        var plan = FileTicket(basis, fingerprint: "fixture")
        func review(readFailed: Bool = false) -> DeviceFilePlanPresentation {
            .init(plan, profile: nil, readFailed: readFailed)
        }

        plan.status = .failed
        plan.outcomes = [.skipped, .failed, .done]
        #expect(review().partialFailure)
        #expect(review().label == ccText("Partially completed", "部分完成"))
        #expect(!review().canApprove && !review().canCancel)
        #expect(review(readFailed: true).label == L10n.text("Unknown"))
        plan.outcomes = [.done, .failed, .done]
        #expect(review().label == ccText("Partially completed", "部分完成"))
        plan.outcomes = [.done, .failed]
        #expect(review().label == L10n.text("Unknown"))
        plan.outcomes = [.skipped, .failed, .failed]
        #expect(!review().partialFailure && review().label == L10n.text("Failed"))

        plan.status = .dispatched
        plan.outcomes = [.done, .failed, .ready]
        #expect(!review().partialFailure && review().label == L10n.text("In progress"))
        plan.status = .unknown
        plan.outcomes = [.done, .failed, .unknown]
        #expect(!review().partialFailure && review().label == L10n.text("Result unknown"))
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
