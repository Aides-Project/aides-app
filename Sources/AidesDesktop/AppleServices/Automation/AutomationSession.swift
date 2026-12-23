import AidesCore
import Foundation

enum AutomationCommand: String {
    case get = "coregetd", count = "corecnte", make = "corecrel", set = "coresetd"
    case open = "aevtodoc", save = "coresave", close = "coreclos", exists = "coredoex"
    case pagesExport = "Pgstexpo", numbersExport = "Nmstexpo", keynoteExport = "Knstexpo"
    case duplicate = "coreclon", move = "coremove", sort = "NmTbSORT", chart = "KntcAddc"
    case rowAbove = "NMTbARab", rowBelow = "NMTbARaf", columnBefore = "NMTbACbf"
    case columnAfter = "NMTbACaf", remove = "NmTbDLT "
    case start = "KnstplaY", stop = "KnststoP", next = "KntcsteF", previous = "KntcsteB", show = "noteshow"

    var changesState: Bool { self != .get && self != .count && self != .exists }
}

/// One non-Sendable transaction, tied to a single verified process and a
/// single operation. Adapters can only assemble approved, typed requests.
final class AutomationSession {
    typealias D = AutomationDescriptor
    typealias Transport = (AutomationCommand, [String: D]) throws -> D
    let target: AutomationTarget
    let operation: String
    private let files: AutomationFiles
    private let notes: AutomationNotes?
    private let transport: Transport
    private let preflight: (Bool) throws -> Void
    private let terms: Set<String>
    private var document: AEObject?
    private var stagedCopy: AutomationCopy?
    private enum CopyState { case initial, saved, reopened, closed }
    private var copyState = CopyState.initial
    private var unconfirmed = false
    private var readBack = false
    private var sentMutation = false
    private var finished = false
    private(set) var presenting: AEObject?
    var presentationCopy: AutomationCopy? { presenting == nil ? nil : stagedCopy }

    init(target: AutomationTarget, operation: String, files: [AutomationFile], notes: AutomationNotes?,
         terms: Set<String>, presenting: AEObject? = nil, presentingCopy: AutomationCopy? = nil,
         preflight: @escaping (Bool) throws -> Void,
         transport: @escaping Transport) throws {
        if case .selection = notes {
            guard target == .notes, operation == "selection" else { throw AppleFailure.unauthorized }
        } else {
            guard (target == .notes) == (notes != nil), target != .shortcuts,
                  AppleRoute.resolve(profile: target.profile, operation: operation) != nil else {
                throw AppleFailure.unsupported
            }
        }
        self.target = target
        self.operation = operation
        self.notes = notes
        self.terms = terms
        self.presenting = presenting
        self.stagedCopy = presentingCopy
        self.preflight = preflight
        self.files = try AutomationFiles(files, target: target)
        self.transport = transport
    }

    func run<T>(_ body: (AutomationSession) throws -> T) throws -> T {
        guard !finished else { throw AppleFailure.revoked }
        defer { finished = true }
        do {
            let result = try body(self)
            guard !unconfirmed, copyState != .saved, copyState != .reopened else { throw AppleFailure.unknown }
            try preflight(true)
            return result
        } catch {
            if sentMutation && !unconfirmed && error as? AppleFailure == .partial { throw AppleFailure.partial }
            if sentMutation { throw AppleFailure.unknown }
            throw error
        }
    }

    func confirm(_ verified: Bool) throws {
        guard verified, readBack, unconfirmed else { throw AppleFailure.unknown }
        unconfirmed = false
    }

    @discardableResult
    private func send(_ command: AutomationCommand, _ parameters: [String: D], evidence: Bool = true,
                      pin: AutomationFile? = nil, validate: (() throws -> Void)? = nil) throws -> AEReply {
        guard !finished else { throw AppleFailure.revoked }
        try preflight(command.changesState || (unconfirmed && !readBack))
        if let pin { try files.require(pin, target: target) }
        try validate?()
        if command.changesState {
            unconfirmed = true
            readBack = false
            sentMutation = true
        }
        let result = try transport(command, parameters)
        guard result.data.count <= 4_194_304 else { throw AppleFailure.tooLarge }
        if evidence && !command.changesState && unconfirmed { readBack = true }
        return AEReply(descriptor: result)
    }

