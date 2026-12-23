import AidesCore
import CryptoKit
import Foundation

extension KeynoteDocument {
    /// The scripting dictionary does not expose stable slide IDs. Verify the
    /// order using the layout, visibility, text, notes and object inventory.
    /// No content from this comparison crosses the local automation boundary.
    private struct Signature: Equatable {
        let layout: String
        let skipped: Bool
        let title, body, notes: SHA256.Digest
        let images, tables, charts: Int
    }

    private func signature(_ index: Int) throws -> Signature {
        let item = try slide(index)
        func digest(_ text: String) -> SHA256.Digest { SHA256.hash(data: Data(text.utf8)) }
        return try Signature(layout: ae.get(.name, of: item.property(.baseLayout)).text(),
                             skipped: ae.get(.skipped, of: item).bool(),
                             title: digest(text(item, title: true)), body: digest(text(item, title: false)),
                             notes: digest(ae.get(.presenterNotes, of: item).text()),
                             images: ae.count(.image, of: item), tables: ae.count(.table, of: item),
                             charts: ae.count(.chart, of: item))
    }

    private func signatures() throws -> [Signature] { try (1...count).map(signature) }

    func save(_ change: KeynotePlan.Change, image: URL?, output: URL) throws -> Int {
        let theme = try ae.get(.id, of: doc.property(.documentTheme)).text()
        let expected = try apply(change, image: image)
        let live = try KeynoteDocument(ae, doc)
        guard live.count == expected.count, try expected.verify(live) else { throw AppleFailure.unknown }
        try ae.save(doc, to: output)
        let reopened = try KeynoteDocument(ae, ae.reopen(doc, at: output))
        guard reopened.count == expected.count,
              try ae.get(.id, of: reopened.doc.property(.documentTheme)).text() == theme else { throw AppleFailure.unknown }
        try ae.confirm(try expected.verify(reopened))
        try ae.finishCopy(reopened.doc)
        return reopened.count
    }

    private struct Expected {
        let count: Int
        let verify: (KeynoteDocument) throws -> Bool
    }

