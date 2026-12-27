import AidesCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidesDesktop

private func testGalleryBytes(_ type: UTType, width: Int = 200, height: Int = 100,
                              orientation: Int = 1) throws -> Data {
    let surface = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    surface.setFillColor(red: 0.3, green: 0.6, blue: 0.8, alpha: 0.4)
    surface.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = NSMutableData()
    let writer = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(writer, try #require(surface.makeImage()),
                               [kCGImagePropertyOrientation: orientation] as CFDictionary)
    try #require(CGImageDestinationFinalize(writer))
    return bytes as Data
}

@MainActor @Test func replyPickerUsesBoundedSnapshotsAndRejectsStaleSelection() async throws {
    let photo = ChatFileAttachment(name: "cover.jpg", image: try testGalleryBytes(.jpeg, orientation: 6))
    let preview = await ChatFilePicker.replyThumbnail(photo, current: { true })
    #expect(preview?.width == 56)
    #expect(preview?.height == 112)
    var checks = 0
    let stale = await ChatFilePicker.replyThumbnail(photo) {
        checks += 1
        return checks == 1
    }
    #expect(checks == 2)
    #expect(stale == nil)
    let damaged = ChatFileAttachment(name: "cover.jpg", image: Data([0, 1]))
    let invalid = await ChatFilePicker.replyThumbnail(damaged, current: { true })
    #expect(invalid == nil)
}

@Test func galleryRespectsOrientationAlphaAndThumbnailBounds() async throws {
    let png = try testGalleryBytes(.png)
    let reduced = try await ChatGalleryImage.decode(png, format: .png, edge: 64)
    #expect(reduced.hasAlpha)
    #expect(!reduced.isFullSize)
    #expect(reduced.bitmap.width == 64)
    #expect(reduced.bitmap.height == 32)
    #expect(reduced.digest == ArtifactFormat.digest(png))
    let jpeg = try testGalleryBytes(.jpeg, orientation: 6)
    let rotated = try await ChatGalleryImage.decode(jpeg, format: .jpeg, edge: 8192)
    #expect(!rotated.hasAlpha)
    #expect(rotated.isFullSize)
    #expect(rotated.pixels == CGSize(width: 100, height: 200))
}

@Test func galleryRejectsWrongTypeDamagedAndOversizedImages() async throws {
    let png = try testGalleryBytes(.png)
    let wide = try testGalleryBytes(.png, width: 8193, height: 1)
    let overBudget = try testGalleryBytes(.jpeg, width: 4001, height: 4000)
    let cases: [(Data, ArtifactFormat)] = [
        (png, .jpeg), (png.prefix(32), .png), (wide, .png), (overBudget, .jpeg),
        (Data("https://example.invalid/image".utf8), .text),
        (Data("<svg/>".utf8), .png)
    ]
    for (bytes, format) in cases {
        await #expect(throws: ChatAttachmentError.self) {
            _ = try await ChatGalleryImage.decode(bytes, format: format, edge: 64)
        }
    }
}

@Test func galleryFitsAspectRatioAndUsesBackingPixelsForActualSize() {
    let scale = ChatGalleryScale(pixels: CGSize(width: 1600, height: 800),
                                 viewport: CGSize(width: 400, height: 300), displayScale: 2)
    #expect(scale.fit == 0.5)
    #expect(scale.size(at: nil) == CGSize(width: 400, height: 200))
    #expect(scale.size(at: 1) == CGSize(width: 800, height: 400))
    #expect(scale.step(nil, by: 2) == 1)
    #expect(scale.step(1, by: 0.5) == nil)
    #expect(scale.step(8, by: 2) == 8)
}

@Test func galleryWritesOnlyFreshMatchingImageDestinations() throws {
    let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(path) }
    let folder = URL(filePath: String(cString: path)).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let png = try testGalleryBytes(.png)
    let target = folder.appendingPathComponent("sample.png")
    #expect(throws: ArtifactFileDestination.Failure.self) {
        _ = try ArtifactFileDestination(target, format: .jpeg)
    }
    let destination = try ArtifactFileDestination(target, format: .png)
    #expect(throws: ArtifactFileDestination.Failure.self) { try destination.write(png, expiresAt: .distantPast) }
    #expect(throws: ArtifactFileDestination.Failure.self) { try destination.write(Data(), expiresAt: nil) }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    try destination.write(png, expiresAt: .distantFuture)
    #expect(throws: ArtifactFileDestination.Failure.self) { try destination.write(png, expiresAt: nil) }
    #expect(try Data(contentsOf: target) == png)
}
