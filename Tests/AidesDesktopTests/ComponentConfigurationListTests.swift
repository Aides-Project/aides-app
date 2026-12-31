import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentConfigurationListTests {
    private final class Draft {
        var value: ComponentJSON?
        init(_ value: ComponentJSON?) { self.value = value }

        @MainActor func editor(_ type: String, format: String? = nil, maximum: Int = 3) -> ComponentConfigurationList {
            let item = ComponentJSON.object(["type": .string(type)]).updating("format", format.map(ComponentJSON.string))
            let spec = ComponentJSON.object(["type": .string("array"), "items": item, "maxItems": .number(Double(maximum))])
            return ComponentConfigurationList(title: "List", identifier: "list", spec: spec,
                value: Binding(get: { self.value }, set: { self.value = $0 }))
        }
    }

    #if DEBUG
    @Test func arrayLimitsCountTheMaximumAndKeepTheActualNumberSeparate() throws {
        let domain = "array-limits." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let display = DesktopLocalization(preferences: defaults)
        display.language = .english
        DesktopLocalization.$shared.withValue(display) {
            func limit(_ low: Int?, _ high: Int?) -> String? {
                let spec = ComponentJSON.object(["type": .string("array")])
                    .updating("minItems", low.map { .number(Double($0)) })
                    .updating("maxItems", high.map { .number(Double($0)) })
                return ComponentConfigurationField(id: "l", spec: spec, title: "L", detail: nil,
                                                   required: false).limits(locale: L10n.locale)
            }
            #expect(limit(1, nil) == "At least 1 item")
            #expect(limit(2, nil) == "At least 2 items")
            #expect(limit(nil, 1) == "Up to 1 item")
            #expect(limit(nil, 2) == "Up to 2 items")
            #expect(limit(1, 1) == "1 item")
            #expect(limit(1, 2) == "1–2 items")
            #expect(Draft(nil).editor("string", maximum: 1).lineSummary == nil)
            #expect(Draft(.array([])).editor("string", maximum: 1).lineSummary == "0 of 1 item")
            let draft = Draft(.array([.string("007")]))
            #expect(draft.editor("string", maximum: 1).lineSummary == "1 of 1 item")
            #expect(draft.editor("string", maximum: 2).lineSummary == "1 of 2 items")
            #expect(draft.value == .array([.string("007")]))
        }
    }
    #endif

    @Test func emptyDraftAndEmptyLineRemainDistinctUntilAnEdit() {
        let initialValues: [ComponentJSON?] = [nil, .array([]), .array([.string("")])]
        let summaries = initialValues.map { Draft($0).editor("string").lineSummary }
        #expect(Set(summaries).count == 3)
        for initial in initialValues {
            let draft = Draft(initial)
            let editor = draft.editor("string")
            #expect(editor.editor == .lines)
            #expect(editor.lines(locale: Locale(identifier: "en")).wrappedValue == "")
            editor.lines(locale: Locale(identifier: "en")).wrappedValue = ""
            #expect(draft.value == initial)
            editor.lines(locale: Locale(identifier: "en")).wrappedValue = "007\n\n  A "
            #expect(draft.value == .array([.string("007"), .string(""), .string("  A ")]))
            editor.lines(locale: Locale(identifier: "en")).wrappedValue = "1.20\r\ntrue\r\n"
            #expect(draft.value == .array([.string("1.20"), .string("true"), .string("")]))
            editor.lines(locale: Locale(identifier: "en")).wrappedValue = ""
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
            editor.lines(locale: Locale(identifier: "en")).wrappedValue = "4\n5"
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

    @Test func changingRegionNeverReinterpretsListValuesOrAnUnfinishedLine() {
        let fr = Locale(identifier: "fr-FR")
        let ar = Locale(components: Locale.Components(identifier: "ar-EG-u-nu-arab"))
        #expect(ar.numberingSystem.identifier == "arab")
        let draft = Draft(.array([.string("-12.50"), .string("0.01")]))
        let field = draft.editor("string", format: "decimal")
        #expect(field.lines(locale: fr).wrappedValue == "-12,50\n0,01")
        #expect(field.lines(locale: ar).wrappedValue.hasSuffix("١٢٫٥٠\n٠٫٠١"))
        #expect(draft.value == .array([.string("-12.50"), .string("0.01")]))
        field.lines(locale: ar).wrappedValue = "١٢٫٥٠\n٠٫"
        #expect(draft.value == .array([.string("12.50"), .string("٠٫")]))
        #expect(field.lines(locale: fr).wrappedValue == "12,50\n٠٫")
        field.lines(locale: fr).wrappedValue = "12,50\n0,20"
        #expect(draft.value == .array([.string("12.50"), .string("0.20")]))
        draft.value = .array([.string("1,50"), .string("2.50")])
        field.lines(locale: fr).wrappedValue = "1,50\n4,50"
        #expect(draft.value == .array([.string("1,50"), .string("4.50")]))
        let literal = draft.editor("string")
        literal.lines(locale: ar).wrappedValue = "007\n١٢٫٥٠\n12.50"
        #expect(draft.value == .array([.string("007"), .string("١٢٫٥٠"), .string("12.50")]))
    }

    @Test func decimalListsUseRegionalDefaultsAndKeepEachStoredScale() {
        let original = ComponentJSON.array([.string("-12.50"), .string("0.01")])
        for region in ["ar", "ar-AE", "ar-EG", "fr-FR", "es-ES", "ja-JP", "fa-IR"] {
            let locale = Locale(identifier: region)
            let draft = Draft(original)
            let field = draft.editor("string", format: "decimal")
            let lines = field.lines(locale: locale)
            let format = FloatingPointFormatStyle<Double>(locale: locale).grouping(.never).precision(.fractionLength(2))
            let first = (-12.5).formatted(format)
            #expect(lines.wrappedValue == first + "\n" + 0.01.formatted(format))
            #expect(draft.value == original)
            lines.wrappedValue = first + "\n" + (-0.25).formatted(format)
            #expect(draft.value == .array([.string("-12.50"), .string("-0.25")]))
        }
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
            #expect(editor.lines(locale: Locale(identifier: "en")).wrappedValue.isEmpty)
            editor.lines(locale: Locale(identifier: "en")).wrappedValue = "1"
            editor.appendItem()
            editor.replace(0, with: nil)
            #expect(draft.value == original)
        }
    }
}
