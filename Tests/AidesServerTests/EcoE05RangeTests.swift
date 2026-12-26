import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE05RangeTests {
    @Test func stableCoordinates() throws {
        let r = try SheetsRange("Z9:AB11")
        #expect(r.qualified("Q1's 编制") == "'Q1''s 编制'!Z9:AB11")
        #expect(r.address(1) == "AA9")
        #expect(r.address(8) == "AB11")
        #expect(r.grid(0,lastRow:true)["startRowIndex"] == .int(10))
        #expect(try r.overlaps(.object([:]),id:0))
        #expect(try !r.overlaps(.object(["endRowIndex":.int(8)]),id:0))
        #expect(try r.overlaps(.object(["sheetId":.int(7),"startColumnIndex":.int(27)]),id:7))
        #expect(throws: ComponentAdapterError.denied) { try r.overlaps(.object([:]),id:1) }
        #expect(throws: ComponentAdapterError.denied) { try r.overlaps(.object(["endRowIndex":.string("7")]),id:0) }
    }

    @Test func missingProtectionBoundsAreOpenButExplicitBoundsMustBeValid() throws {
        let r = try SheetsRange("Z9:AB11")
        #expect(try !r.overlaps(.object(["startRowIndex":.int(11)]),id:0))
        #expect(try r.overlaps(.object(["startRowIndex":.int(10)]),id:0))
        #expect(try !r.overlaps(.object(["startColumnIndex":.int(28)]),id:0))
        #expect(try !r.overlaps(.object(["endColumnIndex":.int(25)]),id:0))
        let malformed: [CJ] = [
            .object(["endRowIndex":.null]),
            .object(["startColumnIndex":.number(2.5)]),
            .object(["startRowIndex":.int(-1)]),
            .object(["startRowIndex":.int(8),"endRowIndex":.int(8)])
        ]
        for value in malformed {
            #expect(throws:ComponentAdapterError.denied) { try r.overlaps(value,id:0) }
        }
    }

    @Test func rejectUnboundedOrAmbiguous() {
        for invalid in ["",":A1","A1:", "A:B","A12:B1","X!A1","A1:B1:C1","Z0","B01","A1:A101","Ａ1","A1,A2","R2C3"] {
            #expect(throws: ComponentAdapterError.invalid) { try SheetsRange(invalid) }
        }
    }
}
