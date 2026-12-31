import Foundation
import PDFKit

package enum FormatFailure: String, Error {
    case invalid, denied, limit, unavailable, failed
}

/// The catalog check follows resolved objects, including compressed ones.
/// Do not infer signature or action status solely from unparsed file bytes.
package final class PDFFormatSafety {
    package static let maximumBytes = 8 << 20
    package init() {}
    private var dictionaries = Set<CGPDFDictionaryRef>()
    private var arrays = Set<CGPDFArrayRef>()
    private var catalogOnly = true
    private var remainingObjects = 100_000
    private var remainingPixels = 96_000_000
    private var remainingDecoded = 64 << 20
    package private(set) var signed = false
    package private(set) var complex = false

    package func open(_ data: Data) throws -> PDFDocument {
        try checkEnvelope(data)
        guard let document = PDFDocument(data: data) else { throw FormatFailure.invalid }
        guard !document.isLocked, document.allowsCopying else { throw FormatFailure.denied }
        guard let pdf = document.documentRef, pdf.isUnlocked, pdf.allowsCopying,
              let catalog = pdf.catalog, pdf.numberOfPages > 0,
              pdf.numberOfPages == document.pageCount else { throw FormatFailure.invalid }
        guard document.pageCount <= 500 else { throw FormatFailure.limit }
        // Do not remove encryption or propagate a restricted document.
        signed = data.range(of: Data("/ByteRange".utf8)) != nil
        complex = document.isEncrypted || !document.allowsDocumentAssembly
        dictionaries.removeAll()
        arrays.removeAll()
        catalogOnly = true
        try visit(catalog, depth: 0)
        dictionaries.removeAll()
        arrays.removeAll()
        catalogOnly = false
        return document
    }

    /// PDFKit repairs truncated trailers and bad xref pointers opportunistically.
    /// Require the original end marker and an actual xref table or stream there.
    private func checkEnvelope(_ data: Data) throws {
        guard data.starts(with: "%PDF-".utf8),
              let start = data.range(of: Data("startxref".utf8), options: .backwards,
                                     in: max(0, data.count - 1024)..<data.count)
        else { throw FormatFailure.invalid }
        let trailer = String(decoding: data[start.lowerBound...], as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard trailer.count == 3, trailer[0] == "startxref", trailer[2] == "%%EOF",
              let offset = Int(trailer[1]), offset > 0, offset < start.lowerBound
        else { throw FormatFailure.invalid }
        let head = data[offset...].prefix(1024)
        if !head.starts(with: "xref".utf8) {
            guard head.first.map({ (48...57).contains($0) }) == true,
                  head.range(of: Data("/XRef".utf8)) != nil else { throw FormatFailure.invalid }
        }
    }

    package func check(_ page: PDFPage) throws {
        guard let ref = page.pageRef, page.rotation.isMultiple(of: 90) else { throw FormatFailure.invalid }
        for type in [CGPDFBox.mediaBox, .cropBox] {
            let box = ref.getBoxRect(type)
            guard abs(box.minX) <= 20_000, abs(box.minY) <= 20_000,
                  (1...20_000).contains(box.width), (1...20_000).contains(box.height)
            else { throw FormatFailure.limit }
        }
        // Only decompress content and resources for selected pages. Resources
        // can be inherited from the page tree, whose Kids must never be walked
        // during selected-page decoding.
        guard let dict = ref.dictionary else { throw FormatFailure.invalid }
        var contents: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(dict, "Contents", &contents), let contents {
            try visit(contents, depth: 0)
        }
        var node = dict
        for _ in 0...48 {
            var resources: CGPDFObjectRef?
            if CGPDFDictionaryGetObject(node, "Resources", &resources), let resources {
                try visit(resources, depth: 0)
                return
            }
            var parent: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(node, "Parent", &parent), let parent else { return }
            node = parent
        }
        throw FormatFailure.limit
    }

    private func charge(_ count: Int, _ depth: Int) throws {
        guard depth <= 48, count <= remainingObjects else { throw FormatFailure.limit }
        remainingObjects -= count
    }

    private func visit(_ dict: CGPDFDictionaryRef, depth: Int) throws {
        guard dictionaries.insert(dict).inserted else { return }
        try charge(CGPDFDictionaryGetCount(dict), depth)
        func name(_ key: String) -> String? {
            var pointer: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(dict, key, &pointer), let pointer else { return nil }
            return String(cString: pointer)
        }
        func has(_ key: String) -> Bool { CGPDFDictionaryGetObject(dict, key, nil) }
        if has("ByteRange") || has("SigFlags") || has("DocMDP") || name("FT") == "Sig"
            || name("Type") == "Sig" || name("Type") == "DocTimeStamp" { signed = true }
        if has("AcroForm") || has("Annots") || has("Perms") || has("OCProperties") { complex = true }
        if ["AA","JS","JavaScript","EmbeddedFiles","XFA","RichMediaContent","EF"].contains(where: has)
            || ["JavaScript","Launch","GoToR","GoToE","SubmitForm","ImportData","Rendition","Sound","Movie"]
                .contains(name("S") ?? "")
            || name("Type") == "EmbeddedFile" { throw FormatFailure.denied }
        if has("OpenAction") {
            var action: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dict, "OpenAction", &action) { throw FormatFailure.denied }
        }
        if !catalogOnly, name("Subtype") == "Image" {
            var width = 0, height = 0
            guard CGPDFDictionaryGetInteger(dict, "Width", &width),
                  CGPDFDictionaryGetInteger(dict, "Height", &height),
                  (1...12_000).contains(width), (1...12_000).contains(height),
                  width * height <= min(24_000_000, remainingPixels) else { throw FormatFailure.limit }
            remainingPixels -= width * height
        }
        var values: [CGPDFObjectRef] = []
        CGPDFDictionaryApplyBlock(dict, { _, value, _ in
            values.append(value)
            return true
        }, nil)
        for value in values { try visit(value, depth: depth + 1) }
    }

    private func visit(_ value: CGPDFObjectRef, depth: Int) throws {
        switch CGPDFObjectGetType(value) {
        case .dictionary:
            var dict: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(value, .dictionary, &dict), let dict else { throw FormatFailure.invalid }
            try visit(dict, depth: depth)
        case .array:
            var array: CGPDFArrayRef?
            guard CGPDFObjectGetValue(value, .array, &array), let array else { throw FormatFailure.invalid }
            guard arrays.insert(array).inserted else { return }
            let count = CGPDFArrayGetCount(array)
            try charge(count, depth)
            for index in 0..<count {
                var item: CGPDFObjectRef?
                guard CGPDFArrayGetObject(array, index, &item), let item else { throw FormatFailure.invalid }
                try visit(item, depth: depth + 1)
            }
        case .stream:
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                  let dict = CGPDFStreamGetDictionary(stream) else { throw FormatFailure.invalid }
            guard !dictionaries.contains(dict) else { return }
            guard !CGPDFDictionaryGetObject(dict, "F", nil) else { throw FormatFailure.denied }
            try visit(dict, depth: depth)
            guard !catalogOnly else { return }
            var format = CGPDFDataFormat.raw
            guard let decoded = CGPDFStreamCopyData(stream, &format) else { throw FormatFailure.invalid }
            let count = CFDataGetLength(decoded)
            guard count <= min(32 << 20, remainingDecoded) else { throw FormatFailure.limit }
            remainingDecoded -= count
        default: break
        }
    }
}