    private func requireScope(_ object: AEObject, counting: AEKind? = nil) throws {
        if let notes {
            guard notes.permits(object, counting: counting) else { throw AppleFailure.unauthorized }
            return
        }
        if counting == .document { throw AppleFailure.unauthorized }
        if let counting, !terms.contains(counting.rawValue) { throw AppleFailure.unsupported }
        guard let first = object.steps.first else {
            guard counting == .template || counting == .theme || counting == nil else {
                throw AppleFailure.unauthorized
            }
            return
        }
        switch first {
        case .child(.document, _):
            guard let document, object.steps.starts(with: document.steps) else { throw AppleFailure.unauthorized }
        case .child(.template, _), .child(.theme, _):
            guard object.steps.count <= 2, counting == nil else { throw AppleFailure.unauthorized }
        case .property(.playing) where target == .keynote && object.steps.count == 1: break
        default: throw AppleFailure.unauthorized
        }
        for step in object.steps.dropFirst() {
            switch step {
            case let .child(kind, _):
                guard terms.contains(kind.rawValue), kind != .document else { throw AppleFailure.unsupported }
            case let .property(field):
                guard field != .container else { throw AppleFailure.unauthorized }
            }
        }
    }

    /// Recheck every ancestor after the final lease refresh. A folder can
    /// become collaborative or be moved without changing its own identifier.
    private func writableNotesFolder(_ folder: AEObject) throws {
        guard folder.kind == .folder else { throw AppleFailure.invalid }
        var item = folder
        while item.kind == .folder {
            let parent = item.parent
            guard let kind = parent.kind, kind == .account || kind == .folder,
                  try metadata(.id, item).text() == item.id,
                  try metadata(.container, item).selector(kind) == .id(parent.id ?? ""),
                  try !metadata(.shared, item).bool() else { throw AppleFailure.unauthorized }
            item = parent
        }
        guard item.kind == .account, try metadata(.id, item).text() == item.id else {
            throw AppleFailure.unauthorized
        }
    }

    private func checkedNote(_ note: AEObject, writing: Bool) throws {
        guard note.kind == .note, let id = note.id else { throw AppleFailure.invalid }
        let folder = note.parent
        guard try metadata(.id, note).text() == id,
              try metadata(.container, note).selector(.folder) == .id(folder.id ?? ""),
              try !metadata(.passwordProtected, note).bool() else { throw AppleFailure.unauthorized }
        if writing {
            guard try !metadata(.shared, note).bool(), try !metadata(.shared, folder).bool(),
                  try send(.count, ["----": D.aeReference(note), "kocl": D(typeCode: automationCode("atts"))],
                           evidence: false).int() == 0 else { throw AppleFailure.unauthorized }
        }
    }

    private func metadata(_ field: AEField, _ object: AEObject) throws -> AEReply {
        try send(.get, ["----": D.aeReference(object.property(field))], evidence: false)
    }

    func count(_ type: AEKind, of object: AEObject = .application) throws -> Int {
        try requireScope(object, counting: type)
        if object.kind == .note { try checkedNote(object, writing: false) }
        let result = try send(.count, ["----": D.aeReference(object), "kocl": D(typeCode: automationCode(type.rawValue))]).int()
        guard result >= 0 else { throw AppleFailure.invalid }
        return result
    }

    func get(_ field: AEField, of object: AEObject) throws -> AEReply { try read(object.property(field)) }

    func read(_ object: AEObject) throws -> AEReply {
        try requireScope(object)
        if target == .notes {
            guard case let .property(field) = object.steps.last else { throw AppleFailure.unauthorized }
            if object.parent.kind == .note && field != .id && field != .passwordProtected {
                try checkedNote(object.parent, writing: false)
            }
        } else if object == .application { throw AppleFailure.invalid }
        return try send(.get, ["----": D.aeReference(object)])
    }

    private func mutable(_ object: AEObject, kinds: Set<AEKind> = []) throws {
        try requireScope(object)
        guard copyState == .initial, let document, object.steps.starts(with: document.steps),
              !["templates", "open", "inspect", "export", "savecopy", "present", "next", "previous", "stop"].contains(operation),
              kinds.isEmpty || object.kind.map(kinds.contains) == true else { throw AppleFailure.unauthorized }
    }

