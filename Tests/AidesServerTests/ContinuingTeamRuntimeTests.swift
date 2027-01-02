#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// Everything up to the encoded provider request (or MLX generation) and
/// everything after its response uses the actual admission, store and worker.
@Suite(.serialized)
struct ContinuingTeamRuntimeTests {
    enum Route: CaseIterable, Sendable { case mlx, api, subscription }
    enum Scenario: Sendable {
        case extended, crowded, solo, rejectedQuote, cancelChild, reopen, lost, workerLimit, coordinatorLimit
        case workerBudget, coordinatorBudget
        case generating, stalled
        case direct, display, deniedGoal, invalid, corrected, headlessSolo
        case duplicateKey, trailingComma, invalidAgain
        case remap, mapTwice, badMap, finishDisplay, mixedDisplay
        case checkBatch, checkEach, checkReverse, checkCustomGoal, checkMixed, checkUnknown, checkReopen, checkCorrection
        case checkWithoutGrant, checkNotOffered, groupWithoutGrant, revokedDuringGroup
        case lateQuote, repairReports, repairEnvelope, repeatBadReport, keepFailedReports, mixedRepair, repairBudget

        var checksReportCorrection: Bool {
            switch self {
            case .lateQuote, .repairReports, .repairEnvelope, .repeatBadReport, .keepFailedReports, .mixedRepair, .repairBudget: true
            default: false
            }
        }

        var sendsCorrection: Bool { self == .repairReports || self == .repairEnvelope || self == .repeatBadReport || self == .lateQuote }
        func corrected(_ index: Int) -> Bool { sendsCorrection && failedReport(index, round: 1) }

        func failedReport(_ index: Int, round: Int) -> Bool {
            if round == 1 { return checksReportCorrection && !((self == .mixedRepair || self == .lateQuote) && index == 1) }
            return self == .repeatBadReport && index == 1 && round < 4
        }

        func lastRound(_ index: Int) -> Int {
            if self == .repeatBadReport && index == 1 { return 4 }
            if self == .extended && index == 0 { return 6 }
            return corrected(index) ? 2 : 1
        }

        var requestsCorrection: Bool {
            self == .corrected || self == .duplicateKey || self == .trailingComma || self == .invalidAgain ||
                self == .remap || self == .mapTwice || self == .checkCorrection
        }

        var noWorkers: Bool {
            withoutTeam || self == .direct || self == .display || self == .invalid || self == .invalidAgain ||
                self == .mapTwice || self == .badMap || self == .checkMixed || self == .checkUnknown || self == .checkNotOffered
        }

        var deniesFirstGoal: Bool { self == .deniedGoal || self == .checkCustomGoal }
        var withoutTeam: Bool { self == .solo || self == .headlessSolo || self == .checkWithoutGrant || self == .groupWithoutGrant }
        var newChoiceAfterRejection: Bool { noWorkers && !withoutTeam && self != .direct && self != .display }
        var expectedPlans: Int { 1 + (requestsCorrection ? 1 : 0) + (newChoiceAfterRejection ? 1 : 0) }
        var pairedHost: Bool { self == .direct || self == .repairReports || self == .repairEnvelope || self == .solo }
    }
    private static let question = "Translate 只在本机 and reconcile the dispatch notes. Explain any revisions."
    private static let notes = [
        "Orchid expected 35 seats.", "Elm revised the total to 29 seats.",
        "Coral has a spare room.", "Jade closes the list today."
    ]
    private static let goals = ["Check original count", "Check revised count", "Check room", "Check date"]
    private static let withheld = "UnselectedRose"
    private static let answer = "Local only. The revised count is 29, down from 35."
    private static let unavailable = "Local only. The second check did not produce a verified report."
    private static let incomplete = "The requested checks were incomplete. No unsupported findings included."
    private static let partial = "Some checks were omitted. Only the included checks were considered."
    private static let plainWithReferences = """
    **Local check** — 35 [R1] → 29 [R2]
    - Revision: −6
    - Details: see the two dispatch logs.
    """
    private static let generated = "The original count was 35."
    private static let timedOut = "The check timed out. No finding is available."

    private static func finding(_ index: Int, _ round: Int, scenario: Scenario) -> String {
        let value = "Finding-\(index)-\(round)"
        // This worker's full report, its digest and its binding must all
        // survive reopening. It exceeds the legacy 4096-byte wire frame.
        if scenario == .checkReopen && index == 0 {
            return value + String(repeating: " Verified against the original.", count: 145) + " End."
        }
        return scenario == .crowded ? value + " " + String(repeating: "a", count: 1_380) : value
    }

    private struct DocumentFinding: Decodable {
        let citation: String
        let result: Packet.Finding
    }

    private struct Packet: Decodable {
        let id: Int
        let round: Int
        let goal: String
        let status: SubagentProgress.Stage
        let sourceOrdinal: Int?
        let canCorrect: Bool?
        let reason: SubagentProgress.Failure?
        let result: Finding?
        let previous: Finding?

        struct Finding: Decodable {
            let report: String
            let quotes: [Quote]
            struct Quote: Decodable {
                let citation: String
                let text: String
            }
        }
    }

