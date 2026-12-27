import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

struct ChatCardPresentationTests {
    private let fields = ["from","through","timeZone","count","income","expenses","net",
                          "days.through","days.net","items.category","items.amount"]
    private func card(_ rows: [[String:ComponentJSON]], partial: Bool = false, status: String? = nil) -> ComponentChatCard {
        .init(id:UUID(), task:UUID(), installation:UUID(), binding:UUID(), page:UUID(),
              component:"Demo", operation:"weekly", source:"Test", layout:"chart", fields:fields,
              rows:rows, partial:partial, createdAt:.now, expires:nil, action:nil, serviceStatus:status)
    }

    @Test func onlyArraysSupplyBarsAndEachUsesItsOwnLabels() {
        let decimal: ComponentJSON = .object(["format":.string("decimal"),"scale":.number(2),"signed":.bool(true)])
        let metadata: ComponentJSON = .object([
            "arrays":.object(["days.through":.string("days"),"days.net":.string("days"),
                               "items.category":.string("items"),"items.amount":.string("items")]),
            "columns":.object(["income":decimal,"expenses":decimal,"net":decimal,"days.net":decimal,"items.amount":decimal])
        ])
        let summary: [String:ComponentJSON] = [
            "from":.string("2026-05-01"),"through":.string("2026-05-07"),"timeZone":.string("UTC"),
            "count":.number(2),"income":.string("11.10"),"expenses":.string("-5.20"),"net":.string("5.90")
        ]
        let days = (1...7).map { day in
            ["days.through":ComponentJSON.string("2026-05-0" + String(day)), "days.net":.string(day == 1 ? "5.90" : "0.00")]
        }
        let categories: [[String:ComponentJSON]] = [
            ["items.category":.string("food"),"items.amount":.string("-5.20")],
            ["items.category":.string("income"),"items.amount":.string("11.10")]
        ]
        let weekly = card([summary] + days + categories)
        let columns = fields.map { PageColumn(path:$0,labels:metadata) }
        let order = Array(weekly.rows.indices)
        let series = ChatCardSeries.resolve(card:weekly,metadata:metadata,columns:columns,order:order)
        #expect(series.map(\.id) == ["days.net","items.amount"])
        #expect(series.map(\.label.key) == ["days.through","items.category"])
        #expect(series.map(\.indices) == [Array(1...7),[8,9]])
        #expect(ChatCardSeries.resolve(card:card([summary]),metadata:metadata,columns:columns,order:[0]).isEmpty)
        #expect(ChatCardSeries.resolve(card:weekly,metadata:.null,columns:columns,order:order).isEmpty)
        let missing = card([["days.through":.string("2026-05-01"), "items.amount":.string("5.00")]])
        #expect(ChatCardSeries.resolve(card:missing,metadata:metadata,columns:columns,order:[0]).isEmpty)
    }

    @Test func sourceKeepsItsBindingAndUsesOnlyMatchingStaticLabels() {
        let result = card([])
        let copy: ComponentJSON = .object(["component.name":.string("Ledger"), "op.weekly":.string("Week"),
                                           "op.save":.string("Save")])
        let labels: ComponentJSON = .object(["component":.string("@l10n:component.name"),
                                             "operation":.string("@l10n:op.weekly"),
                                             "locales":.object(["en":copy])])
        #expect(result.sourceLabels(metadata:labels) == ["Ledger", "Test", "Week"])
        #expect(result.sourceLabels(metadata:.null) == ["Demo", "Test"])
        let other = labels.updating("operation",.string("@l10n:op.save"))
        #expect(result.sourceLabels(metadata:other) == ["Ledger", "Test"])
        let duplicate = labels.updating("locales",.object(["en":copy.updating("op.weekly",.string("Test"))]))
        #expect(result.sourceLabels(metadata:duplicate) == ["Ledger", "Test"])
        #expect(result.source == "Test")
    }

