import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum IWorkFormat {
    static let documentLimit = 128 << 20
    static let imageLimit = 24 << 20

    /// Flat, modern iWork only. The extension (especially .key) and PK header
    /// alone are insufficient. Private IWA bodies are left to the native app.
    static func native(_ data: Data, target: AutomationTarget) throws {
        let members = try IWorkArchive(data).members
        guard let properties = members["Metadata/Properties.plist"], properties.count <= 1 << 20,
              let metadata = (try? PropertyListSerialization.propertyList(from: properties, format: nil)) as? [String: Any],
              let document = members["Index/Document.iwa"], document.count >= 5, document.first == 0,
              members["Index/Metadata.iwa"]?.isEmpty == false,
              !members.keys.contains(where: { $0.lowercased().contains("passwordverifier") }) else {
            throw AppleFailure.invalid
        }
        let slides = members.contains { $0.key.hasPrefix("Index/Slide") && $0.key.hasSuffix(".iwa") && !$0.value.isEmpty }
        let masters = members.contains { $0.key.hasPrefix("Index/MasterSlide") && $0.key.hasSuffix(".iwa") && !$0.value.isEmpty }
        let tables = members.contains { $0.key.hasPrefix("Index/Tables/Tile") && $0.key.hasSuffix(".iwa") && !$0.value.isEmpty }
        switch target {
        case .keynote where slides && masters:
            guard !automatic(metadata) else { throw AppleFailure.unauthorized }
            for (name, value) in members where name.hasPrefix("Data/") {
                // Presentation automation never imports or plays media.
                let suffix = (name as NSString).pathExtension.lowercased()
                if suffix == "pdf" && value.starts(with: "%PDF-".utf8) { continue }
                guard let source = CGImageSourceCreateWithData(value as CFData, nil),
                      let type = CGImageSourceGetType(source) as String?,
                      imageFormats[suffix]?.identifier == type, CGImageSourceGetCount(source) == 1 else {
                    throw AppleFailure.unauthorized
                }
            }
            try KeynoteArchiveSafety.validate(members)
        case .numbers where !slides && !masters && tables: return
        case .pages where !slides && !masters: return
        default: throw AppleFailure.invalid
        }
    }

    private static func automatic(_ value: Any) -> Bool {
        if let dict = value as? [String: Any] {
            return dict.contains { key, value in
                let name = key.lowercased().filter { $0.isLetter }
                if ["autoplay", "selfplaying", "playonopen", "startautomatically"].contains(where: name.contains) {
                    return (value as? Bool) != false
                }
                return automatic(value)
            }
        }
        return (value as? [Any])?.contains(where: automatic) == true
    }

    static func exported(_ data: Data, suffix: String) throws {
        switch suffix {
        case "pdf":
            guard data.starts(with: "%PDF-".utf8), data.suffix(1024).range(of: Data("%%EOF".utf8)) != nil,
                  let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
                  !pdf.isEncrypted, (1...5000).contains(pdf.numberOfPages),
                  pdf.page(at: 1) != nil, pdf.page(at: pdf.numberOfPages) != nil else { throw AppleFailure.invalid }
        case "csv": try csv(data)
        case "docx", "xlsx", "pptx", "epub":
            let members = try IWorkArchive(data).members
            let root: String
            switch suffix {
            case "docx": root = "word/document.xml"
            case "xlsx":
                root = "xl/workbook.xml"
                guard members.keys.contains(where: { $0.hasPrefix("xl/worksheets/sheet") }) else { throw AppleFailure.invalid }
            case "pptx":
                root = "ppt/presentation.xml"
                guard members.keys.contains(where: { $0.hasPrefix("ppt/slides/slide") }) else { throw AppleFailure.invalid }
                for (name, value) in members where name.lowercased().hasPrefix("ppt/notesslides/") && name.hasSuffix(".xml") {
                    // Do not trust placeholder names, namespace prefixes or a
                    // specific encoding to decide whether speaker notes leaked.
                    let tree = try xml(value)
                    let texts = try tree.nodes(forXPath: "//*[local-name()='t']")
                    guard texts.allSatisfy({ $0.stringValue?.isEmpty == true }) else { throw AppleFailure.unauthorized }
                }
            default:
                root = "META-INF/container.xml"
                guard members["mimetype"] == Data("application/epub+zip".utf8),
                      members.keys.contains(where: { $0.hasSuffix(".opf") }),
                      members.keys.contains(where: { $0.hasSuffix(".xhtml") || $0.hasSuffix(".html") }) else {
                    throw AppleFailure.invalid
                }
            }
            if suffix != "epub" {
                guard let types = members["[Content_Types].xml"], try xml(types).rootElement()?.localName == "Types",
                      members["_rels/.rels"]?.isEmpty == false else { throw AppleFailure.invalid }
            }
            guard let main = members[root], let type = try xml(main).rootElement()?.localName,
                  type == ["docx": "document", "xlsx": "workbook", "pptx": "presentation", "epub": "container"][suffix]
            else { throw AppleFailure.invalid }
        default: throw AppleFailure.unsupported
        }
    }

    private static func xml(_ data: Data) throws -> XMLDocument {
        guard data.count <= 16 << 20, let text = String(data: data, encoding: .utf8),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
              let tree = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) else {
            throw AppleFailure.invalid
        }
        return tree
    }

    private static func csv(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 16 << 20, var text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { throw AppleFailure.invalid }
        if text.first == "\u{feff}" { text.removeFirst() }
        var field = "", quoted = false, ended = false
        func verify() throws {
            let value = field.trimmingCharacters(in: .whitespacesAndNewlines)
            if let first = value.first, "=+-@＝＋－＠".contains(first), Double(value)?.isFinite != true {
                throw AppleFailure.invalid
            }
        }
        for char in text {
            if char == "\"" {
                if quoted { quoted = false; ended = true }
                else if ended { field.append(char); quoted = true; ended = false }
                else if field.isEmpty { quoted = true }
                else { throw AppleFailure.invalid }
            } else if !quoted && (char == "," || char.isNewline) {
                try verify()
                field = ""
                ended = false
            } else {
                guard !ended else { throw AppleFailure.invalid }
                field.append(char)
            }
        }
        guard !quoted else { throw AppleFailure.invalid }
        try verify()
    }

    private static let imageFormats: [String: UTType] = [
        "png": .png, "jpg": .jpeg, "jpeg": .jpeg, "heic": .heic, "tif": .tiff, "tiff": .tiff
    ]

    /// Re-encode only pixels into a fresh sRGB buffer. No EXIF, location,
    /// embedded thumbnails, source colour profiles or other private metadata.
    static func png(_ data: Data, suffix: String) throws -> Data {
        guard (1...imageLimit).contains(data.count) else { throw AppleFailure.tooLarge }
        guard let expected = imageFormats[suffix],
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == expected.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 20_000_000 else {
            throw AppleFailure.invalid
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width * image.height == width * height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw AppleFailure.invalid }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let buffer = NSMutableData()
        guard let output = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        else { throw AppleFailure.invalid }
        CGImageDestinationAddImage(destination, output, nil)
        guard CGImageDestinationFinalize(destination), buffer.length <= 64 << 20 else { throw AppleFailure.tooLarge }
        return buffer as Data
    }
}