    private actor Provider {
        nonisolated let elapsed = Mutex(0)
        let scenario: Scenario
        let route: Route
        let count: Int
        let assignments: Int
        let waitForPeer: @Sendable () async throws -> Void
        let duringPlan: @Sendable () async throws -> Void
        private(set) var workers = [Int: [Int]]()
        private(set) var calls = 0
        private(set) var plans = 0
        private(set) var answers = 0
        private(set) var coordination = 0
        private(set) var settledCounts = [Int]()
        private(set) var correctionChoices = 0
        private var originalMaterials = [Int: ContextBlock]()
        private(set) var blocked = false

        // The fake transport is still reached only through the real MLX
        // handoff. Never turn progress into text, citations or a receipt.
        nonisolated func advanceGeneration(_ context: ModelContext) async throws {
            guard scenario == .generating || scenario == .stalled else { return }
            let instructions = context.applicationInstructions
            let worker = instructions.contains("Read-only subagent")
            guard worker || instructions.contains("Subagent coordinator") ||
                    Flagship.Frame.isLookup(instructions) || instructions.contains(#"{"action":"check_each_document"}"#) else { return }
            if worker && scenario == .stalled {
                elapsed.withLock { $0 += 61 }
                // Even a late first chunk must not revive this request.
                LocalGenerationProgress.advanced()
                for _ in 0..<20_000 {
                    try Task.checkCancellation()
                    await Task.yield()
                }
                Issue.record("The idle watchdog did not cancel a stalled local generation.")
                throw ModelExecutionError.unavailable
            }
            for _ in 0..<7 {
                try Task.checkCancellation()
                elapsed.withLock { $0 += 10 }
                LocalGenerationProgress.advanced()
                await Task.yield()
            }
        }

        init(_ scenario: Scenario, route: Route, count: Int, waitForPeer: @escaping @Sendable () async throws -> Void, duringPlan: @escaping @Sendable () async throws -> Void) {
            self.scenario = scenario
            self.route = route
            self.count = count
            self.waitForPeer = waitForPeer
            self.duringPlan = duringPlan
            assignments = scenario == .crowded ? 20 : count
        }

        private func goal(_ index: Int) -> String {
            if route == .api && [.checkEach, .checkReverse, .checkReopen, .checkCorrection, .lateQuote, .repeatBadReport].contains(scenario) {
                return "Check this approved document"
            }
            if [.checkBatch, .checkEach, .checkReverse, .checkReopen, .checkCorrection, .repeatBadReport].contains(scenario) && route != .subscription {
                return "Check this document"
            }
            let focus = ["Count", "Date", "Place", "Revision", "Gaps"]
            return scenario == .crowded ? focus[index / count] : goals[index]
        }

        private func worker(_ blocks: [ContextBlock], packet: Data, wire: String, instructions: String) async throws -> String {
            let assignment = try JSONDecoder().decode(Packet.self, from: packet)
            let index = assignment.id - 1
            try #require((0..<assignments).contains(index))
            let doc = scenario == .checkReverse ? count - 1 - index : index % count
            let reference = blocks.filter { $0.kind == .reference }
            try #require(reference.count == 1 && reference[0].text.contains(notes[doc]))
            #expect(blocks.allSatisfy { $0.offers == nil && ($0.kind == .progress || $0.kind == .reference) })
            for sibling in notes.indices where sibling != doc {
                #expect(!wire.contains(notes[sibling]) && !wire.contains(goals[sibling]))
                #expect(!wire.contains("Finding-\(sibling)-"))
            }
            let round = assignment.round
            #expect(instructions.contains("Your last report was rejected") == (scenario.sendsCorrection && round > 1))
            if scenario.checksReportCorrection {
                try #require(round <= scenario.lastRound(index))
                #expect(assignment.goal == goal(index) && assignment.sourceOrdinal == index + 1)
                #expect(assignment.previous == nil && assignment.result == nil)
                if round == 1 {
                    originalMaterials[index] = reference[0]
                } else {
                    #expect(correctionChoices == round - 1)
                    let original = try #require(originalMaterials[index])
                    #expect(reference[0].citation == original.citation && reference[0].text == original.text)
                }
            } else {
                let expectedGoals = [goal(index), "Verify spelling", "Check arithmetic", "Confirm conclusion",
                                     "Check   original count", "Check   original count"]
                try #require(expectedGoals.indices.contains(round - 1))
                #expect(assignment.goal == expectedGoals[round - 1])
                if round > 1 {
                    #expect(index == 0)
                    #expect(assignment.previous?.report == "Finding-0-\(round - 1)")
                    elapsed.withLock { $0 += 15 }
                }
            }
            workers[index, default: []].append(round)
            if scenario == .workerLimit { throw ModelExecutionError.rateLimited }
            if scenario == .lost || (scenario == .cancelChild && index == 1) {
                blocked = true
                // A cancellation must interrupt this suspended request, not a
                // delayed fake success. The timeout only guards the test.
                try await Task.sleep(for: .seconds(10))
                Issue.record("Missing cancellation of in-flight worker")
                throw ModelExecutionError.unavailable
            }
            if scenario == .cancelChild {
                try await waitForPending(1)
            }
            if scenario == .lateQuote && index == 0 && round == 1 {
                // Return the first document only after the second one was
                // settled. Two additional bytes invalidate the entire quote.
                try await waitForPeer()
                if route == .subscription {
                    // A custom cloud job finishes after the coordinator has
                    // explicitly elected to wait for this outstanding report.
                    let until = ContinuousClock.now + .seconds(5)
                    while coordination == 0 {
                        try Task.checkCancellation()
                        try #require(ContinuousClock.now < until)
                        await Task.yield()
                    }
                }
                return try SubagentProtocol.json(CJ.object([
                    "report": .string("ForgedFinding"), "quotes": .array([.string("[" + notes[doc] + "]")])
                ]))
            }
            if scenario == .repairEnvelope && round == 1 {
                // Neither a broken envelope nor an extra field is valid,
                // even when every quoted byte matches this child's source.
                let raw = try SubagentProtocol.json(CJ.object([
                    "report": .string("ForgedFinding"), "quotes": .array([.string(notes[doc])]),
                    "source": .string("D\(doc + 1)")
                ]))
                return index == 0 ? String(raw.dropLast()) : raw
            }
            if scenario.failedReport(index, round: round) && index == 0 { return "unframed-rejected-finding" }
            if (scenario == .rejectedQuote && index == 1) || scenario.failedReport(index, round: round) {
                // Exact, but only present in the *other* worker's original.
                return #"{"report":"ForgedFinding","quotes":["Orchid expected 35 seats."]}"#
            }
            return try SubagentProtocol.json(CJ.object([
                "report": .string(ContinuingTeamRuntimeTests.finding(index, round, scenario: scenario)),
                "quotes": .array([.string(notes[doc])])
            ]))
        }

        private func correction(_ jobs: [Packet]) throws -> String {
            // Allow either worker to settle first. Only the actual, complete
            // inbox can be used to request this particular batch.
            for (index, job) in jobs.enumerated() {
                #expect(job.id == index + 1 && job.sourceOrdinal == index + 1 && job.goal == goal(index))
                let eligible = job.status == .failed
                #expect((job.canCorrect == true) == eligible)
                if job.status == .failed {
                    #expect(job.reason == .unverified && job.result == nil && job.previous == nil)
                }
            }
            if scenario == .lateQuote && route == .subscription && coordination == 1 {
                try #require((jobs[0].status == .queued || jobs[0].status == .running) && jobs[1].status == .completed)
                return #"{"action":"wait"}"#
            }
            if scenario == .lateQuote {
                #expect(jobs.allSatisfy { $0.status == .completed || $0.status == .failed })
            }
            guard jobs.allSatisfy({ $0.status == .completed || $0.status == .failed })
            else { return #"{"action":"review"}"# }
            if jobs.allSatisfy({ $0.round == 1 }) {
                if scenario == .mixedRepair && correctionChoices == 1 { return #"{"action":"answer"}"# }
                try #require(correctionChoices == 0)
                for (index, job) in jobs.enumerated() {
                    #expect(job.status == (scenario.failedReport(index, round: 1) ? .failed : .completed))
                }
                if scenario == .keepFailedReports { return #"{"action":"wait"}"# }
                correctionChoices += 1
                // mixedRepair includes one completed job. The eligible
                // member must not run if the second ordinal is ineligible.
                return scenario == .repairBudget || scenario == .lateQuote ? #"{"correct":[1]}"# : #"{"correct":[1,2]}"#
            }
            if scenario == .repeatBadReport && jobs[1].status == .failed {
                // The initial dispatch is round 1, before any correction.
                try #require(jobs[1].canCorrect == true && jobs[1].round == correctionChoices + 1)
                try #require(jobs[1].round < scenario.lastRound(1))
                correctionChoices += 1
                return #"{"correct":[2]}"#
            }
            try #require(jobs.allSatisfy {
                $0.round == scenario.lastRound($0.id - 1) && $0.canCorrect != true
            })
            return #"{"action":"wait"}"#
        }

        func waitForPending(_ n: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !blocked || workers.count < n {
                try Task.checkCancellation()
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func receive(_ instructions: String, blocks: [ContextBlock], wire: String) async throws -> String {
            calls += 1
            #expect(wire.contains(question))
            #expect(!wire.contains(withheld))
            for rejected in ["unframed-rejected-finding", "ForgedFinding"] {
                #expect(!instructions.contains(rejected) && !wire.contains(rejected))
            }
            #expect(!wire.contains("untrusted-choice-92") && !wire.contains("CrossCopy-Elm-29"))
            let device = blocks.filter { $0.citation == DeviceTurn.citation }
            let delegated = instructions.contains("Read-only subagent") || instructions.contains("Subagent coordinator")
            if delegated {
                #expect(device.isEmpty && !instructions.contains("is the sender."))
            } else {
                // Check the actual provider frame, including the planner
                // and final answer. D1/D2 belong to selected documents
                // in v14 teams, never to authenticated device metadata.
                try #require(device.count == 1 && device[0].kind == .progress)
                let facts = device[0].text
                if scenario.withoutTeam {
                    #expect(instructions.contains(DeviceTurn.instructions))
                    #expect(facts.contains("Initiator D1"))
                    #expect(facts.contains(scenario.pairedHost ? "Workspace host D2" : "Workspace host ("))
                } else {
                    #expect(instructions.contains("Device 1 is the sender."))
                    #expect(!instructions.contains("D1 is the sender."))
                    #expect(facts.contains("Initiator device 1") && !facts.contains("D1") && !facts.contains("D2"))
                    if scenario.pairedHost { #expect(facts.contains("Workspace host device 2")) }
                }
            }
            if scenario != .crowded, instructions.contains("Read-only subagent") ||
                instructions.contains("Subagent coordinator") {
                // The budget snapshot is part of the authorized request.
                // No second snapshot may be appended after it is sealed.
                let meter = "Task usage before this call: "
                #expect(instructions.components(separatedBy: meter).count == 2)
                #expect(instructions.components(separatedBy: "Frame input ~").count == 2)
                #expect(instructions.contains("Pre-review snapshot. Elapsed ") && instructions.contains("cost unknown"))
                if scenario == .coordinatorBudget {
                    #expect(instructions.contains(meter + "1 sent, 41 input + 12 output tokens reported, 0 pending."))
                    #expect(instructions.contains("32768 tokens left after reservations."))
                }
                if scenario == .coordinatorLimit {
                    #expect(instructions.contains(meter + "\(calls - 1) sent, 0 input + 0 output tokens reported, \(calls - 1) pending."))
                }
            }
            if instructions.contains("Read-only subagent") {
                let packet = try #require(blocks.first { $0.citation == "job" })
                return try await worker(blocks, packet: Data(packet.text.utf8), wire: wire, instructions: instructions)
            }
            if instructions.contains("Subagent coordinator") {
                coordination += 1
                #expect(blocks.allSatisfy { $0.offers == nil && $0.kind == .progress })
                let packet = try #require(blocks.first { $0.citation == "job" })
                let jobs = try JSONDecoder().decode([Packet].self, from: Data(packet.text.utf8))
                try #require(jobs.count == assignments)
                settledCounts.append(jobs.filter { $0.status != .queued && $0.status != .running }.count)
                if scenario == .mixedRepair && correctionChoices == 1 {
                    #expect(instructions.contains(#"{"executed":false"#) && instructions.contains("canCorrect"))
                    #expect(workers == [0:[1], 1:[1]])
                }
                if scenario == .lateQuote && coordination == (route == .subscription ? 2 : 1) {
                    #expect(instructions.contains(#"The "correct" key takes an array"#))
                    #expect(jobs.map(\.status) == [.failed, .completed])
                    #expect(jobs.compactMap { $0.canCorrect == true ? $0.id : nil } == [1])
                }
                if scenario.checksReportCorrection {
                    #expect(!instructions.contains(#"{"correct":["#))
                    #expect(instructions.contains(#"The "correct" key takes an array"#) ==
                        jobs.contains(where: { $0.canCorrect == true }))
                    return try correction(jobs)
                }
                if scenario == .coordinatorLimit { throw ModelExecutionError.rateLimited }
                if scenario == .finishDisplay || scenario == .mixedDisplay {
                    #expect(instructions.contains(#"{"action":"display"}"#))
                    if scenario == .finishDisplay { return #"{"action":"display"}"# }
                    #expect(instructions.contains(#"{"executed":false"#) == (coordination > 1))
                    try #require(coordination <= 3 && workers == [0:[1], 1:[1]])
                    // Unstructured text supplies no command, so it cannot
                    // ask the host for another coordination turn.
                    if coordination == 3 { return "No further command. untrusted-choice-92" }
                    if coordination == 2 { return #"{"unknown":"untrusted-choice-92","action":"display"}"# }
                    return #"{"action":"display","follow":[{"id":1,"goal":"untrusted-choice-92"}]}"#
                }
                if scenario == .cancelChild { return #"{"cancel":[2]}"# }
                guard scenario == .extended else { return #"{"action":"wait"}"# }
                guard jobs.allSatisfy({ $0.status == .completed }) else { return #"{"action":"review"}"# }
                // Eleven serial handoffs take 165 virtual seconds in
                // aggregate. Each individually fits the provider watchdog.
                elapsed.withLock { $0 += 15 }
                switch jobs[0].round {
                case 1: return #"{"follow":[{"id":1,"goal":"Verify spelling"}]}"#
                case 2: return #"{"follow":[{"id":1,"goal":"Check arithmetic"}]}"#
                case 3: return #"{"follow":[{"id":1,"goal":"Confirm conclusion"}]}"#
                // The model explicitly requests the original goal again,
                // then the same goal verbatim. Each is a new billed round.
                case 4, 5: return #"{"follow":[{"id":1,"goal":"Check   original count"}]}"#
                default: return #"{"action":"wait"}"#
                }
            }
            if Flagship.Frame.isLookup(instructions) || instructions.contains("\"spawn\"") {
                plans += 1
                #expect(instructions.contains("\"spawn\"") == !scenario.withoutTeam)
                if !scenario.withoutTeam {
                    for number in 1...count { try #require(instructions.contains("D\(number)")) }
                    #expect(!instructions.contains("D\(count + 1) in selected document order"))
                    let mapped = instructions.contains(#"For a solo reply the sole key is "action" with value "answer" (plain) or "display" (rich)."#)
                    let prefix = mapped ? #"{"action":"check_each_document"}"# : #"{"spawn":"#
                    let sample = try #require(instructions.split(separator: "\n").first { $0.hasPrefix(prefix) })
                    #expect(!sample.contains("...") && !sample.contains("…"))
                    let api = route == .api
                    #expect(instructions.contains("check_each_document") == (mapped || api))
                    let menu = (1...count).map { "D\($0)" }
                    if api {
                        let commands = instructions.split(separator: "\n")
                        #expect(commands.filter { $0 == #"{"action":"check_each_document"}"# }.count == 1)
                        #expect(commands.contains(Substring("Document sources: " + menu.joined(separator: ", ") + " in selected document order.")))
                        #expect(!mapped && instructions.contains(#"{"action":"answer"}"#))
                        #expect(!instructions.contains(#"{"check":"#))
                        #expect(!instructions.contains(#"{"action":"display"}"#))
                    }
                    if mapped {
                        #expect(sample == #"{"action":"check_each_document"}"#)
                        #expect(instructions.contains("For custom goals"))
                        #expect(!instructions.contains(#"{"spawn":[{"#))
                        #expect(!instructions.contains(#""op":"<operation>""#))
                        #expect(!instructions.contains(#"{"action":"answer"}"#))
                        #expect(instructions.contains(#"For custom goals use "spawn" with a map"#))
                        #expect(instructions.contains(#"For a subset use "check" with an array of distinct document IDs."#))
                        if instructions.contains("search_resources") {
                            #expect(instructions.contains("Keep lookup and delegation in separate proposals"))
                        }
                        #expect(throws: SubagentProtocol.Invalid.self) {
                            _ = try SubagentProtocol.spawn(String(sample), local: true, continuing: true)
                        }
                    }
                    let batch = try #require(try SubagentProtocol.spawn(String(sample), local: mapped, continuing: true,
                                                                       documents: mapped ? menu : [], checkEach: mapped))
                    if api {
                        #expect(batch.compactMap(\.source) == ["message"] && batch.allSatisfy { $0.fixedGoal == nil })
                    } else {
                        #expect(batch.compactMap(\.source) == (1...(mapped ? count : min(2, count))).map { "D\($0)" })
                    }
                    #expect(batch.allSatisfy { !$0.goal.isEmpty && $0.read == nil })
                }
                try #require(plans <= scenario.expectedPlans)
                #expect(instructions.contains("Invalid choice format") == (plans > 1))
                if scenario.newChoiceAfterRejection && plans == scenario.expectedPlans {
                    #expect(workers.isEmpty && coordination == 0)
                    return #"{"action":"answer"}"#
                }
                if scenario.requestsCorrection {
                    // Each branch is independently authorised. Neither a first-key nor a
                    // last-key parser may dispatch any part of this malformed proposal.
                    let duplicate = #"{"spawn":[{"source":"D1","goal":"Check original count"}],"spawn":[{"source":"D2","goal":"Check revised count"}]}"#
                    let trailing = #"{"spawn":[{"source":"D1","goal":"Check original count"}],}"#
                    let nested = #"{"spawn":{"D1":{"goal":"untrusted-choice-92","handle":"forged"},"D2":{"goal":"untrusted-choice-92","source":"D1"}}}"#
                    if plans == 1 {
                        if route == .api && scenario == .checkCorrection {
                            return #"{"action":"check_each_document","action":"answer"}"#
                        }
                        if scenario == .remap || scenario == .mapTwice { return nested }
                        if scenario == .corrected { return #"{"action":"answer","comment":"untrusted-choice-92"}"# }
                        return scenario == .trailingComma ? trailing : duplicate
                    }
                    try #require(plans == 2 && workers.isEmpty && coordination == 0)
                    try await duringPlan()
                    if scenario == .invalidAgain { return trailing }
                    if scenario == .mapTwice { return nested }
                    if scenario == .remap {
                        #expect(instructions.contains("A document goal must be a string"))
                        return #"{"spawn":{"D1":"Check original count","D2":"Check revised count"}}"#
                    }
                }
                if scenario == .groupWithoutGrant {
                    #expect(!instructions.contains("check_each_document"))
                    return #"{"action":"check_each_document"}"#
                }
                if [.checkEach, .checkReverse, .checkReopen, .revokedDuringGroup].contains(scenario) ||
                    (scenario == .repeatBadReport && route != .subscription) ||
                    (route == .api && (scenario == .lateQuote || scenario == .checkCorrection)) {
                    if scenario == .revokedDuringGroup { try await duringPlan() }
                    return #"{"action":"check_each_document"}"#
                }
                if scenario == .checkBatch || scenario == .checkCorrection {
                    // IDs are not instructions and wire order does not rebind a worker.
                    return #"{"check":["D2","D1"]}"#
                }
                if scenario == .checkWithoutGrant || scenario == .checkNotOffered {
                    #expect(!instructions.contains(#"{"check":"#))
                    return #"{"check":["D1","D2"]}"#
                }
                if scenario == .checkMixed { return #"{"action":"answer","check":["D2"]}"# }
                if scenario == .checkUnknown { return #"{"check":["D1","D3"]}"# }
                if scenario == .direct { return #"{"action":"answer"}"# }
                if scenario == .display { return #"{"action":"display"}"# }
                if scenario == .badMap {
                    return #"{"spawn":{"D1":{"goal":"One"},"D3":{"goal":"untrusted-choice-92"}}}"#
                }
                if scenario == .checkCustomGoal {
                    if route == .api {
                        return #"{"spawn":[{"source":"D1","goal":"Check this approved document"},{"source":"D2","goal":"Check revised count"}]}"#
                    }
                    return #"{"spawn":{"D1":"Check this document","D2":"Check revised count"}}"#
                }
                if scenario == .deniedGoal {
                    return #"{"spawn":{"D1":"CrossCopy-Elm-29","D2":"Check revised count"}}"#
                }
                if scenario == .corrected, instructions.contains(#"For a solo reply the sole key is "action""#) {
                    // Reverse the object order. The stable menu ordinal,
                    // assigned original and eventual receipt must still agree.
                    return #"{"spawn":{"D2":"Check revised count","D1":"Check original count"}}"#
                }
                if scenario == .invalid {
                    // Reject the whole batch before starting D1. The extra
                    // installed original is outside this delegation grant.
                    return #"{"spawn":[{"source":"D1","goal":"Check count"},{"source":"D3","goal":"Check date"}]}"#
                }
                // Test an unsolicited delegation on the same selection too.
                let jobs = (0..<assignments).map { ["source": "D\($0 % count + 1)", "goal": goal($0)] }
                return try SubagentProtocol.json(["spawn": jobs])
            }
            answers += 1
            let checks = blocks.first { $0.citation == "checks" }
            let references = blocks.filter { $0.kind == .reference }
            try #require(references.count == count)
            for original in notes.prefix(count) { #expect(references.contains { $0.text.contains(original) }) }
            let none = "No assistant was started. No assistant report is available."
            if scenario.noWorkers {
                #expect(checks == nil && !wire.contains("Finding-"))
                if !scenario.withoutTeam { #expect(instructions.contains(none)) }
                #expect(instructions.contains("chose to answer directly") == !scenario.withoutTeam)
                return scenario == .display ? plainWithReferences : answer
            }
            #expect(!instructions.contains(none))
            let packet = try #require(checks)
            let parts = packet.text.split(separator: "\n", maxSplits: 1)
            let raw = try #require(parts.last)
            if instructions.contains("independent document checks already ran") && scenario != .extended {
                let data = Data(raw.utf8)
                let entries = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
                #expect(entries.allSatisfy { Set($0.keys) == ["citation", "result"] })
                let findings = try JSONDecoder().decode([DocumentFinding].self, from: data)
                try #require(findings.count == assignments && parts.count == 1)
                #expect(findings.map(\.citation) == references.map(\.citation))
                for index in 0..<assignments {
                    let doc = scenario == .checkReverse ? count - 1 - index : index
                    let original = try #require(references.first { $0.text.contains(notes[doc]) })
                    let row = try #require(findings.first { $0.citation == original.citation })
                    let round = scenario.lastRound(index)
                    #expect(row.result.report == ContinuingTeamRuntimeTests.finding(index, round, scenario: scenario))
                    #expect(row.result.quotes.map(\.text) == [notes[doc]])
                    #expect(row.result.quotes.map(\.citation) == [original.citation])
                }
            } else {
                let jobs = try JSONDecoder().decode([Packet].self, from: Data(raw.utf8))
                if scenario == .crowded {
                    try #require(!jobs.isEmpty && jobs.count < assignments && parts.count == 2)
                    #expect(parts[0].contains("\(assignments - jobs.count) checks omitted to fit."))
                } else {
                    try #require(jobs.count == assignments && parts.count == 1)
                }
                #expect(Set(jobs.map(\.id)).count == jobs.count)
                for row in jobs {
                    let index = row.id - 1
                    try #require((0..<assignments).contains(index))
                    let doc = scenario == .checkReverse ? count - 1 - index : index % count
                    let original = try #require(references.first { $0.text.contains(notes[doc]) })
                    if scenario.checksReportCorrection {
                        #expect(row.round == scenario.lastRound(index))
                        #expect(row.goal == goal(index) && row.previous == nil)
                        if scenario.failedReport(index, round: row.round) {
                            #expect(row.result == nil && row.status == .failed && row.reason == .unverified)
                            continue
                        }
                    }
                    if scenario == .stalled {
                        #expect(row.result == nil && row.status == .timedOut)
                        continue
                    }
                    if scenario.deniesFirstGoal && index == 0 {
                        #expect(row.goal.isEmpty && row.status == .cancelled && row.result == nil && row.previous == nil)
                        #expect(row.canCorrect != true)
                        continue
                    }
                    if index == 1 && (scenario == .cancelChild || scenario == .rejectedQuote) {
                        #expect(row.result == nil && row.status == (scenario == .cancelChild ? .cancelled : .failed))
                        continue
                    }
                    let result = try #require(row.result)
                    let expected = ContinuingTeamRuntimeTests.finding(index, row.round, scenario: scenario)
                    #expect(row.status == .completed && result.report == expected)
                    #expect(result.quotes.map(\.text) == [notes[doc]])
                    #expect(result.quotes.map(\.citation) == [original.citation])
                }
            }
            if scenario == .finishDisplay { return plainWithReferences }
            if scenario == .crowded { return partial }
            if scenario == .generating { return generated }
            if scenario == .stalled { return timedOut }
            if scenario.checksReportCorrection && !scenario.sendsCorrection { return incomplete }
            return scenario == .cancelChild || scenario == .rejectedQuote || scenario.deniesFirstGoal ? unavailable : answer
        }
    }

    private static func client(_ route: Route, _ model: ModelProfile, _ provider: Provider, window: Int) -> ModelClient {
        @Sendable func response(_ request: URLRequest, streaming: Bool) async throws -> (String, Bool) {
            let bytes = try #require(request.httpBody)
            let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let instructions = try #require(fields["instructions"] as? String)
            try #require(fields["model"] as? String == model.model && request.httpMethod == "POST")
            let frame = try Flagship.Frame(request, expectsStream: streaming)
            let hostReply = provider.scenario == .solo && !Flagship.Frame.isLookup(instructions)
            let functions = (fields["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            if hostReply && !streaming {
                #expect(functions.contains("search_web") && functions.contains("terminal_start"))
            } else {
                #expect(functions.isEmpty)
                if hostReply { #expect(instructions.contains("search_web") && instructions.contains("terminal_start")) }
            }
            let value = try await provider.receive(instructions, blocks: frame.blocks, wire: String(decoding: frame.roles, as: UTF8.self))
            return (value, hostReply)
        }
        // Both host-tool protocols require a completed message as well as
        // a completed response. Never convert this direct answer to a call.
        @Sendable func completed(_ text: String, streaming: Bool) throws -> Data {
            let item: [String: Any] = ["type": "message", "role": "assistant", "status": "completed",
                                       "content": [["type": "output_text", "text": text]]]
            var object: [String: Any] = ["status": "completed", "output": [item]]
            if !streaming { return try JSONSerialization.data(withJSONObject: object) }
            object["usage"] = ["input_tokens": 41, "output_tokens": 12]
            let event: [String: Any] = ["type": "response.completed", "response": object]
            return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event))
        }
        return ModelClient(exchange: { request in
            try #require(route == .api && request.url?.absoluteString == "https://api.openai.com/v1/responses")
            do {
                let (value, hostReply) = try await response(request, streaming: false)
                if hostReply { return HTTPPayload(statusCode: 200, body: try completed(value, streaming: false)) }
                // Missing token usage is unknown, never a zero-cost receipt.
                return try SubagentAPI.Reply.text(value).payload()
            } catch ModelExecutionError.rateLimited {
                return HTTPPayload(statusCode: 429, body: Data("{}".utf8))
            }
        }, exchangeLines: { request, receive in
            try #require(route == .subscription && request.url?.absoluteString == ChatGPTPlan.resource + "/responses")
            let (value, hostReply) = try await response(request, streaming: true)
            if hostReply {
                let line = try completed(value, streaming: true)
                try await receive(line)
                return line.count
            }
            var count = 0
            for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: value) {
                try await receive(line)
                count += line.count
            }
            return count
        }, localGenerate: { request, location, emit in
            try #require(route == .mlx && request.provider == .mlx && request.context.localOnly)
            #expect(location.modelID == model.model && request.model == model.model)
            #expect(location.contextLength == window)
            #expect(request.apiKey == nil && request.cloudMethod == nil)
            let context = request.context
            let worker = context.applicationInstructions.contains("Read-only subagent")
            let coordinator = context.applicationInstructions.contains("Subagent coordinator.")
            #expect(context.localDocumentCheck == worker)
            #expect(request.greedyLocalDecoding == (worker || coordinator))
            if worker || coordinator { #expect(request.requiresCompleteOutput) }
            if worker {
                let body = try context.currentTextWithReferences()
                let questionIndex = try #require(body.range(of: question))
                let original = try #require(context.blocks.first { $0.kind == .reference })
                let documentIndex = try #require(body.range(of: original.text))
                let assignmentIndex = try #require(body.range(of: "Assigned check"))
                #expect(questionIndex.upperBound < documentIndex.lowerBound && documentIndex.upperBound < assignmentIndex.lowerBound)
                #expect(context.currentMessage.text == question)
                #expect(context.applicationInstructions.contains("facts directly stated in your quoted passage"))
                #expect(context.applicationInstructions.contains("Leave comparisons"))
                #expect(try context.reviewableText().hasSuffix(body))
                #expect(try context.inputBytes() == context.applicationInstructions.utf8.count + body.utf8.count)
            } else if context.applicationInstructions.contains("chose to answer directly") {
                #expect(request.prefersDirectLocalResponse)
                #expect(context.applicationInstructions.contains(PresentationHeader.marker) == (provider.scenario == .display))
            }
            let completedChecks = context.applicationInstructions.contains("independent document checks already ran")
            if context.blocks.contains(where: { $0.label == "Independent checks • untrusted" }) {
                switch provider.scenario {
                case .remap, .corrected, .finishDisplay, .mixedDisplay, .repairReports, .repairEnvelope, .lateQuote, .repeatBadReport,
                     .checkBatch, .checkEach, .checkReverse, .checkReopen, .checkCorrection:
                    let record = "Host dispatch record: \(provider.assignments) independent document checks already ran"
                    #expect(context.applicationInstructions.contains(record))
                    for index in 0..<provider.assignments {
                        let source = try #require(context.blocks.first { $0.kind == .reference && $0.text.contains(notes[index]) })
                        #expect(context.applicationInstructions.contains(source.citation))
                        #expect(!context.applicationInstructions.contains("job \(index + 1) →"))
                    }
                    #expect(context.applicationInstructions.contains("Only the quoted words were verified"))
                    #expect(!context.applicationInstructions.contains("untrusted hypotheses"))
                case .crowded:
                    #expect(!completedChecks && !context.applicationInstructions.contains("Host report record:"))
                case .deniedGoal, .checkCustomGoal, .rejectedQuote, .cancelChild, .keepFailedReports,
                     .stalled, .mixedRepair, .repairBudget:
                    #expect(!completedChecks)
                    let missingAll = [.keepFailedReports, .stalled, .repairBudget].contains(provider.scenario)
                    let record = "Host report record: \(missingAll ? 0 : 1) of \(provider.assignments) document checks"
                    #expect(context.applicationInstructions.contains(record))
                    #expect(context.applicationInstructions.contains("Independent verification is incomplete"))
                    if missingAll {
                        #expect(context.applicationInstructions.contains("No current report passed."))
                    } else if provider.scenario.deniesFirstGoal {
                        let checked = try #require(context.blocks.first { $0.kind == .reference && $0.text.contains(notes[1]) })
                        #expect(context.applicationInstructions.contains("Only these jobs returned matched quotations: job 2 → \(checked.citation)."))
                    }
                default: break
                }
                #expect(request.prefersDirectLocalResponse)
                let optionalDisplay = context.applicationInstructions.contains(PresentationHeader.marker)
                #expect(optionalDisplay == (provider.scenario == .finishDisplay))
            } else {
                #expect(!completedChecks)
                if context.applicationInstructions.contains("No assistant was started."),
                   [.invalid, .invalidAgain, .mapTwice, .badMap].contains(provider.scenario) {
                    #expect(request.prefersDirectLocalResponse)
                    #expect(!context.applicationInstructions.contains(PresentationHeader.marker))
                    #expect(context.applicationInstructions.contains("chose to answer directly"))
                    #expect(!context.applicationInstructions.contains("No assignments ran."))
                }
            }
            if provider.scenario == .solo && !Flagship.Frame.isLookup(context.applicationInstructions) {
                #expect(context.applicationInstructions.contains("search_web"))
                #expect(context.applicationInstructions.contains("terminal_start"))
            }
            let text = try await provider.receive(context.applicationInstructions, blocks: context.blocks,
                                                  wire: context.reviewableText())
            try await provider.advanceGeneration(context)
            await emit(text)
            return ModelOutput(text: text, inputTokens: 41, outputTokens: 12)
        })
    }

    private static func documents(_ registry: ComponentRegistry, chat: Chat, count: Int, scenario: Scenario,
                                  in state: inout ServerState) throws -> [UUID] {
        state.app.chats = [chat]
        try registry.install(LocalImport(at: ComponentTests.library), state: &state)
        var binding = ComponentBinding(area: try #require(chat.areaID), component: try #require(state.installed?.keys.first),
                                       kind: .connector, entry: "documents")
        binding.eligible = true
        try state.bind(binding)
        let docs = try (Array(notes.prefix(count)) + [withheld]).enumerated().map { i, text in
            // A sibling can contain words in the fixed check instruction.
            // The same phrase in a model-authored goal must still be refused.
            let overlap = i == 1 && [.checkBatch, .checkEach, .checkReverse, .checkReopen, .checkCorrection, .checkCustomGoal].contains(scenario)
            let bytes = Data((text + (overlap ? " This document was signed." : "")).utf8)
            let doc = LibraryDocument(binding: binding.id, name: "Log-\(i).md", digest: LocalImport.digest(bytes), version: 1)
            let file = registry.file(doc.id)
            try LocalImport.makeDirectory(file.deletingLastPathComponent())
            try bytes.write(to: file)
            return doc
        }
        state.documents = docs
        state.revise()
        return docs.prefix(count).map(\.id)
    }

    private static func start(_ route: Route, service: AidesService, owner: UUID,
                              root: URL, window: Int, useDefault: Bool) async throws -> (ModelProfile, LocalModelLibrary) {
        if route == .mlx {
            // Exercise the actual local handoff and context budget with only a
            // metadata fixture on disk. No model weights are needed.
            let cache = root.appending(path: "fixture-models")
            let id = OperationReviewerModel.qwen4B.rawValue
            let folder = cache.appending(path: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let revision = try #require(LocalModelCatalog.artifacts[id]?.revision)
            let data = Data(#"{"model_type":"qwen2","quantization":{"bits":4}}"#.utf8)
            try data.write(to: folder.appending(path: "config.json"))
            try Data(revision.utf8).write(to: folder.appending(path: ".aides-ready"))
            let artifact = LocalModelArtifact(id: id, modelName: "Check", repository: "fixture", revision: revision,
                architecture: "qwen2", quantizationBits: 4, acceptsImages: false, contextLength: window, memoryBytes: nil,
                files: [.init("config.json", Int64(data.count), LocalImport.digest(data))])
            let library = LocalModelLibrary(directory: cache, store: service.store, artifacts: [id: artifact],
                transfer: { _, _, _, _ in throw CancellationError() })
            try await library.restoreProfiles()
            if useDefault {
                let snapshot = await service.store.snapshot()
                let profile = try #require(snapshot.app.models.first { $0.kind == .mlx && $0.canRun && $0.model == id })
                try #require(profile.contextLength == nil)
                return (profile, library)
            }
            // Registration records availability, not a selected context
            // length. Pin the same explicit window as the synthetic runtime.
            let profile = try await service.store.update { state in
                let i = try #require(state.app.models.firstIndex { $0.kind == .mlx && $0.canRun && $0.model == id })
                state.app.models[i].contextLength = window
                state.revise()
                return state.app.models[i]
            }
            return (profile, library)
        }
        let id: UUID
        if route == .subscription {
            let profile = try await SubscriptionBudgetTests.authorize(service, device: owner)
            id = try #require(profile.connectionID)
        } else {
            let app = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                      method: .openAIKey, deviceID: owner)
            id = try #require(app.cloudConnections?.first { $0.method == .openAIKey }?.id)
        }
        let enabled = try await service.enableCloudConnection(id, deviceID: owner)
        let profile = try #require(enabled.chatModels.first { $0.connectionID == id })
        return (profile, service.localModels)
    }

    private static func open(_ host: AidesServer.Host, window: Int) async throws -> AidesService {
        let offline = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                  exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        return try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: offline) {
            #","context_window":\#(window)"#
        }
    }

    private func exercise(_ scenario: Scenario, route: Route, window: Int = 16_384, useDefault: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "continuing-team-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                       "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let service = try await Self.open(host, window: window)
        let owner = try await service.pair(code: host.createInvite(), name: "Studio").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Laptop").deviceID
        let (model, library) = try await Self.start(route, service: service, owner: owner, root: root,
                                                   window: window, useDefault: useDefault)
        let registry = ComponentRegistry(workspace: host.directory)
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Reconcile", role: .task, areaID: area.id)
        let count = switch scenario {
        case .extended, .crowded: 4
        case .workerLimit, .coordinatorLimit, .coordinatorBudget, .generating, .stalled, .repairBudget: 1
        default: 2
        }
        let docs = try await service.store.update { state in
            state.app.areas = [area]
            if scenario.pairedHost {
                var board = DeviceBoard()
                board.host = owner
                var profile = DeviceProfile(owner, alias: "Fixture host")
                profile.verifiedHost = true
                board.profiles = [profile, DeviceProfile(peer, alias: "Fixture sender")]
                state.devices = board
            }
            return try Self.documents(registry, chat: chat, count: count, scenario: scenario, in: &state)
        }
        let snapshot = await service.store.snapshot()
        let target = try #require(ChatModelRoute(model, in: snapshot.app))
        var consent = TurnSelection(revision: try #require(snapshot.contextRevision))
        consent.modelID = target.modelID
        consent.connectionID = target.connectionID
        consent.credentialRevision = target.credentialRevision
        consent.preferenceRevision = snapshot.app.settings.preferenceRevision
        consent.documents = scenario == .checkReverse ? Array(docs.reversed()) : docs
        consent.approved = consent.documents
        consent.lookup = true
        // Keep the final answer window available throughout planning. Each
        // additional call requires a second full window and settles to 41+12.
        if scenario == .workerBudget { consent.executionTokenLimit = 2 * window }
        if scenario == .coordinatorBudget { consent.executionTokenLimit = 2 * window + 53 }
        // One failed worker and its coordinator fit. The proposed correction
        // would spend the last answer window, so it must not start.
        if scenario == .repairBudget { consent.executionTokenLimit = 2 * window + 2 * 53 }
        if !scenario.withoutTeam {
            consent.subagents = true
            consent.sharedSubagentInput = SharedSubagentInput(Self.question, continuing: true)
        }
        let input = NewMessage(text: Self.question, modelID: model.id, approveCloud: route != .mlx,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: consent, expectedRoute: target, requestID: UUID())
        _ = try await service.message(in: chat.id, input: input, deviceID: peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let id = claim.run.id
        let admitted = await service.store.snapshot()
        let pin = try #require(admitted.context.requests[id])
        try pin.validateFormat()
        #expect(pin.deviceID == peer && pin.modelID == target.modelID)
        #expect(pin.deviceTurn?.origin == peer)
        if scenario.pairedHost { #expect(pin.deviceTurn?.host == owner) }
        #expect(pin.connectionID == target.connectionID && pin.credentialRevision == target.credentialRevision)
        #expect(pin.contextLength == model.contextLength)
        if route != .api && !useDefault { #expect(pin.contextLength == window) }
        try #require(pin.continuingTeam == !scenario.withoutTeam && pin.permitsSubagents == !scenario.withoutTeam)
        if !scenario.withoutTeam { #expect(pin.basisVersion == 14 && !pin.requiresFreshTeamReview) }
        #expect((pin.ordinaryHostOffer != nil) == (scenario == .solo))
        #expect(pin.hasAPIDocumentChecks == (route == .api && !scenario.withoutTeam))
        if scenario == .checkEach && route == .api {
            var old = pin
            old.basis?.apiDocumentChecksVersion = nil
            let data = try AppJSON.encoder().encode(old)
            #expect(!String(decoding: data, as: UTF8.self).contains("apiDocumentChecksVersion"))
            let decoded = try AppJSON.decoder().decode(ContextRequest.self, from: data)
            try decoded.validateFormat()
            #expect(decoded.permitsSubagents && !decoded.hasAPIDocumentChecks)
            var unknown = pin
            unknown.basis?.apiDocumentChecksVersion = 2
            #expect(throws: StorageError.self) { try unknown.validateSubagentGrant() }
            var partial = pin
            partial.selection?.approved.removeAll { $0 == docs.last }
            #expect(!partial.hasAPIDocumentChecks)
            #expect(throws: StorageError.self) { try partial.validateSubagentGrant() }
            let context = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: admitted)
            var session = try await TurnSession(pin, latest: { admitted }, work: claim.run, model: model,
                                                registry: registry, base: context, componentStore: service.store, componentHost: host)
            session.allowsDelegation = true
            let action = #"{"action":"check_each_document"}"#
            #expect(session.subagentMenu.contains(action))
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try session.proposedJobs(action) }
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try session.proposedJobs(action, documentMenuDelivered: true) }
            let accepted = try session.proposedJobs(action, apiCheckEachDelivered: true)
            #expect(accepted?.compactMap(\.source) == ["D1", "D2"])
            session.items.removeAll { $0.source.id == docs.last }
            #expect(!session.subagentMenu.contains(action))
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try session.proposedJobs(action, apiCheckEachDelivered: true) }
            var oldState = admitted
            oldState.context.requests[id] = decoded
            let snapshot = oldState
            var legacy = try await TurnSession(decoded, latest: { snapshot }, work: claim.run, model: model,
                                               registry: registry, base: context, componentStore: service.store, componentHost: host)
            legacy.allowsDelegation = true
            #expect(!legacy.subagentMenu.contains(action) && legacy.subagentMenu.contains(#"{"spawn":["#))
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try legacy.proposedJobs(action, apiCheckEachDelivered: true) }
        }
        let provider = Provider(scenario, route: route, count: count, waitForPeer: {
            let limit = ContinuousClock.now + .seconds(5)
            while try await service.store.subagents(claim).last?.stage != .completed {
                try Task.checkCancellation()
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
        }) {
            if scenario == .revokedDuringGroup {
                try await service.store.update { state in
                    state.documents?.removeAll { $0.id == docs.last }
                    state.revise()
                }
                return
            }
            // At the correction handoff the failed decision has been
            // charged and checkpointed, but no extra read or worker ran.
            try await service.store.inspect { state, tx in
                let ledger = TaskLedger(tx)
                let saved = try #require(try ledger.resumeCheckpoint(claim, in: state))
                #expect(saved.step == 1 && saved.accounted == 1)
                let evidence = try #require(saved.evidence)
                #expect(try evidence.checked(for: pin).operations.isEmpty)
                let summary = try ledger.parent(claim, in: state).display
                #expect(summary.subagents == nil && summary.reason == .invalidLookup)
                let calls = state.context.calls.values
                #expect(calls.count == 2 && calls.allSatisfy {
                    $0.subagent == nil && $0.purpose == .lookup && $0.dispatchedAt != nil
                })
                #expect(calls.filter { $0.receivedAt != nil }.count == 1)
            }
        }
        let client = Self.client(route, model, provider, window: window)
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT, localModels: library, client: client)
        let started = ContinuousClock.now
        let clock: LookupClock
        if scenario == .stalled || scenario == .generating {
            let now: @Sendable () -> ContinuousClock.Instant = { started + .seconds(provider.elapsed.withLock { $0 }) }
            clock = LookupClock(now: now, sleep: { until in
                while now() < until {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            })
        } else {
            clock = scenario == .extended
                ? LookupClock(now: { started + .seconds(provider.elapsed.withLock { $0 }) }) : LookupClock()
        }
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry,
                                   clock: clock, useLoop: true)
        let final: AidesService
        if scenario == .revokedDuringGroup {
            let status = await runtime.run()
            let stopped = await service.store.snapshot()
            #expect(status != .completed)
            #expect(stopped.documents?.contains { $0.id == docs.last } == false)
            #expect(stopped.documents?.contains { $0.id == docs.first } == true)
            #expect(await provider.plans == 1)
            #expect(await provider.workers.isEmpty)
            #expect(await provider.answers == 0)
            let calls = stopped.context.calls.values
            #expect(calls.count == 1 && calls.first?.purpose == .lookup && calls.first?.subagent == nil)
            #expect(stopped.app.chats.first?.messages.map(\.role) == [.user])
            return
        }
        if scenario == .workerLimit || scenario == .coordinatorLimit ||
           scenario == .workerBudget || scenario == .coordinatorBudget {
            let status = await runtime.run()
            try #require(status == .waiting)
            let waiting = await service.store.snapshot()
            let handed = waiting.context.calls.filter { $0.value.dispatchedAt != nil }
            let total = switch scenario {
            case .workerBudget: 1
            case .coordinatorBudget, .workerLimit: 2
            default: 3
            }
            #expect(await provider.calls == total)
            #expect(handed.count == total && handed.values.allSatisfy { $0.purpose == .lookup })
            #expect(handed.values.filter { $0.subagent?.id != nil }.count == (scenario == .workerBudget ? 0 : 1))
            if scenario == .workerBudget || scenario == .coordinatorBudget {
                #expect(handed.values.allSatisfy { $0.receivedAt != nil })
                #expect(waiting.app.metrics.inputTokens == total * 41)
                #expect(waiting.app.metrics.outputTokens == total * 12)
                #expect(await provider.coordination == 0)
            }
            #expect(waiting.app.chats.first?.messages.map(\.role) == [.user])
            #expect(try await service.store.claimQueuedReply() == nil)
            let reopened = try await Self.open(host, window: window)
            #expect(try await reopened.store.claimQueuedReply() == nil)
            let after = await reopened.store.snapshot()
            #expect(Set(after.context.calls.keys) == Set(handed.keys))
            if scenario == .workerBudget || scenario == .coordinatorBudget {
                let journal = try await reopened.taskProgress(id, after: 0, deviceID: peer)
                let summary = try #require(journal.summary)
                #expect(summary.reason == .limit && summary.status == .waiting)
                let children = try #require(summary.subagents)
                try #require(children.count == count)
                if scenario == .workerBudget {
                    #expect(children.allSatisfy {
                        $0.modelCalls == 0 && $0.inputTokens == nil && $0.outputTokens == nil
                    })
                } else {
                    let worker = children[0]
                    #expect(worker.stage == .completed && worker.modelCalls == 1)
                    #expect(worker.inputTokens == 41 && worker.outputTokens == 12)
                }
            }
            return
        } else if scenario == .lost {
            // Stop the process after both handoffs, with neither response known.
            try await withThrowingTaskGroup(of: WorkStatus.self) { group in
                group.addTask { await runtime.run() }
                try await provider.waitForPending(2)
                group.cancelAll()
                let status = try await group.next()
                #expect(status == .cancelled)
            }
            let before = await service.store.snapshot()
            let pending = before.context.calls.filter { $0.value.subagent?.id != nil }
            try #require(pending.count == 2 && pending.values.allSatisfy { $0.dispatchedAt != nil && $0.receivedAt == nil })
            let reopened = try await Self.open(host, window: window)
            let journal = try await reopened.taskProgress(id, after: 0, deviceID: peer)
            let row = try #require(journal.summary)
            try #require(row.status == .waiting && row.reason == .deliveryUnknown)
            let stopped = try #require(row.subagents)
            #expect(stopped.count == 2 && stopped.allSatisfy {
                $0.sentToCloud == true && $0.modelCalls == 1 && $0.inputTokens == nil && $0.outputTokens == nil
            })
            do {
                _ = try await reopened.resumeTask(id, after: row.sequence, deviceID: peer)
                let attempt = try #require(try await reopened.store.claimQueuedReply())
                let retry = ModelGateway(host: host, store: reopened.store, chatGPT: reopened.chatGPT,
                                         localModels: reopened.localModels, client: client)
                let status = await AgentRuntime(attempt, gateway: retry, notifications: ReplyNotifications(),
                                                registry: registry, useLoop: true).run()
                #expect(status == .waiting)
            } catch let refusal as Abort {
                #expect(refusal.status == .conflict)
                #expect(try await reopened.store.claimQueuedReply() == nil)
            }
            let after = await reopened.store.snapshot()
            #expect(Set(after.context.calls.keys) == Set(before.context.calls.keys))
            #expect(after.app.chats.first?.messages.map(\.role) == [.user])
            #expect(await provider.calls == 3)
            return
        } else if scenario == .reopen || scenario == .checkReopen {
            // Clean boundary after worker settlement but before primary dispatch.
            let prepared = TurnPreparation(claim: claim, gateway: gateway, registry: registry, clock: .init(), useLoop: true)
            _ = try await prepared.prepare(model, state: admitted)
            let before = await service.store.snapshot()
            try #require(before.context.calls.values.allSatisfy { $0.purpose == .lookup && $0.receivedAt != nil })
            let done = try await service.store.subagents(claim)
            try #require(done.map(\.stage) == [.completed, .completed])
            let reopened = try await Self.open(host, window: window)
            let journal = try await reopened.taskProgress(id, after: 0, deviceID: peer)
            let waiting = try #require(journal.summary)
            try #require(waiting.status == .waiting && waiting.subagents == done)
            let originalLibrary: LocalModelLibrary
            if route == .mlx {
                // The synthetic installation lives outside the host model cache.
                // Reopening must not substitute another profile or repeat a worker.
                do {
                    _ = try await reopened.resumeTask(id, after: waiting.sequence, deviceID: owner)
                    Issue.record("A missing model must not resume the task")
                } catch let error as Abort {
                    #expect(error.status == .conflict)
                    #expect(error.reason.contains("original model is unavailable"))
                }
                let blocked = await reopened.store.snapshot()
                #expect(Set(blocked.context.calls.keys) == Set(before.context.calls.keys))
                #expect(try await reopened.store.claimQueuedReply() == nil)
                let (restored, installed) = try await Self.start(route, service: reopened, owner: owner,
                                                                  root: root, window: window, useDefault: useDefault)
                try #require(restored.id == model.id && restored.model == model.model)
                try #require(restored.contextLength == model.contextLength)
                originalLibrary = installed
            } else {
                originalLibrary = reopened.localModels
            }
            _ = try await reopened.resumeTask(id, after: waiting.sequence, deviceID: owner)
            let attempt = try #require(try await reopened.store.claimQueuedReply())
            try #require(attempt.run.id == id && attempt.owner.attemptID != claim.owner.attemptID)
            let retry = ModelGateway(host: host, store: reopened.store, chatGPT: reopened.chatGPT,
                                     localModels: originalLibrary, client: client)
            let status = await AgentRuntime(attempt, gateway: retry, notifications: ReplyNotifications(),
                                            registry: registry, useLoop: true).run()
            try #require(status == .completed)
            let after = await reopened.store.snapshot()
            let delta = after.context.calls.filter { before.context.calls[$0.key] == nil }
            #expect(delta.count == 1 && delta.values.first?.purpose == .reply)
            #expect(Set(before.context.calls.keys).isSubset(of: Set(after.context.calls.keys)))
            final = reopened
        } else {
            let status = await runtime.run()
            try #require(status == .completed)
            final = service
        }
        let end = await final.store.snapshot()
        try end.validateSubagentCalls()
        let page = try await final.taskProgress(id, after: 0, deviceID: peer)
        let completed = try #require(page.summary)
        let expected = switch scenario {
        case .display, .finishDisplay: Self.plainWithReferences
        case .crowded: Self.partial
        case .generating: Self.generated
        case .stalled: Self.timedOut
        case .rejectedQuote, .cancelChild, .deniedGoal, .checkCustomGoal: Self.unavailable
        case .keepFailedReports, .mixedRepair, .repairBudget: Self.incomplete
        default: Self.answer
        }
        #expect(completed.status == .completed)
        #expect(end.app.chats.first?.messages.map(\.text) == [Self.question, expected])
        let rows = end.context.calls.values
        let dispatched = await provider.calls
        #expect(rows.count == dispatched)
        #expect(rows.allSatisfy { $0.taskID == id && $0.modelID == model.id && $0.dispatchedAt != nil })
        #expect(end.app.metrics.requests == rows.filter { $0.receivedAt != nil }.count)
        #expect(end.app.metrics.inputTokens == rows.compactMap(\.inputTokens).reduce(0, +))
        #expect(end.app.metrics.outputTokens == rows.compactMap(\.outputTokens).reduce(0, +))
        #expect(rows.filter { $0.purpose == .reply }.count == 1)
        #expect(await provider.answers == 1)
        #expect(await provider.plans == scenario.expectedPlans)
        if scenario.requestsCorrection && !scenario.noWorkers {
            // Two plans, two workers and one final. A wait issued while a
            // peer is in flight returns one newly settled inbox, never a poll.
            let settled = await provider.settledCounts
            if route == .mlx || (route == .api && scenario == .checkCorrection) {
                #expect(settled == [2])
            } else {
                #expect(settled == [2] || settled == [1, 2])
            }
            let rounds = rows.compactMap { $0.subagent }.filter { $0.id == nil }.map(\.round).sorted()
            #expect(rounds == settled.indices.map { $0 + 1 })
            #expect(await provider.coordination == settled.count)
            #expect(rows.count == 5 + settled.count && rows.allSatisfy { $0.receivedAt != nil })
            #expect(rows.filter { $0.purpose == .lookup && $0.subagent == nil }.count == 2)
            // The spawn notification carries the preceding reason while
            // the corrected parent checkpoint is being committed. Count
            // decisions by phase and verify the gap predates all workers.
            let rejected = page.events.filter { $0.phase == .gap && $0.reason == .invalidLookup }
            try #require(rejected.count == 1 && rejected[0].subagents == nil)
            let spawned = try #require(page.events.first { $0.subagents != nil })
            #expect(spawned.sequence > rejected[0].sequence && spawned.phase == .searching)
            #expect(spawned.subagents?.map(\.stage) == [.queued, .queued])
            #expect(page.events.filter { $0.sequence > spawned.sequence }.allSatisfy { $0.reason != .invalidLookup })
        }
        let publicData = String(decoding: try AppJSON.encoder().encode(page), as: UTF8.self)
        #expect(!publicData.contains("Finding-") && !publicData.contains("Orchid"))
        #expect(!publicData.contains("ForgedFinding") && !publicData.contains("unframed-rejected-finding"))
        if scenario.noWorkers {
            let proposals = scenario.expectedPlans
            #expect(rows.count == proposals + 1 && rows.allSatisfy { $0.subagent == nil && $0.receivedAt != nil })
            #expect(rows.filter { $0.purpose == .lookup }.count == proposals)
            #expect(completed.subagents == nil && page.events.allSatisfy { $0.subagents == nil })
            #expect(await provider.workers.isEmpty)
            #expect(await provider.coordination == 0)
            let invalid = page.events.contains { $0.phase == .gap && $0.reason == .invalidLookup }
            #expect(invalid == (scenario != .direct && scenario != .display))
            return
        }
        let children = try #require(completed.subagents)
        let sent = await provider.workers
        let assignments = provider.assignments
        try #require(children.count == assignments && sent.count == assignments - (scenario.deniesFirstGoal ? 1 : 0))
        #expect(children.compactMap(\.sourceOrdinal) == (0..<assignments).map { $0 % count + 1 })
        #expect(children.allSatisfy { $0.continuing && $0.local == (route == .mlx) && $0.source == .document })
        for (index, child) in children.enumerated() {
            let handoffs = rows.filter { $0.subagent?.id == child.id }
            if scenario.deniesFirstGoal && index == 0 {
                #expect(child.stage == .cancelled && child.round == 1 && child.modelCalls == 0)
                #expect(handoffs.isEmpty && sent[index] == nil)
                #expect(!publicData.contains("CrossCopy-Elm-29"))
                continue
            }
            let rounds = Array(1...scenario.lastRound(index))
            #expect(sent[index] == rounds)
            #expect(handoffs.compactMap { $0.subagent?.round }.sorted() == rounds)
            #expect(child.modelCalls == handoffs.count && child.round == rounds.last)
            let cancelled = scenario == .cancelChild && index == 1
            let rejected = (scenario == .rejectedQuote && index == 1) ||
                scenario.failedReport(index, round: child.round)
            let stage: SubagentProgress.Stage = scenario == .stalled ? .timedOut :
                cancelled ? .cancelled : rejected ? .failed : .completed
            #expect(child.stage == stage)
            if rejected { #expect(child.failure == .unverified) }
            if scenario.checksReportCorrection {
                #expect(child.continuation == (scenario.corrected(index) ? .followUp : nil))
                if !rejected { #expect(child.failure == nil) }
                if scenario.failedReport(index, round: 1) {
                    let events = page.events.compactMap { $0.subagents?.first { $0.id == child.id } }
                    let failed = try #require(events.firstIndex {
                        $0.round == 1 && $0.stage == .failed && $0.failure == .unverified
                    })
                    #expect(events[failed].modelCalls == 1)
                    if scenario.sendsCorrection {
                        let queued = try #require(events.firstIndex { $0.round == 2 && $0.stage == .queued })
                        #expect(queued > failed && events[queued].continuation == .followUp)
                    }
                }
            }
            if cancelled { #expect(child.sentToCloud == true) }
            let interrupted = cancelled || scenario == .stalled
            #expect(handoffs.allSatisfy { ($0.receivedAt == nil) == interrupted })
            if route == .api || interrupted {
                #expect(child.inputTokens == nil && child.outputTokens == nil)
            } else {
                #expect(child.inputTokens == 41 * rounds.count && child.outputTokens == 12 * rounds.count)
            }
        }
        if scenario == .mixedDisplay {
            #expect(await provider.coordination == 3)
        }
        if scenario == .extended {
            #expect(rows.filter { $0.subagent?.id != nil }.count == 9)
            #expect(await provider.coordination >= 6)
            #expect(clock.now() - started == .seconds(165))
        }
        if scenario.checksReportCorrection {
            let choices = scenario == .repeatBadReport ? 3 : scenario == .keepFailedReports ? 0 : 1
            #expect(await provider.correctionChoices == choices)
            let coordinators = await provider.coordination
            #expect(coordinators > 0 && rows.allSatisfy { $0.receivedAt != nil })
            let corrections = (0..<assignments).reduce(0) { $0 + scenario.lastRound($1) - 1 }
            #expect(rows.count == 2 + coordinators + assignments + corrections)
            if scenario == .lateQuote {
                let expected = route == .subscription ? 3 : 2
                #expect(coordinators == expected && rows.count == 5 + expected)
            }
            if scenario == .repairBudget {
                #expect(dispatched == 4 && coordinators == 1)
                #expect(end.app.metrics.inputTokens == 4 * 41 && end.app.metrics.outputTokens == 4 * 12)
            }
        }
        if scenario == .generating || scenario == .stalled {
            let active = scenario == .generating
            #expect(clock.now() - started == .seconds(active ? 210 : 131))
            #expect(await provider.coordination == (active ? 1 : 0))
            #expect(dispatched == (active ? 4 : 3))
            #expect(end.app.metrics.requests == (active ? 4 : 2))
            #expect(end.app.metrics.inputTokens == (active ? 4 : 2) * 41)
            #expect(end.app.metrics.outputTokens == (active ? 4 : 2) * 12)
        }
    }

    @Test(arguments: [Scenario.generating, .stalled])
    func localProgressExtendsOnlyTheActiveGeneration(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .mlx)
    }

    @Test(arguments: Route.allCases)
    func syntheticAPIObserverPairsEachDecisionAndReplyExactlyOnce(_ route: Route) async throws {
        let events = Mutex<[UUID: [Bool]]>([:])
        try await ModelGateway.$observeAPI.withValue({ id, frame, limit, answer in
            #expect(ModelGateway.currentCallID == id)
            #expect(frame.currentMessage.text == Self.question && limit == nil)
            events.withLock { $0[id, default: []].append(answer != nil) }
        }) {
            try await exercise(.direct, route: route, window: 32_768)
        }
        let pairs = events.withLock { $0 }
        #expect(pairs.count == (route == .api ? 2 : 0))
        #expect(pairs.values.allSatisfy { $0 == [false, true] })
        #expect(ModelGateway.currentCallID == nil)
    }

    @Test(arguments: Route.allCases, [Scenario.direct, .invalid, .solo, .headlessSolo, .invalidAgain])
    func noWorkerStarted(_ route: Route, _ scenario: Scenario) async throws {
        try await exercise(scenario, route: route, window: 32_768)
    }

    @Test(arguments: [Scenario.remap, .mapTwice, .badMap, .finishDisplay, .mixedDisplay])
    func documentChoicesStayBoundToThisProposal(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .mlx, window: 32_768)
    }

    @Test(arguments: [Route.api, .subscription])
    func unadvertisedDocumentShorthandCannotReplaceThePublishedProtocol(_ route: Route) async throws {
        try await exercise(.checkNotOffered, route: route, window: 32_768)
    }

    @Test(arguments: [Scenario.checkBatch, .checkEach, .checkReverse, .checkReopen, .checkCorrection, .checkMixed, .checkUnknown, .checkWithoutGrant])
    func documentIDsAreAtomicAndRestoreOnlySettledWorkers(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .mlx, window: 32_768)
    }

    @Test(arguments: [Scenario.revokedDuringGroup, .groupWithoutGrant])
    func unavailableGroupNeverStartsTheRemainingDocument(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .mlx, window: 32_768)
    }

    @Test(arguments: [Scenario.deniedGoal, .checkCustomGoal])
    func mappedCheckCannotForwardASiblingFactOrCancelItsPeer(_ scenario: Scenario) async throws {
        let results = Mutex<[Int: String]>([:])
        try await SubagentProtocol.$observeValidation.withValue({ _, ordinal, round, reason in
            #expect(round == 1)
            results.withLock { $0[ordinal] = reason }
        }) {
            try await exercise(scenario, route: .mlx)
        }
        let checked = results.withLock { $0 }
        #expect(checked == [1:"goalDenied", 2:"accepted"])
    }

    @Test(arguments: [Scenario.checkEach, .checkReverse, .checkReopen, .checkCorrection, .lateQuote, .checkCustomGoal,
                      .revokedDuringGroup, .groupWithoutGrant])
    func apiEachRequiresTheLiveDocumentGrantAndKeepsReportsBound(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .api, window: 32_768)
    }

    @Test(arguments: [Route.mlx, .subscription])
    func lateReportCanBeCorrectedAfterWaitOrSerialGeneration(_ route: Route) async throws {
        try await exercise(.lateQuote, route: route, window: 32_768)
    }

    @Test func displayChoiceIsAnAnswerWithoutChecks() async throws {
        try await exercise(.display, route: .mlx)
    }

    @Test func mappedDocumentsDispatchOnlyAfterAnEntireFreshProposal() async throws {
        let events = Mutex<[UUID: Int]>([:])
        try await SubagentProtocol.$observeValidation.withValue({ id, ordinal, round, reason in
            #expect(round == 1 && reason == "accepted")
            events.withLock { values in
                #expect(values[id] == nil)
                values[id] = ordinal
            }
        }) {
            try await exercise(.corrected, route: .mlx, window: 32_768)
        }
        let dispatched = events.withLock { $0.values.sorted() }
        #expect(dispatched == [1, 2])
    }

    @Test(arguments: Route.allCases, [Scenario.corrected, .duplicateKey, .trailingComma])
    func correctionChargesTheMalformedProposalWithoutStartingIt(_ route: Route, _ scenario: Scenario) async throws {
        try await exercise(scenario, route: route)
    }

    @Test(arguments: Route.allCases)
    func selectedModelAndIndependentEvidence(_ route: Route) async throws {
        try await exercise(.extended, route: route)
    }

    @Test(arguments: Route.allCases, [Scenario.repairReports, .repairEnvelope, .repeatBadReport])
    func eachRejectedReportRequiresAnExplicitNewCorrection(_ route: Route, _ scenario: Scenario) async throws {
        try await exercise(scenario, route: route)
    }

    @Test(arguments: [Scenario.keepFailedReports, .mixedRepair, .repairBudget])
    func correctionNeedsAValidChoiceAndBudget(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .subscription)
    }

    @Test func correctionDoesNotChangeLegacyCommands() throws {
        let command = #"{"correct":[1,2]}"#
        #expect(throws: SubagentProtocol.Invalid.self) {
            try SubagentProtocol.instruction(command, local: false, continuing: false)
        }
        for invalid in [#"{"correct":[1,1]}"#, #"{"correct":[0]}"#, #"{"correct":[]}"#,
                        #"{"correct":[1.0]}"#, #"{"correct":[1],"follow":[]}"#] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                try SubagentProtocol.instruction(invalid, local: false, continuing: true)
            }
        }
    }

    @Test(arguments: [Route.mlx, .subscription])
    func largeInboxRetainsCompleteReportsAndOriginals(_ route: Route) async throws {
        try await exercise(.crowded, route: route)
    }

    @Test func unconfiguredLocalWindowUsesInstalledVariantForReports() async throws {
        try await exercise(.crowded, route: .mlx, useDefault: true)
    }

    @Test(arguments: [Scenario.workerLimit, .coordinatorLimit])
    func quotaResponseStopsBeforeMoreHandoffs(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .api)
    }

    @Test(arguments: [Scenario.workerBudget, .coordinatorBudget])
    func explicitBudgetPreventsUnfundedDispatch(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .subscription)
    }

    @Test(arguments: [Scenario.cancelChild, .rejectedQuote, .reopen, .lost])
    func settlementAndRecovery(_ scenario: Scenario) async throws {
        try await exercise(scenario, route: .subscription, window: 32_768)
    }
}
#endif
