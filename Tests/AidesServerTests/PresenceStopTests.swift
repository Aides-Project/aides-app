#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct PresenceStopTests {
    @Test(arguments: Flagship.Package.allCases, [false,true])
    func collectionFollowsApprovalAcrossNouns(_ table: Flagship.Package, _ mismatch: Bool) async throws {
        let category = (table == .tasks) != mismatch ? "task" : "note"
        let question = mismatch ? "Can you find a \(category) titled Kite in \(table.label)?"
                                : "Is there a \(category) titled Kite in \(table.label)?"
        let row = Flagship.Single(id:"scope",question:question,skill:"none",tables:[table.rawValue])
        let expected = ListWirePage(table,"title",title:"Kite")
        try await ListWirePage.run(row,target:table,expected:[expected]) { step,frame in
            guard step == 1 else { return #"{"action":"answer"}"# }
            let action = try #require(frame.reads.first { $0.name.contains(table.label) })
            return try RealComponentFixture.proposal(action.handle,
                ["limit":.int(1),"filter":.object(["title":.string("Kite")])],column:"title")
        }
    }

    enum ScalarProbe: CaseIterable, Sendable {
        case oneThenDefault, defaultThenOne, both, absent, wrong, broad, unknownColumn, repeated
    }

    @Test(arguments: ScalarProbe.allCases)
    func projectionRequiresAValidPageAndSingleColumn(_ mode: ScalarProbe) async throws {
        let title = mode == .absent ? "Willow" : "Pine"
        let question = "只查任务中题为「\(title)」的记录的状态。不要查笔记，也不要启动子助手。"
        let row = Flagship.Single(id:"proof", question:question, skill:"none", tables:["tasks"])
        // Cedar has a different status. A valid alternative filter returns
        // that status and is never reinterpreted as a verified hit on Pine.
        let actual = mode == .wrong ? "Cedar" : title
        let rejected = [ScalarProbe.defaultThenOne,.both,.broad,.unknownColumn].contains(mode)
        let expected = rejected ? [] : [ListWirePage(.tasks,"status",title:actual)]
        let report = try await ListWirePage.run(row,target:.tasks,expected:expected) { step,frame in
            let retry = mode == .oneThenDefault || mode == .defaultThenOne || mode == .repeated
            guard step == 1 || (step == 2 && retry) else { return #"{"action":"answer"}"# }
            let op = try #require(frame.reads.first { $0.name.contains("Tasks") })
            let limits = mode == .both ? [true,false] :
                [mode == .repeated || (step == 1) != (mode == .defaultThenOne)]
            let actions = limits.map { includeLimit -> [String:Any] in
                var input: [String:Any] = ["filter":["title":actual]]
                if includeLimit { input["limit"] = mode == .broad ? 101 : 1 }
                return ["op":"read_operation","handle":op.handle,"input":input,
                        "column":mode == .unknownColumn ? "id" : "status"]
            }
            return String(decoding:try JSONSerialization.data(withJSONObject:["requests":actions]),as:UTF8.self)
        }
        let activity = report.steps.flatMap(\.host)
        #expect(activity.filter { $0 == "invoking" }.count == expected.count)
        if rejected { #expect(activity.contains("selector-rejected")) }
        if mode == .repeated { #expect(report.steps.filter { $0.proposal == ["read_operation"] }.count == 2) }
    }

    enum Pattern: CaseIterable, Sendable {
        case both, together, separate, dropped, changed, revised, incomplete
    }

    @Test(arguments: Pattern.allCases)
    func answerOnlyFromTheVerifiedPredicate(_ pattern: Pattern) async throws {
        let replacement = [.changed,.dropped,.revised].contains(pattern)
        let title = replacement ? "Orchid" : "Lake"
        let query = replacement
            ? "查任务和笔记两个清单。想查的是 Orchid，不是 Kite。分别说有没有，不用告诉我内容。"
            : "Check Notes and Tasks separately for an entry titled Lake. Tell me which lists have it."
        let row = Flagship.Single(id:"predicate",question:query,skill:"none",tables:["tasks","notes"])
        let actual = pattern == .changed ? "Kite" : title
        let selected: [Flagship.Package] = pattern == .incomplete ? [.notes] : [.notes,.tasks]
        let expected = pattern == .dropped ? [] : selected.map { ListWirePage($0,"title",title:actual) }
        let report = try await ListWirePage.run(row,target:.tasks,expected:expected) { step,frame in
            guard step == 1 || (step == 2 && pattern == .separate) else { return #"{"action":"answer"}"# }
            var reads = [[String:Any]]()
            for table in selected {
                if pattern == .separate && ((step == 1) != (table == .notes)) { continue }
                let op = try #require(frame.reads.first { $0.name.contains(table.label) })
                var input: [String:Any] = ["filter":["title":actual],"limit":1]
                if pattern == .dropped && table == .tasks { input["limit"] = nil }
                let read: [String:Any] = ["op":"read_operation","handle":op.handle,"input":input,"column":"title"]
                reads.append(read)
                if pattern == .together && table == .notes { reads.append(read) }
            }
            return String(decoding:try JSONSerialization.data(withJSONObject:["requests":reads]),as:UTF8.self)
        }
        #expect(report.steps.flatMap(\.host).filter { $0 == "invoking" }.count == expected.count)
        if pattern == .incomplete { #expect(report.receipts.map(\.table) == ["notes"]) }
        if pattern == .dropped { #expect(report.steps.first?.host.contains("selector-rejected") == true) }
        if pattern == .together { #expect(report.steps.first?.matchesOffer == [true,true,true]) }
        if pattern == .changed { #expect(Set(report.receipts.map(\.table)) == ["notes","tasks"]) }
    }
}
#endif
