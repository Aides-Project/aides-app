import AidesCore
import Foundation
import Testing

struct CanvasWorkTests {
    private let proposal = #"""
    {"version":1,"title":"Doubling","purpose":"Practice","summary":"Double the number",
      "interaction":"Change n","controls":[{"id":"n","kind":"slider","label":"Number","min":0,"max":10,"step":0.1}],
      "initialState":{"n":1},"script":"if(event) state.n=event.value; state.result=2*state.n; return {state};"}
    """#

    private func work() throws -> CanvasWork { try CanvasWork.decode(Data(proposal.utf8)) }

    private func snapshot(_ input: ComponentJSON = .object([:])) -> CanvasSnapshot {
        CanvasSnapshot(basis: .example, scope: "One practice exercise",
                       capturedAt: Date(timeIntervalSince1970: 1_800_000_000), input: input)
    }

    @Test func roundTripAndMinimumRunnerExposure() throws {
        let document = CanvasDocument(work: try work(), snapshot: snapshot(), savedState: .object(["n": .number(2)]))
        let bytes = try document.encoded()
        #expect(try CanvasDocument.decode(bytes) == document)
        #expect(try CanvasDocument.decode(AppJSON.encoder().encode(document)) == document)
        let invocation = try document.invocation()
        #expect(invocation.state == document.savedState)
        let payload = try JSONDecoder().decode(ComponentJSON.self, from: invocation.encoded())
        #expect(Set(try #require(payload.objectValue).keys) == ["script", "input", "state", "event"])
        #expect(payload["event"] == .null)
        let event = CanvasEvent(id: "n", value: .number(0.1 + 0.2), sequence: 5)
        #expect(try document.invocation(event: event, after: 3).event == event)
        let frame = try CanvasFrame.decode(Data(#"{"state":{"n":0.3,"result":0.6}}"#.utf8))
        try frame.validate(for: document.work)
        #expect(try document.invocation(state: frame.state).state == frame.state)
    }

    @Test func hostManifestMatchesBundledRuntimeAndRejectsTampering() throws {
        let document = CanvasDocument(work: try work(), snapshot: snapshot())
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let version = try String(contentsOf: source.appending(path: "Vendor/quickjs/VERSION"), encoding: .utf8)
        #expect(document.manifest.dependencies["quickjs"] == version.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(document.manifest.renderers == ["controls"])
        let bytes = try document.encoded()
        let value = try JSONDecoder().decode(ComponentJSON.self, from: bytes)
        var root = try #require(value.objectValue)
        let manifest = try #require(root["manifest"]?.objectValue)
        for (key, bad): (String, ComponentJSON) in [
            ("offlineOnly", .bool(false)), ("basis", .string("verified")),
            ("dependencies", .object(["quickjs": .string("external")])),
            ("renderers", .array([.string("scene3d")])), ("unknown", .bool(true))
        ] {
            var changed = manifest
            changed[key] = bad
            root["manifest"] = .object(changed)
            let forged = try JSONEncoder().encode(root)
            #expect(throws: CanvasValidationError.self) { try CanvasDocument.decode(forged) }
        }
        root["manifest"] = nil
        let incomplete = try JSONEncoder().encode(root)
        #expect(throws: CanvasValidationError.self) { try CanvasDocument.decode(incomplete) }
    }

    @Test func rejectsAmbiguousAndPrivilegedProposals() throws {
        for bad in [#""version":2"#, #""version":1,"snapshot":{}"#, #""version":1,"id":"spoof""#,
                    #""version":1,"source":"malicious""#, #""version":1,"\u0076ersion":1"#,
                    #""version":1,"permissions":["host"]"#] {
            let bytes = Data(proposal.replacingOccurrences(of: #""version":1"#, with: bad).utf8)
            #expect(throws: CanvasValidationError.self) { try CanvasWork.decode(bytes) }
        }
        for bad in [#""id":"n","operation":"invoke""#, #""id":"__proto__""#, #""id":"constructor""#] {
            let bytes = Data(proposal.replacingOccurrences(of: #""id":"n""#, with: bad).utf8)
            #expect(throws: CanvasValidationError.self) { try CanvasWork.decode(bytes) }
        }
        let duplicate = proposal.replacingOccurrences(of: #""controls":["#, with: #""controls":[{"id":"n","kind":"button","label":"Press"},"#)
        #expect(throws: CanvasValidationError.self) { try CanvasWork.decode(Data(duplicate.utf8)) }
    }

    @Test func sequenceTypeAndRangeCheckedAgainForEveryEventAndFrame() throws {
        let document = CanvasDocument(work: try work(), snapshot: snapshot())
        for value: ComponentJSON in [.null, .number(-1), .number(10.1), .number(0.15), .number(.nan),
                                     .string("2"), .bool(true), .object(["n": .number(1)])] {
            let event = CanvasEvent(id: "n", value: value, sequence: 4)
            #expect(throws: CanvasValidationError.self) { try document.invocation(event: event, after: 3) }
            let frame = CanvasFrame(state: .object(["n": value]))
            #expect(throws: CanvasValidationError.self) { try frame.validate(for: document.work) }
        }
        for seq in [-1, 0, 3, Int.max] {
            let event = CanvasEvent(id: "n", value: .number(2), sequence: seq)
            #expect(throws: CanvasValidationError.self) { try document.invocation(event: event, after: 3) }
        }
        let unknown = CanvasEvent(id: "other", value: .number(2), sequence: 4)
        #expect(throws: CanvasValidationError.self) { try document.invocation(event: unknown) }
        let invalidSave = CanvasDocument(work: document.work, snapshot: snapshot(), savedState: .object([:]))
        #expect(throws: CanvasValidationError.self) { try invalidSave.encoded() }
    }

    @Test func choicesButtonsAndToggles() throws {
        let controls = [
            CanvasControl(id: "show", kind: .toggle, label: "Show"),
            CanvasControl(id: "reset", kind: .button, label: "Reset"),
            CanvasControl(id: "tab", kind: .tabs, label: "Color", options: ["Green", "Blue"]),
            CanvasControl(id: "sort", kind: .select, label: "Sort", options: ["Low", "High"]),
            CanvasControl(id: "x", kind: .number, label: "x", min: -5, max: 5)
        ]
        let work = CanvasWork(title: "Table", purpose: "Compare", summary: "Sort", interaction: "Choose",
                              controls: controls, initialState: .object(["show": .bool(false), "tab": .string("Green"),
                                                                        "sort": .string("Low"), "x": .number(0)]),
                              script: "return {state};")
        try work.validate()
        for (id, good, bad): (String, ComponentJSON, ComponentJSON) in [
            ("show", .bool(true), .string("true")), ("reset", .bool(true), .bool(false)),
            ("tab", .string("Blue"), .string("Red")), ("sort", .string("High"), .string("down")),
            ("x", .number(-5), .number(-5.1))
        ] {
            try work.validate(event: CanvasEvent(id: id, value: good, sequence: 2), after: 1)
            #expect(throws: CanvasValidationError.self) {
                try work.validate(event: CanvasEvent(id: id, value: bad, sequence: 2), after: 1)
            }
        }
    }

    @Test func formatValidationIsMandatoryAndOutputsCannotExpandCapabilities() throws {
        let plain = try work()
        let frame = CanvasFrame(state: plain.initialState, drawing: .object([:]))
        let parser = CanvasValidators(drawing: { _ in })
        #expect(throws: CanvasValidationError.self) { try frame.validate(for: plain, validators: parser) }
        let rich = CanvasWork(title: "A", purpose: "B", summary: "C", interaction: "D", controls: plain.controls,
                              initialState: plain.initialState, script: plain.script, html: "<div/>",
                              drawing: .object([:]), scene: .object([:]))
        #expect(throws: CanvasValidationError.self) { try rich.validate() }
        #expect(throws: CanvasValidationError.self) { try rich.validate(validators: parser) }
        #expect(throws: CanvasValidationError.self) { try frame.validate(for: rich) }
        let validators = CanvasValidators(layout: { _ in }, drawing: { _ in }, scene: { _ in })
        try rich.validate(validators: validators)
        try frame.validate(for: rich, validators: validators)
        let rejected = CanvasValidators(layout: { _ in throw StorageError("syntheticSecret") })
        do {
            try rich.validate(validators: rejected)
            Issue.record("Unvalidated markup")
        } catch let error as CanvasValidationError {
            #expect(error.field == "layout")
            #expect(!error.localizedDescription.contains("syntheticSecret"))
        }
        for output in [#"{"state":{},"html":"<button/>"}"#, #"{"state":{},"state":{}}"#,
                       #"{"state":{},"operation":"write"}"#, #"{"state":{"x":1e999}}"#] {
            #expect(throws: CanvasValidationError.self) { try CanvasFrame.decode(Data(output.utf8)) }
        }
    }

    @Test func nestedInputAndStateRestrictions() throws {
        let work = try work()
        for bad: ComponentJSON in [.string("file:///synthetic"), .string("/Users/synthetic"), .number(.infinity),
                                   .object(["access_token": .string("synthetic")]),
                                   .object(["__proto__": .number(0)]),
                                   (0..<20).reduce(.null) { value, _ in .array([value]) }] {
            let data = ComponentJSON.object(["n": .number(1), "rows": .array([bad])])
            let document = CanvasDocument(work: work, snapshot: snapshot(data))
            #expect(throws: CanvasValidationError.self) { try document.validate() }
            #expect(throws: CanvasValidationError.self) { try work.validateState(data) }
        }
    }

    @Test func budgetChecks() throws {
        let source = String(repeating: "x", count: CanvasLimits.sourceBytes)
        let state = ComponentJSON.object([:])
        let invocation = CanvasInvocation(script: source, input: .object([:]), state: state, event: nil)
        _ = try invocation.encoded()
        let large = CanvasInvocation(script: source + " ", input: .object([:]), state: state, event: nil)
        #expect(throws: CanvasValidationError.self) { try large.encoded() }
        let row = ComponentJSON.string(String(repeating: "a", count: 65_536))
        let input = ComponentJSON.object(["rows": .array(Array(repeating: row, count: 32))])
        let stateTooLarge = ComponentJSON.object(["rows": .array([row, row])])
        let work = try work()
        #expect(throws: CanvasValidationError.self) { try work.validateState(stateTooLarge) }
        #expect(throws: CanvasValidationError.self) { try CanvasDocument(work: work, snapshot: snapshot(input)).encoded() }
        #expect(throws: CanvasValidationError.self) { try CanvasFrame.decode(Data(count: CanvasLimits.outputBytes + 1)) }
        #expect(throws: CanvasValidationError.self) { try CanvasDocument.decode(Data(count: CanvasLimits.documentBytes + 1)) }
    }
}
