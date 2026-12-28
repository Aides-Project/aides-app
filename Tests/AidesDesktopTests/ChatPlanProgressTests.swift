import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatPlanProgressTests {
    private func plan(_ status: WorkStatus, _ states: [OperationStatus?]) -> OperationPlan {
        let event = TaskProgress(workspaceID: UUID(), taskID: UUID(), chatID: UUID(), originMessageID: UUID(),
                                 attemptID: UUID(), sequence: 12, status: status,
                                 phase: status == .completed ? .completed : .waiting,
                                 verified: 95, missing: 7, date: .now)
        return OperationPlan(event: event, steps: states.map {
            .init(id: UUID(), action: .validate, status: $0)
        })
    }

    @Test func onlyVerifiedReceiptPrefixContributesToTheCount() {
        let waiting = plan(.waiting, [.verified, .pending, nil])
        let progress = PlanProgress(waiting)
        #expect(progress.total == 3)
        #expect(progress.verified == 1)
        #expect(progress.current == waiting.steps[1])
        for receipt: OperationStatus in [.approved, .dispatched, .unknown, .failed, .denied] {
            let stopped = PlanProgress(plan(.failed, [.verified, receipt, nil]))
            #expect(stopped.verified == 1)
            #expect(stopped.current == nil)
        }
        let outOfOrder = PlanProgress(plan(.waiting, [.pending, .verified]))
        #expect(outOfOrder.verified == 0)
        let complete = PlanProgress(plan(.completed, [.verified, .verified]))
        #expect(complete.total == 2 && complete.verified == 2)
        #expect(complete.current == nil)
    }

    @Test func missingReplyNoticeRequiresTheHostFlagAndEveryVerifiedReceipt() {
        var complete = plan(.failed, [.verified, .verified])
        #expect(!PlanProgress(complete).finalReplyLimited)
        complete.finalReplyLimited = true
        #expect(PlanProgress(complete).finalReplyLimited)
        for var other in [plan(.failed, []), plan(.failed, [.verified, nil]),
                          plan(.failed, [.verified, .unknown]), plan(.failed, [.verified, .failed]),
                          plan(.cancelled, [.verified]), plan(.completed, [.verified]), plan(.waiting, [.verified])] {
            other.finalReplyLimited = true
            #expect(!PlanProgress(other).finalReplyLimited)
        }
    }

    @Test func deliveryFailureShowsOnlyRecordedResults() {
        func receipt(_ exit: Int32?, _ actions: [ProjectAction], hint: Bool = true) -> PlanProgress {
            let event = TaskProgress(workspaceID: UUID(), taskID: UUID(), chatID: UUID(), originMessageID: UUID(),
                                     attemptID: UUID(), sequence: 9, status: .failed, phase: .failed,
                                     verified: 0, missing: 0, date: .now)
            var record = OperationPlan(event: event, steps: actions.map {
                .init(id: UUID(), action: $0, status: .verified, exitCode: exit)
            })
            if hint { record.finalReplyLimited = true }
            return PlanProgress(record)
        }
        let full: [ProjectAction] = [.inspect, .validate, .createReport, .verifyReport]
        let passed = receipt(0, full)
        #expect(passed.checkExit == 0 && passed.reportVerified)
        let failed = receipt(2, full)
        #expect(failed.checkExit == 2 && failed.reportVerified)
        let unknown = receipt(nil, full)
        #expect(unknown.checkExit == nil && unknown.reportVerified)
        let check = receipt(0, [.inspect, .validate])
        #expect(check.checkExit == 0 && !check.reportVerified)
        let old = receipt(0, full, hint: false)
        #expect(old.checkExit == nil && !old.reportVerified)
        let missing = receipt(0, [.inspect, .createReport])
        #expect(missing.checkExit == nil && !missing.reportVerified)
    }

    @MainActor @Test func interruptedReportDistinguishesPendingVerificationFromUnknownResult() throws {
        func report(_ state: OperationStatus) -> OperationPlan {
            OperationPlan(event: TaskProgress(workspaceID: UUID(), taskID: UUID(), chatID: UUID(),
                originMessageID: UUID(), attemptID: UUID(), sequence: 4, status: .waiting,
                phase: .waiting, verified: 2, missing: 2, date: .now), steps: [
                    .init(id: UUID(), action: .inspect, status: .verified),
                    .init(id: UUID(), action: .validate, status: .verified),
                    .init(id: UUID(), action: .createReport, status: state),
                    .init(id: UUID(), action: .verifyReport, status: nil)])
        }
        let sent = report(.dispatched), unknown = report(.unknown)
        let before = try #require(PlanStage.reportNotice(sent.steps[2], run: .waiting))
        let after = try #require(PlanStage.reportNotice(unknown.steps[2], run: .waiting))
        #expect(before != after)
        #expect(PlanStage.reportNotice(unknown.steps[2], run: .running) == nil)
        #expect(PlanStage.reportNotice(report(.verified).steps[2], run: .waiting) == nil)
        #expect(PlanStage.reportNotice(plan(.waiting, [.unknown]).steps[0], run: .waiting) == nil)
        for scheme in [ColorScheme.light, .dark] {
            func height(_ plan: OperationPlan) throws -> Int {
                let view = TaskOperationPlan(plan: plan).frame(width: 186)
                    .environment(\.colorScheme, scheme)
                    .environment(\.desktopTypography, DesktopTypography(ui: 20))
                return try #require(ImageRenderer(content: view).cgImage).height
            }
            let normal = try height(report(.pending))
            for state in [sent, unknown] {
                let visible = try height(state)
                #expect(visible > normal)
                #expect(PlanProgress(state).current == state.steps[2])
            }
        }
    }

    @MainActor @Test func narrowPlanExpandsForTheInterfaceFontInBothAppearances() throws {
        let waiting = plan(.waiting, [.verified, .pending, nil])
        for scheme in [ColorScheme.light, .dark] {
            var previousHeight = 0
            for ui in [13, 20] {
                let view = TaskOperationPlan(plan: waiting)
                    .frame(width: 176)
                    .environment(\.colorScheme, scheme)
                    .environment(\.desktopTypography, DesktopTypography(ui: ui))
                let image = try #require(ImageRenderer(content: view).cgImage)
                #expect(image.width == 176 && image.height > previousHeight)
                previousHeight = image.height
            }
        }
    }
}
