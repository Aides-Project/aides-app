import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS14ReportTests {
    private static let report = #"""
    {"Reports":[{"ReportType":"ProfitAndLoss","ReportTitles":["P&L","Demo","February 2024"],
     "Rows":[{"RowType":"Header","Cells":[{"Value":""},{"Value":"29 Feb 24"}]},
             {"RowType":"Section","Title":"Income","Rows":[
                {"RowType":"Row","Cells":[{"Value":"Sales"},{"Value":"432.10","Attributes":[{"Id":"account","Value":"sensitive"}]}]},
                {"RowType":"SummaryRow","Cells":[{"Value":"Subtotal"},{"Value":"432.10"}]}]},
             {"RowType":"Section","Rows":[
                {"RowType":"Row","Cells":[{"Value":"Net"},{"Value":"-17.05"}]}]}]}]}
    """#

    private func scope(_ basis: String) throws -> XeroScope {
        try XeroSample.scope("profit", input: ["basis": .string(basis)], scopes: ["invoices.read", "reports.read"])
    }

    @Test func standardReportPreservesHierarchyBasisAndSubtotals() async throws {
        for basis in ["cash","accrual"] {
            let reader = XeroSample.api(try scope(basis)) { request in
                #expect(request.path == ["api.xro","2.0","Reports","ProfitAndLoss"])
                #expect(request.query == [.init(name: "fromDate", value: "2024-02-01"),
                                          .init(name: "toDate", value: "2024-02-29"),
                                          .init(name: "standardLayout", value: "true"),
                                          .init(name: "paymentsOnly", value: basis == "cash" ? "true" : "false")])
                return XeroSample.reply(Self.report)
            }
            let result = try await reader.execute()
            #expect(result["basis"] == .string(basis))
            #expect(result["titles"]?.list.last == .string("February 2024"))
            let rows = try #require(result["items"]?.arrayValue)
            #expect(rows.map { $0["depth"] } == [0, 0, 1, 1, 0, 1].map { CJ.int($0) })
            #expect(rows[3]["kind"] == .string("SummaryRow") && rows[3]["value"] == .string("432.10"))
            #expect(rows[5]["value"] == .string("-17.05"))
            #expect(try !JSONEncoder().encode(result).contains(Data("sensitive".utf8)))
        }
    }

    @Test func permissionFailureIsNotAnInvoiceFailure() async throws {
        let report = XeroSample.api(try scope("cash")) { _ in XeroSample.reply("sensitive", status: 403) }
        let denied = try await report.execute()
        #expect(denied["status"] == .string("forbidden"))
        #expect(denied["items"] == .array([]))
        let invoices = XeroSample.api(try XeroSample.scope(scopes: ["reports.read", "invoices.read"])) { _ in
            XeroSample.bills([XeroSample.bill(1)], size: 25)
        }
        let allowed = try await invoices.execute()
        #expect(allowed["status"] == .string("ok"))
        #expect(allowed["items"]?.list.count == 1)
    }

    @Test func rejectInvalidReportOrWrite() async throws {
        for bad in [Self.report.replacingOccurrences(of: "ProfitAndLoss", with: "BalanceSheet"),
                    Self.report.replacingOccurrences(of: "SummaryRow", with: "Total"),
                    Self.report.replacingOccurrences(of: "Cells", with: "Attributes"),
                    Self.report.replacingOccurrences(of: #""Reports""#, with: #""Status":"ERROR","Reports""#)] {
            let reader = XeroSample.api(try scope("cash")) { _ in XeroSample.reply(bad) }
            await #expect(throws: ComponentAdapterError.invalid) { try await reader.execute() }
        }
        let endpoint = try ServiceEndpoint(official: "https://api.xero.com")
        for command in [ServiceCommand.post(.object([:])), .patch(.object([:])), .query(.object([:]))] {
            #expect(throws: ComponentAdapterError.denied) {
                try command.prepare(on: endpoint, path: ["api.xro","2.0","Invoices"], action: "read",
                                    headers: [:], profile: "xero")
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try ServiceCommand.get.prepare(on: endpoint, path: ["connections"], action: "read",
                headers: ["xero-tenant-id": XeroSample.tenant], profile: "xero")
        }
    }
}
