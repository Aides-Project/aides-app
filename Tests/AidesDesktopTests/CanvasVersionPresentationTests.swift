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

    @Test func recoveryOnlyOffersEditingForIndependentExamplesInLiveChats() {
        let work = CanvasWork(title: "Preview", purpose: "Test", summary: "Scale", interaction: "Drag",
                              controls: [], initialState: .object([:]), script: "return {state};")
        func document(_ basis: CanvasSnapshot.Basis, _ input: ComponentJSON) -> CanvasDocument {
            CanvasDocument(work: work, snapshot: .init(basis: basis, scope: "Test", capturedAt: .now, input: input))
        }
        let example = document(.example, .object([:]))
        let values = ComponentJSON.object(["total": .number(12)])
        let snapshots = [document(.verified, values), document(.verified, .object([:])), document(.example, values)]
        let changes = L10n.text("To request a fix, click the version number and describe the problem under “Ask for changes”.")
        for issue in [ChatCanvasSessionError.unavailable, .limit] {
            let reason = issue.localizedDescription
            #expect(issue.guidance(for: example, archived: false).hasSuffix(changes))
            #expect(issue.guidance(for: example, archived: true) == reason)
            for snapshot in snapshots {
                #expect(issue.guidance(for: snapshot, archived: false) == reason)
            }
        }
        let runtime = ChatCanvasSessionError.runtime
        #expect(runtime.guidance(for: example, archived: false) == runtime.localizedDescription)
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
