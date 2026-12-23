import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidesDesktop

enum IWorkSample {
    static func archive(_ extras: [(String, Data)] = [], autoplay: Bool = false) throws -> Data {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["AutoPlay": autoplay],
                                                       format: .binary, options: 0)
        return try IWorkArchive.store([("Index/Document.iwa", Data([0, 1, 0, 0, 1])),
                                       ("Index/Metadata.iwa", Data([1])),
                                       ("Metadata/Properties.plist", plist)] + extras)
    }

    static func image() throws -> Data {
        let buffer = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil))
        let context = try #require(CGContext(data: nil, width: 30, height: 20, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let props = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Synthetic Artist"]]
        CGImageDestinationAddImage(encoder, image, props as CFDictionary)
        guard CGImageDestinationFinalize(encoder) else { throw AppleFailure.invalid }
        return buffer as Data
    }
}

struct IWorkFormatTests {
    @Test func rejectsTraversalDuplicatesCorruptLengthsEncryptedAndInvalidCRC() throws {
        let zip = try IWorkArchive.store([("Index/File.iwa", Data([1]))])
        #expect(try IWorkArchive(zip).members == ["Index/File.iwa": Data([1])])
        for name in ["../path", "/path", "a/../path", "A\\path", "a:path", "."] {
            #expect(throws: AppleFailure.invalid) { try IWorkArchive(IWorkArchive.store([(name, Data())])) }
        }
        #expect(throws: AppleFailure.invalid) { try IWorkArchive(IWorkArchive.store([("a", Data()), ("A", Data())])) }
        for index in [0, 6, 14, 18, 22, 26, 28, 30, 44, zip.count - 6] {
            var broken = zip
            broken[index] ^= 1
            #expect(throws: AppleFailure.invalid) { try IWorkArchive(broken) }
        }
        for end in 0..<zip.count {
            #expect(throws: AppleFailure.invalid) { try IWorkArchive(zip.prefix(end)) }
        }
        let deflated = try #require(Data(base64Encoded:
            "UEsDBBQAAAAIAF0JmF2CidH3BwAAAAUAAAAHAAAARXhhbXBsZfNIzcnJBwBQSwECFAMUAAAACABdCZhdgonR9wcAAAAFAAAABwAAAAAAAAAAAAAAgAEAAAAARXhhbXBsZVBLBQYAAAAAAQABADUAAAAsAAAAAAA="))
        #expect(try IWorkArchive(deflated).members["Example"] == Data("Hello".utf8))
    }

    @Test func nativeRequiresContainerStructureAndBlocksMedia() throws {
        let pages = try IWorkSample.archive()
        try IWorkFormat.native(pages, target: .pages)
        #expect(throws: AppleFailure.invalid) { try IWorkFormat.native(pages, target: .numbers) }
        #expect(throws: AppleFailure.invalid) { try IWorkFormat.native(pages, target: .keynote) }
        #expect(throws: AppleFailure.invalid) { try IWorkFormat.native(Data("not a slide deck".utf8), target: .keynote) }
        let numbers = try IWorkSample.archive([("Index/Tables/Tile.iwa", Data([1]))])
        try IWorkFormat.native(numbers, target: .numbers)
        let slides = [("Index/Slide.iwa", Data([1])), ("Index/MasterSlide.iwa", Data([1]))]
        #expect(throws: AppleFailure.unauthorized) {
            try IWorkFormat.native(IWorkSample.archive(slides, autoplay: true), target: .keynote)
        }
        #expect(throws: AppleFailure.unauthorized) {
            try IWorkFormat.native(IWorkSample.archive(slides + [("Data/test.mov", Data([1]))]), target: .keynote)
        }
    }

    @Test func pixelsOnlyAndFormatCheck() throws {
        let jpeg = try IWorkSample.image()
        let data = try IWorkFormat.png(jpeg, suffix: "jpg")
        #expect(data.starts(with: [137, 80, 78, 71]))
        #expect(data.range(of: Data("Synthetic Artist".utf8)) == nil)
        #expect(throws: AppleFailure.invalid) { try IWorkFormat.png(jpeg, suffix: "png") }
        #expect(throws: AppleFailure.invalid) { try IWorkFormat.png(Data("png".utf8), suffix: "png") }
    }

    @Test func validatesOutputsAndRejectsNotesOrSpreadsheetInjection() throws {
        let office = [("[Content_Types].xml", Data("<Types/>".utf8)), ("_rels/.rels", Data("<Relationships/>".utf8))]
        let deck = office + [("ppt/presentation.xml", Data("<presentation/>".utf8)),
                             ("ppt/slides/slide1.xml", Data("<sld/>".utf8))]
        try IWorkFormat.exported(IWorkArchive.store(deck), suffix: "pptx")
        let notes = ("ppt/notesSlides/notesSlide1.xml", Data("<t>private</t>".utf8))
        #expect(throws: AppleFailure.unauthorized) { try IWorkFormat.exported(IWorkArchive.store(deck + [notes]), suffix: "pptx") }
        try IWorkFormat.exported(IWorkArchive.store(office + [("word/document.xml", Data("<document/>".utf8))]), suffix: "docx")
        for ext in ["pdf", "epub", "docx", "xlsx", "pptx"] {
            #expect(throws: AppleFailure.invalid) { try IWorkFormat.exported(Data("invalid".utf8), suffix: ext) }
        }
        try IWorkFormat.exported(Data("日期,Amount\r\n\"a\"\"b\",-38.56".utf8), suffix: "csv")
        for row in ["a,=SUM(1)", "a,\" @x\"", "a,\"-cmd\"", "abc\n+test", "\u{feff}=1+2", "b,\"invalid"] {
            #expect(throws: AppleFailure.invalid) { try IWorkFormat.exported(Data(row.utf8), suffix: "csv") }
        }
    }
}
