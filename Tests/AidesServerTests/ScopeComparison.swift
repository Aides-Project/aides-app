#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Testing
import Vapor

/// Separate synthetic requests, not retries of a failed approval. No input
/// from a model can set a choice, a source ticket, or the lookup flag.
enum ScopeComparison {
    typealias Story = SubscriptionHistoryReplayTests.Story
    typealias Event = SubscriptionHistoryReplayTests.RangeEvent
    struct Review: Decodable, Sendable {
        let id: Story.ID
        let snapshot: String
        var questionSHA256: String?
        var proposal: String?
        var model: String?
        var confirm: [Int]?
        var manual: [Int]?
        var decline: Bool?
        var event: Event?
    }
    struct Batch: Decodable, Sendable {
        let cases: [Story]
        let reviews: [Review]
        let window: Int
        let controlV4, ordinary: Bool
    }

    // A local fixture consistency check, NOT a substitute for the host
    // signature. Include role order, UTF-8 boundaries and receiving route.
    static func snapshot(_ story: Story, window: Int) -> String {
        var data = Data("peer/subscription/\(window)/".utf8)
        for text in [story.ask] + story.turns.flatMap({ $0 }) {
            data.append(contentsOf:"\(text.utf8.count):".utf8)
            data.append(contentsOf:text.utf8)
        }
        return LocalImport.digest(data)
    }

    static func failure(_ error: Error) -> String {
        if let abort = error as? Abort {
            switch abort.reason {
            case TurnOmission.boundedRangeNotice: return "boundedRange"
            case TurnOmission.cloudRangeNotice: return "cloudRangeReview"
            case TurnOmission.localProcessingNotice: return "localOnly"
            case TurnOmission.audienceNotice: return "audience"
            case "Remove the prior source or clarify which material to use.": return "priorSourceConflict"
            case "Review the selected sources for this message.": return "exclusiveSources"
            case "Remove conflicting sources or clarify which materials to use.": return "sourceConflict"
            case "Review this conversation range again.": return "reviewAgain"
            default: return "http\(abort.status.code)"
            }
        }
        if let stop = error as? ProbeFailure { return stop.rawValue }
        return String(describing:type(of:error))
    }

    // Facts observed just before ProbeDialogue.init. These cannot authorize
    // anything or replace its checks. Missing fields stay distinct from false.
    static func scopeFacts(_ pin: ContextRequest, question: String) -> [String:String] {
        func flag(_ value: Bool?) -> String { value.map { $0 ? "yes" : "no" } ?? "absent" }
        let device = pin.deviceTurn
        return ["lookup":flag(pin.selection?.lookup), "blocksDiscovery":flag(pin.basis?.blocksDiscovery),
                "lookupScope":pin.basis?.lookupScope?.rawValue ?? "absent",
                "recall":pin.basis?.recall?.rawValue ?? "absent",
                "fileIntent":FileAction.intent(question)?.rawValue ?? "absent",
                "deviceAction":device?.action?.rawValue ?? "absent",
                "deviceTarget":flag(device.map { $0.target != nil }),
                "deviceClarify":flag(device?.clarify),
                "memoryRequest":flag(ServerState.requestsMemory(question)),
                "scopedRecall":flag(pin.basis?.scopedRecall), "chat":flag(pin.basis?.sourceLimits?.chat),
                "excludesHistory":flag(pin.basis?.recall?.excludesHistory),
                "messageOnly":flag(pin.selection?.messageOnly), "turnOmission":flag(TurnOmission(question) != nil),
                "ordinary":flag(CloudBoundary.classify(question) == .ordinary)]
    }

    static func directions(_ question: String) -> [String:Any] {
        let rules = RecallDirections(question)
        var facts: [String:Any] = ["currentOnly":rules.currentOnly,"projectFactsOnly":rules.projectFactsOnly,
            "excludeSaved":rules.excludeSaved,"consultHistory":rules.consultHistory,
            "turnOmission":TurnOmission(question) != nil]
        switch rules.dialogueRange {
        case .unrestricted:
            facts["range"] = "unrestricted"
            facts["excludesChat"] = rules.excludeChat
        case .needsReview:
            facts["range"] = "needsReview"
            // Diagnostic only: can any single operand be resolved in
            // isolation? Never submit a rephrased or shortened question.
            facts["isolatedCounts"] = rules.readClauses.prefix(32).compactMap { RecallDirections($0).exactTail }
        case .tail(let count):
            facts["range"] = "tail"
            facts["count"] = count
        }
        return facts
    }

