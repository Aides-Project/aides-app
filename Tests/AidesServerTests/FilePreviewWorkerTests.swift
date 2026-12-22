#if DEBUG
import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import AidesServer

private final class PreviewTestBundle {}

struct FilePreviewWorkerTests {
    private func preview(_ bytes:Data, type:String, page:Int = 1) async throws -> CJ {
        let job = FormatInvocation(previewHandle:Host.token(),type:type,page:page)
        let directory = Bundle(for:PreviewTestBundle.self).bundleURL.deletingLastPathComponent()
        return try await job.run([bytes],directory:directory,check:{}).result
    }

    @Test func sandboxRendersOnlyOneRequestedPage() async throws {
        let bytes = NSMutableData()
        let sink = try #require(CGDataConsumer(data:bytes))
        var box = CGRect(x:0,y:0,width:320,height:640)
        let pdf = try #require(CGContext(consumer:sink,mediaBox:&box,nil))
        for shade:CGFloat in [1,0] {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(gray:shade,alpha:1)
            pdf.fill(box)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let result = try await preview(bytes as Data,type:"pdf",page:2)
        #expect(result["pages"] == .int(2))
        #expect(result["page"] == .int(2))
        #expect(result["width"] == .int(144))
        #expect(result["height"] == .int(288))
        let pixels = try #require(Data(base64Encoded:result["rgbx"]?.text ?? ""))
        #expect(pixels.count == 144*288*4)
        #expect(pixels.starts(with:[0,0,0,255]))
        let file = bytes as Data
        await #expect(throws:ComponentAdapterError.invalid) { try await preview(file,type:"pdf",page:3) }
        await #expect(throws:ComponentAdapterError.invalid) { try await preview(file,type:"png") }
    }

    @Test func formatsArePrivateBoundedAndDoNotForwardSource() async throws {
        #expect(throws:ComponentAdapterError.unavailable) {
            try FormatInvocation(profile:"preview",action:"inspect",input:.object([:]))
        }
        let context = try #require(CGContext(data:nil,width:602,height:301,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red:1,green:0,blue:0,alpha:1)
        context.fill(CGRect(x:0,y:0,width:602,height:301))
        let image = try #require(context.makeImage())
        for type in ["png","jpeg"] {
            let bytes = NSMutableData()
            let sink = try #require(CGImageDestinationCreateWithData(bytes,("public."+type) as CFString,1,nil))
            CGImageDestinationAddImage(sink,image,nil)
            try #require(CGImageDestinationFinalize(sink))
            let result = try await preview(bytes as Data,type:type)
            #expect(result["width"] == .int(288))
            #expect(result["height"] == .int(144))
            let pixels = try #require(Data(base64Encoded:result["rgbx"]?.text ?? ""))
            #expect(pixels.count == 288*144*4)
            #expect(pixels[0] > 245 && pixels[1] < 10 && pixels[2] < 10)
            #expect(result.objectValue?.count == 6)
        }
        for type in ["png","jpeg","pdf","svg"] {
            await #expect(throws:ComponentAdapterError.invalid) {
                try await preview(Data("<svg href='https://invalid.example'/>".utf8),type:type)
            }
        }
    }
}
#endif
