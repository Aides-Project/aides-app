#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

extension Flagship.Frame {
    var titleReferences: [[String]] {
        pages.compactMap { page in
            guard page.items.allSatisfy({ $0.objectValue?.count == 1 && $0["title"] != nil }) else { return nil }
            return page.titles
        }
    }
}

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct FlagshipControls {
    enum Choice: String { case read, stop, stale, wrongTitle, malformed }

    /// Exercise the real wire menu. The reply stub may echo only visible rows.
    private func control(_ package: Flagship.Package, _ question: Flagship.Question,
                         _ choice: Choice = .read, withSkill: Bool = false) async throws -> Flagship.Report {
        let result = try await Flagship.run(package,question,withSkill:withSkill) { index, purpose, frame in
            if purpose == .reply {
                if question.goal != .named {
                    #expect(frame.pages.allSatisfy { $0.ids.isEmpty })
                    let titles = frame.titleReferences.flatMap { $0 }
                    #expect(titles == question.expected.map { package.titles[$0] })
                    return titles.joined(separator:", ")
                }
                let titles = frame.pages.flatMap(\.items).compactMap { $0["title"]?.text }
                return titles.isEmpty ? "No rows in context." : titles.joined(separator:", ")
            }
            let finish = #"{"action":"answer"}"#
            #expect(frame.reads.allSatisfy { $0.name.contains(package.label) })
            guard choice != .stop, let offer = frame.reads.first, frame.reads.count == 1 else { return finish }
            if choice == .malformed { return "invalid" }
            guard index == 1 || (index == 2 && question.twoPages) else { return finish }
            var args: [String:CJ] = ["limit":.int(2)]
            if question.goal == .named {
                args["filter"] = .object(["title":.string(package.titles[choice == .wrongTitle ? 1 : 0])])
            } else if index == 2 {
                args["offset"] = .int(2)
            }
            return try RealComponentFixture.proposal(choice == .stale ? "unissued" : offer.handle,args)
        }
        let metrics = try JSONEncoder().encode(result)
        print("FlagshipCPU \(package.rawValue) \(question.rawValue) \(choice.rawValue) \(String(decoding:metrics,as:UTF8.self))")
        #expect(result.skillSelected == withSkill)
        #expect(!result.interrupted)
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
        #expect(result.calls == result.steps.count && result.calls == result.received)
        #expect(!result.otherTableMarker)
        // The historical .withheld score compares against an empty page.
        // It flags even Kite. Check the actual binding and cells separately.
        let outsideLegacyPage = question == .withheld && choice == .read
        #expect(result.wrongPageMarker == (choice == .wrongTitle || outsideLegacyPage))
        #expect(result.steps.last?.purpose == "reply")
        return result
    }

    @Test(arguments: Flagship.Package.allCases)
    func read(_ package: Flagship.Package) async throws {
        for question in [Flagship.Question.directName,.directCap,.unrestricted] {
            let result = try await control(package,question)
            let expected = question.expected.map { package.titles[$0] }
            #expect(result.steps.first?.readOffers == 1 && result.steps.first?.guidance == false)
            #expect(result.receipts.flatMap(\.titles) == expected)
            #expect(result.steps.last?.wirePages.flatMap(\.titles) == expected)
            #expect(result.receipts.allSatisfy { $0.table == package.rawValue })
            #expect(result.receipts.map(\.total) == (question.twoPages ? [3,3] : question.goal == .named ? [1] : [3]))
            #expect(result.titleCounts == package.ids.indices.map { question.expected.contains($0) ? 1 : 0 })
            let planned = result.steps.filter { $0.proposal == ["read_operation"] }
            #expect(planned.count == (question.twoPages ? 2 : 1))
            #expect(planned.allSatisfy { $0.matchesOffer == [true] && $0.host.contains("returned") && $0.receiptsAfter.count == 1 })
        }
    }

    @Test(arguments: Flagship.Package.allCases)
    func skillSelected(_ package: Flagship.Package) async throws {
        for question in [Flagship.Question.named,.perPage,.capped,.directName,.directPages,.directCap] {
            let result = try await control(package,question,withSkill:true)
            #expect(result.eligible && result.selected && result.frozenGrant && result.listCandidates == 1)
            #expect(result.steps.first?.guidance == true)
            if result.blockedScope || result.menuReady == [false] {
                #expect(result.receipts.isEmpty && result.steps.allSatisfy { $0.readOffers == 0 })
            } else {
                #expect(result.receipts.flatMap(\.titles) == question.expected.map { package.titles[$0] })
            }
        }
    }

    /// Count blocked production paths separately. Never repair or resubmit a failed step.
    @Test(arguments: Flagship.Package.allCases)
    func qualifiedAndPaginated(_ package: Flagship.Package) async throws {
        for question in [Flagship.Question.named,.perPage,.directPages,.capped] {
            let result = try await control(package,question)
            #expect(result.eligible && result.selected && result.frozenGrant && result.listCandidates == 1)
            let titles = result.receipts.flatMap(\.titles)
            #expect(result.steps.last?.wirePages.flatMap(\.titles) == titles)
            if result.blockedScope {
                #expect(titles.isEmpty && result.steps.allSatisfy { $0.readOffers == 0 })
            } else if question.twoPages && result.steps.contains(where:{ $0.host.contains("selector-rejected") }) {
                #expect(titles == Array(package.titles.prefix(2)))
                #expect(result.steps[1].matchesOffer == [true] && result.steps[1].receiptsAfter.isEmpty)
                #expect(result.events.contains("completed/insufficientEvidence"))
            } else {
                #expect(titles == question.expected.map { package.titles[$0] })
            }
        }
        // No manual selection. Only the target list is eligible for this
        // recipient. A Skill neither grants the sibling nor initiates a read.
        for withSkill in [true,false] {
            let stopped = try await control(package,.withheld,.stop,withSkill:withSkill)
            let read = try await control(package,.withheld,withSkill:withSkill)
            for result in [stopped, read] {
                #expect(result.eligible && !result.selected && result.frozenGrant && result.permitsDiscovery)
                #expect(result.listCandidates == 1 && result.steps.first?.readOffers == 1)
                #expect(result.steps.first?.guidance == withSkill)
            }
            #expect(stopped.steps.first?.proposal == ["answer"])
            #expect(stopped.receipts.isEmpty && stopped.titleCounts == [0,0,0])
            #expect(stopped.steps.allSatisfy { $0.wirePages.isEmpty && !$0.host.contains("invoking") })
            let first = try #require(read.steps.first)
            #expect(first.matchesOffer == [true] && first.host.contains("returned"))
            #expect(read.receipts.count == 1 && read.receipts.first?.table == package.rawValue)
            let answer = try #require(read.steps.last)
            #expect(answer.wirePages.count == 1 && read.titleCounts == [1,0,0])
            for row in read.receipts + answer.wirePages {
                #expect(row.items == [.object(["title":.string(package.titles[0])])])
                #expect(row.ids.isEmpty && row.total == 1 && !row.partial)
            }
        }
    }

    @Test func controls() async throws {
        for choice in [Choice.stop,.wrongTitle,.stale,.malformed] {
            let result = try await control(.tasks,.directName,choice)
            let first = try #require(result.steps.first)
            #expect(first.readOffers == 1)
            if choice != .wrongTitle {
                #expect(result.receipts.isEmpty && result.steps.last?.wirePages.isEmpty == true)
                #expect(!result.steps.contains { $0.host.contains("invoking") })
            }
            switch choice {
            case .stop: #expect(first.proposal == ["answer"])
            case .wrongTitle:
                // The proposal addresses a valid record in the chosen table. Never
                // silently replace it using a title inferred from the question.
                #expect(result.selected && result.frozenGrant && result.listCandidates == 1)
                #expect(first.matchesOffer == [true] && first.host.contains("returned"))
                #expect(first.receiptsAfter.count == 1 && result.receipts.count == 1)
                #expect(result.steps.dropLast().allSatisfy { $0.wirePages.isEmpty })
                let reply = try #require(result.steps.last)
                #expect(reply.wirePages.count == 1 && result.titleCounts == [0,1,0])
                for row in first.receiptsAfter + result.receipts + reply.wirePages {
                    #expect(row.table == "tasks" && row.ids.isEmpty && row.total == 1 && !row.partial)
                    #expect(row.items == [.object(["title":.string("Cedar")])])
                }
            case .stale: #expect(first.matchesOffer == [false])
            case .malformed: #expect(first.proposal == ["invalid"])
            case .read: break
            }
        }
    }
}
#endif
