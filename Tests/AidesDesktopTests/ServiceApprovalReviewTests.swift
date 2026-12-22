import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ServiceApprovalReviewTests {
    private let operation = UUID()
    private let options = [
        ServiceApprovalChoice(id: "save", label: "Always permit", persistent: true, denies: false),
        ServiceApprovalChoice(id: "no", label: "Decline", persistent: false, denies: true),
        ServiceApprovalChoice(id: "one", label: "Only once", persistent: false, denies: false)
    ]

    private func question(id: UUID = UUID(), owner: UUID? = nil, deadline: Date = .now.addingTimeInterval(60),
                          choices: [ServiceApprovalChoice]? = nil) -> ServiceApprovalPrompt {
        ServiceApprovalPrompt(id: id, operationID: owner ?? operation, provider: "Synthetic", account: "Fixture",
                              tool: "search", message: "**Text**\n[untrusted](https://fixture.invalid)",
                              question: "Allow?", choices: choices ?? options, expiresAt: deadline)
    }

    @Test func originalChoicesAreIndependentAndEachQuestionCanBeAnsweredOnce() async {
        var next = question()
        var answers = [ServiceApprovalAnswer]()
        let review = ServiceApprovalReview(operationID: operation, current: { true }) { answer in
            if let answer { answers.append(answer) }
            return .init(prompt: answer == nil ? next : nil)
        }
        for choice in ["one", "no", "save", nil] as [String?] {
            next = question()
            let count = answers.count
            #expect(await review.refresh())
            #expect(review.prompt == next)
            await review.respond(to: UUID(), choice: choice)
            await review.respond(to: next.id, choice: "forged")
            #expect(answers.count == count)
            await review.respond(to: next.id, choice: choice)
            #expect(review.prompt == nil)
            #expect(await review.refresh())
            #expect(review.prompt == nil)
            await review.respond(to: next.id, choice: choice)
            #expect(answers.count == count + 1)
            #expect(answers.last == ServiceApprovalAnswer(id: next.id, operationID: operation, choice: choice))
        }
    }

    @Test func expiredWithdrawnAndDisconnectedPromptsAreNeverSubmitted() async {
        let first = question()
        var connected = true
        var next: ServiceApprovalPrompt? = first
        let review = ServiceApprovalReview(operationID: operation, current: { connected }) { answer in
            #expect(answer == nil)
            return .init(prompt: next)
        }
        #expect(await review.refresh())
        next = nil
        #expect(await review.refresh())
        #expect(review.prompt == nil)
        await review.respond(to: first.id, choice: "one")
        next = first
        #expect(await review.refresh())
        connected = false
        await review.respond(to: first.id, choice: "one")
        #expect(await !review.refresh())
        #expect(review.prompt == nil)
        connected = true
        #expect(await review.refresh())
        review.expire(first.id, now: first.expiresAt)
        #expect(review.prompt == nil && review.notice == .expired)
        await review.respond(to: first.id, choice: "one")
        next = question(deadline: .distantPast)
        #expect(await review.refresh())
        #expect(review.prompt == nil && review.notice == .expired)
    }

    @Test func wrongOperationChangedOrAmbiguousChoicesAndBidiOverridesAreRejected() async {
        let first = question()
        let forged = ServiceApprovalChoice(id: "other", label: "\u{202e}yes", persistent: false, denies: false)
        for bad in [question(owner: UUID()), question(choices: options + [options[0]]),
                    question(choices: options + [forged]), question(id: first.id, choices: options.reversed())] {
            var next = first
            let review = ServiceApprovalReview(operationID: operation, current: { true }) { answer in
                #expect(answer == nil)
                return .init(prompt: next)
            }
            #expect(await review.refresh())
            next = bad
            #expect(await !review.refresh())
            #expect(review.prompt == nil && review.notice == .invalid)
            await review.respond(to: first.id, choice: "one")
        }
    }

    @Test func staleReadsCannotRestoreAnAnsweredOrDismissedQuestion() async {
        let first = question()
        var review: ServiceApprovalReview!
        var duringRead: (() async -> Void)?
        var submissions = 0
        review = ServiceApprovalReview(operationID: operation, current: { true }) { answer in
            if answer != nil {
                submissions += 1
                return .init(prompt: nil)
            }
            await duringRead?()
            return .init(prompt: first)
        }
        defer { duringRead = nil; review = nil }
        #expect(await review.refresh())
        duringRead = { review.discard() }
        #expect(await review.refresh())
        #expect(review.prompt == nil)
        duringRead = nil
        #expect(await review.refresh())
        duringRead = { await review.respond(to: first.id, choice: "one") }
        #expect(await review.refresh())
        #expect(review.prompt == nil && submissions == 1)
    }

    @Test func lostPostAndConflictAreNeverRetried() async {
        for status in [409, 503] {
            var submissions = 0
            let first = question()
            let review = ServiceApprovalReview(operationID: operation, current: { true }) { answer in
                if answer != nil {
                    submissions += 1
                    throw ServerError.response(status: status, message: "Do not display")
                }
                return .init(prompt: first)
            }
            #expect(await review.refresh())
            await review.respond(to: first.id, choice: "one")
            #expect(await review.refresh())
            #expect(review.prompt == nil)
            #expect(review.notice == (status == 409 ? .expired : .unconfirmed))
            await review.respond(to: first.id, choice: "one")
            #expect(submissions == 1)
        }
    }

    @Test func transportFailureClearsQuestionAndLegacyServerStopsPolling() async {
        let first = question()
        var status: Int?
        let review = ServiceApprovalReview(operationID: operation, current: { true }) { answer in
            #expect(answer == nil)
            if let status { throw ServerError.response(status: status, message: "Do not display") }
            return .init(prompt: first)
        }
        #expect(await review.refresh())
        status = 503
        #expect(await review.refresh())
        #expect(review.prompt == nil && review.notice == .unavailable)
        status = nil
        #expect(await review.refresh())
        #expect(review.prompt == first && review.notice == nil)
        status = 404
        #expect(await !review.refresh())
        #expect(review.prompt == nil && review.notice == nil)
    }
}
