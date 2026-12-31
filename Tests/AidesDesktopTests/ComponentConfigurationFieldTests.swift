import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentConfigurationFieldTests {
    typealias J = ComponentJSON

    private func check(_ spec: J, value: J?, required: Bool = true) -> Bool {
        let schema = J.object(["properties": .object(["field": spec]),
                               "required": .array(required ? [.string("field")] : [])])
        return ComponentConfiguration.validFields(schema: schema, value: J.object([:]).updating("field", value))
    }

    @Test func requiredOrderAndTypeDoNotDependOnTranslationOrNumericLookingTitles() {
        let schema = J.object(["required": .array([.string("z"), .string("x"), .string("z"), .string("missing")]),
            "properties": .object([
                "x": .object(["type": .string("integer"), "title": .string("001")]),
                "z": .object(["type": .string("string"), "title": .string("@l10n:translated"), "description": .string("@l10n:help")]),
                "b": .object(["type": .string("number"), "enum": .array([.number(3), .number(1)])]),
                "a": .object(["type": .string("boolean")])
            ])])
        for name in ["Date", "布尔值"] {
            let copy = ComponentCopy(tables: ["en": .object(["translated": .string(name), "help": .string("007")])],
                                     preferences: ["en"])
            let fields = ComponentConfigurationField.fields(schema, copy: copy)
            #expect(fields.map(\.id) == ["z", "x", "a", "b"])
            #expect(fields.map(\.required) == [true, true, false, false])
            #expect(fields.map { $0.kind } == [.text, .number, .toggle, .choice])
            #expect(fields.first?.title == name && fields.first?.detail == "007")
            #expect(fields.last?.options == [.number(3), .number(1)])
        }
    }

    @Test func scalarAbsenceFalseZeroAndStringPrecisionHaveDistinctMeanings() {
        let boolean = J.object(["type": .string("boolean")])
        #expect(!check(boolean, value: nil))
        #expect(check(boolean, value: nil, required: false))
        #expect(check(boolean, value: .bool(false)))
        #expect(!check(boolean, value: .number(0)))
        let integer = J.object(["type": .string("integer"), "minimum": .number(-8), "maximum": .number(0)])
        #expect(check(integer, value: .number(-8)))
        #expect(check(integer, value: .number(0)))
        #expect(!check(integer, value: .number(-8.1)))
        #expect(!check(integer, value: .number(-0.5)))
        #expect(!check(integer, value: .number(1)))
        let decimal = J.object(["type": .string("string"), "format": .string("decimal"), "scale": .number(2)])
        #expect(check(decimal, value: .string("-12.50")))
        #expect(!check(decimal, value: .number(12.5)))
        #expect(!check(decimal, value: .string("-12.503")))
        let options = J.object(["type": .string("string"), "enum": .array([.string(""), .string("007")])])
        #expect(check(options, value: .string("")))
        #expect(check(options, value: .string("007")))
        #expect(!check(options, value: .number(7)))
        #expect(!check(options, value: nil))
    }

    @Test func datesNeverNormalizeMissingInvalidOrCivilDaysThroughTheLocalTimeZone() throws {
        let date = J.object(["type": .string("string"), "format": .string("date")])
        #expect(check(date, value: nil, required: false))
        for raw in ["2027-02-29", "2001-4-09", "2024-13-09", "0000-01-01", "2029-12-21T12:00:00Z"] {
            #expect(!check(date, value: .string(raw)))
        }
        for raw in ["2024-02-29", "2011-12-30", "2027-01-01"] {
            let value = try #require(ComponentConfigurationDate.parse(.string(raw), instant: false))
            #expect(ComponentConfigurationDate.stored(value, instant: false) == .string(raw))
        }
        let time = date.updating("format", .string("date-time"))
        let iso = J.string("2027-01-02T03:04:05+10:00")
        #expect(check(time, value: iso))
        #expect(!check(time, value: .string("2027-01-02")))
        let instant = try #require(ComponentConfigurationDate.parse(iso, instant: true))
        let zone = try #require(TimeZone(secondsFromGMT: 36_000))
        #expect(ComponentConfigurationDate.stored(instant, instant: false, zone: zone) == .string("2027-01-02"))
        #expect(ComponentConfigurationDate.stored(instant, instant: true) == .string("2027-01-01T17:04:05Z"))
    }

    @Test func keepTypedAndUnavailableOptionsUntilDeliberatelyRemoved() {
        let offered: [J] = [.number(5), .number(7), .number(10)]
        let old = J.array([.number(7), .string("expired")])
        func choose(_ option: J, _ enabled: Bool, in value: J, maximum: Int = 3) -> J? {
            ComponentConfigurationChoices.select(option, enabled: enabled, in: value, offered: offered, maximum: maximum)
        }
        #expect(choose(.number(5), true, in: old) == .array([.number(7), .string("expired"), .number(5)]))
        #expect(choose(.number(5), true, in: old, maximum: 2) == old)
        #expect(choose(.string("5"), true, in: old) == old)
        #expect(choose(.number(7), false, in: old, maximum: 2) == .array([.string("expired")]))
        #expect(choose(.number(5), true, in: .bool(true)) == .bool(true))
        let spec = J.object(["type": .string("array"), "minItems": .number(1), "maxItems": .number(2),
                             "items": .object(["type": .string("integer"), "enum": .array(offered)])])
        #expect(check(spec, value: .array([.number(7)])))
        #expect(!check(spec, value: old))
        #expect(!check(spec, value: .array([])))
        #expect(!check(spec, value: .array(offered)))
    }

    @Test func onlyAnExplicitChoiceAmongLiveProjectedIdentitiesCanSatisfyAReference() {
        let field = J.object(["type": .string("string"), "format": .string("resource"),
                              "enum": .array([.string("allowed"), .string("quarantined")]), "default": .string("allowed")])
        let list = J.object(["type": .string("array"), "items": field, "default": .array([.string("allowed")])])
        let nested = J.object(["type": .string("object"), "properties": .object(["source": field]),
                               "default": .object(["source": .string("allowed")])])
        let schema = J.object(["properties": .object(["source": field, "list": list, "detail": nested]),
                               "required": .array([.string("source")])])
        let live = J.object(["id": .string("allowed"), "name": .string("A")])
        let rows = [live, live.updating("id", .string("quarantined")).updating("quarantined", .bool(true)),
                    live.updating("id", .string("outOfScope"))]
        let draft = ComponentConfiguration.applyingDefaults(schema, to: .object([:]))
        #expect(draft == .object([:]))
        #expect(ComponentConfiguration.eligible(rows, for: field) == [live])
        let selected = draft.updating("source", .string("allowed"))
        func legal(_ input: J, _ candidates: [J]) -> Bool {
            ComponentConfiguration.validReferences(schema: schema, value: input, references: ["resource": candidates])
        }
        #expect(!legal(draft, rows))
        #expect(legal(selected, rows))
        #expect(!legal(selected, []))
        #expect(!legal(selected, rows + [live]))
        #expect(!legal(selected.updating("list", .array([.string("outOfScope")])), rows))
        #expect(!legal(selected.updating("list", .array([.number(1)])), rows))
    }
}