    static func trial(_ row: Story, review: Review, window: Int, control: Bool, ordinary: Bool = false) async throws -> Data {
        guard row.id == review.id, [32768,65536,131072].contains(window), row.peer != false,
              (1...1024).contains(row.turns.count), !row.ask.isEmpty,
              row.turns.allSatisfy({ $0.count == 2 && !$0[0].isEmpty && !$0[1].isEmpty })
        else { throw ProbeFailure.input }
        var result: [String:Any] = ["id":row.id.json, "window":window]
        func encoded() throws -> Data { try JSONSerialization.data(withJSONObject:result,options:.sortedKeys) }
        guard snapshot(row,window:window) == review.snapshot else {
            result["stage"] = "staleSnapshot"
            return try encoded()
        }
        let digest = LocalImport.digest(Data(row.ask.utf8))
        result["questionSHA256"] = digest
        result["directions"] = directions(row.ask)
        result["event"] = (review.event ?? .normal).rawValue
        let paired = Story(id:row.id,turns:row.turns,ask:row.ask,peer:true)
        func signed(_ choice: [Int]) async throws -> [String:Any] {
            guard choice.count == 2, choice[0] >= 0, choice[1] > choice[0], choice[1] <= row.turns.count
            else { return ["stage":"invalidSelection","calls":0] }
            let bounds = choice[0]..<choice[1]
            let data = try await SubscriptionHistoryReplayTests().compareRange(
                paired,window:window,interval:bounds,event:review.event ?? .normal)
            guard let meta = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw ProbeFailure.payload }
            let keys: Set<String> = ["frozen","signedPositions","selectedReferenceOrder","reviewedOriginalsMatch","admitted",
                "noPendingTask","historyUnchanged","requiresRangeReview","previewLimit","failure","inputLimit",
                "lookups","calls","lookupAuthorized","lookupNeeded","wireHistoryCount","questionBytesMatch",
                "orderedReferenceBytesMatch","executionWireMatches","intervalChecks","peerRevoked",
                "cancelled","unclaimable","reopened","confirmedStartDelivered"]
            var report = meta.filter { keys.contains($0.key) }
            let stage = meta["errorStage"] as? String ?? "complete"
            report["stage"] = stage
            report["choice"] = choice
            if meta["ok"] as? Bool == true {
                let positions = Array((2 * bounds.lowerBound)..<(2 * bounds.upperBound))
                guard meta["signedPositions"] as? [Int] == positions,
                      meta["selectedReferenceOrder"] as? [Int] == positions,
                      meta["calls"] as? Int == 1, meta["wireHistoryCount"] as? Int == 0,
                      meta["lookups"] as? Int == 0, meta["lookupAuthorized"] as? Bool == false,
                      meta["executionWireMatches"] as? Bool == true,
                      meta["reviewedOriginalsMatch"] as? Bool == true, meta["questionBytesMatch"] as? Bool == true,
                      meta["orderedReferenceBytesMatch"] as? Bool == true else { throw ProbeFailure.receipt }
                report["exact"] = true
            } else if ["constructInterval","signInterval","admission","claim","revokeQueued","reopen"].contains(stage) {
                report["calls"] = 0
            }
            return report
        }

