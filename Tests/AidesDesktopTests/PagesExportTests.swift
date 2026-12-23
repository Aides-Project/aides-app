import AidesCore
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import AidesDesktop

struct PagesExportTests {
    let sample = "August 月报"

    @Test func readableTwoPagePDFAndWrongPageCount() throws {
        var bounds = CGRect(x: 0, y: 0, width: 360, height: 260)
        let bytes = NSMutableData()
        let stream = try #require(CGDataConsumer(data: bytes))
        let context = try #require(CGContext(consumer: stream, mediaBox: &bounds, nil))
        for line in ["August 2026", "Page 2"] {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 20, y: 100)
            let text = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 16, nil)
            ])
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            context.endPDFPage()
        }
        context.closePDF()
        try IWorkFormat.exported(bytes as Data, suffix: "pdf")
        try PagesExport(format: .pdf, pages: 2, text: "August 2026\nPage 2").verify(bytes as Data)
        #expect(throws: AppleFailure.conflict) {
            try PagesExport(format: .pdf, pages: 2, text: "August 2026\nPage 3").verify(bytes as Data)
        }
        #expect(throws: AppleFailure.conflict) {
            try PagesExport(format: .pdf, pages: 1, text: "August 2026").verify(bytes as Data)
        }
        #expect(throws: AppleFailure.conflict) {
            try PagesExport(format: .pdf, pages: 2, text: "Not in this document").verify(bytes as Data)
        }
    }

    @Test func wordTextMustMatchVisibleRuns() throws {
        let xml = #"<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>August</w:t></w:r><w:r><w:t>月报</w:t></w:r></w:p></w:body></w:document>"#
        let data = try IWorkArchive.store([
            ("word/document.xml", Data(xml.utf8)),
            ("[Content_Types].xml", Data("<Types/>".utf8)),
            ("_rels/.rels", Data("<Relationships/>".utf8))])
        try IWorkFormat.exported(data, suffix: "docx")
        try PagesExport(format: .word, pages: 1, text: sample).verify(data)
        #expect(throws: AppleFailure.conflict) {
            try PagesExport(format: .word, pages: 1, text: "December").verify(data)
        }
    }

    @Test func wordCannotUseHiddenOrRemovedRunsAsProofAndMustExcludeComments() throws {
        let word = PagesExport(format: .word, pages: 1, text: sample)
        func archive(_ fragment: String, comments: Bool = false) throws -> Data {
            let xml = #"<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p>\#(fragment)</w:p></w:body></w:document>"#
            var entries = [("word/document.xml", Data(xml.utf8))]
            if comments { entries.append(("word/comments.xml", Data("<comments/>".utf8))) }
            return try IWorkArchive.store(entries)
        }
        let run = "<w:r><w:t>August 月报</w:t></w:r>"
        for body in ["<w:moveFrom>\(run)</w:moveFrom>", "<w:del>\(run)</w:del>",
                     "<w:r><w:rPr><w:vanish/></w:rPr><w:t>August 月报</w:t></w:r>",
                     "<other:t xmlns:other='urn:different'>August 月报</other:t>"] {
            #expect(throws: AppleFailure.conflict) { try word.verify(archive(body)) }
        }
        #expect(throws: AppleFailure.unauthorized) { try word.verify(archive(run, comments: true)) }
    }

    @Test func epubNavigationAndInvisibleTextCannotVerifyAChapter() throws {
        for element in ["nav", "script", "style", "section hidden='hidden'", "template"] {
            let tag = String(element.prefix { $0 != " " })
            let html = "<html><body><\(element)>August 月报</\(tag)><p>Other</p></body></html>"
            let data = try IWorkArchive.store([("chapter.xhtml", Data(html.utf8))])
            #expect(throws: AppleFailure.conflict) {
                try PagesExport(format: .epub, pages: 1, text: sample).verify(data)
            }
        }
    }

    @Test func epubExcludesMetadataAndExternalEntities() throws {
        let body = "<!DOCTYPE html><html><head><title>private</title></head><body><p>August 月报</p></body></html>"
        let data = try IWorkArchive.store([
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("<container/>".utf8)),
            ("book.opf", Data("<package/>".utf8)),
            ("chapter.xhtml", Data(body.utf8))])
        try IWorkFormat.exported(data, suffix: "epub")
        try PagesExport(format: .epub, pages: 1, text: sample).verify(data)
        #expect(throws: AppleFailure.conflict) {
            try PagesExport(format: .epub, pages: 1, text: "private").verify(data)
        }
        let malicious = "<!DOCTYPE html [<!ENTITY outside SYSTEM 'urn:aides:synthetic'>]><html><body>&outside;</body></html>"
        let invalid = try IWorkArchive.store([("chapter.xhtml", Data(malicious.utf8))])
        #expect(throws: AppleFailure.invalid) {
            try PagesExport(format: .epub, pages: 1, text: sample).verify(invalid)
        }
    }
}