    private func encode(_ value: AEValue, for field: AEField) throws -> D {
        switch (field, value) {
        case let (.value, .date(date)):
            guard target == .numbers, operation == "cells",
                  date.timeIntervalSince1970.isFinite, date.timeIntervalSince1970.rounded() == date.timeIntervalSince1970,
                  (-2_082_844_800...253_402_300_799).contains(date.timeIntervalSince1970) else {
                throw AppleFailure.invalid
            }
            return D(date: date)
        case let (.value, .formula(formula)):
            guard target == .numbers, operation == "formula" else { throw AppleFailure.unauthorized }
            return try Self.formula(formula)
        case let (.value, .text(text)):
            guard !["=", "-", "+", "@"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)) else {
                throw AppleFailure.invalid
            }
            return try D.aeText(text)
        case let (.format, .format(format)):
            if operation == "cells", format != .text { throw AppleFailure.unauthorized }
            guard terms.contains(format.rawValue) else { throw AppleFailure.unsupported }
            return D(enumCode: automationCode(format.rawValue))
        case let (.file, .image(url)):
            try files.require(.image(url), target: target)
            return D(fileURL: url)
        case let (.position, .point(x, y)):
            return try D.aeList([D.aeInteger(x), D.aeInteger(y)])
        case let (.documentTemplate, .reference(ref)), let (.documentTheme, .reference(ref)),
             let (.baseLayout, .reference(ref)), let (.activeSheet, .reference(ref)):
            let expected: [AEField: AEKind] = [.documentTemplate: .template, .documentTheme: .theme,
                                                .baseLayout: .layout, .activeSheet: .sheet]
            try requireScope(ref)
            guard ref.kind == expected[field] else { throw AppleFailure.invalid }
            return try D.aeReference(ref)
        case let (.name, .text(text)), let (.font, .text(text)), let (.fontName, .text(text)),
             let (.bodyText, .text(text)), let (.body, .text(text)), let (.presenterNotes, .text(text)),
             let (.objectText, .text(text)), let (.description, .text(text)):
            return try D.aeText(text)
        case let (.height, .integer(n)), let (.width, .integer(n)), let (.rowCount, .integer(n)),
             let (.columnCount, .integer(n)), let (.headerRowCount, .integer(n)), let (.headerColumnCount, .integer(n)),
             let (.fontSize, .integer(n)), let (.size, .integer(n)), let (.value, .integer(n)):
            guard field == .value || (0...10000).contains(n) else { throw AppleFailure.invalid }
            return try D.aeInteger(n)
        case let (.value, .number(n)), let (.size, .number(n)), let (.fontSize, .number(n)):
            return try D.aeNumber(n)
        case let (.titleShowing, .boolean(flag)), let (.bodyShowing, .boolean(flag)),
             let (.skipped, .boolean(flag)), let (.textWrap, .boolean(flag)), let (.value, .boolean(flag)):
            return D(boolean: flag)
        default: throw AppleFailure.invalid
        }
    }

    /// Even an approved formula operation cannot introduce URLs, external
    /// references, scripting, arbitrary functions, or an unbounded expression.
    /// The Numbers adapter independently checks each referenced cell's scope.
    static func formula(_ value: String) throws -> D {
        guard value.utf8.count <= 2048, value.first == "=", value.count > 1 else { throw AppleFailure.invalid }
        let allowed = ["SUM", "MIN", "MAX", "COUNT", "AVERAGE", "ABS", "ROUND", "IF", "PRODUCT"]
        var depth = 0
        var token = ""
        for character in value.dropFirst().uppercased() + " " {
            if character.isASCII, character.isLetter || character.isNumber || character == "$" {
                token.append(character)
                continue
            }
            guard " +-*/^():.,%<>=;".contains(character) else { throw AppleFailure.invalid }
            if !token.isEmpty {
                if character == "(" {
                    guard allowed.contains(token) else { throw AppleFailure.invalid }
                } else {
                    guard token.allSatisfy(\.isNumber) ||
                            token.range(of: #"^\$?[A-Z]{1,3}\$?[1-9][0-9]{0,5}$"#, options: .regularExpression) != nil
                    else { throw AppleFailure.invalid }
                }
                token = ""
            }
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            guard (0...16).contains(depth) else { throw AppleFailure.invalid }
        }
        guard depth == 0, !value.contains("::") else { throw AppleFailure.invalid }
        return try D.aeText(value)
    }

    private func allowsWrite(_ field: AEField, of object: AEObject) -> Bool {
        if field == .name && object.kind != .sheet && object.kind != .table { return false }
        if field == .value && object.kind != .cell { return false }
        if [.baseLayout, .titleShowing, .bodyShowing, .skipped, .presenterNotes].contains(field)
            && object.kind != .slide { return false }
        if field == .activeSheet && object != document { return false }
        return switch field {
        case .file, .documentTheme, .documentTemplate: false
        case .bodyText, .objectText: ["create", "replace", "paragraph", "text", "page", "section", "addslide"].contains(operation)
        case .font, .size: ["create", "style", "paragraph", "text"].contains(operation)
        case .name, .activeSheet: ["create", "sheet", "table"].contains(operation)
        case .value: ["create", "cells", "formula", "table"].contains(operation)
        case .format where target == .numbers && operation == "cells": object.kind == .cell
        case .format, .fontName, .fontSize, .textWrap: ["create", "format", "table"].contains(operation)
        case .rowCount, .columnCount, .headerRowCount, .headerColumnCount: ["create", "table", "rows", "columns"].contains(operation)
        case .position, .width, .height, .description: ["create", "image", "table", "text", "format"].contains(operation)
        case .presenterNotes: ["create", "notes", "addslide"].contains(operation)
        case .baseLayout, .titleShowing, .bodyShowing, .skipped: ["create", "layout", "text", "addslide"].contains(operation)
        default: false
        }
    }

    func set(_ field: AEField, of object: AEObject, to value: AEValue) throws {
        guard target != .notes else { throw AppleFailure.unauthorized }
        try mutable(object)
        guard allowsWrite(field, of: object) else { throw AppleFailure.unauthorized }
        try send(.set, ["----": D.aeReference(object.property(field)), "data": encode(value, for: field)])
    }

    func write(_ object: AEObject, to text: String) throws {
        guard target == .pages, ["paragraph", "replace", "create"].contains(operation) else { throw AppleFailure.unauthorized }
        try mutable(object, kinds: [.paragraph, .placeholder])
        try send(.set, ["----": D.aeReference(object), "data": D.aeText(text)])
    }

    @discardableResult
    func make(_ type: AEKind, in parent: AEObject = .application, properties: [AEField: AEValue] = [:],
              validateNotesSource: (() throws -> Void)? = nil) throws -> AEObject {
        var fields = ["kocl": D(typeCode: automationCode(type.rawValue))]
        let allowed: Set<AEField>
        switch type {
        case .document:
            guard operation == "create", parent == .application, target.nativeExtension != nil,
                  document == nil, copyState == .initial else {
                throw AppleFailure.unauthorized
            }
            allowed = target == .keynote ? [.documentTheme, .width, .height] : [.documentTemplate]
        case .note:
            try requireScope(parent, counting: .note)
            guard operation == "create", parent.kind == .folder, try !metadata(.shared, parent).bool() else {
                throw AppleFailure.unauthorized
            }
            allowed = [.name, .body]
        case .slide, .sheet, .table, .image, .textItem, .page, .section:
            try mutable(parent, kinds: [.document, .slide, .sheet, .page, .section])
            guard terms.contains(type.rawValue) else { throw AppleFailure.unsupported }
            let action: [AEKind: String] = [.slide: "addslide", .sheet: "sheet", .table: "table",
                                            .image: "image", .textItem: "text", .page: "page", .section: "section"]
            guard operation == "create" || action[type] == operation else { throw AppleFailure.unauthorized }
            switch type {
            case .slide: allowed = [.baseLayout, .titleShowing, .bodyShowing, .presenterNotes]
            case .sheet: allowed = [.name]
            case .table: allowed = [.name, .rowCount, .columnCount, .headerRowCount, .headerColumnCount, .position]
            case .image: allowed = [.file, .position, .width, .height, .description]
            case .textItem: allowed = [.objectText, .position, .width, .height]
            default: allowed = []
            }
        default: throw AppleFailure.unsupported
        }
        if type != .document { fields["insh"] = try D.aeInsertion(parent, after: false) }
        guard allowed.isSuperset(of: properties.keys) else { throw AppleFailure.invalid }
        if !properties.isEmpty {
            var encoded = [String: D]()
            for (field, value) in properties { encoded[field.rawValue] = try encode(value, for: field) }
            fields["prdt"] = try D.aeRecord(encoded)
        }
        let image: AutomationFile?
        if case let .image(url) = properties[.file] { image = .image(url) } else { image = nil }
        let reply = try send(.make, fields, pin: image) {
            if type == .note {
                try self.writableNotesFolder(parent)
                try validateNotesSource?()
            }
        }
        let object = try parent.child(type, reply.selector(type))
        if type == .document {
            guard object.id != nil else { throw AppleFailure.unknown }
            document = object
        }
        if type == .note { try checkedNote(object, writing: false) }
        return object
    }

    func open(_ copy: URL) throws -> AEObject {
        guard target.nativeExtension != nil, document == nil, copyState == .initial,
              !["templates", "next", "previous", "stop"].contains(operation) else { throw AppleFailure.unauthorized }
        try files.require(.document(copy), target: target)
        return try openCopy(AutomationCopy(copy, target: target))
    }

    // Count without enumerating identities, titles, or other document contents.
    // Reusing an already-open window is not evidence of ownership.
    private func documentCount() throws -> Int {
        let count = try send(.count, ["----": D.null(), "kocl": D(typeCode: automationCode("docu"))],
                             evidence: false).int()
        guard (0...100_000).contains(count) else { throw AppleFailure.conflict }
        return count
    }

    private func openCopy(_ copy: AutomationCopy) throws -> AEObject {
        let previous = try documentCount()
        let result = try send(.open, ["----": D.aeList([D(fileURL: copy.url)])]) { [self] in
            if copyState == .initial { try files.require(.document(copy.url), target: target) }
            try copy.requireUnchanged()
        }
        let object = try AEObject.application.child(.document, result.selector(.document))
        guard try documentCount() == previous + 1 else { throw AppleFailure.conflict }
        try requireClean(object, copy: copy)
        document = object
        stagedCopy = copy
        return object
    }

    private func requireClean(_ object: AEObject, copy: AutomationCopy) throws {
        guard let id = object.id, !id.isEmpty, try metadata(.id, object).text() == id else {
            throw AppleFailure.conflict
        }
        let file = try metadata(.file, object).url()
        guard [nil, "", "localhost"].contains(file.host), file.query == nil, file.fragment == nil,
              file.standardizedFileURL.path == copy.url.path,
              try !metadata(.protectedDocument, object).bool(),
              try !metadata(.modified, object).bool() else { throw AppleFailure.conflict }
        try copy.requireUnchanged()
    }

    func save(_ document: AEObject, to output: URL) throws {
        guard document == self.document, copyState == .initial, output.pathExtension.lowercased() == target.nativeExtension,
              !["open", "inspect", "export", "present", "next", "previous", "stop"].contains(operation) else {
            throw AppleFailure.unauthorized
        }
        try send(.save, ["----": D.aeReference(document), "kfil": D(fileURL: output)], pin: .output(output))
        copyState = .saved
        stagedCopy = nil
        let copy = try files.savedCopy(output, target: target)
        try requireClean(document, copy: copy)
        stagedCopy = copy
    }

    /// Only the exact native save in this session can be reopened. A second
    /// "open" on a still-open document would just read the in-memory model.
    func reopen(_ document: AEObject, at output: URL) throws -> AEObject {
        guard copyState == .saved, self.document == document, let copy = stagedCopy, copy.url == output else {
            throw AppleFailure.unauthorized
        }
        try closeCopy(document, copy: copy)
        let result = try openCopy(copy)
        copyState = .reopened
        return result
    }

    func finishCopy(_ document: AEObject) throws {
        guard self.document == document, let copy = stagedCopy,
              copyState == .reopened || (copyState == .initial && ["inspect", "export"].contains(operation))
        else { throw AppleFailure.unauthorized }
        // A close receipt must never stand in for the adapter's content check.
        guard !unconfirmed else { throw AppleFailure.unknown }
        try closeCopy(document, copy: copy)
        copyState = .closed
        unconfirmed = false
    }

    private func closeCopy(_ object: AEObject, copy: AutomationCopy) throws {
        // Check after the last lease refresh. Never save or discard changes
        // on the user's behalf. "ask" + neverInteract fails closed for edits
        // arriving between the modified check and the close command.
        let ref = try D.aeReference(object)
        try send(.close, ["----": ref, "savo": D(enumCode: automationCode("ask "))]) { [self] in
            if target == .keynote, try metadata(.playing, .application).bool() { throw AppleFailure.busy }
            try requireClean(object, copy: copy)
        }
        document = nil
        stagedCopy = nil
        guard try !send(.exists, ["----": ref], evidence: false).bool() else { throw AppleFailure.unknown }
        try copy.requireUnchanged()
    }

    func export(_ document: AEObject, to output: URL, as format: AEExport) throws {
        guard operation == "export", document == self.document else { throw AppleFailure.unauthorized }
        let details = try format.details(target)
        guard terms.contains(details.code),
              (details.suffix ?? "") == output.pathExtension.lowercased() else { throw AppleFailure.unsupported }
        let command: AutomationCommand
        var options: [String: D]
        switch target {
        case .pages:
            command = .pagesExport
            options = ["PxRC": D(boolean: false), "PxRA": D(boolean: false)]
        case .numbers:
            command = .numbersExport
            options = ["NxRC": D(boolean: false)]
        case .keynote:
            command = .keynoteExport
            options = ["KxRC": D(boolean: false), "Kxps": D(boolean: false)]
            if format == .pdf { options["Kxpw"] = D(enumCode: automationCode("Kpwi")) }
            if format == .images { options["Kxif"] = D(enumCode: automationCode("Kifp")) }
        default: throw AppleFailure.unsupported
        }
        guard terms.isSuperset(of: options.keys) else { throw AppleFailure.unsupported }
        try send(command, ["----": D.aeReference(document), target == .keynote ? "kfil" : "pfil": D(fileURL: output),
                           "exft": D(enumCode: automationCode(details.code)), "expr": D.aeRecord(options)],
                 pin: .output(output))
    }

    func show(_ note: AEObject, validate: (() throws -> Void)? = nil) throws {
        guard target == .notes, operation == "open" else { throw AppleFailure.unauthorized }
        try requireScope(note)
        try checkedNote(note, writing: false)
        let shown = try send(.show, ["----": D.aeReference(note)]) {
            try validate?()
            try self.checkedNote(note, writing: false)
        }
        guard try shown.selector(.note) == .id(note.id ?? "") else { throw AppleFailure.unknown }
    }

    /// Compare again after the last potentially slow network lease check.
    /// The public Notes dictionary offers no atomic conditional write.
    func replaceNote(_ note: AEObject, html: String, expectedHTML: String, modified: Date,
                     validate: (() throws -> Void)? = nil) throws {
        guard target == .notes, ["append", "update"].contains(operation) else { throw AppleFailure.unauthorized }
        try requireScope(note)
        try send(.set, ["----": D.aeReference(note.property(.body)), "data": D.aeText(html)]) {
            try self.writableNotesFolder(note.parent)
            try validate?()
            try self.checkedNote(note, writing: true)
            guard try !self.metadata(.passwordProtected, note).bool(),
                  try self.metadata(.body, note).text().utf8.elementsEqual(expectedHTML.utf8),
                  try self.metadata(.modificationDate, note).date() == modified else {
                throw AppleFailure.conflict
            }
        }
    }
}

