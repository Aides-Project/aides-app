import AidesCore
import Foundation
import Testing

struct CanvasRevisionTests {
    private func sample(_ basis: CanvasSnapshot.Basis = .example, input: ComponentJSON = .object([:])) -> CanvasDocument {
        let work = CanvasWork(title: "Example", purpose: "Practice", summary: "Double", interaction: "Change n",
                              controls: [.init(id: "n", kind: .slider, label: "n", min: 0, max: 10),
                                         .init(id: "reset", kind: .button, label: "Reset")],
                              initialState: .object(["n": .number(2)]), script: "return {state};")
        return .init(work: work, snapshot: .init(basis: basis, scope: "Practice", capturedAt: .now, input: input))
    }

    @Test func changesOnlySelectedValues() throws {
        let document = sample()
        let next = try document.revising(name: "Updated", parameters: ["n": .number(4)])
        #expect(next.work.title == "Updated")
        #expect(next.savedState == .object(["n": .number(4)]))
        #expect(document.savedState == nil)
        #expect(next.work.initialState == document.work.initialState)
        #expect(next.snapshot == document.snapshot)
        for invalid: [String: ComponentJSON] in [["reset": .bool(true)], ["x": .number(1)], ["n": .number(11)]] {
            #expect(throws: (any Error).self) { try document.revising(name: nil, parameters: invalid) }
        }
        for derived in [sample(.verified), sample(input: .object(["a": .number(2)]))] {
            #expect(throws: (any Error).self) { try derived.revising(name: nil, parameters: [:]) }
        }
    }

    @Test func separateReviewFromCSVAndOtherSources() throws {
        let access = ArtifactAccess(workspaceID: UUID(), areaID: nil, chatID: UUID(), messageID: UUID(),
                                    reference: .init(id: UUID(), revision: 1), purpose: .edit)
        var selection = TurnSelection(revision: 1)
        selection.canvasRevision = .init(source: access)
        let encoded = try JSONEncoder().encode(selection)
        let other = try JSONDecoder().decode(TurnSelection.self, from: encoded)
        #expect(other.scopedCanvasRevision?.source == access)
        selection.lookup = true
        #expect(selection.scopedCanvasRevision == nil)
        selection.lookup = false
        selection.canvasSummary = .init(documentID: UUID(), version: 1, bindingID: UUID())
        #expect(selection.scopedCanvasRevision == nil)
        #expect(selection.scopedCanvasSummary == nil)
    }
}

extension CanvasRevisionTests {
    @Test func portableSourceKeepsEmptyLabelsAcrossEncoding() throws {
        let document = sample()
        for label in ["Password:", "密码：", "The label is “Password:”", "API_key = ",
                      "designToken is a field", "护照 VISA", #"{"password":""}"#] {
            #expect(!CanvasDocument.containsSensitiveText(label))
            let copy = try document.revising(name: label, parameters: [:])
            let wire = try copy.encoded(validators: .standard)
            #expect(!CanvasDocument.containsSensitiveText(String(decoding: wire, as: UTF8.self)))
            try copy.validatePortable()
        }
    }

    @Test func portableSourceExcludesLocalPathsAndCredentials() throws {
        let document = sample()
        try document.validatePortable()
        for unsafe in ["/Users/example/file", "bearer abcdef", #"{"client_secret":"fixture"}"#, "file:///tmp/new",
                       #"C:\example\file"#, "~/example", "ghp_abcdefghijkl", "sk-abcdefghijkl", "github_pat_abcdefghijkl",
                       "password: x", "accessToken=q", "密码是甲", "Bearer a", "身份证号 ABCD",
                       #"{"password":"x"}"#, #"{"label":"Password:","token":"s"}"#] {
            #expect(CanvasDocument.containsSensitiveText(unsafe))
            let copy = try document.revising(name: unsafe, parameters: [:])
            #expect(throws: (any Error).self) { try copy.validatePortable() }
        }
        #expect(throws: (any Error).self) { try sample(.verified).validatePortable() }
    }
}
