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
