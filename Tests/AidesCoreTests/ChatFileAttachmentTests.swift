import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

struct ChatFileAttachmentTests {
    @Test func reviewAndModelNumberAllAttachmentsAcrossGroups() {
        let a = ChatFileAttachment(name:"index.txt",text:"first")
        let b = ChatFileAttachment(name:"clip.excerpt.txt",text:"Frame 00:00:09.000")
        let frame = ChatFileAttachment(name:"clip Frame 00:00:09.000.jpg",image:Data())
        let files = [a,b,frame]
        #expect(frame.reviewTitle(in:files) == "A3 · clip Frame 00:00:09.000.jpg")
        #expect(b.reviewTitle(in:files) == "A2 · clip.excerpt.txt")
        #expect(frame.reviewTitle(in:[b,frame]).hasPrefix(ChatFileAttachment.citation(at:1) + " · "))
    }

    @Test func readsAnImageAsABoundedSnapshotAndStoresOnlyItsLabel() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "aides-picture-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "picture.png")
        let context = try #require(CGContext(
            data: nil, width: 1_392, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1_392, height: 32))
        let output = try #require(CGImageDestinationCreateWithURL(
            file as CFURL, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(output, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(output))

        let attachment = try ChatFileSnapshot.read(file)
        let bytes = try #require(attachment.image)
        let image = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        #expect(CGImageSourceGetType(image) as String? == UTType.jpeg.identifier)
        #expect(CGImageSourceCreateImageAtIndex(image, 0, nil)?.width == 1_280)
        #expect(attachment.text == nil)
        #expect(attachment.label.isImage == true)
        let group = [attachment, ChatFileAttachment(name: attachment.name, image: bytes),
                     ChatFileAttachment(name: "three.jpg", image: bytes)]
        try ChatFileAttachment.validate(group)
        #expect(throws: ChatAttachmentError.imageCount) {
            try ChatFileAttachment.validate(group + [ChatFileAttachment(name: "four.jpg", image: bytes)])
        }
        #expect(throws: ChatAttachmentError.invalid) {
            try ChatFileAttachment.validate([attachment, attachment])
        }
        // Valid JPEG application segments push each image above one third
        // of the group budget while keeping it within the per-file limit.
        var large = Data(bytes.prefix(2))
        for _ in 0..<3 {
            large.append(contentsOf: [0xff, 0xef, 0xf0, 0x00])
            large.append(Data(count: 0xf000 - 2))
        }
        large.append(bytes.dropFirst(2))
        var heavy = (1...3).map { _ in ChatFileAttachment(name: "cover.jpg", image: large) }
        heavy[0].keepSnapshot = true
        #expect(throws: ChatAttachmentError.imageSize) { try ChatFileAttachment.validate(heavy) }
        let fitted = try ChatFileAttachment.fittingImages(heavy, after: 1)
        try ChatFileAttachment.validate(fitted)
        #expect(fitted[0].id == heavy[0].id && fitted[0].image == large && fitted[0].keepSnapshot == true)
        #expect(fitted.compactMap(\.image).count == 3)
        #expect(throws: ChatAttachmentError.invalid) { try ChatFileAttachment.fittingImages(heavy, after: 0) }

        let message = Message("What is this?", role: .user, attachments: [attachment.label])
        #expect(!String(decoding: try AppJSON.encoder().encode(message), as: UTF8.self)
            .contains(bytes.base64EncodedString()))
        #expect(throws: ChatAttachmentError.self) {
            try ChatFileAttachment.validate([ChatFileAttachment(name: "fake.jpg", image: Data([1, 2, 3]))])
        }
    }

    @Test func snapshotsOnlySelectedTextAndImmediateFolderNames() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "aides-chat-attachments-\(UUID().uuidString)", directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }

        let note = folder.appending(path: "notes.md")
        try "A private note".write(to: note, atomically: true, encoding: .utf8)
        try "secret".write(to: folder.appending(path: ".env"), atomically: true, encoding: .utf8)
        let subfolder = folder.appending(path: "nested", directoryHint: .isDirectory)
        try files.createDirectory(at: subfolder, withIntermediateDirectories: false)
        try "not enumerated".write(to: subfolder.appending(path: "inside.txt"), atomically: true, encoding: .utf8)
        let link = folder.appending(path: "linked.txt")
        try files.createSymbolicLink(at: link, withDestinationURL: note)

        let file = try ChatFileSnapshot.read(note)
        #expect(file.kind == .file)
        #expect(file.name == "notes.md")
        #expect(file.text == "A private note")

        let listing = try ChatFileSnapshot.read(folder)
        #expect(listing.kind == .folder)
        #expect(listing.name == folder.lastPathComponent)
        #expect(listing.entries == ["nested/", "notes.md"])
        #expect(listing.text == nil)
        #expect(listing.truncated == false)

        #expect(throws: ChatAttachmentError.self) { try ChatFileSnapshot.read(link) }
        #expect(throws: ChatAttachmentError.self) { try ChatFileSnapshot.read(folder.appending(path: ".env")) }
        let escapingParent = folder.appending(path: "escape")
        try files.createSymbolicLink(at: escapingParent, withDestinationURL: subfolder)
        #expect(throws: (any Error).self) {
            try ChatFileSnapshot.read(escapingParent.appending(path: "inside.txt"))
        }
    }

    @Test func enforcesPayloadBoundsAndKeepsContentsOutOfMessageLabels() throws {
        let text = ChatFileAttachment(name: "notes.txt", text: "private contents")
        let label = text.label
        let message = Message("Read this", role: .user, attachments: [label])
        let encoded = try AppJSON.encoder().encode(message)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private contents"))
        let restored = try AppJSON.decoder().decode(Message.self, from: encoded)
        #expect(restored.attachments == [label])
        try ChatFileAttachment.validate([text])

        let oldMessage = Data("""
            {"id":"\(UUID())","text":"Before attachments","role":"user","createdAt":"2026-11-22T00:00:00Z"}
            """.utf8)
        #expect(try AppJSON.decoder().decode(Message.self, from: oldMessage).attachments == nil)

        #expect(throws: ChatAttachmentError.self) { try ChatFileAttachment.validate([text, text]) }
        #expect(throws: ChatAttachmentError.self) {
            try ChatFileAttachment.validate([.init(name: "unsafe", entries: ["../secrets"], truncated: false)])
        }
        #expect(throws: ChatAttachmentError.self) {
            try ChatFileAttachment.validate([.init(name: "binary.txt", text: "nul\0byte")])
        }
        #expect(throws: ChatAttachmentError.self) {
            let limit = ChatFileAttachment.maximumFileBytes
            try ChatFileAttachment.validate([.init(name: "large.txt", text: String(repeating: "x", count: limit + 1))])
        }
        #expect(throws: ChatAttachmentError.self) {
            let limit = ChatFileAttachment.maximumFileBytes
            let first = ChatFileAttachment(name: "first.txt", text: String(repeating: "x", count: limit))
            let second = ChatFileAttachment(name: "second.txt", text: String(repeating: "y", count: limit))
            try ChatFileAttachment.validate([first, second])
        }
    }
}
