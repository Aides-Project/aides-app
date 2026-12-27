import AidesCore
import Foundation

/// Decode money from the original JSON. CJ parses numbers as Double, which
/// cannot be used to add monetary balances or rank close decimal amounts.
private struct XeroMoney: Decodable {
    let amount: Decimal

    init(from decoder: Decoder) throws {
        let field = try decoder.singleValueContainer()
        if let value = try? field.decode(String.self) {
            guard value.wholeMatch(of: /-?[0-9]{1,18}(\.[0-9]{1,8})?/) != nil,
                  let decimal = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
            else { throw ComponentAdapterError.invalid }
            amount = decimal
        } else {
            amount = try field.decode(Decimal.self)
        }
        guard amount.description.wholeMatch(of: /-?[0-9]{1,18}(\.[0-9]{1,8})?/) != nil
        else { throw ComponentAdapterError.invalid }
    }
}

private struct XeroInvoice: Decodable {
    struct Page: Decodable { let Invoices: [XeroInvoice] }

    enum CodingKeys: String, CodingKey {
        case invoiceID = "InvoiceID"
        case type = "Type"
        case invoiceNumber = "InvoiceNumber"
        case status = "Status"
        case dueDateString = "DueDateString"
        case dueDate = "DueDate"
        case currencyCode = "CurrencyCode"
        case amountPaid = "AmountPaid"
        case amountCredited = "AmountCredited"
        case amountDue = "AmountDue"
        case total = "Total"
        case totalTax = "TotalTax"
        case hasErrors = "HasErrors"
    }

    let invoiceID: String
    let type: String
    let invoiceNumber: String?
    let status: String
    let dueDateString: String?
    let dueDate: String?
    let currencyCode: String
    let amountPaid: XeroMoney
    let amountCredited: XeroMoney
    let amountDue: XeroMoney
    let total: XeroMoney
    let totalTax: XeroMoney?
    let hasErrors: Bool?

    var id: String { invoiceID.lowercased() }
    var side: String { type == "ACCPAY" ? "payable" : "receivable" }
    var balance: Decimal { amountDue.amount }

    func day() throws -> String {
        if let value = dueDateString {
            guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}(T00:00:00(\.0+)?Z?)?/) != nil
            else { throw ComponentAdapterError.invalid }
            let day = String(value.prefix(10))
            _ = try XeroScope.date(day)
            return day
        }
        guard let value = dueDate,
              let match = value.wholeMatch(of: #//Date\((-?[0-9]{1,14})(?:\+0000)?\)//#),
              let ms = Double(match.1) else { throw ComponentAdapterError.invalid }
        return XeroScope.day(Date(timeIntervalSince1970: ms / 1000))
    }

    func validate(_ scope: XeroScope) throws {
        guard XeroScope.uuid(id), hasErrors != true, ["ACCPAY","ACCREC"].contains(type),
              ["AUTHORISED", "PAID", "VOIDED"].contains(status),
              currencyCode.wholeMatch(of: /[A-Z]{3}/) != nil, balance >= 0,
              (invoiceNumber?.utf8.count ?? 0) <= 256,
              invoiceNumber?.rangeOfCharacter(from: .controlCharacters) == nil else { throw ComponentAdapterError.invalid }
        let due = try day()
        if let invoice = scope.invoice {
            guard id == invoice else { throw ComponentAdapterError.denied }
        } else {
            guard side == scope.side, (scope.from...scope.to).contains(due),
                  scope.operation == "invoices" || status == "AUTHORISED"
            else { throw ComponentAdapterError.denied }
        }
    }

    func item() throws -> CJ {
        var fields: [String:CJ] = [
            "id": .string(id), "side": .string(side), "state": .string(status), "due": .string(try day()),
            "currency": .string(currencyCode), "paid": .string(amountPaid.amount.description),
            "credited": .string(amountCredited.amount.description), "balance": .string(balance.description),
            "total": .string(total.amount.description)
        ]
        if let value = invoiceNumber, !value.isEmpty { fields["number"] = .string(value) }
        if let value = totalTax { fields["tax"] = .string(value.amount.description) }
        return .object(fields)
    }
}

