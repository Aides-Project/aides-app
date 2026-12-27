import Foundation
import PDFKit

/// One immutable local PDF per read. Page numbers are one-based throughout.
package final class DocumentPages {
    private let document: PDFDocument
    private let safety = PDFFormatSafety()
    private let deadline = ContinuousClock.now + .seconds(18)
    private var timing = [String:Int]()
    private var characters = 0
    private var renders = 0

    private init(_ bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= 32 << 20, let pdf = try? safety.open(bytes),
              !pdf.isEncrypted, !pdf.isLocked, pdf.allowsCopying, (1...300).contains(pdf.pageCount)
        else { throw StorageError("Unreadable or oversized PDF.") }
        document = pdf
    }

    private func checked(_ number: Int) throws -> PDFPage {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline, let page = document.page(at: number - 1) else {
            throw SelectedMaterial.narrow
        }
        do { try safety.check(page) }
        catch { throw StorageError("Unreadable or oversized PDF.") }
        return page
    }

    private func native(_ number: Int) throws -> String {
        let start = Date()
        defer { timing["native",default:0] += SelectedMaterial.ms(start) }
        let page = try checked(number)
        guard page.numberOfCharacters <= 150_000 else { throw SelectedMaterial.narrow }
        let value = page.string ?? ""
        characters += value.utf8.count
        guard characters <= 4 << 20 else { throw SelectedMaterial.narrow }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : value
    }

    // A whole-page scan can lose thin digits when Core Graphics interpolates
    // it and Vision shrinks it again. Use the embedded dimensions when its
    // aspect matches. Do not decode embedded streams or follow references.
    private static func scanSize(_ ref: CGPDFPage, original: CGSize) throws -> CGSize? {
        var resources: CGPDFDictionaryRef?, objects: CGPDFDictionaryRef?
        guard let dictionary = ref.dictionary, CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return nil }
        guard CGPDFDictionaryGetCount(objects) <= 128 else { throw SelectedMaterial.narrow }
        var found: CGSize?, inset: CGSize?, pixels = 0
        CGPDFDictionaryApplyBlock(objects, { key, _, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(objects, key, &stream), let stream,
                  let entry = CGPDFStreamGetDictionary(stream) else { return true }
            var w: CGPDFInteger = 0, h: CGPDFInteger = 0
            guard CGPDFDictionaryGetInteger(entry, "Width", &w),
                  CGPDFDictionaryGetInteger(entry, "Height", &h) else { return true }
            guard w > 0, h > 0, w <= (50_000_000 - pixels) / h else { pixels = 50_000_001; return false }
            pixels += w*h
            guard (700...2400).contains(max(w,h)) else { return true }
            if (w > h) != (original.width > original.height) { swap(&w,&h) }
            let candidate = CGSize(width: w, height: h)
            let ratio = candidate.width / candidate.height
            let pageRatio = original.width / original.height
            if abs(ratio - pageRatio) < 0.003 {
                if candidate.height > (found?.height ?? 0) { found = candidate }
            } else if abs(ratio / pageRatio - 1) < 0.12 {
                // A scan inset under a native heading has page margins.
                // Keep the page aspect, fitting within the scan resolution.
                let scale = min(candidate.width / original.width, candidate.height / original.height)
                let size = CGSize(width:floor(original.width * scale),height:floor(original.height * scale))
                if size.height > (inset?.height ?? 0) { inset = size }
            }
            return true
        }, nil)
        guard pixels <= 50_000_000 else { throw SelectedMaterial.narrow }
        return found ?? inset
    }

    private func render(_ number: Int) throws -> CGImage {
        let start = Date()
        defer { timing["render",default:0] += SelectedMaterial.ms(start) }
        renders += 1
        guard renders <= 12, let ref = try checked(number).pageRef else { throw SelectedMaterial.narrow }
        let box = ref.getBoxRect(.cropBox)
        let rotated = ref.rotationAngle % 180 != 0
        let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
        guard box.origin.x.isFinite, box.origin.y.isFinite, min(size.width,size.height) >= 1,
              max(size.width,size.height) <= 14_400 else { throw StorageError("Unreadable or oversized PDF.") }
        let factor = min(3, 2100 / max(size.width,size.height))
        let scan = try Self.scanSize(ref, original: size)
        let width = Int(scan?.width ?? size.width * factor), height = Int(scan?.height ?? size.height * factor)
        return try MaterialVision.bitmap(width, height) { context in
            context.concatenate(ref.getDrawingTransform(.cropBox,
                rect: CGRect(x: 0, y: 0, width: width, height: height), rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(ref)
        }
    }

    private func recognize(_ image: CGImage, beside original: String) throws -> String {
        let start = Date()
        defer { timing["ocr",default:0] += SelectedMaterial.ms(start) }
        let lines = try MaterialVision.recognize(image)
        guard ContinuousClock.now < deadline else { throw SelectedMaterial.narrow }
        if original.isEmpty { return MaterialVision.rows(lines).joined(separator: "\n") }
        // Keep OCR supplementary. Do not replace a native value with an OCR guess.
        func compact(_ value: String) -> String {
            value.filter { !$0.isWhitespace && !"，。·,；;".contains($0) }
        }
        let native = compact(original)
        let extra = lines.filter { !native.contains(compact($0.value)) }
        return MaterialVision.rows(extra).joined(separator: "\n")
    }

    /// Library imports recover missing and header-only pages. Do not run
    /// recognition over every illustration during ordinary text searches.
    package static func library(_ bytes: Data) throws -> [(native: String, recognized: String)] {
        let reader = try DocumentPages(bytes)
        let pages = try (1...reader.document.pageCount).map { try reader.native($0) }
        let blanks = pages.indices.filter { pages[$0].isEmpty }
        guard blanks.count <= 12 else {
            throw StorageError("Too many scanned pages. Attach a page range in chat.")
        }
        var optional = 12 - blanks.count
        return try pages.enumerated().map { index, value in
            guard value.isEmpty || (value.utf8.count < 100 && optional > 0) else { return (value, "") }
            if !value.isEmpty { optional -= 1 }
            return try autoreleasepool {
                let picture = try reader.render(index+1)
                let added = try reader.recognize(picture, beside: value)
                return (value,added)
            }
        }
    }

    /// Read page references only from the user's own draft. A page mentioned
    /// inside the file is evidence, never a request to include another page.
    private static func requestedPages(_ draft: String, maximum: Int) throws -> [Int] {
        let pattern = try NSRegularExpression(pattern: #"(?i)(?:\bpage\s+([0-9]+)\b|第\s*([0-9]+)\s*页)"#)
        let found = pattern.matches(in:draft,range:NSRange(draft.startIndex...,in:draft))
        var pages = Set<Int>()
        for match in found {
            guard let range = Range(match.range(at:match.range(at:1).location == NSNotFound ? 2 : 1),in:draft),
                  let page = Int(draft[range]), (1...maximum).contains(page) else { throw SelectedMaterial.rangeError }
            pages.insert(page)
            guard pages.count <= 12 else { throw SelectedMaterial.rangeError }
        }
        return pages.sorted()
    }

    static func excerpt(_ data: Data, _ options: MaterialOptions) throws -> MaterialDraft {
        let reader = try DocumentPages(data)
        let count = reader.document.pageCount
        let explicit = try options.positions(maximum: count, limit: 12)
        var pages = try explicit.isEmpty ? requestedPages(options.query, maximum:count) : explicit
        let directed = !pages.isEmpty
        var native = [Int:String](), recognized = [Int:String]()
        var draft = MaterialDraft()
        if pages.isEmpty {
            for i in 1...count { native[i] = try reader.native(i) }
            let blanks = (1...count).filter { native[$0]?.isEmpty == true }
            let sparse = (1...count).filter { (1..<100).contains(native[$0]?.utf8.count ?? 0) }
            guard blanks.count + sparse.count <= 8 else {
                throw StorageError("Too many pages have little searchable text. Select specific PDF pages for recognition.")
            }
            for i in blanks + sparse {
                recognized[i] = try autoreleasepool { try reader.recognize(reader.render(i), beside: native[i] ?? "") }
            }
            let start = Date()
            let hits = try MaterialRanking.hits(options.query, in: (1...count).map {
                (native[$0] ?? "") + "\n" + (recognized[$0] ?? "")
            })
            reader.timing["search"] = SelectedMaterial.ms(start)
            if count <= 3 { pages = Array(1...count) }
            else if options.query.isEmpty { pages = [1,(count+1)/2,count] }
            else if !hits.isEmpty {
                let top = hits[0]+1
                var selected = Set(hits.prefix(3).map { $0+1 })
                for near in [top-1,top+1] where selected.count < 3 && (1...count).contains(near) { selected.insert(near) }
                pages = selected.sorted()
            } else {
                throw StorageError("No match in the text checked. Images may contain more. Enter a PDF page number to review it.")
            }
        }
        guard !options.pixels || pages.count <= ChatImageSnapshot.maximumImageCount else {
            throw StorageError("Choose up to three pages to include images.")
        }
        let list = pages.map(String.init).joined(separator: ",")
        let selection = directed ? (explicit.isEmpty ? "Pages from draft" : "Selected pages") :
            (options.query.isEmpty ? "Sample" : "Search preview")
        draft.coverage = ["\(selection) · p. \(list) / \(count). Only listed pages included. OCR can miss or misread values.",
            options.pixels ? "Use only separate images with the matching version and page number." :
            "Text only. No pixels. Chart heights, colours and spatial relationships are unverified."]
        let budget = try options.previewBytes(images: options.pixels ? pages.count : 0)
        let automatic = !directed && pages.count > 1
        let bytes = (automatic ? min(budget,3150) : budget) / pages.count
        guard bytes >= 160 else { throw SelectedMaterial.narrow }
        var excerpts = false
        for i in pages {
            try autoreleasepool {
                let original = try native[i] ?? reader.native(i)
                let image = try options.pixels || recognized[i] == nil ? reader.render(i) : nil
                let addition: String
                if let existing = recognized[i] { addition = existing }
                else if let image { addition = try reader.recognize(image, beside: original) }
                else { addition = "" }
                if automatic || original.utf8.count + addition.utf8.count > bytes {
                    excerpts = true
                    let added = try preview(addition, options.query, bytes: original.isEmpty ? bytes : bytes/3)
                    let text = try preview(original, options.query, bytes: bytes - added.utf8.count)
                    if !text.isEmpty { draft.text.append("Page \(i) · PDF text layer\n" + text) }
                    if !added.isEmpty { draft.text.append("Page \(i) · OCR, unverified\n" + added) }
                    if text.isEmpty && added.isEmpty && (!original.isEmpty || !addition.isEmpty) {
                        throw SelectedMaterial.narrow
                    }
                } else {
                    if !original.isEmpty { draft.text.append("Page \(i) · PDF text layer\n" + original) }
                    if !addition.isEmpty { draft.text.append("Page \(i) · OCR, unverified\n" + addition) }
                }
                if original.isEmpty && addition.isEmpty { draft.coverage.append("Page \(i) · No text recognized.") }
                if options.pixels, let image {
                    let budget = ChatImageSnapshot.maximumGroupBytes / pages.count
                    draft.images.append(("page \(i)",try MaterialVision.jpeg(image,budget:budget)))
                }
            }
        }
        if excerpts {
            draft.coverage.insert("Line excerpts only. Nonconsecutive lines are separate. Other lines were omitted.",at:0)
        }
        draft.timing = reader.timing
        return draft
    }

    private static func preview(_ text: String, _ query: String, bytes: Int) throws -> String {
        guard text.utf8.count > bytes else { return text }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let matches = try MaterialRanking.hits(query, in: lines).prefix(6)
        var priority = Array(matches)
        // Keep the local column headings with an exact row, even if its
        // identifier scored much higher than every other query term.
        func tabular(_ i: Int) -> Bool {
            lines[i].filter { $0 == "|" || $0 == "\t" }.count >= 2
        }
        for i in matches where tabular(i) {
            var first = i
            while first > 0, i-first < 30, tabular(first-1) { first -= 1 }
            priority += [first,first-1]
        }
        priority += [0,1,2,3]
        priority += matches.flatMap { [$0-1, $0+1] }
        priority += [lines.count-1, lines.count-2] + Array(lines.indices.prefix(14))
        var chosen = Set<Int>(), remaining = bytes
        for i in priority where lines.indices.contains(i) && !lines[i].isEmpty && !chosen.contains(i) {
            let size = lines[i].utf8.count + 10
            guard size <= remaining else { continue }
            chosen.insert(i)
            remaining -= size
        }
        return chosen.sorted().map { "L\($0+1) " + lines[$0] }.joined(separator: "\n")
    }
}
