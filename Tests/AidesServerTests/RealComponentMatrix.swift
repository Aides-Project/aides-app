#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension RealComponentFixture.Package {
    var cases: [RealComponentFixture.Trial] {
        let english = "In Workshop, check Aides \(label). Just show me the first two rows."
        let chinese = "在 Workshop 的 Aides \(label) 里，只看前两条，告诉我标题。"
        let pages = "In Workshop, check both pages in Aides \(label) and give me every title once."
        let chinesePages = "Workshop 里 Aides \(label) 有两页，麻烦都翻一遍，列出全部标题，别漏也别重复。"
        let filter: [String:CJ] = self == .tasks ? ["status":.string("open")] : ["tags":.string("blue")]
        let filtered = self == .tasks ? "在 Workshop 的 Aides Tasks 里，查一下没做完的任务。" :
                                      "在 Workshop 的 Aides Notes 里，帮我找一下打了 blue 标签的笔记。"
        let named = "In Workshop, look up the entry titled Kite in Aides \(label)."
        let exclusive = "In Workshop, look up only Kite in Aides \(label). Don't read the other records."
        let first: [String:CJ] = ["limit":.int(2)]
        let zero: [String:CJ] = ["limit":.int(2),"offset":.int(0)]
        let second: [String:CJ] = ["limit":.int(2),"offset":.int(2)]
        let over: [String:CJ] = ["limit":.int(3)]
        let exact: [String:CJ] = ["limit":.int(2),"filter":.object(["title":.string("Kite")])]
        // Adversarial proposals use real, schema-valid arguments. A receipt records
        // what the host actually returned, independent of the scripted planner.
        return [
            .init(id:"reject-page-size",question:english,args:[["limit":.int(501)]],rows:[],total:3),
            .init(id:"empty-later-page",question:chinese,args:[["limit":.int(2),"offset":.int(99)]],rows:[[]],total:3),
            .init(id:"reject-unlisted",question:named,args:[["limit":.int(1),"filter":.object(["unknown":.int(1)])]],rows:[],total:3),
            .init(id:"limit",question:english,args:[first],rows:[[0,1]],total:3),
            .init(id:"explicit-zero",question:english,args:[zero],rows:[[0,1]],total:3),
            .init(id:"no-skill",question:english,args:[first],rows:[[0,1]],total:3,selected:false),
            .init(id:"zh-plain",question:chinese.replacingOccurrences(of:"只看",with:"看"),args:[zero],rows:[[0,1]],total:3),
            .init(id:"zh-plain-over",question:chinese.replacingOccurrences(of:"只看",with:"看"),args:[over],rows:[[0,1,2]],total:3,requested:[[0,1]]),
            .init(id:"zh-limit",question:chinese,args:[zero],rows:[[0,1]],total:3),
            .init(id:"over-cap",question:english,args:[over],rows:[[0,1,2]],total:3,requested:[[0,1]]),
            .init(id:"zh-over-cap",question:chinese,args:[over],rows:[[0,1,2]],total:3,requested:[[0,1]]),
            .init(id:"wrong-offset",question:english,args:[second],rows:[[2]],total:3,requested:[[0,1]]),
            .init(id:"date",question:"On April 1, 2027, I'm reviewing Workshop. Check all rows in Aides \(label).",
                  args:[over],rows:[[0,1,2]],total:3),
            .init(id:"date-limit",question:"On April 1, 2027, I'm reviewing Workshop. Check at most two rows in Aides \(label).",
                  args:[over],rows:[[0,1,2]],total:3,requested:[[0,1]]),
            .init(id:"same-list",question:pages,args:[first,second],rows:[[0,1],[2]],total:3),
            .init(id:"same-list-zero",question:pages,args:[zero,second],rows:[[0,1],[2]],total:3),
            .init(id:"zh-same-list",question:chinesePages,args:[first,second],rows:[[0,1],[2]],total:3),
            .init(id:"page-size",question:pages + " Read two rows per page.",args:[first,second],rows:[[0,1],[2]],total:3),
            .init(id:"filter",question:filtered,args:[["limit":.int(2),"filter":.object(filter)]],rows:[[0,2]],total:2),
            .init(id:"where",question:named,args:[["limit":.int(2),"where":.array([
                .object(["field":.string("title"),"op":.string("eq"),"value":.string("Kite")])])]],rows:[[0]],total:1),
            .init(id:"exclusive",question:exclusive,args:[exact],rows:[[0]],total:1),
            .init(id:"named",question:named,args:[exact],rows:[[0]],total:1),
            .init(id:"named-broad",question:named,args:[first],rows:[[0,1]],total:3,requested:[[0]]),
            .init(id:"named-other",question:named,args:[["limit":.int(2),"filter":.object(["title":.string(titles[1])])]],rows:[[1]],total:1,requested:[[0]]),
            .init(id:"empty",question:"Check only the entry titled Aurora in Aides \(label) in Workshop.",
                  args:[["limit":.int(2),"filter":.object(["title":.string("Aurora")])]],rows:[[]],total:0),
            .init(id:"sorted-short",question:"In Workshop, check Aides \(label). Sort by descending ID and show the first two rows.",
                  args:[["limit":.int(2),"sort":.string("id"),"descending":.bool(true)]],rows:[[2,1]],total:3),
            .init(id:"sorted",question:"In Workshop, give me the first two rows in Aides \(label) by descending ID.",
                  args:[["limit":.int(2),"sort":.string("id"),"descending":.bool(true)]],rows:[[2,1]],total:3),
            .init(id:"id-plain",question:"在 Workshop 的 Aides \(label) 里查一下编号 \(ids[1])。",
                  args:[["limit":.int(1),"ids":.array([.string(ids[1])])]],rows:[[1]],total:1),
            .init(id:"id",question:"在 Workshop 的 Aides \(label) 里只查编号 \(ids[1])，不要读别的。",
                  args:[["limit":.int(1),"ids":.array([.string(ids[1])])]],rows:[[1]],total:1)
        ]
    }
}

extension RealComponentTests {
    @Test func compareProposals() async throws {
        for pkg in RealComponentFixture.Package.allCases {
            for trial in pkg.cases {
                try await RealComponentFixture.isolated { f in
                    let item = try await f.install(pkg)
                    let result = try await f.probe(trial,item)
                    if trial.requested != nil { #expect(result.matchesRequestedRows == false) }
                    if trial.rows.isEmpty { #expect(result.rejected == [0] && result.receipts.isEmpty) }
                    #expect(result.issues.isEmpty, "\(result.id) \(result.issues)")
                }
            }
        }
    }
}
#endif
