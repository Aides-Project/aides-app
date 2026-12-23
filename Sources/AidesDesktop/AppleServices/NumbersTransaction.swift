import AidesCore
import Foundation
import CryptoKit

struct NumbersTransaction: Sendable {
    var result: [String: ComponentJSON] = [:]
    var csv: Data?
    var sample: NumbersExport?

    /// Return only a generation-scoped selector. A stale page, rebind,
    /// renamed template or changed local ordering cannot silently retarget.
    private static func token(index: Int, id: String, name: String, generation: UUID) -> String {
        let input = [generation.uuidString, id, name].joined(separator: "\0")
        return "\(index)." + SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func templates(_ ae: AutomationSession, offset: Int, generation: UUID) throws -> ComponentJSON {
        let count = try ae.count(.template)
        guard count <= 1024, offset >= 0, offset <= count else { throw AppleFailure.invalid }
        let end = min(count, offset + 20)
        let items: [ComponentJSON] = try (offset..<end).map {
            let ref = AEObject.application.child(.template, .index($0 + 1))
            let name = try ae.get(.name, of: ref).text(), id = try ae.get(.id, of: ref).text()
            guard (1...256).contains(name.utf8.count), (1...4096).contains(id.utf8.count) else {
                throw AppleFailure.unsupported
            }
            let key = token(index: $0 + 1, id: id, name: name, generation: generation)
            return .object(["id": .string(key), "name": .string(name)])
        }
        var result: [String: ComponentJSON] = ["items": .array(items)]
        if end < count { result["next"] = .number(Double(end)) }
        return .object(result)
    }

    static func run(_ plan: NumbersPlan, ae: AutomationSession, source: URL?, output: URL?,
                    version: String, generation: UUID) throws -> Self {
        guard ae.target == .numbers, ae.operation == plan.operation else { throw AppleFailure.unauthorized }
        let doc: AEObject
        if case let .create(template) = plan.action {
            var properties: [AEField: AEValue] = [:]
            var selectedID: String?
            if let template {
                guard let index = Int(template.prefix(while: { $0.isNumber })), (1...1024).contains(index),
                      try index <= ae.count(.template) else { throw AppleFailure.invalid }
                let selected = AEObject.application.child(.template, .index(index))
                let id = try ae.get(.id, of: selected).text(), name = try ae.get(.name, of: selected).text()
                guard token(index: index, id: id, name: name, generation: generation) == template else {
                    throw AppleFailure.conflict
                }
                selectedID = id
                properties[.documentTemplate] = .reference(.application.child(.template, .id(id)))
            }
            doc = try ae.make(.document, properties: properties)
            if let selectedID, try ae.get(.id, of: doc.property(.documentTemplate)).text() != selectedID {
                throw AppleFailure.conflict
            }
        } else {
            guard let source, plan.operation == "inspect" || plan.version == version else { throw AppleFailure.conflict }
            doc = try ae.open(source)
        }
        let book = NumbersBook(ae: ae, document: doc)
        var transaction = Self()
        switch plan.action {
        case .templates: throw AppleFailure.invalid
        case let .inspect(target):
            if let target {
                transaction.result = try target.result(book.read(target))
            } else {
                let sheets = try book.inventory()
                transaction.result = ["sheets": sheets, "catalog": try catalog(sheets)]
            }
            transaction.result["version"] = .string(version)
        case .open:
            try ae.confirm(try ae.get(.id, of: doc).text() == doc.id)
            transaction.result["opened"] = .bool(true)
            return transaction
        case let .csv(selection):
            transaction.csv = try NumbersCell.csv(book.read(selection), range: selection.range)
        case let .export(format):
            guard let output else { throw AppleFailure.invalid }
            transaction.sample = try NumbersExport.capture(book)
            try ae.export(doc, to: output, as: format)
        default:
            guard let output else { throw AppleFailure.invalid }
            let readBack = try book.edit(plan.action)
            try ae.save(doc, to: output)
            let saved = try ae.reopen(doc, at: output)
            transaction.result = try readBack(NumbersBook(ae: ae, document: saved))
            try ae.confirm(try ae.get(.id, of: saved).text() == saved.id)
            try ae.finishCopy(saved)
            return transaction
        }
        try ae.confirm(try ae.get(.id, of: doc).text() == doc.id)
        try ae.finishCopy(doc)
        return transaction
    }

    private static func catalog(_ sheets: ComponentJSON) throws -> ComponentJSON {
        var entries = [ComponentJSON]()
        for sheet in sheets.arrayValue ?? [] {
            guard let name = sheet["sheet"], var tables = sheet["tables"]?.arrayValue else { throw AppleFailure.invalid }
            if tables.isEmpty {
                tables = [NumbersTable(rows: 0, columns: 0, headerRows: 0, footerRows: 0,
                                       headerColumns: 0, filtered: false).json("")]
            }
            for table in tables {
                guard var entry = table.objectValue else { throw AppleFailure.invalid }
                entry["sheet"] = name
                entries.append(.object(entry))
            }
        }
        return .array(entries)
    }
}
