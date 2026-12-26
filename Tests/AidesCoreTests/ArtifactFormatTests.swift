import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Test func artifactContainersValidateBeforeUse() throws {
    let bytes = Data(repeating: 65, count: ArtifactFormat.text.maximumBytes)
    #expect(ArtifactFormat.text.accepts(bytes))
    #expect(!ArtifactFormat.text.accepts(bytes + Data([65])))
    #expect(!ArtifactFormat.markdown.accepts(Data([65, 0])))
    #expect(!ArtifactFormat.csv.accepts(Data([0xff])))
    #expect(!ArtifactFormat.canvas.accepts(Data(#"{"a":1,"\u0061":2}"#.utf8)))
    #expect(!ArtifactFormat.chart.accepts(Data(#"{"value":1e999}"#.utf8)))
    #expect(!ArtifactFormat.chart.accepts(Data("[]".utf8)))
    #expect(ArtifactFormat.chart.accepts(Data(#"{"series":[0.5,1]}"#.utf8)))
    #expect(ArtifactFormat.digest(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
}

@Test func artifactImagesCheckRealTypeAndDimensions() throws {
    for width in [8, 8_193] {
        let context = try #require(CGContext(data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        for type in [UTType.png, UTType.jpeg] {
            let data = NSMutableData()
            let sink = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(sink, image, nil)
            #expect(CGImageDestinationFinalize(sink))
            #expect(ArtifactFormat.png.accepts(data as Data) == (width == 8 && type == .png))
            #expect(ArtifactFormat.jpeg.accepts(data as Data) == (width == 8 && type == .jpeg))
        }
    }
}

@Test func artifactPDFRequiresReadableContainer() throws {
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: data))
    var page = CGRect(x: 0, y: 0, width: 100, height: 100)
    let context = try #require(CGContext(consumer: consumer, mediaBox: &page, nil))
    context.beginPDFPage(nil)
    context.fill(page)
    context.endPDFPage()
    context.closePDF()
    #expect(ArtifactFormat.pdf.accepts(data as Data))
    #expect(!ArtifactFormat.pdf.accepts(Data("text".utf8)))
    #expect(!ArtifactFormat.png.accepts(data as Data))
}