extension AutomationSession {
    func edit(_ action: AETableEdit, _ object: AEObject) throws {
        let isRow = object.kind == .row
        guard target == .numbers, (isRow && operation == "rows" || !isRow && operation == "columns"),
              action == .remove || (isRow ? [.rowAbove, .rowBelow] : [.columnBefore, .columnAfter]).contains(action),
              let command = AutomationCommand(rawValue: action.rawValue) else { throw AppleFailure.unauthorized }
        try mutable(object, kinds: [.row, .column])
        try send(command, ["----": D.aeReference(object)])
    }

    func sort(_ table: AEObject, column: Int, ascending: Bool) throws {
        guard target == .numbers, operation == "sort" else { throw AppleFailure.unauthorized }
        try mutable(table, kinds: [.table])
        try send(.sort, ["----": D.aeReference(table), "NMsb": D.aeReference(table.child(.column, .index(column))),
                         "NMsd": D(enumCode: automationCode(ascending ? "ascn" : "dscn"))])
    }

    func duplicate(_ slide: AEObject, after anchor: AEObject) throws {
        try rearrange(.duplicate, slide, after: anchor)
    }

    func move(_ slide: AEObject, after anchor: AEObject) throws {
        try rearrange(.move, slide, after: anchor)
    }

    private func rearrange(_ command: AutomationCommand, _ slide: AEObject, after anchor: AEObject) throws {
        guard target == .keynote, operation == (command == .move ? "reorder" : "duplicate"),
              slide.parent == document, anchor.parent == document else { throw AppleFailure.unauthorized }
        try mutable(slide, kinds: [.slide])
        try mutable(anchor, kinds: [.slide])
        try send(command, ["----": D.aeReference(slide), "insh": D.aeInsertion(anchor, after: true)])
    }