    private func apply(_ change: KeynotePlan.Change, image: URL?) throws -> Expected {
        switch change {
        case .create(_, let content), .add(let content):
            let index: Int
            if case .create = change {
                guard count == 1 else { throw AppleFailure.unsupported }
                index = 1
                if !content.layout.isEmpty {
                    try ae.set(.baseLayout, of: slide(1), to: .reference(layout(content.layout)))
                }
            } else {
                guard count < 512 else { throw AppleFailure.tooLarge }
                index = count + 1
                try ae.make(.slide, in: doc, properties: [.baseLayout: .reference(layout(content.layout))])
            }
            let item = doc.child(.slide, .index(index))
            if !content.title.isEmpty { try write(content.title, title: true, item: item) }
            if !content.body.isEmpty { try write(content.body, title: false, item: item) }
            if !content.notes.isEmpty { try ae.set(.presenterNotes, of: item, to: .text(content.notes)) }
            return Expected(count: index) { deck in
                let slide = try deck.slide(index)
                return try !deck.ae.get(.skipped, of: slide).bool()
                    && (content.layout.isEmpty || deck.ae.get(.name, of: slide.property(.baseLayout)).text() == content.layout)
                    && (content.title.isEmpty || deck.text(slide, title: true) == content.title)
                    && (content.body.isEmpty || deck.text(slide, title: false) == content.body)
                    && (content.notes.isEmpty || deck.ae.get(.presenterNotes, of: slide).text() == content.notes)
            }
        case .duplicate(let index, let after), .move(let index, let after):
            let source = try slide(index), anchor = try slide(after)
            var order = try signatures()
            if case .move = change {
                let value = order.remove(at: index - 1)
                order.insert(value, at: index < after ? after - 1 : after)
                try ae.move(source, after: anchor)
            } else {
                guard count < 512 else { throw AppleFailure.tooLarge }
                order.insert(order[index - 1], at: after)
                try ae.duplicate(source, after: anchor)
            }
            return Expected(count: order.count) { try $0.signatures() == order }
        case .layout(let index, let name):
            try ae.set(.baseLayout, of: slide(index), to: .reference(layout(name)))
            return Expected(count: count) { d in
                try d.ae.get(.name, of: d.slide(index).property(.baseLayout)).text() == name
            }
        case .text(let index, let title, let value):
            try write(value, title: title, item: slide(index))
            return Expected(count: count) { d in
                let item = try d.slide(index)
                return try d.ae.get(title ? .titleShowing : .bodyShowing, of: item).bool()
                    && d.text(item, title: title) == value
            }
        case .notes(let index, let value):
            try ae.set(.presenterNotes, of: slide(index), to: .text(value))
            return Expected(count: count) { d in try d.ae.get(.presenterNotes, of: d.slide(index)).text() == value }
        case .image(let index, let frame):
            guard let image, try frame.x + frame.width <= ae.get(.width, of: doc).int(),
                  try frame.y + frame.height <= ae.get(.height, of: doc).int() else { throw AppleFailure.invalid }
            let item = try slide(index)
            let total = try ae.count(.image, of: item) + 1
            let created = try ae.make(.image, in: item, properties: [
                .file: .image(image), .position: .point(frame.x, frame.y),
                .width: .integer(frame.width), .height: .integer(frame.height)
            ])
            let ordinal = try ordinal(created, kind: .image, on: item, count: total)
            return Expected(count: count) { d in
                let slide = try d.slide(index)
                let result = slide.child(.image, .index(ordinal))
                return try d.ae.count(.image, of: slide) == total && d.ae.get(.width, of: result).int() == frame.width
                    && d.ae.get(.height, of: result).int() == frame.height
                    && d.ae.get(.position, of: result).at(frame.x, frame.y)
            }
        case .table(let index, let rows):
            let item = try slide(index)
            let total = try ae.count(.table, of: item) + 1
            let table = try ae.make(.table, in: item, properties: [
                .rowCount: .integer(rows.count), .columnCount: .integer(rows[0].count),
                .headerRowCount: .integer(0), .headerColumnCount: .integer(0)
            ])
            let ordinal = try ordinal(table, kind: .table, on: item, count: total)
            for (r, row) in rows.enumerated() {
                for (c, value) in row.enumerated() {
                    let cell = table.child(.row, .index(r + 1)).child(.cell, .index(c + 1))
                    try ae.set(.format, of: cell, to: .format(.text))
                    try ae.set(.value, of: cell, to: .text(value))
                }
            }
            return Expected(count: count) { d in
                let slide = try d.slide(index), result = slide.child(.table, .index(ordinal))
                guard try d.ae.count(.table, of: slide) == total,
                      try d.ae.get(.rowCount, of: result).int() == rows.count,
                      try d.ae.get(.columnCount, of: result).int() == rows[0].count else { return false }
                for (r, row) in rows.enumerated() {
                    for (c, value) in row.enumerated() {
                        let cell = result.child(.row, .index(r + 1)).child(.cell, .index(c + 1))
                        guard try d.ae.get(.value, of: cell).text() == value else { return false }
                    }
                }
                return true
            }
        case .chart(let index, let chart):
            let item = try slide(index)
            let total = try ae.count(.chart, of: item) + 1
            try ae.chart(item, rows: chart.rows, columns: chart.columns, values: chart.values, type: chart.type)
            // The public chart object exposes geometry, not a data-series getter.
            return Expected(count: count) { d in
                let slide = try d.slide(index)
                guard try d.ae.count(.chart, of: slide) == total, total <= 64 else { return false }
                for i in 1...total {
                    let result = slide.child(.chart, .index(i))
                    guard try d.ae.get(.width, of: result).double() > 0,
                          try d.ae.get(.height, of: result).double() > 0 else { return false }
                }
                return true
            }
        case .save:
            let original = try signatures()
            return Expected(count: count) { try $0.signatures() == original }
        }
    }

    private func write(_ text: String, title: Bool, item: AEObject) throws {
        try ae.set(title ? .titleShowing : .bodyShowing, of: item, to: .boolean(true))
        try ae.set(.objectText, of: item.property(title ? .defaultTitleItem : .defaultBodyItem), to: .text(text))
    }

    private func ordinal(_ object: AEObject, kind: AEKind, on item: AEObject, count: Int) throws -> Int {
        guard try ae.count(kind, of: item) == count else { throw AppleFailure.unknown }
        if case let .child(_, .index(index)) = object.steps.last, (1...count).contains(index) { return index }
        // Some versions return an ID rather than the insertion index.
        guard let id = object.id, count <= 128 else { throw AppleFailure.unknown }
        for i in 1...count {
            let entry = item.child(kind, .index(i))
            if try ae.read(entry).selector(kind) == .id(id) { return i }
        }
        throw AppleFailure.unknown
    }
}

private extension AEReply {
    func at(_ x: Int, _ y: Int) throws -> Bool {
        guard let list = descriptor.coerce(toDescriptorType: typeAEList), list.numberOfItems == 2,
              let left = list.atIndex(1), let top = list.atIndex(2) else { throw AppleFailure.unknown }
        return try AEReply(descriptor: left).int() == x && AEReply(descriptor: top).int() == y
    }
}
