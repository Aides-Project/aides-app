import AidesCore
import AppKit
import Foundation
import Testing
@testable import AidesDesktop

struct KeynoteExportTests {
    private func powerpoint(hidden: Bool = false, reversed: Bool = false, chart: Bool = true,
                            notes: Bool = false, chartTarget: String = "../charts/chart1.xml",
                            chartBody: String = "<barChart><ser><val><numLit><pt idx='0'><v>3</v></pt></numLit></val></ser></barChart>") throws -> Data {
        let first = reversed ? "b" : "a", second = reversed ? "a" : "b"
        let order = """
            <p:presentation xmlns:p="urn:slides" xmlns:r="urn:rels">
                <p:sldIdLst><p:sldId id="3" r:id="\(first)"/><p:sldId id="4" r:id="\(second)"/></p:sldIdLst>
            </p:presentation>
            """
        let relationships = """
            <Relationships><Relationship Target="../ppt/slides/slide2.xml" Id="a" Type="urn:rels/slide"/>
            <Relationship Target="slides/slide1.xml" Id="b" Type="urn:rels/slide"/></Relationships>
            """
        let firstSlide = """
            <sld show="\(hidden ? 0 : 1)" xmlns:r="urn:rels"><t>测试</t>\(chart ? "<chart r:id='ch'/>" : "")</sld>
            """
        let chartRels = "<Relationships><Relationship Target='\(chartTarget)' Id='ch' Type='urn:rels/chart'/></Relationships>"
        let chartXML = "<chartSpace><chart><plotArea>\(chartBody)</plotArea></chart></chartSpace>"
        var files: [(String, Data)] = [
            ("[Content_Types].xml", Data("<Types/>".utf8)), ("_rels/.rels", Data("<Relationships/>".utf8)),
            ("ppt/presentation.xml", Data(order.utf8)), ("ppt/_rels/presentation.xml.rels", Data(relationships.utf8)),
            ("ppt/slides/slide2.xml", Data(firstSlide.utf8)), ("ppt/slides/slide1.xml", Data("<sld><t>Second</t></sld>".utf8))
        ]
        if chart {
            files.append(("ppt/slides/_rels/slide2.xml.rels", Data(chartRels.utf8)))
            files.append(("ppt/charts/chart1.xml", Data(chartXML.utf8)))
        }
        if notes { files.append(("ppt/notesSlides/notesSlide1.xml", Data("<notes><t>Private</t></notes>".utf8))) }
        return try IWorkArchive.store(files)
    }

    @Test func validatePowerPointSequenceByRelationshipsAndDetectLostCharts() throws {
        let export = KeynoteExport(pages: [.init(title: "测试", charts: 1), .init(title: "Second", charts: 0)])
        let valid = try powerpoint()
        try IWorkFormat.exported(valid, suffix: "pptx")
        try export.verifyPowerPoint(valid)
        for bad in try [powerpoint(hidden: true), powerpoint(reversed: true), powerpoint(chart: false)] {
            #expect(throws: AppleFailure.self) { try export.verifyPowerPoint(bad) }
        }
        #expect(throws: AppleFailure.unauthorized) { try IWorkFormat.exported(powerpoint(notes: true), suffix: "pptx") }
    }

    @Test func chartRequiresAnInternalRelationshipAndPlottedData() throws {
        let export = KeynoteExport(pages: [.init(title: "测试", charts: 1), .init(title: "Second", charts: 0)])
        try export.verifyPowerPoint(powerpoint(chartTarget: "/ppt/charts/chart1.xml"))
        try export.verifyPowerPoint(powerpoint(chartTarget: "../../ppt/charts/chart1.xml"))
        for target in ["../charts/chart2.xml", "https://example.invalid/chart.xml", "../charts/../charts/chart1.xml"] {
            #expect(throws: AppleFailure.self) { try export.verifyPowerPoint(powerpoint(chartTarget: target)) }
        }
        for body in ["", "<lineChart><ser/></lineChart>", "<pieChart><ser><val><numLit><pt><v>NaN</v></pt></numLit></val></ser></pieChart>"] {
            #expect(throws: AppleFailure.self) { try export.verifyPowerPoint(powerpoint(chartBody: body)) }
        }
    }

    @Test func pdfChecksActualPageCountAndVisibleTitles() throws {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var rect = CGRect(x: 0, y: 0, width: 300, height: 200)
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &rect, nil))
        for title in ["First", "Second"] {
            pdf.beginPDFPage(nil)
            let string = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 14)])
            pdf.textPosition = CGPoint(x: 40, y: 80)
            CTLineDraw(CTLineCreateWithAttributedString(string), pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let result = data as Data
        try IWorkFormat.exported(result, suffix: "pdf")
        let pages: [KeynoteExport.Page] = [.init(title: "First", charts: 0), .init(title: "Second", charts: 0)]
        try KeynoteExport(pages: pages).verifyPDF(result)
        #expect(throws: AppleFailure.unsupported) { try KeynoteExport(pages: pages.reversed()).verifyPDF(result) }
        #expect(throws: AppleFailure.invalid) { try KeynoteExport(pages: [pages[0]]).verifyPDF(result) }
    }

    @Test func exportNeverAsksForHiddenSlidesOrSpeakerNotes() throws {
        for format in [AEExport.pdf, .images, .powerPoint] {
            let peer = try KeynotePeer()
            peer.notes = format == .powerPoint ? "" : "Not for export"
            let folder = peer.root.appendingPathComponent("output")
            let target = try format.details(.keynote)
            let output = target.suffix.map { folder.appendingPathExtension($0) } ?? folder
            peer.override = { command, args in
                guard command == .keynoteExport else { return nil }
                let options = try #require(args["expr"])
                #expect(options.forKeyword(automationCode("Kxps"))?.booleanValue == false)
                #expect(options.forKeyword(automationCode("KxRC"))?.booleanValue == false)
                #expect(args["exft"]?.enumCodeValue == automationCode(target.code))
                if format == .images {
                    #expect(options.forKeyword(automationCode("Kxif"))?.enumCodeValue == automationCode("Kifp"))
                }
                return .null()
            }
            let proof = try peer.session("export", extra: [.output(output)]).run { ae in
                try KeynoteExport.write(KeynoteDocument(ae, ae.open(peer.source)), to: output, as: format)
            }
            #expect(proof.pages.count == 2)
            #expect(peer.changes == [.open, .keynoteExport, .close])
        }
        for hidden in [true, false] {
            let peer = try KeynotePeer()
            peer.hidden = hidden
            peer.notes = hidden ? "" : "Private"
            let output = peer.root.appendingPathComponent("result.pptx")
            #expect(throws: AppleFailure.unknown) {
                try peer.session("export", extra: [.output(output)]).run { ae in
                    try KeynoteExport.write(KeynoteDocument(ae, ae.open(peer.source)), to: output, as: .powerPoint)
                }
            }
            #expect(peer.changes == [.open])
        }
    }
}
