import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatPlanTests {
    private let workspace = UUID()
    private let taskID = UUID()
    private let chat = UUID()
    private let origin = UUID()
    private let attempt = UUID()
    private let now = Date(timeIntervalSince1970: 10_000)

    private func run(_ status: WorkStatus) -> RunSummary {
        var task = RunSummary(title: "Verified everything", chatID: chat, now: now, id: taskID, inputMessageID: origin)
        task.hasOperations = true
        task.status = status
        return task
    }

    private func event(_ sequence: Int, _ phase: TaskPhase, _ status: WorkStatus = .running,
                       worker: UUID? = nil, step: UUID? = nil) -> TaskProgress {
        TaskProgress(workspaceID: workspace, taskID: taskID, chatID: chat, originMessageID: origin,
                     attemptID: worker ?? attempt, sequence: sequence, status: status, phase: phase,
                     stepID: step, verified: 0, missing: 0, date: now)
    }

    @Test func incompleteOrMismatchedPlansNeverProduceApproval() throws {
        let op = UUID()
        let start = event(3, .waiting, .waiting)
        let task = run(.waiting)
        let inspect = OperationPlan.Step(id: op, action: .validate, status: .pending)
        let next = OperationPlan.Step(id: UUID(), action: .createReport, status: nil)
        let plan = OperationPlan(event: start, steps: [inspect, next])
        var summary = OperationDetails(entries: [], sequence: 3)
        summary.plan = plan
        #expect(plan.matches(task: task, origin: origin, workspace: workspace,
                             event: start, page: summary, reviewing: false))
        #expect(!plan.matches(task: task, origin: origin, workspace: workspace,
                              event: start, page: summary, reviewing: true))
        #expect(summary.control(at: now) == .stop)
        #expect(summary.decision(approve: true, at: now) == nil)
        func review(_ id: UUID) -> OperationDetails {
            let entry = OperationDetail(id: id, action: .validate, target: "check.sh", environment: .seatbelt,
                status: .pending, fingerprint: "authorized", expires: now.addingTimeInterval(120), reason: "ask",
                exitCode: nil, sequence: 3, deviceName: "Test", scriptDigest: "digest", payloadBytes: 12, changes: nil)
            var page = OperationDetails(entries: [entry], sequence: 3)
            page.plan = plan
            return page
        }
        let page = review(op)
        #expect(page.control(at: now) == .review)
        #expect(page.decision(approve: false, at: now)?.id == op)
        #expect(review(UUID()).control(at: now) == .stop)
        #expect(!plan.matches(task: task, origin: origin, workspace: workspace,
                              event: event(3, .waiting, .waiting, worker: UUID()), page: page, reviewing: true))
        #expect(!plan.matches(task: task, origin: UUID(), workspace: workspace,
                              event: start, page: page, reviewing: true))
        #expect(!plan.matches(task: task, origin: origin, workspace: UUID(),
                              event: start, page: page, reviewing: true))
        let outOfOrder = OperationPlan(event: start, steps: [next, inspect])
        #expect(!outOfOrder.matches(task: task, origin: origin, workspace: workspace,
                                    event: start, page: summary, reviewing: false))
        let legacy = try JSONDecoder().decode(OperationDetails.self, from: Data(#"{"entries":[],"sequence":1}"#.utf8))
        #expect(legacy.plan == nil)
    }

    @Test func retryKeepsRealAttemptsAndRejectsLateOrRepeatedSteps() throws {
        let step = UUID()
        let retry = UUID()
        let before = [event(1, .started), event(2, .adjusted, step: step), event(3, .waiting, .waiting)]
        let after = [event(4, .resumed, .queued), event(5, .started, worker: retry)]
        let final = event(6, .completed, .completed, worker: retry)
        var history = ReplyHistory()
        try history.append(.init(summary: final, events: before + after, reset: false, hasMore: true),
                           for: run(.completed), origin: origin)
        #expect(history.activity.filter { $0.title.key == "Attempt [[1]]" }.map(\.title.values) == [["1"], ["2"]])
        #expect(history.activity[1].title.key == "Tried a different search")
        for stale in [event(6, .completed, .completed), event(6, .completed, .completed, worker: retry, step: step)] {
            #expect(throws: ServerError.self) {
                try history.append(.init(summary: stale, events: [stale], reset: false, hasMore: false),
                                   for: run(.completed), origin: origin)
            }
        }
        try history.append(.init(summary: final, events: [final], reset: false, hasMore: false),
                           for: run(.completed), origin: origin)
        #expect(history.events.last == final)
        #expect(!final.belongs(to: run(.completed), workspace: workspace, origin: UUID()))
        #expect(!final.belongs(to: run(.running), workspace: workspace, origin: origin))
        #expect(!final.belongs(to: run(.completed), workspace: UUID(), origin: origin))
    }

    @Test func unknownDeliveryDoesNotFollowResumeOrSourceReview() {
        let pending = TaskProgress(workspaceID: workspace, taskID: taskID, chatID: chat, originMessageID: origin,
                                   sequence: 3, status: .waiting, phase: .waiting, verified: 0, missing: 0,
                                   reason: .deliveryUnknown, date: now)
        #expect(pending.unresolvedDelivery && !pending.requiresReview)
        #expect(!event(3, .waiting, .waiting).unresolvedDelivery)
    }

    @Test func unrecordedAndUncertainStagesNeverAppearVerified() {
        func stage(_ receipt: OperationStatus?, _ status: WorkStatus) -> PlanStage {
            PlanStage(.init(id: UUID(), action: .validate, status: receipt), run: status)
        }
        #expect(stage(nil, .waiting) == .planned)
        #expect(stage(nil, .cancelled) == .skipped)
        #expect(stage(nil, .failed) == .skipped)
        #expect(stage(.dispatched, .waiting) == .unknown)
        #expect(stage(.dispatched, .running) == .dispatched)
        #expect(stage(.unknown, .cancelled) == .unknown)
        #expect(stage(.verified, .failed) == .verified)
        for key in ["Planned", "Task plan", "Task plan and results", "Attempt [[1]]", "Verified · [[1]]",
                    "Plan adjusted · Tried a different search", "Recorded steps"] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }

    @MainActor @Test func narrowPlansWrapInLightAndDark() throws {
        let plan = OperationPlan(event: event(2, .waiting, .waiting), steps: [
            .init(id: UUID(), action: .inspect, status: .verified),
            .init(id: UUID(), action: .validate, status: .pending),
            .init(id: UUID(), action: .createReport, status: nil)
        ])
        for scheme in [ColorScheme.light, .dark] {
            let view = TaskOperationPlan(plan: plan).frame(width: 176).environment(\.colorScheme, scheme)
            let image = try #require(ImageRenderer(content: view).cgImage)
            #expect(image.width == 176 && image.height > 100)
        }
    }
}
