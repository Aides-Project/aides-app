import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CanvasVersionPresentationTests {
    @Test func missingReceiptRequiresVerificationBeforeResubmitting() {
        #expect(CanvasWriteIssue(ServerError.invalidResponse) == .unknown)
        #expect(CanvasWriteIssue(URLError(.timedOut)) == .unknown)
        #expect(CanvasWriteIssue(CancellationError()) == .unknown)
        for code in [408, 500, 503] {
            #expect(CanvasWriteIssue(ServerError.response(status: code, message: "")) == .unknown)
        }
        #expect(CanvasWriteIssue(ServerError.response(status: 409, message: "")) == .conflict)
        #expect(CanvasWriteIssue(ServerError.response(status: 403, message: "")) == .declined)
    }

    @Test func changesUseParameterNamesAndPreserveMathematicalSymbols() {
        let work = CanvasWork(title: "Example", purpose: "Testing", summary: "Scale", interaction: "Drag",
                              controls: [.init(id: "n", kind: .slider, label: "N · m", min: 0, max: 10)],
                              initialState: .object(["n": .number(1)]), script: "return {state};")
        let snapshot = CanvasSnapshot(basis: .example, scope: "Test", capturedAt: .now, input: .object([:]))
        let first = CanvasDocument(work: work, snapshot: snapshot)
        let second = CanvasDocument(work: work, snapshot: snapshot, savedState: .object(["n": .number(3)]))
        #expect(CanvasComparison.between(first, second) == ["N · m\n1 → 3"])
    }
}