    @Test func serviceFailuresNeverMasqueradeAsEmptySearchOrLeakProviderText() {
        #expect(card([]).showsEmptyState)
        #expect(!card([],partial:true).showsEmptyState)
        #expect(card([],partial:true).resultNotice == .partial)
        for (status, notice) in [
            ("restricted",ExternalServiceState.insufficientPermissions),("rateLimited",.rateLimited),
            ("offline",.offline),("timedOut",.timedOut),("paused",.paused),("signInRequired",.signInRequired),
            ("noResources",.noResources),("unsupported",.unavailable),("arbitrary response",.unavailable)
        ] {
            let empty = card([],status:status)
            #expect(empty.resultNotice == notice)
            #expect(!empty.showsEmptyState)
            let partial = card([["count":.number(2)]],partial:true,status:status)
            #expect(partial.resultNotice == notice)
            #expect(!partial.showsEmptyState)
        }
    }
}

extension ChatCardPresentationTests {
    @Test func recordLinksRequireHostSelectionAndNeverComeFromDisplayedFields() {
        let weekly = card([["count":.number(2)],["days.through":.string("2026-05-07")]])
        let links: ComponentJSON = .object(["recordLinks":.array([.number(1),.number(2)])])
        for row in weekly.rows.indices {
            #expect(!weekly.hasRecordLink(row, metadata:.null))
        }
        #expect(!weekly.hasRecordLink(0, metadata:links))
        #expect(weekly.hasRecordLink(1, metadata:links))
        #expect(!weekly.hasRecordLink(2, metadata:links))
        #expect(!card([]).hasRecordLink(0,metadata:links))
        let single = card([["count":.number(1)]])
        #expect(single.hasRecordLink(0,metadata:.object(["recordLinks":.array([.number(0)])])))
        let leased = ComponentChatCard(id:UUID(),task:UUID(),installation:UUID(),binding:UUID(),page:UUID(),
            component:"Workbook",operation:"inspect",source:"Test",layout:"table",fields:weekly.fields,
            rows:weekly.rows,partial:false,createdAt:.now,expires:.distantFuture,action:nil)
        #expect(!leased.hasRecordLink(1,metadata:links))
    }
}

extension ChatCardPresentationTests {
    @Test func repeatedComponentPrefixLeavesVerbatimMailboxNameAndFractionalDateIsTyped() {
        func source(_ name: String, _ labels: ComponentJSON = .null) -> [String] {
            let message = ComponentChatCard(id:UUID(),task:UUID(),installation:UUID(),binding:UUID(),page:nil,
                component:"Email",operation:"find",source:name,layout:"list",fields:["items.date"],
                rows:[],partial:true,createdAt:.now,expires:.distantFuture,action:nil)
            return message.sourceLabels(metadata:labels)
        }
        #expect(source("Email · Hidden mailbox alias") == ["Email · Hidden mailbox alias"])
        let localized = ComponentJSON.object(["component":.string("@l10n:component.name"),
            "locales":.object(["en":.object(["component.name":.string("Mail")])])])
        #expect(source("Email · Alias",localized) == ["Email · Alias"])
        #expect(source("Mail · Alias",localized) == ["Mail · Alias"])
        #expect(source("Email Plus",localized) == ["Mail", "Email Plus"])
        #expect(source("Email") == ["Email"])
        #expect(source("Email Plus") == ["Email", "Email Plus"])
        #expect(source("@l10n:field.name") == ["Email", "@l10n:field.name"])
        let spec: ComponentJSON = .object(["format":.string("dateTime"),"timeZone":.string("local")])
        let metadata: ComponentJSON = .object(["columns":.object(["items.date":spec])])
        let received = PageColumn(path:"items.date",labels:metadata)
        let raw = "2026-01-01T01:00:00.125Z"
        for locale in [Locale(identifier:"en"),Locale(identifier:"zh-Hans")] {
            let full = received.display(.string(raw),locale:locale)
            #expect(full != raw)
            #expect(full == received.display(.string("2026-01-01T01:00:00Z"),locale:locale))
        }
        #expect(received.display(.string("Jan?")) == "Jan?")
        #expect(PageColumn(path:"items.date",labels:.null).display(.string(raw)) == raw)
    }
}

extension ChatCardPresentationTests {
    @Test func optionalFieldsOnAllDayRowsKeepTheirLabelAndDisplayAnEmptyValue() {
        let time = PageColumn(path:"items.time",labels:.null)
        #expect(time.display(.string("")) == "—")
        #expect(time.display(.string("00:00")) == "00:00")
        #expect(time.display(.string("  ")) == "  ")
    }
}
