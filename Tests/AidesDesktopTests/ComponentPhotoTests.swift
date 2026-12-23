import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

struct ComponentPhotoTests {
    typealias JSON = ComponentJSON
    typealias Action = ComponentPhotoAction

    @Test func calendarAndNames() {
        var dates = ComponentPhotoDates(today: Date(timeIntervalSince1970: 86_400 * 30 + 1))
        #expect(dates.fields(offset: 20) == .object([
            "from": .string("1970-01-02"), "to": .string("1970-01-31"), "offset": .number(20)]))
        dates.to = dates.from.addingTimeInterval(365 * 86_400)
        #expect(dates.valid)
        dates.to = dates.from.addingTimeInterval(366 * 86_400)
        #expect(!dates.valid)
        dates.to = dates.from.addingTimeInterval(-86_400)
        #expect(!dates.valid)
        #expect(Action.validName("相册"))
        #expect(Action.validName("样本.jpg", jpeg: true))
        for name in ["", "a.png", "x/y.jpg", "../x.jpg", ".x.jpg", "x\u{202E}.jpg", String(repeating: "样", count: 32) + ".jpg"] {
            #expect(!Action.validName(name, jpeg: true))
        }
        #expect(Action.allCases.filter { !$0.requiresApproval } == [.list, .preview, .classify])
    }

    static func image(width: Int = 64, type: NSBitmapImageRep.FileType = .jpeg) throws -> JSON {
        let pixels = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<32 {
            for x in 0..<width {
                pixels.setColor(NSColor(deviceRed: CGFloat(x) / CGFloat(width), green: CGFloat(y) / 32,
                                         blue: 0.5, alpha: 1), atX: x, y: y)
            }
        }
        let data = try #require(pixels.representation(using: type, properties: [:]))
        return .string(data.base64EncodedString())
    }

    @Test func onlyBoundedJPEG() throws {
        let image = try ComponentPhoto.thumbnail(.object(["preview": Self.image()]))
        #expect(image.width == 64 && image.height == 32)
        for invalid in [try Self.image(type: .png), try Self.image(width: 385),
                        .string("not base64"), .string(String(repeating: "x", count: 262_145))] {
            #expect(throws: (any Error).self) { try ComponentPhoto.thumbnail(.object(["preview": invalid])) }
        }
    }

    @Test func boundedVisionResult() throws {
        typealias Result = ComponentPhoto.Classification
        let row = JSON.object(["label": .string("gradient"), "confidence": .number(0.7)])
        let valid = try Result.read(.object(["labels": .array([row])]))
        #expect(valid == [Result(label: "gradient", confidence: 0.7)])
        for invalid in [[row.updating("confidence", .number(2))], [row.updating("label", .string("a\nb"))],
                        Array(repeating: row, count: 6)] {
            #expect(throws: (any Error).self) { try Result.read(.object(["labels": .array(invalid)])) }
        }
    }
}
