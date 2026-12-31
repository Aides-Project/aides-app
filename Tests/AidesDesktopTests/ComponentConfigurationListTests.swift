import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentConfigurationListTests {
    private final class Draft {
        var value: ComponentJSON?
        init(_ value: ComponentJSON?) { self.value = value }

        @MainActor func editor(_ type: String, format: String? = nil) -> ComponentConfigurationList {
            let item = ComponentJSON.object(["type": .string(type)]).updating("format", format.map(ComponentJSON.string))
            let spec = ComponentJSON.object(["type": .string("array"), "items": item, "maxItems": .number(3)])
            return ComponentConfigurationList(title: "List", identifier: "list", spec: spec,
                value: Binding(get: { self.value }, set: { self.value = $0 }))
        }
    }

    @Test func emptyDraftAndEmptyLineRemainDistinctUntilAnEdit() {
        let initialValues: [ComponentJSON?] = [nil, .array([]), .array([.string("")])]
        let summaries = initialValues.map { Draft($0).editor("string").lineSummary }
        #expect(Set(summaries).count == 3)
        for initial in initialValues {
            let draft = Draft(initial)
            let editor = draft.editor("string")
            #expect(editor.editor == .lines)
            #expect(editor.lines.wrappedValue == "")
            editor.lines.wrappedValue = ""
            #expect(draft.value == initial)
            editor.lines.wrappedValue = "007\n\n  A "
            #expect(draft.value == .array([.string("007"), .string(""), .string("  A ")]))
            editor.lines.wrappedValue = "1.20\r\ntrue\r\n"
            #expect(draft.value == .array([.string("1.20"), .string("true"), .string("")]))
            editor.lines.wrappedValue = ""
            #expect(draft.value == .array([]))
        }
    }

    @Test func editsPreserveTypesOrderAndExplicitLimits() {
        for type in ["number", "integer"] {
            let draft = Draft(.array([.number(-15), .number(7)]))
            let editor = draft.editor(type)
            #expect(editor.editor == .numbers)
            let edit = ComponentJSON.number(type == "number" ? -0.75 : -9)
            editor.replace(1, with: edit)
            editor.lines.wrappedValue = "4\n5"
            editor.replace(0, with: .string("13"))
            editor.replace(0, with: .number(.infinity))
            editor.appendItem()
            editor.appendItem()
            #expect(draft.value == .array([.number(-15), edit, .number(0)]))
            editor.replace(0, with: nil)
            editor.replace(2, with: nil)
            #expect(draft.value == .array([edit, .number(0)]))
        }
        let flags = Draft(nil)
        let editor = flags.editor("boolean")
        #expect(editor.editor == .flags)
        editor.appendItem()
        editor.appendItem()
        editor.replace(0, with: .bool(true))
        editor.replace(1, with: .number(1))
        #expect(flags.value == .array([.bool(true), .bool(false)]))
    }

    @Test func unsupportedOrStaleValuesDoNotBecomeEditableText() {
        let cases: [(String, String?, ComponentJSON)] = [
            ("string", "resource", .array([.string("approved")])),
            ("string", nil, .array([.string("one\ntwo")])),
            ("string", nil, .array([.string("old"), .bool(false)])),
            ("object", nil, .array([.object([:])])),
            ("number", nil, .array([.string("22")])),
            ("boolean", nil, .null)
        ]
        for (type, format, original) in cases {
            let draft = Draft(original)
            let editor = draft.editor(type, format: format)
            #expect(editor.editor == .unavailable)
            #expect(editor.lines.wrappedValue.isEmpty)
            editor.lines.wrappedValue = "1"
            editor.appendItem()
            editor.replace(0, with: nil)
            #expect(draft.value == original)
        }
    }
}