extension XeroReader {
    private func query(page: Int, size: Int) -> [URLQueryItem] {
        func date(_ day: String) -> String {
            "DateTime(" + day.split(separator: "-").compactMap { Int($0).map(String.init) }.joined(separator: ",") + ")"
        }
        let type = scope.side == "payable" ? "ACCPAY" : "ACCREC"
        let filter = "Type==\"\(type)\" and DueDate>=\(date(scope.from)) and DueDate<=\(date(scope.to))"
        return [.init(name: "where", value: filter),
                .init(name: "Statuses", value: scope.operation == "invoices" ? "AUTHORISED,PAID,VOIDED" : "AUTHORISED"),
                .init(name: "order", value: "InvoiceID ASC"),
                .init(name: "summaryOnly", value: "true"),
                .init(name: "pageSize", value: String(size)), .init(name: "page", value: String(page))]
    }

    func invoices(_ connection: String) async throws -> [String:CJ] {
        let list = scope.operation == "invoices"
        let size = list ? 25 : 100
        var seen = Set<String>(), outstanding = [XeroInvoice]()
        var output: [String:CJ] = ["from": .string(scope.from), "to": .string(scope.to)]
        var pages = try ServiceOffsetWindow(limit: size, maxPages: 11)
        var page = scope.page
        while true {
            if page != scope.page { try await verify(connection) }
            let reply = try await accounting(scope.invoice == nil ? query(page: page, size: size) : [])
            guard let rows = try? JSONDecoder().decode(XeroInvoice.Page.self, from: reply.data).Invoices,
                  rows.count <= size else { throw ComponentAdapterError.invalid }
            for row in rows {
                try row.validate(scope)
                guard seen.insert(row.id).inserted else { throw ComponentAdapterError.conflict }
            }
            if scope.invoice != nil {
                guard rows.count == 1 else { throw ComponentAdapterError.invalid }
                return ["items": .array(try rows.map { try $0.item() })]
            }

            var total: Int?
            if let info = reply.json["pagination"] {
                guard info["page"] == .int(page), info["pageSize"] == .int(size),
                      let count = info["itemCount"]?.intValue, (0...100_000).contains(count),
                      let pageCount = info["pageCount"]?.intValue,
                      pageCount == (count + size - 1) / size || (count == 0 && pageCount == 1),
                      rows.count == min(size, count - (page - 1) * size)
                else { throw ComponentAdapterError.conflict }
                total = count
            }
            if list {
                output["side"] = .string(scope.side)
                output["items"] = .array(try rows.map { try $0.item() })
                if total.map({ page * size < $0 }) ?? (rows.count == size) {
                    if page < 40 { output["next"] = .string(String(page + 1)) }
                    else { output["status"] = .string("partial") }
                }
                return output
            }
            outstanding.append(contentsOf: rows.filter { $0.balance > 0 })
            guard try pages.advance(count: rows.count, total: total) else { break }
            if page == 10 {
                output["status"] = .string("partial")
                return output // No totals, rankings or counts from an incomplete scan.
            }
            page += 1
        }
        if scope.operation == "week" {
            output["count"] = .int(outstanding.count)
            output["items"] = .array([.object(["count": .int(outstanding.count)])])
        } else {
            let groups = Dictionary(grouping: outstanding, by: \.currencyCode)
            guard groups.count <= 24 else { throw ComponentAdapterError.limit }
            output["items"] = .array(try groups.keys.sorted().map { currency in
                let bills = groups[currency] ?? []
                let largest = bills.sorted {
                    $0.balance == $1.balance ? $0.id < $1.id : $0.balance > $1.balance
                }.prefix(3)
                let summary = try largest.map { bill in
                    let label = bill.invoiceNumber.flatMap { $0.isEmpty ? nil : $0 } ?? bill.id
                    let invoice = ServiceRowText.qualified(label, by: try bill.day())
                    return ServiceRowText.details([invoice, "\(currency) \(bill.balance.description)"])
                }.joined(separator: "\n\n")
                return .object(["currency": .string(currency), "count": .int(bills.count),
                    "balance": .string(bills.reduce(Decimal.zero) { $0 + $1.balance }.description),
                    "largest": .string(summary), "top": .array(try largest.map { try $0.item() })])
            })
        }
        return output
    }
}
