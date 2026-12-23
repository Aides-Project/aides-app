import AidesCore
import CoreText
import Foundation

extension PagesDocument {
    /// Re-evaluate against the document returned by reopen, never using
    /// references to objects in the earlier window.
    typealias Verification = (PagesDocument) throws -> Bool

    static func replacement(in original: String, find: String?, text: String) throws -> String {
        guard let find else { return text }
        guard !find.isEmpty, let range = original.range(of: find, options: .literal),
              original.range(of: find, options: [.backwards, .literal]) == range else {
            throw AppleFailure.conflict
        }
        let next = original.replacingCharacters(in: range, with: text)
        guard next.utf8.count <= 524288 else { throw AppleFailure.tooLarge }
        return next
    }

    static func checkFont(_ font: String?) throws {
        if let font {
            // No font matching/fallback or downloading absent fonts.
            guard let names = CTFontManagerCopyAvailablePostScriptNames() as? [String],
                  names.contains(font) else { throw AppleFailure.unsupported }
        }
    }

    func text(_ part: Part, _ index: Int = 1) throws -> String {
        try ae.read(textObject(part, index)).text()
    }

    func representative() throws -> String? {
        if hasBody { return try text(.body) }
        if try ae.count(.textItem, of: doc) > 0 { return try text(.item) }
        if try ae.count(.shape, of: doc) > 0 { return try text(.shape) }
        return nil
    }

    func apply(_ action: PagesPlan.Action, image: URL?) throws -> Verification {
        switch action {
        case .create(_, let value):
            if let value {
                guard hasBody else { throw AppleFailure.unsupported }
                try ae.set(.bodyText, of: doc, to: .text(value))
                return { try $0.text(.body) == value }
            }
            fallthrough
        case .savecopy:
            let sample = try representative()
            let body = hasBody
            return { try $0.hasBody == body && $0.representative() == sample }
        case let .replace(part, index, tag, find, text):
            return try replace(part, index: index, tag: tag, find: find, text: text)
        case let .paragraph(index, text):
            let object = try textObject(.paragraph, index)
            let existing = try ae.read(object).text()
            // Some dictionaries include the paragraph's terminator in the
            // selected range. Preserve it to avoid joining adjacent paragraphs.
            let ending = existing.last.flatMap { $0.isNewline ? String($0) : nil } ?? ""
            let count = try ae.count(.paragraph, of: doc.property(.bodyText))
            try ae.write(object, to: text + ending)
            return { reopened in
                try reopened.ae.count(.paragraph, of: reopened.doc.property(.bodyText)) == count
                    && reopened.text(.paragraph, index) == text + ending
            }
        case let .style(part, index, font, size):
            try Self.checkFont(font)
            let object = try textObject(part, index)
            let before = try ae.read(object).text()
            guard !before.isEmpty else { throw AppleFailure.conflict }
            if let font { try ae.set(.font, of: object, to: .text(font)) }
            if let size { try ae.set(.size, of: object, to: .integer(size)) }
            return { reopened in
                let object = try reopened.textObject(part, index)
                if let font, try reopened.ae.get(.font, of: object).text() != font { return false }
                if let size, try reopened.ae.get(.size, of: object).double() != Double(size) { return false }
                return try reopened.ae.read(object).text() == before
            }
        case let .table(page, rows): return try table(page, rows: rows)
        case let .image(page, x, y, width, height):
            guard let image else { throw AppleFailure.unauthorized }
            return try insertImage(image, on: page, x: x, y: y, width: width, height: height)
        case .page, .section:
            let kind: AEKind = if case .page = action { .page } else { .section }
            let previous = try ae.count(kind, of: doc)
            let sample = try representative()
            try ae.make(kind, in: doc)
            return { try $0.ae.count(kind, of: $0.doc) == previous + 1 && $0.representative() == sample }
        default: throw AppleFailure.invalid
        }
    }