extension ComponentConfigurationFieldTests {
    @Test func explicitEmptyAndUnsetAreSeparateDraftChoices() {
        func field(_ spec: J, required: Bool = true) -> ComponentConfigurationField {
            .init(id: "value", spec: spec, title: "Value", detail: nil, required: required)
        }
        let string = J.object(["type": .string("string"), "minLength": .number(0)])
        #expect(field(string).explicitEmpty == .string(""))
        #expect(field(string).textValue("") == .string(""))
        #expect(field(string, required: false).textValue("") == nil)
        #expect(field(string).textValue("007") == .string("007"))
        #expect(field(string.updating("format", .string("date"))).explicitEmpty == nil)
        #expect(field(string.updating("format", .string("resource"))).explicitEmpty == nil)
        for item in [string, string.updating("enum", .array([.string("A")])), string.updating("format", .string("resource"))] {
            let list = J.object(["type": .string("array"), "items": item, "maxItems": .number(0)])
            #expect(field(list).explicitEmpty == .array([]))
            #expect(!check(list, value: nil) && check(list, value: .array([])))
            #expect(!check(list, value: .array([.string("A")])))
            let atLeastOne = list.updating("maxItems", nil).updating("minItems", .number(1))
            #expect(field(atLeastOne).explicitEmpty == nil)
            #expect(!check(atLeastOne, value: .array([]), required: false))
            #expect(check(atLeastOne, value: nil, required: false))
        }
    }

