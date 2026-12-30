#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ComponentInputTrialTests {
    typealias Fixture = RealComponentFixture
    typealias Trial = ComponentInputTrial
    private var mirror: URL {
        get throws {
            URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_REAL_COMPONENTS"]))
        }
    }

    @Test func unchangedMenuAndRecords() async throws {
        for pkg in Fixture.Package.allCases {
            let prior = try await Fixture.isolated { f in
                let item = try await f.install(pkg)
                let library = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:f.service.store)
                let model = try #require((await f.service.store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
                return try await f.worker(item,goal:.named,model:model,library:library.library,proposal:.exact)
            }
            let step = Trial.Step(table:try #require(Trial.Table(rawValue:pkg.rawValue)),input:Fixture.Proposal.exact.input(pkg))
            let selected = try #require(Trial.Skill(rawValue:pkg.skill))
            var trial = Trial(id:"external",question:prior.question,skill:selected,
                              missing:nil,correction:nil,correctionAt:nil,proposals:[step])
            trial.tables = [step.table]
            let report = try await trial.cpu(mirror:mirror)
            #expect(report.selectedTables == [pkg.rawValue])
            #expect(report.admitted && report.sameAnswerOnBothDevices)
            // The other package is also installed in the dual-table trial.
            // The selected menu entry stays identical to its single-table run.
            let chosen = "read_operation/" + pkg.label + " · "
            let other = "read_operation/" + (pkg == .tasks ? Fixture.Package.notes : .tasks).label + " · "
            #expect(report.requests.map { $0.menu.filter { $0.hasPrefix(chosen) } } == prior.requests.map(\.menu))
            for request in report.requests where request.purpose == "lookup" {
                let sibling = request.menu.filter { $0.hasPrefix(other) }
                #expect(sibling.count == 1 && sibling.first?.contains("(selected)") == false)
                #expect(request.menu.filter { $0.hasPrefix("load_skill/") }.count == 1)
                #expect(request.menu.count == 3)
            }
            #expect(report.requests.map(\.pages) == prior.requests.map(\.pages))
            #expect(report.requests.map(\.receiptCount) == prior.requests.map(\.receiptCount))
            #expect(report.requests.map { $0.loadedSkills == [pkg.skill] } == prior.requests.map(\.skill))
            #expect(report.receipts.map(\.page) == prior.receipts)
            #expect(report.receipts.map(\.table) == [pkg.rawValue])
            #expect(report.receipts.flatMap { $0.page.titles } == [pkg.titles[0]])
            #expect(report.events == prior.events && report.attempts == prior.attempts)
            #expect(pkg.titles.map { report.titleOccurrences[$0] ?? -1 } == prior.titleOccurrences)
            #expect(report.titleOccurrences["Kite"] == 1)
            #expect(report.skippedProposals.isEmpty && report.unusedProposals == 0)
        }
    }

    @Test(arguments:[true,false])
    func activeSubsetAndExplicitColumn(_ pickedTasks: Bool) async throws {
        let request = Trial.Step(table:.tasks,input:["limit":.int(1),
            "filter":.object(["title":.string("Kite")])],column:"priority")
        let trial = Trial(id:"selected",question:"Check both tables.",skill:nil,missing:nil,
                          correction:nil,correctionAt:nil,proposals:[request],tables:pickedTasks ? [.tasks] : [.notes])
        let report = try await trial.cpu(mirror:mirror)
        #expect(report.selectedTables == (pickedTasks ? ["tasks"] : ["notes"]))
        #expect(report.skippedProposals.isEmpty && report.unusedProposals == 0)
        let menu = try #require(report.requests.first { $0.purpose == "lookup" }?.menu)
        let tasks = try #require(menu.first { $0.hasPrefix("read_operation/Tasks · ") })
        #expect(tasks.contains("(selected)") == pickedTasks)
        try #require(report.receipts.count == 1)
        let receipt = report.receipts[0]
        #expect(receipt.table == "tasks" && receipt.page.items == [.object(["priority":.string("high")])])
        #expect(report.requests.last?.pages == [receipt.page])
        #expect(report.sameAnswerOnBothDevices)
        let encoded = String(decoding:try JSONEncoder().encode(report),as:UTF8.self)
        #expect(!encoded.contains(#""priority":"high""#) && !encoded.contains(trial.question))
    }

    @Test func ordinaryMessageAndUnavailableSource() async throws {
        var greeting = Trial(id:"hello",question:"你好，可以聊一会儿吗？",skill:nil,missing:nil,
                             correction:nil,correctionAt:nil,proposals:[])
        greeting.tables = []
        let chat = try await greeting.cpu(mirror:mirror)
        #expect(chat.selectedTables.isEmpty && chat.requests.map(\.purpose) == ["lookup","reply"])
        #expect(chat.requests.first?.choices == ["answer"])
        #expect(chat.requests.first?.menu.filter { $0.hasPrefix("read_operation/") }.count == 2)
        #expect(chat.admitted && chat.sameAnswerOnBothDevices && chat.receipts.isEmpty)
        #expect(chat.requests.contains { $0.purpose == "reply" && $0.originalQuestion })
        #expect(chat.requests.allSatisfy { $0.loadedSkills.isEmpty && $0.pages.isEmpty })
        let lookup = Trial.Step(table:.tasks,input:Fixture.Proposal.exact.input(.tasks))
        let direct = Trial(id:"direct",question:Fixture.Goal.named.text(.tasks),skill:nil,
                           missing:nil,correction:nil,correctionAt:nil,proposals:[lookup])
        let target = try await direct.cpu(mirror:mirror)
        #expect(target.admitted && target.sameAnswerOnBothDevices)
        #expect(target.receipts.flatMap { $0.page.titles } == ["Kite"])
        #expect(target.requests.allSatisfy { $0.loadedSkills.isEmpty })
        for pkg in Fixture.Package.allCases {
            let table = try #require(Trial.Table(rawValue:pkg.rawValue))
            var trial = Trial(id:"missing",question:Fixture.Goal.missingSource.text(pkg),skill:Trial.Skill(rawValue:pkg.skill),
                              missing:table,correction:nil,correctionAt:nil,
                              proposals:[.init(table:table,input:Fixture.Proposal.exact.input(pkg))])
            trial.tables = [table]
            let denied = try await trial.cpu(mirror:mirror)
            #expect(denied.admitted && denied.receipts.isEmpty && denied.observedCardRows.isEmpty)
            let missing = "read_operation/" + pkg.label + " · "
            let other = "read_operation/" + (pkg == .tasks ? Fixture.Package.notes : .tasks).label + " · "
            #expect(denied.requests.allSatisfy { $0.pages.isEmpty && !$0.menu.contains { $0.hasPrefix(missing) } })
            #expect(denied.requests.contains { $0.menu.contains { $0.hasPrefix(other) } })
            #expect(denied.skippedProposals == [1] && denied.selectedTables.isEmpty)
            #expect(denied.titleOccurrences.values.allSatisfy { $0 == 0 })
        }
    }

    // Inject a local receiver, never a model. An unmodified stop must reach the
    // real runtime even when a valid list handle and exact title are available.
    @Test func receiverCanDeclineWithoutAForcedRead() async throws {
        let row = Trial(id:"opaque_c7",question:Fixture.Goal.named.text(.tasks),skill:.tasks,missing:nil,
                        correction:nil,correctionAt:nil,proposals:nil)
        let result = try await Fixture.isolated { f in
            let library = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:f.service.store)
            let model = try #require((await f.service.store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
            return try await row.run(f,model:model,library:library.library) { request,_,_ in
                let context = request.context
                let leaked = context.currentMessage.text.contains(row.id) || context.blocks.contains { $0.text.contains(row.id) }
                #expect(!leaked)
                let lookup = request.maxOutputTokens == ContextPurpose.lookup.outputLimit
                return ModelOutput(text:lookup ? #"{"action":"answer"}"# : "Synthetic receiver output.",inputTokens:12,outputTokens:1)
            }
        }
        #expect(result.requests.contains { !$0.menu.isEmpty && $0.choices == ["answer"] })
        #expect(result.requests.allSatisfy { $0.scriptedStep == nil && $0.pages.isEmpty })
        #expect(result.receipts.isEmpty && result.observedCardRows.isEmpty && result.sameAnswerOnBothDevices)
        let bytes = try JSONEncoder().encode(result)
        #expect(!String(decoding:bytes,as:UTF8.self).contains("Synthetic receiver output."))
    }

    @Test func correctionUsesPairedServiceAndDoesNotReplayRead() async throws {
        let step = Trial.Step(table:.notes,input:Fixture.Proposal.exact.input(.notes))
        let row = Trial(id:"stop",question:Fixture.Goal.named.text(.notes),skill:.noteguide,missing:nil,
                        correction:"No tools. Don't use the previous results.",correctionAt:.receipt,proposals:[step,step])
        let report = try await row.cpu(mirror:mirror)
        #expect(report.correction == "accepted" && report.correctionReplayedOnce == true)
        #expect(report.priorFit == "invalidated")
        #expect(report.checkpointBefore == ["rows:1"] && report.checkpointAfter == [])
        #expect(report.receipts.map { $0.page.titles } == [["Kite"]])
        #expect(report.requests.contains { $0.correctionAcceptedDuringCall && !$0.containsCorrection })
        #expect(report.requests.contains { $0.containsCorrection && $0.purpose == "reply" && $0.pages.isEmpty })
        #expect(report.titleOccurrences["Kite"] == 0)
        #expect(report.sameAnswerOnBothDevices)
        let data = String(decoding:try JSONEncoder().encode(report),as:UTF8.self)
        let correction = try #require(row.correction)
        #expect(!data.contains(row.question) && !data.contains(correction))
    }

    @Test func listGateTraceRecordsTheProposedFilterNotTheQuestion() async throws {
        let titles = Fixture.Package.notes.titles
        for n in 0...2 {
            let question = n == 2 ? Fixture.Goal.capped.text(.notes) :
                "Check the record titled \(titles[1]) in Aides Notes."
            var args: [String:CJ] = ["limit":.int(2)]
            if n != 2 { args["filter"] = .object(["title":.string(titles[n])]) }
            let row = Trial(id:"gate\(n)",question:question,skill:.noteguide,missing:nil,
                            correction:nil,correctionAt:nil,proposals:[.init(table:.notes,input:args)])
            let meter = ComponentListTrace()
            let full = try await row.cpu(mirror:mirror,trace:meter)
            let trial = meter.result(full,trial:row)
            let catalog = try #require(trial.events.first { $0.stage == "catalog" })
            #expect(catalog.tables == ["notes","tasks"])
            let check = try #require(trial.events.first { $0.stage.hasPrefix("selector-") })
            #expect(check.source == "notes")
            #expect(check.record == (n == 2 ? "page" : "filter"))
            #expect(check.matchesSource == "yes")
            #expect(check.stage == "selector-passed")
            #expect(trial.events.contains { $0.stage == "gateway-returned" })
            #expect(trial.receipts.map(\.rows) == full.receipts.map { $0.page.ids })
            #expect(trial.receipts.count == 1 && trial.receipts.first?.count == (n == 2 ? 2 : 1))
            #expect(full.receipts.flatMap { $0.page.titles } == (n == 2 ? Array(titles.prefix(2)) : [titles[n]]))
            #expect(ListReadProbe.observe == nil)
            let raw = String(decoding:try JSONEncoder().encode(trial),as:UTF8.self)
            #expect(!raw.contains(question) && !raw.contains("Workshop") && !raw.contains(" · "))
            #expect(!titles.contains(where: { raw.contains($0) }))
        }
    }
}
#endif