    private func replace(_ part: Part, index: Int, tag: String?, find: String?, text: String) throws -> Verification {
        let object = try textObject(part, index)
        let original = try ae.read(object).text()
        let updated = try Self.replacement(in: original, find: find, text: text)
        switch part {
        case .body: try ae.set(.bodyText, of: doc, to: .text(updated))
        case .item, .shape: try ae.set(.objectText, of: object.parent, to: .text(updated))
        case .placeholder:
            if let tag, try ae.get(.tag, of: object).text() != tag { throw AppleFailure.conflict }
            let verify = try placeholderEvidence(index, previous: original, updated: updated)
            try ae.write(object, to: updated)
            return verify
        default: throw AppleFailure.invalid
        }
        return { try $0.text(part, index) == updated }
    }

    /// A filled placeholder can cease to be a placeholder. If its surrounding
    /// text is unambiguous verify the whole container after opening the result.
    /// Otherwise accept only the same placeholder slot and unchanged count.
    private func placeholderEvidence(_ index: Int, previous: String, updated: String) throws -> Verification {
        let count = try ae.count(.placeholder, of: doc)
        var containers: [(Part, Int)] = hasBody ? [(.body, 1)] : []
        for (part, kind) in [(Part.item, AEKind.textItem), (.shape, .shape)] {
            let n = try ae.count(kind, of: doc)
            if n <= 16 { containers += (0..<n).map { (part, $0 + 1) } }
        }
        for (part, slot) in containers {
            let current = try text(part, slot)
            if let expected = try? Self.replacement(in: current, find: previous, text: updated), expected != current {
                return { reopened in
                    let total = try reopened.ae.count(.placeholder, of: reopened.doc)
                    if total == count { return try reopened.text(.placeholder, index) == updated }
                    return try total == count - 1 && reopened.text(part, slot) == expected
                }
            }
        }
        return { try $0.ae.count(.placeholder, of: $0.doc) == count && $0.text(.placeholder, index) == updated }
    }

    private func table(_ page: Int, rows: [[String]]) throws -> Verification {
        guard let width = rows.first?.count else { throw AppleFailure.invalid }
        let parent = try child(.page, index: page)
        let expected = try ae.count(.table, of: parent) + 1
        let table = try ae.make(.table, in: parent, properties: [
            .rowCount: .integer(rows.count), .columnCount: .integer(width),
            .headerRowCount: .integer(0), .headerColumnCount: .integer(0)
        ])
        guard try ae.count(.table, of: parent) == expected else { throw AppleFailure.conflict }
        for (row, entries) in rows.enumerated() {
            for (column, value) in entries.enumerated() {
                let cell = table.child(.row, .index(row + 1)).child(.cell, .index(column + 1))
                try ae.set(.format, of: cell, to: .format(.text))
                try ae.set(.value, of: cell, to: .text(value))
            }
        }
        return { reopened in
            let ae = reopened.ae
            let parent = try reopened.child(.page, index: page)
            guard try ae.count(.table, of: parent) == expected else { return false }
            let table = parent.child(.table, .index(expected))
            guard try ae.get(.rowCount, of: table).int() == rows.count,
                  try ae.get(.columnCount, of: table).int() == width else { return false }
            for (row, entries) in rows.enumerated() {
                for (column, value) in entries.enumerated() {
                    let cell = table.child(.row, .index(row + 1)).child(.cell, .index(column + 1))
                    guard try ae.get(.formula, of: cell).isMissing, try ae.get(.value, of: cell).text() == value
                    else { return false }
                }
            }
            return true
        }
    }

    private func insertImage(_ image: URL, on page: Int, x: Int, y: Int, width: Int, height: Int) throws -> Verification {
        let parent = try child(.page, index: page)
        let expected = try ae.count(.image, of: parent) + 1
        try ae.make(.image, in: parent, properties: [.file: .image(image), .position: .point(x, y),
                                                    .width: .integer(width), .height: .integer(height)])
        return { reopened in
            let parent = try reopened.child(.page, index: page)
            guard try reopened.ae.count(.image, of: parent) == expected else { return false }
            let object = parent.child(.image, .index(expected))
            let point = try reopened.ae.get(.position, of: object).descriptor
            guard point.descriptorType == typeAEList, point.numberOfItems == 2,
                  let left = point.atIndex(1), let top = point.atIndex(2) else { return false }
            return try AEReply(descriptor: left).int() == x && AEReply(descriptor: top).int() == y
                && reopened.ae.get(.width, of: object).int() == width
                && reopened.ae.get(.height, of: object).int() == height
        }
    }
}
