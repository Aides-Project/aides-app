import AidesCore
import Foundation

/// Only the fingerprint is retained. A workbook that changed and reverted
/// must still not accept an already dispatched request or an expired review.
actor SheetsReviews {
    static let shared = SheetsReviews()
    private var entries = [String:(String,Date)]()

    func issue(_ fingerprint: String, now: Date = .now) throws -> String {
        entries = entries.filter { $0.value.1 > now }
        guard entries.count < 512 else { throw ComponentAdapterError.limit }
        let ticket = ComponentAdapterHost.digest(Data(UUID().uuidString.utf8))
        entries[ticket] = (fingerprint,now.addingTimeInterval(300))
        return ticket
    }

    func consume(_ ticket: String, fingerprint: String, now: Date = .now) throws {
        guard let (issued,expires) = entries.removeValue(forKey:ticket), expires > now, issued == fingerprint else {
            throw ComponentAdapterError.conflict
        }
    }
}

extension EcoE05 {
    static func review(_ request: HostRequest) async throws -> String? {
        guard request.action != "read" else { return nil }
        if request.operation["id"] == .string("export") { return try await WorkspaceOffice.review(request) }
        guard let route = routes.first(where:{
            $0.profile == request.profile && request.operation["id"] == .string($0.operation)
        }) else { throw ComponentAdapterError.denied }
        let session = try await route.authorize(request,transport:.init())
        try await session.check()
        return try summary(request.input,account:session.principal().name,operation:route.operation,file:request.selector)
    }

    static func summary(_ input: CJ, account: String, operation: String, file: String?) throws -> String {
        var lines = ["Google Sheets · " + account.debugDescription]
        if operation == "create" {
            guard file == nil else { throw ComponentAdapterError.denied }
            lines.append("Create blank spreadsheet · 新建空白表格 · " + (try input.field("title")).debugDescription)
        } else {
            let modes = ["text":"Literal text · 原样文本","number":"Numbers · 数字",
                         "append":"Append text in last row · 末行追加文本","format":"Format · 批量格式",
                         "formula":"Calculate in last cell · 在末格写入公式"]
            let mode = try input.field("mode"), tab = try input.field("sheet"), id = try input.field("sheetId")
            let range = try SheetsRange(input.field("range")), draft = try input.field("draft")
            guard let file, GoogleOfficeFile.valid(file), let label = modes[mode],
                  operation == (mode == "formula" ? "formula" : "commit"),
                  input["version"]?.stringValue?.wholeMatch(of:/[a-f0-9]{64}/) != nil else {
                throw ComponentAdapterError.denied
            }
            lines += [file + " · " + tab.debugDescription + " (#" + id.debugDescription + ") · " + range.a1,
                      label + " → " + draft.debugDescription,
                      "Changes the shared original. Concurrent edits and recalculation are possible. Google may notify an unknown number of collaborators.",
                      "将修改共享原件。可能发生并发编辑或重算，Google 可能通知协作者，人数未知。"]
        }
        return lines.joined(separator:"\n")
    }
}
