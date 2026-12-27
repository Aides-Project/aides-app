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
        let values = rows.map(\.text)
        let shown: [Int]
        var groups: [MaterialVision.Row]?
        if let focused = try matchingRows(values,options:options,budget:budget) {
            shown = focused.indices
            if focused.missing == 0,
               let records = matchingColumns(shown.map { rows[$0] },options:options),
               records.reduce(0,{ $0 + $1.text.utf8.count + 2 }) <= budget {
                groups = records
                result.coverage.append("Only matching column groups with their original headings are shown. Review the full table to see other columns.")
            }
            if focused.missing > 0 {
                result.coverage.append("No exact OCR match for \(focused.missing) requested identifiers. Do not guess. Try a closer crop or review the full table.")
            }
            if !shown.isEmpty {
                result.coverage.append("Exact matches and nearby labels only. Original row numbers: " +
                    shown.map { String($0+1) }.joined(separator:", ") + ". Not for whole-table totals.")
            }
        } else {
            shown = try selectedRows(values,query:options.query,budget:budget)
        }
        let selected = groups ?? shown.map { rows[$0] }
        result.text = selected.map(\.text)
        result.locations = selected.enumerated().map { "\($0.offset+1) · " + $0.element.position }
        if shown.count < rows.count || groups != nil {
            result.notice = .shortened
            result.coverage.append("OCR excerpts only. \(shown.count)/\(rows.count) detected rows. Other rows omitted.")
        }
        if options.pixels {
            let encode = Date()
            let selected = try MaterialVision.tile(image,rect:area)
            result.images = [("region \(limits)",try MaterialVision.jpeg(selected))]
            result.timing["encode"] = ms(encode)
        }
        return result
    }

    // Match an entire short identifier, never a substring in a neighbouring
    // record. Leave broad, visual and aggregate questions on the normal path.
    static func matchingRows(_ values: [String], options: MaterialOptions, budget: Int) throws -> (indices:[Int], missing:Int)? {
        guard options.focusRows, !options.pixels, options.range.isEmpty, values.count > 12,
              values.reduce(0,{ $0 + $1.utf8.count }) > 1200 else { return nil }
        let query = options.query
        guard query.range(of:#"全[表部页]|整[表页张]|所有|汇总|合计|总[数额计]|平均|统计|最[大小高低]|排序|图形|形状|颜色|色彩|\b(?:all|every|whole|entire|full|summari[sz]e|sum|count|total|average|highest|lowest|max(?:imum)?|min(?:imum)?|statistics|sort|shape|colou?r)\b"#,
                          options:[.regularExpression,.caseInsensitive]) == nil else { return nil }
        guard query.range(of:#"除.+外|排除|忽略|其[余他]|以外|不要|不含|别看|\b(?:except|excluding|exclude|other than|ignore|without|omit|not|rest)\b"#,
                          options:[.regularExpression,.caseInsensitive]) == nil else { return nil }
        let wanted = keys(query)
        guard (1...3).contains(wanted.count) else { return nil }
        var records = Set<Int>(), hits = Set<Int>(), missing = wanted
        for (i,value) in values.enumerated() {
            try Task.checkCancellation()
            let found = keys(value)
            if !found.isEmpty { records.insert(i) }
            if !found.isDisjoint(with:wanted) { hits.insert(i); missing.subtract(found) }
        }
        // Don't shrink ordinary prose with an isolated reference. A failed
        // lookup must not substitute a near match from the same column.
        guard records.count >= values.count/2, let first = records.min() else { return nil }
        if hits.isEmpty { return ([], missing.count) }
        var selected = hits
        selected.formUnion(0..<min(3,first))
        let adjacent = query.range(of:#"相邻|上下行|前后|\b(?:adjacent|nearby|neighbou?ring|preceding|following)\b"#,
                                   options:[.regularExpression,.caseInsensitive]) != nil
        for i in hits {
            for index in [i-1,i+1] where values.indices.contains(index) {
                if adjacent || !records.contains(index) { selected.insert(index) }
            }
        }
        guard selected.reduce(0,{ $0 + values[$1].utf8.count + 2 }) <= budget else { throw narrow }
        return (selected.sorted(), missing.count)
    }

    private static func keys(_ string: String) -> Set<String> {
        let text = string.precomposedStringWithCompatibilityMapping.uppercased()
        return Set(text.matches(of:/[A-Z0-9]+(?:[-_][A-Z0-9]+)*/).compactMap {
            let value = $0.output
            guard (3...40).contains(value.utf8.count), value.contains(where:\.isLetter),
                  value.contains(where:\.isNumber) else { return nil }
            return String(value)
        })
    }

    /// Only called on the already selected original rows. Columns come
    /// directly from Vision cells, never a delimiter in recognized text.
    static func matchingColumns(_ rows:[MaterialVision.Row], options:MaterialOptions) -> [MaterialVision.Row]? {
        let wanted = keys(options.query)
        guard !wanted.isEmpty, options.query.range(of:#"对比|比较|对照|相邻|前后|上下行|\b(?:compare|comparison|difference|adjacent|nearby|neighbou?ring|preceding|following)\b"#,
              options:[.regularExpression,.caseInsensitive]) == nil,
              let first = rows.firstIndex(where: { !keys($0.text).isDisjoint(with:wanted) }), first > 0 else { return nil }
        let header = rows[first-1].cells
        let labels = header.map { $0.value.precomposedStringWithCompatibilityMapping.lowercased() }
        guard let name = labels.first, !name.isEmpty,
              let width = labels.dropFirst().firstIndex(of:name), width >= 2,
              labels.count.isMultiple(of:width), Set(labels.prefix(width)).count == width else { return nil }
        let starts = stride(from:0,to:labels.count,by:width)
        let exact = starts.allSatisfy { labels[$0..<($0+width)].elementsEqual(labels.prefix(width)) }
        if !exact {
            // Recognition may disagree on a non-key label. Require repeated
            // key headings, a stable second field and matching key geometry
            // throughout. Never correct the heading from a neighbouring group.
            guard labels.count / width >= 3,
                  labels.indices.filter({ labels[$0] == name }) == Array(starts),
                  (1..<width).contains(where: { column in
                      starts.allSatisfy { labels[$0+column] == labels[column] }
                  }) else { return nil }
        }
        var found = Set<String>(), result = Array(rows.prefix(first-1))
        for row in rows[first...] {
            guard row.cells.count == labels.count else { return nil }
            let before = found.count
            for start in starts {
                let range = start..<(start+width)
                let cells = row.cells[range]
                let key = row.cells[start].value.precomposedStringWithCompatibilityMapping.uppercased()
                guard keys(key) == [key], cells.dropFirst().allSatisfy({ keys($0.value).isEmpty }) else { return nil }
                if !exact {
                    let x = row.cells[start].box.midX, box = header[start].box
                    guard abs(x - box.midX) < max(box.width,row.cells[start].box.width),
                          x < (box.midX + header[start+1].box.midX)/2,
                          start == 0 || x > (header[start-1].box.midX + box.midX)/2 else { return nil }
                }
                if wanted.contains(key) {
                    guard found.insert(key).inserted else { return nil }
                    result.append(.init(cells:Array(header[range])))
                    result.append(.init(cells:Array(cells)))
                }
            }
            guard found.count > before else { return nil }
        }
        return found == wanted ? result : nil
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