    @Test func editingANumberCannotSilentlyKeepTheLastValidNumber() {
        let spec = J.object(["type": .string("number")])
        for raw in ["-", "1e", " ", "-.", "1.2.3", "1e309", "nan", "0x10"] {
            let edit = ComponentNumberEntry.parse(raw, locale: Locale(identifier: "en"), allowMissing: true)
            #expect(edit == .null)
            #expect(!check(spec, value: edit, required: false))
        }
        #expect(ComponentNumberEntry.parse("", locale: Locale(identifier: "en"), allowMissing: true) == nil)
        #expect(ComponentNumberEntry.parse("", locale: Locale(identifier: "en"), allowMissing: false) == .null)
        #expect(ComponentNumberEntry.parse("-1,75", locale: Locale(identifier: "fr"), allowMissing: true) == .number(-1.75))
        #expect(ComponentNumberEntry.parse("0", locale: Locale(identifier: "en"), allowMissing: true) == .number(0))
        #expect(ComponentNumberEntry.parse("1e-3", locale: Locale(identifier: "en"), allowMissing: true) == .number(0.001))
    }

    @Test func nativeRegionalNumbersRoundTripWithoutAssumingOneDigitSetPerLanguage() {
        let spec = J.object(["type": .string("number")])
        let amount = J.object(["type": .string("string"), "format": .string("decimal"), "scale": .number(2)])
        let field = ComponentConfigurationField(id: "price", spec: amount, title: "", detail: nil, required: false)
        for region in ["ar", "ar-AE", "ar-EG", "fr-FR", "es-ES", "ja-JP", "fa-IR"] {
            let locale = Locale(identifier: region)
            let signed = (-12.5).formatted(.number.locale(locale).grouping(.never))
            let fixed = (-12.5).formatted(.number.locale(locale).grouping(.never).precision(.fractionLength(2)))
            #expect(ComponentNumberFormat(locale: locale).display("-12.5") == signed)
            #expect(ComponentNumberEntry.parse(signed, locale: locale, allowMissing: true) == .number(-12.5))
            #expect(PageField.canonical(signed, node: spec, locale: locale) == .number(-12.5))
            #expect(field.displayedText(.string("-12.50"), locale: locale) == fixed)
            #expect(field.textValue(fixed, locale: locale) == .string("-12.50"))
            let partial = String(fixed.dropLast(2))
            #expect(ComponentNumberEntry.parse(partial, locale: locale, allowMissing: true) == .null)
            #expect(!field.accepts(field.textValue(partial, locale: locale)))
        }
    }

