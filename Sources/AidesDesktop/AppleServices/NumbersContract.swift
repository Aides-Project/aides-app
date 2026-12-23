import AidesCore
import Foundation

struct NumbersSelection: Sendable {
    let sheet: String
    let table: String
    let range: NumbersRange

    func result(_ cells: [NumbersCell]) -> [String: ComponentJSON] {
        ["sheet": .string(sheet), "table": .string(table), "range": .string(range.a1), "cells": .array(cells.map(\.json))]
    }
}

struct NumbersPlan: Sendable {
    enum Action: Sendable {
        case templates(Int), inspect(NumbersSelection?), create(String?), open, savecopy
        case export(AEExport), csv(NumbersSelection)
        case addSheet(String), renameSheet(String, String), selectSheet(String)
        case addTable(String, String, Int, Int), renameTable(String, String, String)
        case cells(NumbersSelection, [NumbersValue]), formula(NumbersSelection, NumbersFormula)
        case edit(String, String, AEKind, Int, AETableEdit)
        case sort(NumbersSelection, Int, Bool), format(NumbersSelection, AEFormat)
    }

    let operation: String
    let action: Action
    let version: String?
    let name: String?

    init(operation: String, input: ComponentJSON) throws {
        self.operation = operation
        guard let args = input.objectValue else { throw AppleFailure.invalid }
        let bad = AppleFailure.invalid
        var used = Set<String>()
        func string(_ key: String, limit: Int = 256) throws -> String {
            guard let s = args[key]?.stringValue, (1...limit).contains(s.utf8.count),
                  !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !s.unicodeScalars.contains(where: { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) })
            else { throw bad }
            used.insert(key)
            return s
        }
        func integer(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let value = args[key]?.intValue, range.contains(value) else { throw bad }
            used.insert(key)
            return value
        }
        func selection() throws -> NumbersSelection {
            try NumbersSelection(sheet: string("sheet"), table: string("table"), range: NumbersRange(string("range", limit: 20)))
        }

        version = ["templates", "create", "inspect"].contains(operation) ? nil : try string("version", limit: 1024)
        if ["templates", "open", "inspect"].contains(operation) {
            name = nil
        } else {
            let filename = try string("name", limit: 160)
            let ext = operation == "export" ? try string("format") : "numbers"
            guard !filename.hasPrefix("."), !filename.contains("/"), !filename.contains("\\"),
                  !filename.contains(":"), filename.lowercased().hasSuffix("." + ext) else { throw bad }
            name = filename
        }

        switch operation {
        case "templates": action = .templates(args["offset"] == nil ? 0 : try integer("offset", 0...1024))
        case "create":
            if args["template"] == .string("") {
                used.insert("template")
                action = .create(nil)
            } else {
                action = .create(args["template"] == nil ? nil : try string("template"))
            }
        case "inspect": action = .inspect(args.isEmpty ? nil : try selection())
        case "open": action = .open
        case "savecopy": action = .savecopy
        case "export":
            switch try string("format") {
            case "xlsx": action = .export(.excel)
            case "pdf": action = .export(.pdf)
            case "csv": action = try .csv(selection())
            default: throw bad
            }
        case "sheet":
            switch try string("mode") {
            case "add": action = try .addSheet(string("title"))
            case "rename": action = try .renameSheet(string("sheet"), string("title"))
            case "select": action = try .selectSheet(string("sheet"))
            default: throw bad
            }
        case "table":
            switch try string("mode") {
            case "add":
                action = try .addTable(string("sheet"), string("title"), integer("rows", 2...10000), integer("columns", 2...1000))
            case "rename": action = try .renameTable(string("sheet"), string("table"), string("title"))
            default: throw bad
            }
        case "cells":
            let target = try selection(), kind = try string("kind")
            let values: [ComponentJSON]
            if let items = args["values"]?.arrayValue {
                used.insert("values")
                values = items
            } else if let lines = args["lines"]?.stringValue {
                guard lines.utf8.count <= 524288 else { throw AppleFailure.tooLarge }
                let text = lines.replacingOccurrences(of: "\r\n", with: "\n")
                guard !text.contains("\r") else { throw bad }
                used.insert("lines")
                values = text.split(separator: "\n", maxSplits: target.range.count,
                                    omittingEmptySubsequences: false).map { .string(String($0)) }
            } else { throw bad }
            guard values.count == target.range.count else { throw bad }
            action = try .cells(target, values.map {
                guard let raw = $0.stringValue else { throw bad }
                return try NumbersValue(kind: kind, raw: raw)
            })
        case "formula":
            let target = try selection()
            action = try .formula(target, NumbersFormula(address: string("address"), expression: string("expression", limit: 2048),
                                                         range: target.range))
        case "rows", "columns":
            let row = operation == "rows"
            let edit: AETableEdit
            switch try string("mode") {
            case "before": edit = row ? .rowAbove : .columnBefore
            case "after": edit = row ? .rowBelow : .columnAfter
            case "remove": edit = .remove
            default: throw bad
            }
            action = try .edit(string("sheet"), string("table"), row ? .row : .column, integer("index", 1...999999), edit)
        case "sort":
            guard let ascending = args["ascending"]?.boolValue else { throw bad }
            used.insert("ascending")
            action = try .sort(selection(), integer("column", 1...18278), ascending)
        case "format":
            let options: [String: AEFormat] = [
                "automatic": .automatic, "number": .number, "currency": .currency, "text": .text,
                "percent": .percent, "date": .date, "checkbox": .checkbox, "scientific": .scientific
            ]
            guard let format = options[try string("format")] else { throw bad }
            action = try .format(selection(), format)
        default: throw AppleFailure.unsupported
        }
        guard used == Set(args.keys) else { throw bad }
    }
}
