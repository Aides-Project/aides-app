import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AnalyticsNativeTests {
    typealias J = ComponentJSON
    let site = "https://example.org/Case/"
    let property = "1/2"

    func fields(_ source: AnalyticsNativeSource) -> J {
        source.defaults.updating("resource",.string(source == .ga4 ? property : site))
            .updating("endDate",.string("2026-03-11"))
    }

    func receipt(_ source: AnalyticsNativeSource) -> J {
        var row = J.object(["source":.string(source.rawValue),"fetched":.string("2026-03-17T01:21:33Z"),
            "status":.string("ok"),"partial":.bool(false),"previousStart":.string("2026-02-26"),
            "previousEnd":.string("2026-03-04"),"currentStart":.string("2026-03-05"),"currentEnd":.string("2026-03-11"),
            "previous":.number(0),"current":.number(5),"delta":.number(5),"items":.array([]),
            "timeZone":.string("America/Los_Angeles"),"resource":fields(source)["resource"]!])
        if source == .ga4 {
            row = row.updating("unit",.string("sessions")).updating("traffic",.string("organic")).updating("page",.number(1))
            for key in ["thresholded","sampled","otherRow"] { row = row.updating(key,.bool(false)) }
            return row
        }
        return row.updating("unit",.string("clicks")).updating("site",.string(site)).updating("dataState",.string("final"))
            .updating("previousImpressions",.number(10)).updating("currentImpressions",.number(50))
            .updating("previousCTR",.number(0)).updating("currentCTR",.number(0.1))
    }

    @Test func listingNeverImpliesRead() throws {
        for source in [AnalyticsNativeSource.ga4,.searchconsole] {
            let list = try #require(AnalyticsNativeRead(source.directory,source:source,fields:fields(source),
                                                      allowed:[source.directory],resources:[]))
            #expect(list.input == .object(["page":.number(1)]))
            #expect(AnalyticsNativeRead("report",source:source,fields:fields(source),allowed:[source.directory],
                                      resources:[property,site]) == nil)
            #expect(AnalyticsNativeRead("report",source:source,fields:fields(source),allowed:["report"],resources:[]) == nil)
            #expect(AnalyticsNativeRead("report",source:source,fields:source.defaults,allowed:["report"],
                                      resources:[property,site]) == nil)
        }
    }

    @Test func exactKeywordAndSiteStayInDetails() throws {
        let base = fields(.searchconsole)
        func read(_ operation: String, fields: J, page: Int = 1) -> AnalyticsNativeRead? {
            AnalyticsNativeRead(operation,source:.searchconsole,fields:fields,
                                allowed:["report","details"],resources:[site],page:page)
        }
        let filtered = base.updating("keyword",.string("Aides"))
        #expect(read("report",fields:filtered) == nil)
        #expect(read("report",fields:base,page:2) == nil)
        #expect(read("details",fields:filtered,page:101) == nil)
        for key in [" Aides","a\nb",String(repeating:"界",count:86)] {
            #expect(read("details",fields:base.updating("keyword",.string(key))) == nil)
        }
        for wrong in [String(site.dropLast()),site.lowercased(),"sc-domain:example.org"] {
            #expect(read("details",fields:filtered.updating("resource",.string(wrong))) == nil)
        }
        let query = try #require(read("details",fields:filtered,page:2))
        #expect(query.input["keyword"] == .string("Aides") && query.input["days"] == .number(7))
        let item = J.object(["keyword":.string("Aides"),"date":.string("2026-03-08")])
        let valid = receipt(.searchconsole).updating("items",.array([item])).updating("page",.number(2))
            .updating("next",.number(3)).updating("keyword",.string("Aides")).updating("topRowsOnly",.bool(true))
        #expect(AnalyticsNativeReceipt(valid,request:query)?.next == 3)
        for key in ["keyword","page","topRowsOnly","site","resource","currentEnd","dataState"] {
            #expect(AnalyticsNativeReceipt(valid.updating(key,nil),request:query) == nil)
        }
        #expect(AnalyticsNativeReceipt(valid.updating("next",.number(4)),request:query) == nil)
        #expect(AnalyticsNativeReceipt(valid.updating("items",.array([item.updating("keyword",.string("aides"))])),request:query) == nil)
    }

    @Test func durationFiltersAndMissingPeriods() throws {
        for source in [AnalyticsNativeSource.ga4,.searchconsole] {
            let query = try #require(AnalyticsNativeRead("report",source:source,fields:fields(source),
                                                        allowed:["report"],resources:[property,site]))
            let result = receipt(source)
            #expect(AnalyticsNativeReceipt(result,request:query)?.value["previous"] == .number(0))
            #expect(AnalyticsNativeReceipt(result.updating("changePercent",.number(1)),request:query) == nil)
            let complete = result.updating("previous",.number(4)).updating("delta",.number(1)).updating("changePercent",.number(25))
            #expect(AnalyticsNativeReceipt(complete,request:query) != nil)
            #expect(AnalyticsNativeReceipt(complete.updating("changePercent",.number(0.25)),request:query) == nil)
            let gap = result.updating("previous",nil).updating("delta",nil)
            #expect(AnalyticsNativeReceipt(gap,request:query) == nil)
            let partial = gap.updating("status",.string("partial")).updating("partial",.bool(true))
            #expect(AnalyticsNativeReceipt(partial,request:query)?.hasPeriods == true)
            for key in ["source","resource","timeZone","unit","previousStart","currentStart","currentEnd","previousEnd"] {
                #expect(AnalyticsNativeReceipt(result.updating(key,nil),request:query) == nil)
            }
            let limited = J.object(["status":.string("rateLimited"),"fetched":result["fetched"]!,"source":result["source"]!,
                                    "retryAfter":.number(30),"items":.array([])])
            #expect(AnalyticsNativeReceipt(limited,request:query)?.hasPeriods == false)
            #expect(AnalyticsNativeReceipt(limited.updating("current",.number(2)),request:query) == nil)
        }
        let query = try #require(AnalyticsNativeRead("report",source:.ga4,
            fields:fields(.ga4).updating("traffic",.string("all")),allowed:["report"],resources:[property]))
        #expect(AnalyticsNativeReceipt(receipt(.ga4),request:query) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_VIEW"] != nil))
    func packagedViews() throws {
        let env = ProcessInfo.processInfo.environment
        func load(_ name: String) throws -> J {
            try JSONDecoder().decode(J.self,from:Data(contentsOf:URL(fileURLWithPath:name)))
        }
        let root = try #require(env["AIDES_TEST_ANALYTICS_VIEW"])
        let dir = env["AIDES_TEST_ANALYTICS_COPY"] ?? root + "/locales"
        let tables = try ["en":load(dir+"/en.json"),"zh-Hans":load(dir+"/zh-Hans.json")]
        for source in [AnalyticsNativeSource.ga4,.searchconsole] {
            let content = try load(root+"/views/"+source.rawValue+".json")
            for lang in ["en","zh-Hans"] {
                let page = try ComponentPage(content,tables:tables,preferences:[lang])
                #expect(source.accepts(page))
                #expect(!page.title.isEmpty)
                #expect(!(source == .ga4 ? AnalyticsNativeSource.searchconsole : .ga4).accepts(page))
            }
        }
    }
}
