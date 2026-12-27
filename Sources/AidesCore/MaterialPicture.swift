import CoreGraphics
import Foundation

extension SelectedMaterial {
    private static func crop(_ raw: String, size: CGSize) throws -> CGRect {
        let full = CGRect(origin:.zero,size:size)
        guard !raw.isEmpty else { return full }
        let parts = raw.replacingOccurrences(of:"，",with:",").split(separator:",",omittingEmptySubsequences:false)
        let numbers = parts.compactMap { Int($0.trimmingCharacters(in:.whitespaces)) }
        guard parts.count == 4, numbers.count == 4, numbers.allSatisfy({ (0...100_000_000).contains($0) }),
              numbers[2] > 0, numbers[3] > 0 else { throw rangeError }
        let rect = CGRect(x:numbers[0],y:numbers[1],width:numbers[2],height:numbers[3])
        guard full.contains(rect) else { throw rangeError }
        return rect
    }

    static func picture(_ data: Data, _ options: MaterialOptions) throws -> MaterialDraft {
        var result = MaterialDraft()
        let start = Date()
        let (image,size,orientation,multiple) = try ChatImageSnapshot.original(data)
        let requested = try crop(options.range,size:size)
        let sx = Double(image.width) / size.width, sy = Double(image.height) / size.height
        let x = ceil(requested.minX*sx), y = ceil(requested.minY*sy)
        let area = CGRect(x:x,y:y,width:floor(requested.maxX*sx)-x,height:floor(requested.maxY*sy)-y)
        guard area.width >= 1, area.height >= 1 else { throw rangeError }
        let limits = [requested.minX,requested.minY,requested.width,requested.height].map { String(Int($0)) }.joined(separator:",")
        result.timing["decode"] = ms(start)
        let ocr = Date()
        let raw = try MaterialVision.inspect(image,region:area,deadline:.now + .seconds(14))
        result.timing["ocr"] = ms(ocr)
        let lines = raw.map { item in
            MaterialVision.Line(value:item.value,box:item.box.applying(.init(scaleX:1/sx,y:1/sy)))
        }
        let rows = MaterialVision.grouped(lines)
        result.coverage = [
            "Image \(Int(size.width))×\(Int(size.height)), upright coordinates from top left. Source orientation \(orientation), decoded \(image.width)×\(image.height).",
            "Region x,y,w,h \(limits). OCR can misread signs, values or columns.",
            options.pixels ? "Only the matching separate image contains pixels." : "Text only. Colour and geometry not verified."
        ]
        if multiple { result.coverage.append("First frame only. Additional images or animation were not reviewed.") }
        if rows.isEmpty {
            result.notice = .noText
            result.coverage.append("No text recognized. Try a closer crop or send pixels to a vision model.")
        }
        let budget = try options.previewBytes(images:options.pixels ? 1 : 0)
        let shown = try selectedRows(rows.map(\.text),query:options.query,budget:budget)
        result.text = shown.map { rows[$0].text }
        result.locations = shown.enumerated().map { "\($0.offset+1) · " + rows[$0.element].position }
        if result.text.count < rows.count {
            result.notice = .shortened
            result.coverage.append("OCR excerpts only. \(result.text.count)/\(rows.count) detected rows. Other rows omitted.")
        }
        if options.pixels {
            let encode = Date()
            let selected = try MaterialVision.tile(image,rect:area)
            result.images = [("region \(limits)",try MaterialVision.jpeg(selected))]
            result.timing["encode"] = ms(encode)
        }
        return result
    }

    static func selectedRows(_ rows:[String], query:String, budget:Int) throws -> [Int] {
        if rows.reduce(0,{ $0 + $1.utf8.count + 2 }) <= budget { return Array(rows.indices) }
        let hits = try MaterialRanking.hits(query,in:rows)
        let first = Array(hits.prefix(8))
        let choices = first + [0,1] + first.flatMap { [$0-1,$0+1] } + [rows.count-1,rows.count/2] + Array(rows.indices.prefix(12))
        var included = Set<Int>(), room = budget
        for i in choices where rows.indices.contains(i) && !included.contains(i) {
            let count = rows[i].utf8.count+2
            guard count <= room else { continue }
            room -= count
            included.insert(i)
        }
        guard !included.isEmpty, hits.isEmpty || included.contains(hits[0]) else { throw narrow }
        return included.sorted()
    }
}
