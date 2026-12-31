import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

struct CanvasLayoutViewTests {
    @Test func numericDraftIsNotAnUnboundedInputChannel() {
        let control = CanvasControl(id: "value", kind: .number, label: "Value", min: -2, max: 6, step: 0.25)
        let en = Locale(identifier: "en_US")
        let de = Locale(identifier: "de_DE")
        #expect(CanvasLayoutInput.number("1.25", for: control, locale: en) == 1.25)
        #expect(CanvasLayoutInput.number("-1,75", for: control, locale: de) == -1.75)
        for draft in ["1.2", "12", "-3", "NaN", "1e9999", "0x1", "1,000", "1/2", "1foo", "", String(repeating: "0", count: 65)] {
            #expect(CanvasLayoutInput.number(draft, for: control, locale: en) == nil)
        }
    }

    @Test func numericDraftKeepsItsMeaningWhenSwitchingNumberSystems() {
        let control = CanvasControl(id: "x", kind: .number, label: "X", min: -2, max: 6, step: 0.25)
        let en = Locale(identifier: "en_US")
        let de = Locale(identifier: "de_DE")
        let ar = Locale(components: Locale.Components(identifier: "ar-EG-u-nu-arab"))
        let input = (-1.75).formatted(.number.locale(ar).grouping(.never))
        let draft = CanvasLayoutInput.NumberDraft(input, locale: ar)
        #expect(draft.value(for: control) == -1.75)
        #expect(draft.visible(for: control, in: de) == "-1,75")
        #expect(draft.visible(for: control, in: ar) == input)
        let exact = CanvasLayoutInput.NumberDraft("-1,750", locale: de)
        #expect(exact.visible(for: control, in: en) == "-1.750")
        #expect(exact.value(for: control) == -1.75)

        let incomplete = CanvasLayoutInput.NumberDraft("1,000", locale: en)
        #expect(incomplete.visible(for: control, in: de) == "1,000")
        #expect(incomplete.value(for: control) == nil)
        for invalid in ["١٫٢", "١٬٠٠٠", "١\u{061c}-٢", "١e٩٩٩٩", String(repeating: "٠", count: 33)] {
            #expect(CanvasLayoutInput.NumberDraft(invalid, locale: ar).value(for: control) == nil)
        }
    }

    @Test func sliderAlwaysEmitsValidStepEvenIfMaximumIsOffGrid() throws {
        for step: Double? in [0.3, 0.2, 1e-9, nil] {
            let work = CanvasWork(title: "Slider", purpose: "Learn", summary: "Change a value", interaction: "Slide",
                                  controls: [.init(id: "x", kind: .slider, label: "X", min: 0, max: 1, step: step)],
                                  initialState: .object(["x": .number(0)]), script: "return {state};")
            try work.validate()
            for fraction in [-1, 0, 0.5, 0.9, 1, 1.5] {
                let value = CanvasLayoutInput.slider(fraction, low: 0, high: 1, step: step)
                try work.validate(event: .init(id: "x", value: .number(value), sequence: 1), after: 0)
            }
        }
    }

    @MainActor @Test func onlyScalarOutputsArePrintedInPlainWorks() {
        let work = CanvasWork(title: "Test", purpose: "Test", summary: "Test", interaction: "Test",
                              controls: [.init(id: "x", kind: .toggle, label: "X")],
                              initialState: .object(["x": .bool(false), "answer": .number(42),
                                                     "points": .array([.number(12)]), "extra": .object([:])]),
                              script: "return {state};")
        #expect(CanvasLayoutView.outputs(work: work, state: work.initialState) == ["answer"])
    }

    @MainActor @Test func buttonDoesNotHideAnOutputWithTheSameID() throws {
        let work = CanvasWork(title: "Estimate", purpose: "Example", summary: "Estimate a cost", interaction: "Calculate",
                              controls: [.init(id: "cost", kind: .button, label: "Calculate"),
                                         .init(id: "quantity", kind: .number, label: "Quantity", min: 1, max: 10)],
                              initialState: .object(["ready": .bool(true), "quantity": .number(2)]),
                              script: "if(event) state.cost = 6 * state.quantity; return {state};")
        try work.validate()
        let result = ComponentJSON.object(["ready": .bool(true), "quantity": .number(2), "cost": .number(12)])
        try work.validateState(result)
        #expect(CanvasLayoutView.outputs(work: work, state: work.initialState) == ["ready"])
        #expect(CanvasLayoutView.outputs(work: work, state: result) == ["cost", "ready"])
    }

    @MainActor @Test func nativeSnapshotRespondsToTabChangeWithoutSendingAnyEvent() throws {
        let work = CanvasWork(title: "Example", purpose: "Preview", summary: "Tabs", interaction: "Switch tabs",
                              controls: [.init(id: "tab", kind: .tabs, label: "Tab", options: ["One", "Two"])],
                              initialState: .object(["tab": .string("One")]), script: "return {state};",
                              html: "<main><input data-control='tab'/><h1 data-when='tab=Two'>Second page</h1></main>",
                              svg: "<svg viewBox='0 0 320 100'><circle cx='60' cy='50' r='36' fill='#0077cc'/></svg>")
        try work.validate(validators: CanvasValidators(layout: CanvasValidators.validateLayout))
        var events = 0
        func snapshot(_ tab: String) throws -> CGImage {
            let body = CanvasLayoutView(work: work, state: .object(["tab": .string(tab)])) { _, _ in events += 1 }
                .frame(width: 300)
                .environment(\.canvasLayoutSnapshot, true)
            let renderer = ImageRenderer(content: body)
            return try #require(renderer.cgImage)
        }
        let first = try snapshot("One")
        let second = try snapshot("Two")
        #expect(second.height > first.height)
        #expect(first.width == 300 && first.height > 90)
        #expect(events == 0)
    }
}
