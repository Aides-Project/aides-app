import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct NumbersContractTests {
    @Test func rangesRejectOutOfBoundsAndParseRectanglesInRowOrder() throws {
        #expect(try NumbersRange("Z9:AA10").addresses.map(\.a1) == ["Z9", "AA9", "Z10", "AA10"])
        #expect(try NumbersRange("B2").count == 1)
        for invalid in ["B2:A3", "B2:B1", "A", "A0", "$B2", "Ａ3", "1", "A1:B2:", "A1\n", "A1::B1",
                        "Budget::A1", "A0001", "A1:ZZZ999999", "A1:A129", "AAAA1"] {
            #expect(throws: AppleFailure.self) { try NumbersRange(invalid) }
        }
    }

    @Test func expressionsAuthorizeAllReferencesBeforeOpening() throws {
        let range = try NumbersRange("B2:C5")
        let formula = try NumbersFormula(address: "C5", expression: "=ROUND(SUM($B$2:B4)*0.5,2)", range: range)
        #expect(formula.references.map(\.a1).sorted() == ["B2", "B3", "B4"])
        #expect(formula.matches("=ROUND(SUM($B$2:B4) × 0.5, 2)"))
        #expect(!formula.matches("=ROUND(SUM(B1:B4)*0.5,2)"))
        for ok in ["=IF(B2>0,B2,0)", "=MIN(B3;C4)", "=ABS(-1)", "=COUNT(B2:B4)", "=(B2+C2)/3", "=PRODUCT(B3:B5)"] {
            _ = try NumbersFormula(address: "C5", expression: ok, range: range)
        }
        for invalid in ["=SUM(A1:B3)", "=SUM(B2:C5)", "=C5", "=C6", "=$A$2", "=B2::C2", "=Sheet::B2", "=B2 + X",
                        "=B2:C3:B4", "=B2 C3", "=B2(1)", "=INDIRECT(B2)", "=SUM()", "=IF(C2)", "=ROUND(B3,)",
                        "=1+", "=(", "=B2+☃", "=SUM(B2:A3)", "=B2:H2", "=B2:B10000", "=B2&&B2"] {
            #expect(throws: AppleFailure.self) { try NumbersFormula(address: "C5", expression: invalid, range: range) }
        }
        #expect(throws: AppleFailure.invalid) { try NumbersFormula(address: "A1", expression: "=2", range: range) }
    }

    @Test func typedInputsKeepDatesPrecisionAndFormulaIntentSeparate() throws {
        for invalid in [" =1+1", "+2", "\tcmd", "＠SUM", "\u{FEFF}-123", "\rtest", "−B2", "＝SUM(A1)"] {
            #expect(throws: AppleFailure.invalid) { try NumbersValue(kind: "text", raw: invalid) }
        }
        for invalid in ["1e14", "1,000", "NaN", "0x10", "1234567890123456"] {
            #expect(throws: AppleFailure.invalid) { try NumbersValue(kind: "number", raw: invalid) }
        }
        #expect(try NumbersValue(kind: "text", raw: "001") == .text("001"))
        #expect(try NumbersValue(kind: "number", raw: "-123.456789012345") == .number(-123.456789012345))
        #expect(try NumbersValue(kind: "date", raw: "2024-02-29T12:30:01Z").raw == "2024-02-29T12:30:01Z")
        #expect(throws: AppleFailure.invalid) { try NumbersValue(kind: "date", raw: "2026-02-29T00:00:00Z") }
        #expect(try NumbersValue(kind: "boolean", raw: "true") == .boolean(true))
    }

    @Test func csvUsesOnlySelectedDisplayAndEscapesUntrustedData() throws {
        let range = try NumbersRange("C3:D4")
        let values = ["=cmd", "中,文\"稿", "12.30", "-45.60"]
        let cells = zip(range.addresses, values).map { address, value in
            NumbersCell(address: address, value: .number(12.30), formula: "=secret", display: value)
        }
        #expect(try String(decoding: NumbersCell.csv(cells, range: range), as: UTF8.self) ==
                "\"'=cmd\",\"中,文\"\"稿\"\r\n\"12.30\",\"-45.60\"\r\n")
        #expect(throws: AppleFailure.conflict) { try NumbersCell.csv(cells, range: NumbersRange("A1:B2")) }
    }

    @Test func unknownFieldsWrongTypesMissingScopesAndUnsafeDestinationsFailClosed() throws {
        let base: [String: ComponentJSON] = ["name": .string("copy.numbers"), "version": .string("v1"),
            "sheet": .string("Budget"), "table": .string("Revenue"), "range": .string("B1:B2"),
            "kind": .string("number"), "values": .array([.string("0"), .string("1")])]
        _ = try NumbersPlan(operation: "cells", input: .object(base))
        var multiline = base
        multiline["lines"] = .string("0\r\n1")
        #expect(throws: AppleFailure.invalid) { try NumbersPlan(operation: "cells", input: .object(multiline)) }
        multiline["values"] = nil
        _ = try NumbersPlan(operation: "cells", input: .object(multiline))
        for invalid in ["0\n1\n", "0\n", "0\r1", "0\n1\n2"] {
            multiline["lines"] = .string(invalid)
            #expect(throws: AppleFailure.invalid) { try NumbersPlan(operation: "cells", input: .object(multiline)) }
        }
        for key in base.keys {
            #expect(throws: AppleFailure.invalid) {
                try NumbersPlan(operation: "cells", input: .object(base.filter { $0.key != key }))
            }
        }
        for (key, value) in ["sheet": .bool(true), "kind": .string("formula"), "values": .array([.number(1)]),
                             "path": .string("a"), "name": .string("../copy.numbers"), "address": .string("C1")] as [String: ComponentJSON] {
            #expect(throws: AppleFailure.invalid) {
                try NumbersPlan(operation: "cells", input: .object(base.merging([key: value]) { $1 }))
            }
        }
        #expect(throws: AppleFailure.invalid) {
            try NumbersPlan(operation: "export", input: .object(["name": .string("copy.csv"), "format": .string("csv"),
                                                                  "version": .string("v1")]))
        }
    }
}