    func chart(_ slide: AEObject, rows: [String], columns: [String], values: [[Double]], type: AEChart) throws {
        guard target == .keynote, operation == "chart", terms.contains(type.rawValue) else { throw AppleFailure.unauthorized }
        guard (1...128).contains(rows.count), (1...128).contains(columns.count),
              values.count == rows.count, values.allSatisfy({ $0.count == columns.count }) else { throw AppleFailure.invalid }
        try mutable(slide, kinds: [.slide])
        try send(.chart, ["----": D.aeReference(slide), "KCrn": D.aeList(rows.map { try D.aeText($0, limit: 256) }),
                          "KCcn": D.aeList(columns.map { try D.aeText($0, limit: 256) }),
                          "KCdt": D.aeList(values.map { try D.aeList($0.map(D.aeNumber)) }),
                          "KCct": D(enumCode: automationCode(type.rawValue)),
                          "KCgb": D(enumCode: automationCode("KCgr"))])
    }

    func present(_ document: AEObject, from slide: AEObject) throws {
        guard target == .keynote, operation == "present", document == self.document, slide.kind == .slide,
              slide.parent == document, presenting == nil, try !metadata(.playing, .application).bool() else {
            throw AppleFailure.conflict
        }
        try send(.start, ["----": D.aeReference(document), "kfro": D.aeReference(slide)]) { [self] in
            guard let stagedCopy, try documentCount() == 1,
                  try !metadata(.playing, .application).bool(),
                  try !metadata(.autoPlay, document).bool(),
                  try !metadata(.skipped, slide).bool() else { throw AppleFailure.conflict }
            try requireClean(document, copy: stagedCopy)
        }
        guard try metadata(.playing, .application).bool() else { throw AppleFailure.unknown }
        presenting = document
    }

    func presentation() throws -> AEObject {
        guard target == .keynote, ["next", "previous", "stop"].contains(operation),
              let presenting, let id = presenting.id, try metadata(.playing, .application).bool(),
              try metadata(.id, presenting).text() == id else { throw AppleFailure.conflict }
        // next/previous are application-global in the Keynote dictionary.
        // Only issue them if there is no other possible presentation target.
        guard try documentCount() == 1, let stagedCopy else { throw AppleFailure.conflict }
        try requireClean(presenting, copy: stagedCopy)
        document = presenting
        return presenting
    }

    func control(_ action: AEShow, document: AEObject) throws {
        guard action.rawValue == operation, document == (try presentation()) else { throw AppleFailure.unauthorized }
        let command: AutomationCommand = switch action {
        case .next: .next
        case .previous: .previous
        case .stop: .stop
        }
        let parameters = try action == .stop ? ["----": D.aeReference(document)] : [:]
        try send(command, parameters) { [self] in
            // A lease refresh can race a foreground edit, external stop, or
            // another open window. Recheck after that refresh.
            guard try presentation() == document else { throw AppleFailure.conflict }
        }
        if try !metadata(.playing, .application).bool() { presenting = nil }
    }
}