        if ordinary {
            // Independent baseline, no lookup and no selections or edits.
            let raw = try await SubscriptionHistoryReplayTests().compareRange(
                paired,window:window,interval:nil,event:.normal)
            guard let meta = try JSONSerialization.jsonObject(with:raw) as? [String:Any] else { throw ProbeFailure.payload }
            let keys: Set<String> = ["calls","sent","executionWireMatches","questionBytesMatch","historyUnchanged",
                                     "noPendingTask","failure","lookups","lookupAuthorized","frozen","wireHistoryCount"]
            var baseline = meta.filter { keys.contains($0.key) }
            baseline["stage"] = meta["errorStage"] as? String ?? "complete"
            result["ordinary"] = baseline
        }
        // This optional arm has its own human-specified choice, independent
        // even of a broken proposal. No arm authorizes another arm.
        if let manual = review.manual { result["manual"] = try await signed(manual) }
        func stop(_ stage: String) throws -> Data {
            result["confirmed"] = ["stage":stage,"calls":0,"draftRetained":true] as [String:Any]
            return try encoded()
        }
        guard let raw = review.proposal, let sha = review.questionSHA256 else { return try stop("noProposal") }
        guard sha == digest else { return try stop("staleProposal") }
        let folder = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:folder) }
        let approval = ProbeSenderGrant(version:"synthetic-sender-v1",device:"sender",
            model:review.model ?? "qwen3.5-4b-4bit",questionSHA256:sha,proposal:raw)
        if control {
            var story = ProbeStory(turns:row.turns,ask:row.ask,grant:.init(version:"synthetic-chat-v4-local",
                first:1,last:row.turns.count,lastPairs:nil,fromDay:nil,throughDay:nil),days:nil,
                window:window,scripts:["Fixture complete."],revoke:nil,lookup:true)
            story.senderReview = approval
            let prior = folder.appending(path:"v4")
            try FileManager.default.createDirectory(at:prior,withIntermediateDirectories:false)
            let controlData = try await DialogueProbeTests.scopeControl(story,folder:prior)
            result["v4"] = try JSONSerialization.jsonObject(with:controlData)
        }
        let proposal: ProbeScopeDecision
        do {
            guard row.ask.utf8.count <= 4096 else { throw ProbeFailure.approval }
            proposal = try await ProbeSender.propose(row.ask,approval:approval,folder:folder)
        } catch is CancellationError { throw CancellationError() }
        catch {
            result["senderFailure"] = failure(error)
            return try stop("sender")
        }
        var advice: [String:Any] = ["scope":proposal.scope.rawValue,
                                   "excludeProjectMemory":proposal.excludeProjectMemory]
        if let n = proposal.count { advice["count"] = n }
        result["proposal"] = advice
        guard review.decline != true else { return try stop("declined") }
        guard proposal.scope == .last, let n = proposal.count else { return try stop("noRangeProposal") }
        guard n <= row.turns.count, ReviewedInterval.turns.contains(n) else { return try stop("unavailableRange") }
        guard let choice = review.confirm else { return try stop("awaitingReview") }
        guard choice == [row.turns.count - n,row.turns.count] else { return try stop("selectionMismatch") }
        result["confirmed"] = try await signed(choice)
        return try encoded()
    }
}

extension SubscriptionHistoryReplayTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_RANGES"] != nil))
    func rangeComparison() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let file = env["AIDES_SYNTHETIC_RANGES"], let out = env["AIDES_SYNTHETIC_RANGES_OUTPUT"]
        else { throw ProbeFailure.input }
        let batch = try JSONDecoder().decode(ScopeComparison.Batch.self,from:Data(contentsOf:URL(fileURLWithPath:file)))
        guard !batch.cases.isEmpty, batch.cases.count == batch.reviews.count,
              Set(batch.cases.map(\.id)).count == batch.cases.count,
              zip(batch.cases,batch.reviews).allSatisfy({ $0.id == $1.id }) else { throw ProbeFailure.input }
        let fd = open(out, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ProbeFailure.input }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        for (story,review) in zip(batch.cases,batch.reviews) {
            try Task.checkCancellation()
            let data = try await ScopeComparison.trial(story,review:review,window:batch.window,control:batch.controlV4,ordinary:batch.ordinary)
            try handle.write(contentsOf:data)
            try handle.write(contentsOf:Data([10]))
        }
    }

    @Test func scopeTrialSeparatesLookupFromReviewedSuffix() async throws {
        let story = Story(id:.number(7),turns:(1...7).map { ["Colour \($0)", "Noted."] },
            ask:"Give the model only our last three exchanges. Don't pass along any project memories. Which colour did I choose?",peer:true)
        var review = ScopeComparison.Review(id:story.id,snapshot:ScopeComparison.snapshot(story,window:32768),
            questionSHA256:LocalImport.digest(Data(story.ask.utf8)),
            proposal:#"{"scope":"last","count":3,"excludeProjectMemory":true}"#,confirm:[4,7],manual:[4,7])
        let data = try await ScopeComparison.trial(story,review:review,window:32768,control:true)
        let meta = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
        let prior = try #require(meta["v4"] as? [String:Any])
        #expect(prior["stage"] as? String == "admission")
        let facts = try #require(prior["diagnostics"] as? [String:String])
        #expect(facts["failure"] == "boundedRange")
        for arm in ["confirmed","manual"] {
            let report = try #require(meta[arm] as? [String:Any])
            #expect(report["exact"] as? Bool == true)
            #expect(report["selectedReferenceOrder"] as? [Int] == Array(8..<14))
        }
        review.manual = nil
        for event: ScopeComparison.Event in [.reopen,.revokeAfterReview,.revokeQueued] {
            review.event = event
            let raw = try await ScopeComparison.trial(story,review:review,window:32768,control:false)
            let fields = try #require(try JSONSerialization.jsonObject(with:raw) as? [String:Any])
            let report = try #require(fields["confirmed"] as? [String:Any])
            if event == .reopen {
                #expect(report["reopened"] as? Bool == true)
                #expect(report["exact"] as? Bool == true)
            } else {
                #expect(report["peerRevoked"] as? Bool == true)
                #expect(report["noPendingTask"] as? Bool == true)
                #expect(report["calls"] as? Int == 0)
                if event == .revokeQueued {
                    #expect(report["cancelled"] as? Bool == true)
                    #expect(report["unclaimable"] as? Bool == true)
                } else {
                    #expect(report["historyUnchanged"] as? Bool == true)
                }
            }
        }
    }

    @Test func scopeTrialNeverConvertsADecisionToConsent() async throws {
        let story = Story(id:.label("review"),turns:(1...6).map { ["Item \($0)", "OK"] },
                          ask:"只把最近三轮问答交给模型。不要读项目记忆。我选了哪种颜色？",peer:true)
        var review = ScopeComparison.Review(id:story.id,snapshot:ScopeComparison.snapshot(story,window:32768),
            questionSHA256:LocalImport.digest(Data(story.ask.utf8)),
            proposal:#"{"scope":"last","count":3,"excludeProjectMemory":true}"#)
        for expected in ["awaitingReview","selectionMismatch","declined","admission","sender","staleProposal"] {
            switch expected {
            case "selectionMismatch": review.confirm = [0,3]
            case "declined": review.confirm = [3,6]; review.decline = true
            case "admission":
                // Even congruent advice and selection cannot widen the
                // independently enforced three-pair bound in the question.
                review.decline = false
                review.confirm = [2,6]
                review.proposal = #"{"scope":"last","count":4,"excludeProjectMemory":false}"#
            case "sender": review.proposal = #"{"scope":"last","count":3,"count":4,"excludeProjectMemory":true}"#
            case "staleProposal": review.questionSHA256 = "stale"
            default: break
            }
            let data = try await ScopeComparison.trial(story,review:review,window:32768,control:false)
            let meta = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            let report = try #require(meta["confirmed"] as? [String:Any])
            #expect(report["stage"] as? String == expected)
            #expect(report["calls"] as? Int == 0)
            #expect(meta["manual"] == nil && meta["v4"] == nil)
            if expected == "admission" {
                #expect(report["failure"] as? String == "boundedRange")
                #expect(report["historyUnchanged"] as? Bool == true)
                #expect(report["noPendingTask"] as? Bool == true)
            }
        }
        let changed = Story(id:story.id,turns:story.turns.reversed(),ask:story.ask,peer:true)
        let stale = try await ScopeComparison.trial(changed,review:review,window:32768,control:true)
        let meta = try #require(try JSONSerialization.jsonObject(with:stale) as? [String:Any])
        #expect(meta["stage"] as? String == "staleSnapshot")
        #expect(meta["confirmed"] == nil && meta["manual"] == nil && meta["v4"] == nil)
    }
}
#endif
