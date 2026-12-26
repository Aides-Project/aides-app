import AidesCore
import Foundation
import Testing

struct EcoServiceBitmapPreviewTests {
    @Test(arguments:[ServiceBitmapPreview.slides,.immich])
    func onePageProjectionFitsThePrivatePickupLimit(_ route:ServiceBitmapPreview) throws {
        let slides = route == .slides
        let side = slides ? 200 : 288
        // Every base64 slash may be escaped by JSONEncoder.
        let pixels = Data(repeating:255,count:side * side * 4).base64EncodedString()
        var bitmap: [String:ComponentJSON] = [
            "type":.string("bitmap"), "page":.number(1), "pages":.number(1),
            "width":.number(Double(side)), "height":.number(Double(side)), "rgbx":.string(pixels)]
        let limit = Double(slides ? 524_288 : 2_097_152)
        var fields: [String:ComponentJSON] = [
            "name":.string(slides ? "slide.png" : "photo.jpg"), "kind":.string("staged"),
            "mediaType":.string(slides ? "image/png" : "image/jpeg"), "size":.number(limit),
            "preview":.object(bitmap)]
        #expect(route.accepts(.object(fields)))
        #expect(try JSONEncoder().encode(ComponentJSON.object(fields)).count < 1 << 20)
        for key in ["contentUrl","handle","file","transfer","text"] {
            fields[key] = .string("secret")
            #expect(!route.accepts(.object(fields)))
            fields[key] = nil
        }
        fields["size"] = .number(limit + 1)
        #expect(!route.accepts(.object(fields)))
        fields["size"] = .number(1)
        for (key,value) in [("pages",ComponentJSON.number(2)),("page",.number(0)),("rgbx",.string("----")),
                            ("contentUrl",.string("secret")),("width",.number(Double(side + 1)))] {
            let saved = bitmap[key]
            bitmap[key] = value
            fields["preview"] = .object(bitmap)
            #expect(!route.accepts(.object(fields)))
            bitmap[key] = saved
        }
    }
}