    @Test func localeNumberEditsAcceptTheDisplayedSignAndDigitsOnlyInNumericFields() {
        // Locale(identifier:) on macOS can discard "arab" as a redundant script
        // even when it is a Unicode numbering-system extension.
        let arabic = Locale(components: Locale.Components(identifier: "ar-EG-u-nu-arab"))
        #expect(arabic.numberingSystem.identifier == "arab")
        let french = Locale(identifier: "fr-FR")
        let signed = (-12.5).formatted(.number.locale(arabic).grouping(.never))
        #expect(signed.hasSuffix("١٢٫٥"))
        let format = ComponentNumberFormat(locale: arabic)
        #expect(format.display("-12.5") == signed)
        #expect(format.canonical(signed) == "-12.5")
        #expect(ComponentNumberEntry.parse(signed, locale: arabic, allowMissing: true) == .number(-12.5))
        #expect(ComponentNumberEntry.parse("-١٢٫٥", locale: arabic, allowMissing: true) == .number(-12.5))
        let positive = 12.formatted(.number.locale(arabic).sign(strategy: .always()))
        #expect(ComponentNumberEntry.parse(positive, locale: arabic, allowMissing: true) == .number(12))
        let spec = J.object(["type": .string("number"), "minimum": .number(-12.5)])
        let field = ComponentConfigurationField(id: "n", spec: spec, title: "", detail: nil, required: false)
        #expect(field.limits(locale: arabic) == "≥ " + signed)
        #expect(field.limits(locale: french) == "≥ -12,5")
        for raw in ["-", "١٫", "١٫٢.٣", "١٬٢٣٤", "١e-", "١⁴", "①", "٣\u{061C}٤", "\u{202E}-١", "١\u{200F}"] {
            let edit = ComponentNumberEntry.parse(raw, locale: arabic, allowMissing: true)
            #expect(edit == .null)
            #expect(!check(spec, value: edit, required: false))
            #expect(PageField.canonical(raw, node: spec, locale: arabic) == nil)
            let draft = ComponentNumberDraft(text: raw, locale: arabic, value: edit)
            #expect(draft.visible(for: .null, in: french) == raw)
            #expect(draft.visible(for: .number(0), in: french) == nil)
        }
        let draft = ComponentNumberDraft(text: signed, locale: arabic, value: .number(-12.5))
        #expect(draft.visible(for: .number(-12.5), in: arabic) == signed)
        #expect(draft.visible(for: .number(-12.5), in: french) == nil)
        #expect(draft.value == .number(-12.5))
    }

    @Test func decimalProjectionIsLosslessAndPlainStringsAndDatesAreUntouched() {
        let decimal = J.object(["type": .string("string"), "format": .string("decimal"), "scale": .number(2)])
        let field = ComponentConfigurationField(id: "price", spec: decimal, title: "", detail: nil, required: false)
        let input = J.object(["type": .string("decimal"), "scale": .number(2)])
        for raw in ["1,25", "١٫٢٥", " 12.50", "12.50 ", "1."] {
            #expect(!check(decimal, value: .string(raw)))
            #expect(!PageField.valid(input, value: .string(raw), choices: []))
        }
        for identifier in ["fr-FR", "ar-EG-u-nu-arab", "ar-AE-u-nu-latn", "ja", "es"] {
            let locale = Locale(components: Locale.Components(identifier: identifier))
            if identifier == "ar-AE-u-nu-latn" { #expect(locale.numberingSystem.identifier == "latn") }
            for raw in ["-12.50", "999999999999999999999999.09", "0.00"] {
                let display = field.displayedText(.string(raw), locale: locale)
                if identifier == "fr-FR" { #expect(display == raw.replacingOccurrences(of: ".", with: ",")) }
                if identifier == "ar-EG-u-nu-arab", raw == "-12.50" { #expect(display.hasSuffix("١٢٫٥٠")) }
                #expect(field.textValue(display, locale: locale) == .string(raw))
                #expect(PageField.canonical(display, node: input, locale: locale) == .string(raw))
                #expect(check(decimal, value: .string(raw)))
            }
            let invalid = field.displayedText(.string("0.123"), locale: locale)
            #expect(!check(decimal, value: field.textValue(invalid, locale: locale)))
            #expect(PageField.canonical(invalid, node: input, locale: locale) == nil)
            for raw in ["007", "12.50", "12,50", "١٢٫٥٠", "2024-02-29", "2024-02-29T11:10:00+10:00"] {
                let spec = J.object(["type": .string("string")])
                let plain = ComponentConfigurationField(id: "id", spec: spec, title: "", detail: nil, required: true)
                #expect(plain.displayedText(.string(raw), locale: locale) == raw)
                #expect(plain.textValue(raw, locale: locale) == .string(raw))
            }
        }
    }

    @Test func unknownKeysAreNotDiscardedToMakeARestrictedFormPass() {
        let schema = J.object(["properties": .object([:]), "additionalProperties": .bool(false)])
        let existing = J.object(["earlier": .bool(true)])
        #expect(!ComponentConfiguration.validFields(schema: schema, value: existing))
        #expect(ComponentConfiguration.validFields(schema: schema.updating("additionalProperties", .bool(true)), value: existing))
        #expect(ComponentConfiguration.applyingDefaults(schema, to: existing) == existing)
    }
}
