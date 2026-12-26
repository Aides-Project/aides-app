import AidesCore
import Foundation

struct SheetsAPI: Sendable {
    typealias Exchange = @Sendable (SheetsCommand) async throws -> CJ
    let file: String
    let authority: CJ
    let input: CJ
    let operation: String
    let metadata: @Sendable (Bool) async throws -> CJ
    let exchange: Exchange

    static func create(title: String, exchange: Exchange) async throws -> CJ {
        guard !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, title.utf8.count <= 200,
              title.rangeOfCharacter(from:.controlCharacters) == nil else { throw ComponentAdapterError.invalid }
        let created = try await exchange(.create(title))
        guard let file = created["spreadsheetId"]?.stringValue, GoogleOfficeFile.valid(file),
              created["properties"]?["title"] == .string(title) else { throw ComponentAdapterError.unknown }
        let check = try await exchange(.get(file,nil))
        guard check["spreadsheetId"] == .string(file), check["properties"]?["title"] == .string(title),
              check["sheets"]?.list.isEmpty == false else { throw ComponentAdapterError.unknown }
        return .object(["id":.string(file),"title":.string(title),"verified":.bool(true)])
    }

    func run() async throws -> CJ {
        let output = try await perform()
        guard try JSONEncoder.sortedComponent(output).count <= 32_000 else { throw ComponentAdapterError.limit }
        return output
    }

    private func perform() async throws -> CJ {
        let editing = ["preview","formula","commit"].contains(operation)
        let revision = try await metadata(editing)
        if operation == "catalog" || operation == "open" {
            let root = try await exchange(.get(file,nil))
            let catalog = try SheetsGrid.catalog(root,file:file)
            if operation == "catalog" { return catalog }
            return .object(["id":.string(file),"link":.string("https://docs.google.com/spreadsheets/d/" + file + "/edit")])
        }
        let sheet = try input.field("sheet"), id = try input.field("sheetId"), range = try SheetsRange(input.field("range"))
        guard id.wholeMatch(of:/0|[1-9][0-9]{0,9}/) != nil, Int32(id) != nil,
              sheet.utf8.count <= 400, sheet.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw ComponentAdapterError.invalid
        }
        func read() async throws -> SheetsGrid {
            let root = try await exchange(.get(file, range.qualified(sheet)))
            return try SheetsGrid(root,file:file,range:range,sheet:sheet,sheetID:id)
        }
        let grid = try await read()
        if operation == "read" { return try grid.result() }
        let mode = try input.field("mode"), draft = try input.field("draft")
        let change = try SheetsChange(grid,mode:mode,draft:draft,authority:.array([authority,revision]))
        if operation == "preview" {
            let ticket = try await SheetsReviews.shared.issue(change.version)
            return try grid.result(proposal:change.proposal,proof:ticket)
        }
        guard operation == (mode == "formula" ? "formula" : "commit") else { throw ComponentAdapterError.denied }
        try await SheetsReviews.shared.consume(input.field("version"),fingerprint:change.version)
        guard try await metadata(true) == revision else {
            throw ComponentAdapterError.conflict
        }
        try Task.checkCancellation()
        let ack = try await exchange(.update(file,change.body))
        guard ack["spreadsheetId"] == .string(file), let replies = ack["replies"]?.arrayValue,
              replies.count == 1, replies.first?.objectValue != nil, ack["error"] == nil else {
            throw ComponentAdapterError.unknown
        }
        let after = try await read()
        try change.verify(after)
        return try after.result(verified:true)
    }
}
