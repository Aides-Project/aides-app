import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct BackgroundReadDisclosureTests {
    @Test func disclosesOnlyMappedParametersInRequestOrder() {
        let execution = ComponentJSON.object([
            "bind":.array([.string("place")]),"fixed":.object(["unit":.string("metric")]),
            "query":.array([.string("place"),.string("unit"),.string("days"),.string("missing")])
        ])
        let fields = BackgroundReadDisclosure.fields(execution,
            configuration:.object(["place":.string("city"),"other":.string("private")]),
            input:.object(["place":.string("wrong"),"unit":.string("wrong"),"days":.number(3)]))
        #expect(fields == ["place = city","unit = metric","days = 3"])
    }
}

extension BackgroundReadDisclosureTests {
    @Test func disclosesOnlyTheSelectedResourceAndAccount() {
        let binding = ComponentJSON.object(["name":.string("Inbox"),
            "resources":.array([.string("one"),.string("two")]),
            "configuration":.object(["private":.string("hidden")])])
        let account = ComponentJSON.object(["id":.string("abcdefgh-123"),"name":.string("Example"),
            "origin":.string("https://example.org"),"secret":.string("hidden")])
        let fields = BackgroundReadDisclosure.scope(binding,account:account,input:.object(["resource":.string("two")]))
        #expect(fields.dropFirst() == ["Inbox","Example","https://example.org","two"])
    }

    @Test func reportsLastSuccessStalenessProgressAndRateLimit() {
        let rule = ComponentJSON.object(["network":.bool(true), "lastRefresh":.number(1_600_000_000),
            "stale":.bool(true), "issue":.string("throttled"), "retryAfter":.number(2_000_000_000),
            "pages":.number(2), "result":.string("private")])
        let english = BackgroundReadDisclosure.status(rule,at:.init(timeIntervalSince1970:1_900_000_000),language:.english)
        #expect(english.count == 5)
        let warnings = BackgroundReadDisclosure.warnings(rule, at: .init(timeIntervalSince1970: 1_900_000_000), language: .english)
        #expect(warnings.contains("Rate limited") && warnings.contains("Snapshot may be outdated"))
        #expect(!warnings.contains("Pages saved: 2"))
        #expect(BackgroundReadDisclosure.progress(rule, language: .english).count == 2)
        #expect(english.first?.hasPrefix("Last successful sync") == true)
        #expect(english.last?.hasPrefix("Retry after") == true)
        #expect(english.contains("Pages saved: 2") && english.contains("Snapshot may be outdated"))
        let chinese = BackgroundReadDisclosure.status(rule,at:.init(timeIntervalSince1970:2_000_000_001),language:.simplifiedChinese)
        #expect(chinese.count == 4)
        #expect(chinese.first?.hasPrefix("上次同步成功") == true)
        #expect(chinese.contains("请求已被限流") && chinese.contains("快照可能已过期"))
    }
}
