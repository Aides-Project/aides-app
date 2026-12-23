import AidesCore
import Foundation
import CoreText
import Testing
@testable import AidesDesktop

struct NumbersExportTests {
    @Test func exportedPDFMustContainTheSelectedDisplaySample() throws {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 300, height: 300)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        let text = NSAttributedString(string: "Budget 123.50")
        context.textPosition = CGPoint(x: 30, y: 150)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        context.endPDFPage()
        context.closePDF()
        try IWorkFormat.exported(data as Data, suffix: "pdf")
        func verify(_ display: String) throws {
            let cell = try NumbersCell(address: NumbersAddress("B2"), value: .number(123.5), formula: "", display: display)
            try NumbersExport(samples: [cell]).verify(data as Data, as: .pdf)
        }
        try verify("123.50")
        #expect(throws: AppleFailure.conflict) { try verify("123.51") }
    }

    @Test func xlsxReadbackChecksSharedTextAndNumericResults() throws {
        let samples = try NumbersExport(samples: [
            NumbersCell(address: NumbersAddress("A1"), value: .text("预算"), formula: "", display: "预算"),
            NumbersCell(address: NumbersAddress("B2"), value: .number(1.25), formula: "=SUM(B3:B4)", display: "1.25")
        ])
        func excel(_ amount: String, _ title: String) throws -> Data {
            let files = [
                "xl/workbook.xml": "<workbook><sheets><sheet name='Budget'/></sheets></workbook>",
                "xl/sharedStrings.xml": "<sst><si><t>\(title)</t></si></sst>",
                "xl/worksheets/sheet1.xml": """
                    <worksheet><sheetData><row><c t='s'><v>0</v></c><c><f>SUM(B3:B4)</f><v>\(amount)</v></c></row></sheetData></worksheet>
                    """
            ]
            return try IWorkArchive.store(files.map { ($0.key, Data($0.value.utf8)) })
        }
        try samples.verify(excel("1.25", "预算"), as: .excel)
        #expect(throws: AppleFailure.conflict) { try samples.verify(excel("1.2", "预算"), as: .excel) }
        #expect(throws: AppleFailure.conflict) { try samples.verify(excel("1.25", "其他"), as: .excel) }
        #expect(throws: AppleFailure.invalid) { try samples.verify(excel("1.25", "<!DOCTYPE bad>"), as: .excel) }
        #expect(throws: AppleFailure.unsupported) { try samples.verify(excel("1.25", "预算"), as: .csv) }
    }

    @Test func equalExcelValuesCannotStandInForMultipleSamplesOrLostFormulas() throws {
        let amount = try NumbersCell(address: NumbersAddress("A1"), value: .number(10), formula: "", display: "10")
        let total = try NumbersCell(address: NumbersAddress("B2"), value: .number(10), formula: "=SUM(B3:B4)", display: "10")
        let samples = NumbersExport(samples: [amount, total, amount])
        let literal = "<c><v>10</v></c>"
        let computed = "<c><f>SUM(B3:B4)</f><v>10</v></c>"
        try samples.verify(excel(literal + computed + literal), as: .excel)
        for lost in [literal + computed, literal + literal + literal,
                     literal + literal + "<c><f>SUM(B6:B7)</f><v>10</v></c>",
                     literal + literal + "<c><f>SUM(B3:B4)</f><v>12</v></c>"] {
            #expect(throws: AppleFailure.conflict) { try samples.verify(excel(lost), as: .excel) }
        }
    }

    @Test func excelSerialCannotAccountForBothADateAndANumber() throws {
        let date = Date(timeIntervalSince1970: 1_700_051_234)
        let local = date.timeIntervalSince1970 + Double(TimeZone.current.secondsFromGMT(for: date))
        let serial = 25569 + local / 86400
        let samples = try NumbersExport(samples: [
            NumbersCell(address: NumbersAddress("A1"), value: .number(serial), formula: "", display: String(serial)),
            NumbersCell(address: NumbersAddress("B2"), value: .date(date), formula: "", display: date.ISO8601Format())
        ])
        let cell = "<c><v>\(serial)</v></c>"
        try samples.verify(excel(cell + cell), as: .excel)
        #expect(throws: AppleFailure.conflict) { try samples.verify(excel(cell), as: .excel) }
    }

    private func excel(_ cells: String) throws -> Data {
        try IWorkArchive.store([
            ("xl/workbook.xml", Data("<workbook><sheets><sheet name='Budget'/></sheets></workbook>".utf8)),
            ("xl/worksheets/sheet1.xml", Data("<worksheet><sheetData><row>\(cells)</row></sheetData></worksheet>".utf8))
        ])
    }
}
