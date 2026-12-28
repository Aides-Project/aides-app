import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewScopeTests {
    private func queue(_ count: Int, in f: OperationFixture, titles: [String] = []) async throws -> [UUID] {
        var ids = [UUID]()
        for index in 0..<count {
            let id = UUID()
            _ = try await f.service.createChat(.init(title: titles.indices.contains(index) ? titles[index] : "Parcel \(index)", role: .task, projectID: nil,
                                                      areaID: nil, id: id), deviceID: f.owner)
            let input = NewMessage(text: "Private body F507", modelID: f.model.id, approveCloud: false,
                                   cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                   toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await f.service.message(in: id, input: input, deviceID: f.owner)
            ids.append(id)
        }
        return ids
    }

    private func plan(_ text: String, in state: ServerState, by device: UUID, id: UUID,
                      zh: Bool = false) throws -> HomeReplyPlan {
        var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
        action.language = zh ? "zh" : "en"
        action.question = text
        action.conversationID = id
        return try HomeReplyPlan(action, in: state, device: device, now: .now)
    }

    /// Local CPU diagnostic on a copied synthetic state. Timings overlap
    /// (a complete plan already contains the projection and parse).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_SCOPE_COST"] == "1"))
    func measureScopePlanning() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(12, in: f)
        var state = await f.service.store.snapshot()
        var board = state.devices ?? DeviceBoard()
        board.aliases = [DeviceAlias(f.owner, value: "Harbor"), DeviceAlias(f.peer, value: "Cloudberry")]
        state.devices = board
        let devices = [(id: f.owner, name: "Harbor"), (id: f.peer, name: "Cloudberry")]
        let now = Date()
        let id = UUID()
        let source = HomeAgentConversation(id: id)
        let snapshot = try state.homeSnapshot(for: f.owner, now: now, conversationID: id)
        let questions = [
            ("ordinary", "Explain photosynthesis."),
            ("tasks", "Which tasks are queued?"),
            ("origin", "Which queued tasks were started from Harbor?"),
            ("target", "List queued tasks assigned to Cloudberry."),
            ("both", "Which queued tasks from Harbor were assigned to Cloudberry?"),
            ("missing", "Which queued tasks from Harbor were assigned to a laptop?"),
            ("bilingual", "列出从 Harbor 发起、目标设备为 Cloudberry 的排队任务。")
        ]
        for (kind, text) in questions {
            var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
            action.question = text
            action.conversationID = id
            let resolved = state.homeTurn(text, initial: true)
            let prepared = try HomeReplyPlan(action, in: state, device: f.owner, now: now)
            let answer = prepared.answer(interpretation: nil).text
            var results = [String: [Double]]()
            for n in -2..<20 {
                func measure<T>(_ stage: String, _ block: () throws -> T) rethrows {
                    let before = DispatchTime.now().uptimeNanoseconds
                    let value = try block()
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6
                    withExtendedLifetime(value) {}
                    if n >= 0 { results[stage, default: []].append(elapsed) }
                }
                measure("roles") { HomeOriginClause.assignment(text.lowercased(), devices: devices) }
                measure("subject") { HomeListIntent(text, devices: devices) }
                measure("turn") { state.homeTurn(text, initial: true) }
                try measure("snapshot") { try state.homeSnapshot(for: f.owner, now: now, conversationID: id) }
                measure("page") {
                    state.homeOverviewPage(question: text, snapshot: snapshot, conversation: source, device: f.owner,
                                           now: now, parsed: resolved)
                }
                try measure("plan") { try HomeReplyPlan(action, in: state, device: f.owner, now: now) }
                var next = state
                try measure("save") { try prepared.save(answer, in: &next, now: now) }
                var end = state
                try measure("request") {
                    let fresh = try HomeReplyPlan(action, in: end, device: f.owner, now: now)
                    try fresh.save(fresh.answer(interpretation: nil).text, in: &end, now: now)
                }
            }
            for stage in results.keys.sorted() {
                let sample = try #require(results[stage]?.sorted())
                print("HomeScopeCost \(kind) \(stage) n=\(sample.count) median_ms=\((sample[9]+sample[10])/2) p95_ms=\(sample[18])")
            }
        }
    }

    @Test func aTitleCannotSelectTheOperationOrRecoverAnUnrelatedDraft() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let labels = ["Shipping", "起草周报", "再短一点", "Explain why", "Make it shorter", "Draft plans"]
        let chats = try await queue(labels.count, in: f, titles: labels)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let first = try plan("Draft an update about “Shipping”", in: state, by: f.owner, id: id)
        #expect(first.supportsGeneration && first.tasks.map(\.chatID) == [chats[0]])
        try first.save("private draft", in: &state, now: .now, isDraft: true)
        for (index, title) in labels.enumerated().dropFirst() {
            let text = title.first?.isASCII == true ? "Status of “\(title)”?" : "“\(title)”的状态？"
            let asked = try plan(text, in: state, by: f.owner, id: id)
            #expect(asked.tasks.map(\.chatID) == [chats[index]])
            #expect(asked.writing == .none && !asked.supportsGeneration)
            #expect(asked.modelHistory.isEmpty && asked.draft == nil)
            #expect(!asked.answer(interpretation: nil).text.contains("unavailable"))
        }
        let changed = try plan("Make “Draft plans” shorter", in: state, by: f.owner, id: id)
        #expect(changed.tasks.map(\.chatID) == [chats.last!])
        #expect(changed.draft == nil && changed.modelHistory.isEmpty)
    }

    @Test func refiningAPreviousScopeDoesNotRefreshItOrDiscardNewRestrictions() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(9, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let list = try plan("List all tasks", in: state, by: f.owner, id: id)
        #expect(list.page.totalMatches == 9)
        try list.save("list", in: &state, now: .now)
        for question in ["这批里雨林项目有哪些在排队？", "Which of those in project Cloud are queued?"] {
            let narrowed = try plan(question, in: state, by: f.owner, id: id)
            #expect(narrowed.page.focus == .choose && narrowed.tasks.isEmpty)
        }
        let filters = ["这批里有哪些在排队？", "Which of those are queued?"]
        for text in filters {
            let stable = try plan(text, in: state, by: f.owner, id: id)
            #expect(stable.page.totalMatches == 9)
        }
        _ = try await queue(1, in: f)
        let next = try plan("Next page", in: state, by: f.owner, id: id)
        try next.save("continued", in: &state, now: .now)
        for count in ["How many in that entire list?", "What is the overall total?"] {
            let tally = try plan(count, in: state, by: f.owner, id: id)
            #expect(tally.page.totalMatches == 9 && tally.page.countOnly && !tally.supportsGeneration)
        }
        var changed = await f.service.store.snapshot()
        changed.homeAgent = state.homeAgent
        for text in filters {
            let stale = try plan(text, in: changed, by: f.owner, id: id)
            #expect(stale.page.issue == .changed && stale.tasks.isEmpty)
            #expect(stale.page.totalMatches == nil && !stale.supportsGeneration)
        }
        let refreshed = try plan("Refresh the list", in: changed, by: f.owner, id: id)
        #expect(refreshed.page.totalMatches == 10)
    }

    @Test func firstMiddleAndLastPagesAreDisplayOnlyEvenWhenAskedToDraft() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chats = try await queue(17, in: f)
        let initial = await f.service.store.snapshot()
        let local = ModelProfile(name: "Test", kind: .mlx, endpoint: "", model: "fixture",
                                 downloadAvailable: true, contextLength: 512)
        for available in [false, true] {
            var state = initial
            let id = UUID()
            if available {
                state.app.models.append(local)
                state.homeAgent = .init(workspace: try #require(state.workspaceID))
                state.homeAgent?.settings.modelID = local.id
            }
            var displayed = Set<UUID>()
            for (index, query) in ["Explain which tasks are queued", "还有哪些？", "What else?"].enumerated() {
                let current = try plan(query, in: state, by: f.owner, id: id, zh: index == 1)
                #expect((current.model != nil) == available)
                #expect(current.page.totalMatches == 17)
                #expect(current.page.hasMore == (index < 2))
                #expect(current.page.continuation == (index != 0))
                #expect(current.tasks.count == (index == 2 ? 1 : 8))
                #expect(!current.supportsGeneration && current.page.lines(chinese: false, forModel: true).isEmpty)
                let result = current.answer(interpretation: "Unsound ranking")
                #expect(!result.isDraft && !result.text.contains("Unsound ranking") && !result.text.contains("F507"))
                #expect(result.text.contains("17") && result.text.contains(index == 1 ? "本页" : "page"))
                displayed.formUnion(current.tasks.map(\.chatID))
                try current.save(result.text, in: &state, now: .now)
                for text in ["Compare them", "根据这些任务帮我写一份汇总", "Draft a summary of them all"] {
                    let related = try plan(text, in: state, by: f.owner, id: id)
                    #expect(!related.supportsGeneration && related.modelHistory.isEmpty)
                    let denied = related.answer(interpretation: "Draft based on one page")
                    #expect(!denied.isDraft && !denied.text.contains("Draft based on one page"))
                }
            }
            #expect(displayed == Set(chats))
            let total = try plan("How many are there?", in: state, by: f.owner, id: id)
            #expect(total.page.totalMatches == 17 && !total.supportsGeneration)
            let ambiguous = try plan("Draft a summary", in: state, by: f.owner, id: id)
            #expect(!ambiguous.supportsGeneration)
            let several = try plan("Compare the tasks “Parcel 0” and “Parcel 1”", in: state, by: f.owner, id: id)
            #expect(!several.supportsGeneration && several.tasks.isEmpty)
            let one = try plan("第九项呢？", in: state, by: f.owner, id: id)
            try one.save(one.answer(interpretation: nil).text, in: &state, now: .now)
            let noImplicitList = try plan("Compare them", in: state, by: f.owner, id: id)
            #expect(!noImplicitList.supportsGeneration)
            let named = try plan("Explain the status of “Parcel 0”", in: state, by: f.owner, id: id)
            #expect(named.tasks.map(\.chatID) == [chats[0]] && named.page.totalMatches == 1)
            #expect(!named.supportsGeneration && named.answer(interpretation: "Executed").text.contains("Queued"))
            let writing = try plan("Draft an update for “Parcel 0”", in: state, by: f.owner, id: id)
            #expect(writing.supportsGeneration && writing.tasks == named.tasks)
            let small = writing.answer(interpretation: nil, capacityExceeded: true)
            #expect(small.text.contains("narrow") && !small.isDraft)
            let broad = try plan("Draft an update on all queued tasks", in: state, by: f.owner, id: UUID())
            #expect(!broad.supportsGeneration && broad.page.totalMatches == 17)
            let missing = try plan("Draft an update on the task “No such parcel”", in: state, by: f.owner, id: UUID())
            #expect(!missing.supportsGeneration && !missing.answer(interpretation: "fiction").isDraft)
            for chinese in [true, false] {
                let answer = missing.page.answer(chinese: chinese)
                #expect(answer.contains(chinese ? "原对话" : "original chat"))
                #expect(!answer.contains(chinese ? "提供任务名" : "title in quotes"))
                #expect(!answer.contains(chinese ? "仅统计" : "Home only counts"))
            }
        }
    }

    @Test func theFirstInventoryExplainsItsScopeWithoutTestingForHiddenRows() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(1, in: f)
        let state = await f.service.store.snapshot()
        for text in ["List all tasks", "Which are queued?", "这台设备发起的任务有哪些？"] {
            let inventory = try plan(text, in: state, by: f.owner, id: UUID())
            #expect(inventory.page.totalMatches == 1)
            let notice = "仅统计主页可核实的任务"
            #expect(inventory.page.answer(chinese: true).components(separatedBy: notice).count == 2)
            #expect(!inventory.page.lines(chinese: true, forModel: true).joined().contains(notice))
        }
        let proof = try plan("Explain why “Parcel 0” was delivered", in: state, by: f.owner, id: UUID())
        #expect(proof.tasks.count == 1 && !proof.supportsGeneration && proof.page.needsExternalReceipt)
        #expect(proof.answer(interpretation: "Already sent").text.contains("cannot confirm"))
        let detail = try plan("Show task “Parcel 0”", in: state, by: f.owner, id: UUID())
        #expect(!detail.page.answer(chinese: false).contains("Home only counts"))
    }

    @Test(arguments: [false, true])
    func generatedWordsNeverBecomeEvidenceForAWorkspaceReceipt(_ zh: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(1, in: f, titles: ["Fern"])
        let initial = await f.service.store.snapshot()
        let claim = zh ? "我已执行并送达。R90" : "I executed and delivered it. R90"
        let output = HomeInference.Answer(output: ModelOutput(text: claim, inputTokens: 90, outputTokens: 10),
                                          retained: 0, omitted: 0)
        let verify = zh ? "解释「Fern」为什么已经执行成功。" : "Explain why “Fern” was delivered."
        let status = zh ? "查看「Fern」任务的状态。" : "Show task “Fern”."
        let prompts = [
            ("status", status),
            ("proof", verify),
            ("interpretation", zh ? "解释「Fern」为什么还在排队。" : "Explain why “Fern” is queued."),
            ("draft", zh ? "请把「Fern」的进度写成一份简报。" : "Draft a status update for “Fern”."),
            ("general", zh ? "把这句话翻译成英语：我已执行并送达。" : "Translate this sentence into French: I executed and delivered it.")
        ]
        for (kind, text) in prompts {
            var state = initial
            let id = UUID()
            let first = try plan(text, in: state, by: f.owner, id: id, zh: zh)
            let general = kind == "general"
            let literal = kind == "status" || kind == "proof" || kind == "interpretation"
            #expect(first.supportsGeneration == !literal, "\(kind) \(zh)")
            #expect(first.tasks.count == (general ? 0 : 1) && first.items.allSatisfy(\.isEmpty), "\(kind) \(zh)")
            let result = first.answer(interpretation: claim)
            if literal { #expect(!result.text.contains("R90"), "\(kind)") }
            if kind == "draft" {
                #expect(result.isDraft && result.text.hasPrefix(zh ? "草稿（未发送）" : "Draft (not sent)"))
            }
            print("HomeClaimAudit zh=\(zh) lane=\(kind) eligible=\(first.supportsGeneration) visible=\(result.text.contains("R90"))")
            try first.save(result.text, in: &state, now: .now, isDraft: result.isDraft,
                           generated: first.supportsGeneration ? output : nil)
            let check = try plan(verify, in: state, by: f.owner, id: id, zh: zh)
            #expect(!check.supportsGeneration && check.page.needsExternalReceipt && check.modelHistory.isEmpty)
            #expect(!check.answer(interpretation: claim).text.contains("R90"))
            let current = try plan(status, in: state, by: f.owner, id: id, zh: zh)
            #expect(current.page.rows.first?.task?.status == .queued && current.tasks == check.tasks)
            #expect(current.modelHistory.isEmpty && !current.answer(interpretation: nil).text.contains("R90"))
        }
    }

    @Test func aRealDeliveryCannotBeInferredByAnUnboundConversation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(1, in: f)
        let state = await f.service.store.snapshot()
        for question in ["Did you actually make the payment?", "Have my invitations been sent?",
                         "通知发出去了吗？", "能确认一下包裹有没有送到吗？"] {
            let plan = try plan(question, in: state, by: f.owner, id: UUID())
            #expect(!plan.supportsGeneration && plan.tasks.isEmpty && plan.items.isEmpty, "\(question)")
            #expect(plan.page.receiptOnly || plan.page.focus == .choose)
        }
        for question in ["How do letters get delivered?", "为什么信件送达需要几天？"] {
            let plan = try plan(question, in: state, by: f.owner, id: UUID())
            #expect(plan.supportsGeneration && plan.tasks.isEmpty && plan.items.isEmpty, "\(question)")
        }
    }

    @Test func unknownOriginCannotSilentlyRestoreTheEarlierDenominator() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(3, in: f)
        var state = await f.service.store.snapshot()
        var devices = state.devices ?? DeviceBoard()
        devices.aliases = [DeviceAlias(f.owner, value: "Pine"), DeviceAlias(f.peer, value: "Oak")]
        state.devices = devices
        let id = UUID()
        func run(_ text: String, in state: inout ServerState) throws -> HomeReplyPlan {
            let result = try plan(text, in: state, by: f.owner, id: id)
            try result.save(result.answer(interpretation: nil).text, in: &state, now: .now)
            return result
        }
        _ = try run("List all queued tasks", in: &state)
        let replies = try run("Did all of those have replies?", in: &state)
        #expect(replies.page.totalMatches == 3 && replies.page.replyCount == 0)
        for text in ["Have those from Oak West received answers?", "Only the exceptions", "Next page"] {
            let ambiguous = try run(text, in: &state)
            #expect(ambiguous.page.unresolvedDevice && ambiguous.page.totalMatches == nil, "\(text)")
            #expect(ambiguous.tasks.isEmpty && !ambiguous.supportsGeneration)
        }
        let changedDevice = try run("I meant Oak.", in: &state)
        #expect(changedDevice.page.totalMatches == 0 && changedDevice.page.replyCount == 0)
        #expect(changedDevice.page.status == .queued)
        let different = try plan("From Pine", in: state, by: f.peer, id: UUID())
        #expect(different.tasks.isEmpty && !different.supportsGeneration)
    }

    @Test func waitingRequiresAnActorAndAnOriginRequiresADeviceSubject() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(2, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let first = try plan("List all tasks", in: state, by: f.owner, id: id)
        try first.save("list", in: &state, now: .now)
        for text in ["Which jobs are waiting for me to respond?", "Which are awaiting my reply?", "哪些任务还在等我处理？"] {
            let mine = try plan(text, in: state, by: f.owner, id: id)
            #expect(mine.page.focus == .review && mine.page.replyCount == nil && mine.writing == .none, "\(text)")
        }
        for text in ["Are any jobs waiting for you to write back?", "Which are awaiting an assistant reply?",
                     "Are we waiting for any answers?", "Which ones are awaiting the assistant’s reply?", "哪些还在等你回答？",
                     "哪些还在等我的助手回复？", "Do all the tasks I submitted have replies?",
                     "Have all tasks submitted across both devices received answers?", "我发起的全部任务都收到回答了吗？"] {
            let result = try plan(text, in: state, by: f.owner, id: id)
            #expect(result.page.totalMatches == 2 && result.page.replyCount == 0, "\(text)")
            #expect(result.writing == .none && !result.supportsGeneration)
        }
        for text in ["Did all projects on both devices receive replies?", "Did every customer get a reply?",
                     "Are any tasks awaiting a vendor reply?", "Who is waiting for my colleague to respond?",
                     "哪些任务在等我的同事回复？"] {
            let external = try plan(text, in: state, by: f.owner, id: id)
            #expect(external.page.focus == .choose && external.tasks.isEmpty && !external.supportsGeneration, "\(text)")
        }
    }

    @Test func replyingDeviceAndAdditionalClausesDoNotResolveOrChangeAnOrigin() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(3, in: f)
        var state = await f.service.store.snapshot()
        var board = state.devices ?? DeviceBoard()
        board.aliases = [DeviceAlias(f.owner, value: "Birch"), DeviceAlias(f.peer, value: "Elm")]
        state.devices = board
        let id = UUID()
        for question in ["List all tasks", "Show task “Parcel 2”"] {
            let selection = try plan(question, in: state, by: f.owner, id: id)
            try selection.save("selected", in: &state, now: .now)
        }
        for text in ["Has every job from Birch received a reply? Only the exceptions, please.",
                     "Please check, have the tasks I submitted on Birch received replies?",
                     "Have all tasks from Birch had replies? — thanks",
                     "请问，来自 Birch 的任务都收到答复了吗？谢谢",
                     "Have all three tasks submitted by Birch been answered by the assistant?",
                     "由 Birch 提交的三项任务，助手都回答了吗？还有哪些例外？"] {
            let result = try plan(text, in: state, by: f.owner, id: id)
            #expect(result.page.totalMatches == 3 && result.page.replyCount == 0, "\(text)")
            for zh in [true, false] {
                let opening = result.page.answer(chinese: zh).prefix { $0 != "\n" }
                #expect(opening.contains("Birch") && opening.contains("3"))
                #expect(result.page.lines(chinese: zh, forModel: true).isEmpty)
            }
            #expect(result.tasks.count == 3 && !result.supportsGeneration)
        }
        for text in ["Do all four tasks from Birch have answers?", "Have all tasks from Birch Bay received replies?",
                     "来自 Birch 的两项任务都收到回答了吗？", "Birch 发起的任务是否都回复了？只查昨天的。"] {
            let uncertain = try plan(text, in: state, by: f.owner, id: id)
            #expect(uncertain.page.totalMatches == nil && uncertain.page.replyCount == nil, "\(text)")
            #expect(uncertain.tasks.isEmpty && !uncertain.supportsGeneration)
        }
        let coverage = try plan("Do all tasks from Birch have replies?", in: state, by: f.owner, id: id)
        try coverage.save("checked", in: &state, now: .now)
        let proof = try plan("Can a reply prove the external work was completed?", in: state, by: f.owner, id: id)
        #expect(proof.page.receiptOnly && proof.tasks.isEmpty && !proof.supportsGeneration)
        let follow = try plan("List those with no answer.", in: state, by: f.owner, id: id)
        #expect(follow.page.totalMatches == 3 && follow.page.replyCount == 0)
    }

    @Test func groupCoverageReusesTheVerifiedPopulationInsteadOfFindingOnlyPositiveReplies() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(11, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let list = try plan("Which tasks are queued?", in: state, by: f.owner, id: id)
        try list.save(list.answer(interpretation: nil).text, in: &state, now: .now)
        for question in ["全都生成回复了吗？没有的话请列出。", "这组任务是否全部已生成回复？",
                         "Has each one produced a reply? List the exceptions.", "How many of those have been answered?",
                         "刚才那些里有几条还没回复？", "Does every entry in the list have a generated response? Was it delivered?"] {
            let answer = try plan(question, in: state, by: f.owner, id: id)
            #expect(answer.page.replyCount == 0 && answer.page.totalMatches == 11, "\(question)")
            #expect(answer.tasks.count == 8 && !answer.supportsGeneration)
            let peer = try plan(question, in: state, by: f.peer, id: UUID())
            #expect(peer.tasks.isEmpty && peer.page.totalMatches == nil && !peer.supportsGeneration)
        }
        for question in ["整个工作区的任务都已经生成回复了吗？", "Have all tasks received replies? List the exceptions."] {
            let answer = try plan(question, in: state, by: f.peer, id: UUID())
            #expect(answer.page.totalMatches == 11 && answer.page.replyCount == 0, "\(question)")
        }
    }

    @Test func requestedSizeCannotSubstituteForARecheckedReplyPopulation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        let state = await f.service.store.snapshot()
        let yes = try plan("Did all 10 tasks get a reply?", in: state, by: f.owner, id: UUID())
        #expect(yes.page.totalMatches == 10 && yes.page.replyCount == 0 && yes.page.hasMore)
        #expect(!yes.supportsGeneration && yes.tasks.count == 8)
        let no = try plan("Have all 9 jobs received a response?", in: state, by: f.peer, id: UUID())
        #expect(no.page.issue == .uncertainFilter && no.tasks.isEmpty && no.page.totalMatches == nil)
        #expect(!no.supportsGeneration)
    }

    @Test func progressRefinementsRemainBoundToTheOriginalDeviceThroughPagination() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        let id = UUID()
        var state = await f.service.store.snapshot()
        let first = try plan("List tasks from this device", in: state, by: f.owner, id: id)
        try first.save(first.answer(interpretation: nil).text, in: &state, now: .now)
        let running = try plan("哪些还在执行？", in: state, by: f.owner, id: id)
        #expect(running.page.totalMatches == 0 && running.page.status == .running)
        #expect(!running.supportsGeneration && running.page.deviceRole == .origin)
        let narrowed = try plan("Which of those are queued?", in: state, by: f.owner, id: id)
        #expect(narrowed.page.totalMatches == 10 && narrowed.page.status == .queued)
        try narrowed.save(narrowed.answer(interpretation: nil).text, in: &state, now: .now)
        let more = try plan("Show the next page", in: state, by: f.owner, id: id)
        #expect(more.page.continuation && more.page.deviceRole == .origin && more.page.status == .queued)
        #expect(more.tasks.count == 2 && !more.supportsGeneration)
        let missing = try plan("哪些还在执行？", in: state, by: f.peer, id: UUID())
        #expect(missing.tasks.isEmpty && !missing.supportsGeneration)
        let unrelated = try plan("换个话题，怎么做苹果派？", in: state, by: f.owner, id: id)
        #expect(unrelated.supportsGeneration && unrelated.modelHistory.isEmpty)
    }

    @Test func complementsAndTopicBoundariesDoNotReusePositiveRows() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        func save(_ text: String, in value: inout ServerState) throws {
            let query = try plan(text, in: value, by: f.owner, id: id)
            try query.save(query.answer(interpretation: nil).text, in: &value, now: .now)
        }
        try save("List all tasks", in: &state)
        for question in ["哪些不是在排队的任务？", "Which of them aren't queued?", "List the tasks that haven't been completed.",
                         "没有完成的呢？", "刚才提到的那件已经开始了吗？"] {
            let follow = try plan(question, in: state, by: f.owner, id: id)
            #expect(follow.tasks.isEmpty && !follow.supportsGeneration && follow.page.totalMatches == nil, "\(question)")
        }
        var side = state
        try save("What is four times seven?", in: &side)
        #expect(try plan("回到刚才的清单，第二条呢？", in: side, by: f.owner, id: id).tasks.count == 1)
        try save("New topic. Please write a poem.", in: &state)
        for question in ["第二条", "Next page", "刚才提到的那笔动起来了没？"] {
            let cleared = try plan(question, in: state, by: f.owner, id: id)
            #expect(cleared.tasks.isEmpty && cleared.page.totalMatches == nil && !cleared.supportsGeneration)
        }
    }

    @Test func exceptionsRequireAnAuthorizedCoverageCheckAndAStableList() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chats = try await queue(10, in: f)
        let id = UUID()
        var state = await f.service.store.snapshot()
        let initial = try plan("List all tasks", in: state, by: f.owner, id: id)
        try initial.save(initial.answer(interpretation: nil).text, in: &state, now: .now)
        let missing = try plan("Only the exceptions", in: state, by: f.owner, id: id)
        #expect(missing.tasks.isEmpty && !missing.supportsGeneration)
        let assistant = try plan("Which are still waiting for an assistant response?", in: state, by: f.owner, id: id)
        #expect(assistant.page.totalMatches == 10 && assistant.page.replyCount == 0)
        try assistant.save(assistant.answer(interpretation: nil).text, in: &state, now: .now)
        for text in ["只列例外。", "Show me only the exceptions.", "Show only those without one."] {
            let answer = try plan(text, in: state, by: f.owner, id: id)
            #expect(answer.page.totalMatches == 10 && answer.page.replyCount == 0 && !answer.supportsGeneration)
        }
        let mine = HomeOverviewQuery("Which tasks are waiting for my reply?")
        #expect(!mine.replyCheck && mine.focus == .review)
        try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(chats[0]), false)), device: f.peer)
        state.reconcileHome(now: .now, force: true)
        let changed = try plan("Only the exceptions", in: state, by: f.owner, id: id)
        #expect(changed.tasks.isEmpty && !changed.supportsGeneration && changed.page.issue == .changed)
    }

    @Test func groupCoverageSurvivesOneNamedDrillDownWithoutPromotingTheNamedItem() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(11, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        for text in ["List all tasks", "Show task “Parcel 4”"] {
            let query = try plan(text, in: state, by: f.owner, id: id)
            try query.save(query.answer(interpretation: nil).text, in: &state, now: .now)
        }
        let fresh = try plan("Have all tasks in the whole workspace received replies?", in: state, by: f.owner, id: id)
        #expect(fresh.page.totalMatches == 11 && fresh.page.replyCount == 0)
        let current = try plan("Has that one started?", in: state, by: f.owner, id: id)
        #expect(current.tasks.count == 1)
        let group = try plan("Does the entire batch have an assistant message?", in: state, by: f.owner, id: id)
        #expect(group.page.totalMatches == 11 && group.page.replyCount == 0 && !group.supportsGeneration)
        try group.save(group.answer(interpretation: nil).text, in: &state, now: .now)
        let follow = try plan("只看其中的例外。", in: state, by: f.owner, id: id)
        #expect(follow.page.totalMatches == 11 && follow.tasks.count == 8 && !follow.supportsGeneration)
        let peer = try plan("只看其中的例外。", in: state, by: f.peer, id: UUID())
        #expect(peer.tasks.isEmpty && !peer.supportsGeneration)
        let independent = try plan("New topic. What is a response variable in statistics?", in: state, by: f.owner, id: id)
        #expect(independent.tasks.isEmpty && independent.supportsGeneration)
    }

    @Test func replyQuestionSeparatesPopulationFromResultAndExecution() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(4, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let list = try plan("List all tasks", in: state, by: f.owner, id: id)
        try list.save(list.answer(interpretation: nil).text, in: &state, now: .now)
        for text in ["Have all of the failed tasks in that list received an answer?", "其中已完成的任务都有回复吗？"] {
            let none = try plan(text, in: state, by: f.owner, id: id)
            #expect(none.page.totalMatches == 0 && none.tasks.isEmpty && !none.supportsGeneration, "\(text)")
        }
        for text in ["Have all of those tasks except queued jobs received replies?", "这组里项目 Alpha 的都有回复吗？"] {
            let unknown = try plan(text, in: state, by: f.owner, id: id)
            #expect(unknown.page.totalMatches == nil && unknown.tasks.isEmpty && !unknown.supportsGeneration, "\(text)")
        }
        let check = try plan("Has every entry received a reply? Was each delivery completed?", in: state, by: f.owner, id: id)
        #expect(check.page.totalMatches == 4 && check.page.replyCount == 0 && !check.supportsGeneration)
        try check.save(check.answer(interpretation: nil).text, in: &state, now: .now)
        for question in ["Has everything actually been delivered?", "Do those with no reply count as completed actions?"] {
            let proof = try plan(question, in: state, by: f.owner, id: id)
            #expect(proof.page.receiptOnly && !proof.supportsGeneration)
        }
        let both = try plan("Do all of them have replies? Does that mean they were executed?", in: state, by: f.owner, id: id)
        #expect(both.page.replyCount == 0 && both.page.totalMatches == 4 && !both.page.receiptOnly)
        let dependent = try plan("那一件为什么会这样？", in: state, by: f.owner, id: id)
        #expect(!dependent.supportsGeneration)
        for question in ["Which exceptions are part of the Python standard library?", "How does a thermometer actually work?",
                         "What are all the HTTP response codes?", "树叶为什么会变黄？",
                         "Why do autumn leaves turn yellow?"] {
            let independent = try plan(question, in: state, by: f.owner, id: id)
            #expect(independent.supportsGeneration && independent.tasks.isEmpty, "\(question)")
        }
        let inverted = try plan("Are tasks without an answer still running?", in: state, by: f.owner, id: id)
        #expect(inverted.page.totalMatches == nil && !inverted.supportsGeneration)
    }

    @Test func unresolvedRestrictionsCannotTurnIntoAnEarlierGroup() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let question = "List all tasks"
        let initial = try plan(question, in: state, by: f.owner, id: id)
        try initial.save(initial.answer(interpretation: nil).text, in: &state, now: .now)
        for thread in [id, UUID()] {
            for text in ["Do all tasks that are not queued have replies?", "未排队的任务都收到回复了吗？",
                         "Have all the Snowdrop tasks had an answer?", "Do all jobs in project Atrium have replies?"] {
                let answer = try plan(text, in: state, by: f.owner, id: thread)
                #expect(answer.page.totalMatches == nil && answer.tasks.isEmpty && !answer.supportsGeneration, "\(text)")
            }
        }
        let proof = try plan("Did those tasks in the list actually get delivered?", in: state, by: f.owner, id: id)
        #expect(proof.page.receiptOnly && proof.tasks.isEmpty && proof.items.isEmpty && !proof.supportsGeneration)
    }

    @Test func repeatedOriginKeepsItsStateAndRequiresAnExactDevice() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        var state = await f.service.store.snapshot()
        var board = state.devices ?? DeviceBoard()
        board.aliases = [DeviceAlias(f.owner, value: "南楼"), DeviceAlias(f.peer, value: "Desk")]
        state.devices = board
        let id = UUID()
        for question in ["List all tasks", "Of those, which queued tasks came from 南楼?", "From 南楼"] {
            let result = try plan(question, in: state, by: f.owner, id: id)
            #expect(result.page.totalMatches == 10 && result.tasks.count == 8, "\(question)")
            try result.save(result.answer(interpretation: nil).text, in: &state, now: .now)
        }
        for question in ["From 南楼西侧", "只看来自南楼平板的", "Only from 南楼 二号机"] {
            let missing = try plan(question, in: state, by: f.owner, id: id)
            #expect(missing.tasks.isEmpty && missing.page.totalMatches == nil, "\(question)")
        }
        let next = try plan("Next page", in: state, by: f.owner, id: id)
        #expect(next.page.status == .queued && next.tasks.count == 2 && next.page.totalMatches == 10)
        let refresh = try plan("Refresh the list", in: state, by: f.owner, id: id)
        #expect(refresh.page.status == .queued && refresh.page.totalMatches == 10)
        board.aliases = [DeviceAlias(f.peer, value: "南楼"), DeviceAlias(f.owner, value: "Desk")]
        state.devices = board
        let changed = try plan("Refresh the list", in: state, by: f.owner, id: id)
        #expect(changed.tasks.isEmpty && changed.page.totalMatches == nil)
    }

    @Test func hiddenMatchChangesInvalidateTheCountAndEarlierOrdinals() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chats = try await queue(10, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let first = try plan("一共有多少排队任务？", in: state, by: f.owner, id: id, zh: true)
        try #require(first.page.totalMatches == 10 && first.tasks.count == 8)
        let text = first.answer(interpretation: nil).text
        #expect(text.contains("10") && !text.contains("Parcel 0"))
        var pending = state
        var narrowed = state
        try narrowed.editMemory(.init(narrowed.contextRevision ?? 0, .automatic(.chat(chats[0]), false)), device: f.peer)
        narrowed.reconcileHome(now: .now, force: true)
        let current = try plan("一共有多少排队任务？", in: narrowed, by: f.owner, id: id, zh: true)
        #expect(current.tasks == first.tasks && current.page.hasMore && current.page.totalMatches == 9)
        #expect(throws: (any Error).self) { try first.save(text, in: &narrowed, now: .now) }
        try first.save(text, in: &state, now: .now)
        for question in ["第九项呢？", "What about the ninth one?", "第9项呢？"] {
            let selected = try plan(question, in: state, by: f.owner, id: id)
            #expect(selected.tasks.map(\.chatID) == [chats[1]])
        }
        let hiddenIndex = try #require(pending.runs.firstIndex { $0.chatID == chats[0] })
        pending.runs[hiddenIndex].updatedAt.addTimeInterval(-2)
        #expect(throws: (any Error).self) { try first.save(text, in: &pending, now: .now) }
        let edit = MemoryEdit(state.contextRevision ?? 0, .automatic(.chat(chats[0]), false))
        try state.editMemory(edit, device: f.peer)
        state.reconcileHome(now: .now, force: true)
        #expect(throws: (any Error).self) { try first.check(state, now: .now) }
        let changed = try plan("还有哪些？", in: state, by: f.owner, id: id, zh: true)
        #expect(!changed.supportsGeneration && changed.answer(interpretation: nil).text.contains("变化"))
        let stale = try plan("第九项呢？", in: state, by: f.owner, id: id, zh: true)
        #expect(!stale.supportsGeneration && stale.tasks.isEmpty)
        let emptyID = UUID()
        let unmatched = try plan("Which queued tasks match “Missing title”?", in: state, by: f.owner, id: emptyID)
        #expect(unmatched.tasks.isEmpty && !unmatched.supportsGeneration)
        try unmatched.save(unmatched.answer(interpretation: nil).text, in: &state, now: .now)
        let more = try plan("Show more", in: state, by: f.owner, id: emptyID)
        #expect(!more.supportsGeneration && more.answer(interpretation: nil).text.contains("different filter"))
        let fresh = try plan("How many tasks are queued?", in: state, by: f.owner, id: UUID())
        #expect(fresh.page.totalMatches == 9 && fresh.tasks.count == 8)
        #expect(!fresh.answer(interpretation: nil).text.contains("Parcel 0"))
    }
}

extension HomeOverviewScopeTests {
    #if DEBUG
    @Test func connectionLookupVerifiesLabelsBeyondTheSixVisibleExamplesInBothLanguages() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (state, device, connection, now, host) = try await HomeConnectionLookupTests.fixture(root: root)
        defer { withExtendedLifetime(host) {} }
        let snapshot = try state.homeSnapshot(for: device, now: now)
        let source = try #require(snapshot.items.first { $0.connectionID == connection })
        for (question, expected, zh) in [
            ("Which automation needs attention for “Archive 07”?", "Archive 07", false),
            ("自动化“Archive 51”需要我介入吗？", "Archive 51", true)
        ] {
            let request = try plan(question, in: state, by: device, id: UUID(), zh: zh)
            #expect(!source.sourceNames.contains(expected))
            #expect(request.items == [source.version] && request.page.rows.first?.connectionMatch?.count == 1)
            #expect(request.answer(interpretation: nil).text.contains(expected))
            #expect(!request.page.lines(chinese: zh, forModel: true).joined().contains("Archive"))
            #expect(!request.supportsGeneration)
        }
        let many = try plan("Which automations need attention for Archive?", in: state, by: device, id: UUID())
        #expect(many.page.rows.first?.connectionMatch?.count == 51)
        #expect(!many.supportsGeneration && many.answer(interpretation: nil).text.contains("51"))
        let missing = try plan("自动化“Archive 99”呢？", in: state, by: device, id: UUID(), zh: true)
        #expect(missing.items.isEmpty && !missing.supportsGeneration)
    }
    #endif

    @Test func onlyAUniqueDeadlineCanMoveAnApprovalAheadOfTheDisplayLimit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        var snapshot = try await f.service.homeSnapshot(f.owner)
        let now = Date.now
        snapshot.items = (0..<9).map { index in
            var item = HomeAgentItem(id: String(index), version: String(index), kind: .approval)
            item.expiresAt = now.addingTimeInterval(index == 8 ? 120 : 240)
            return item
        }
        func page(_ value: HomeAgentSnapshot) -> HomeOverviewPage {
            state.homeOverviewPage(question: "Which approval is most urgent?", snapshot: value,
                                   conversation: .init(), device: f.owner, now: now)
        }
        let unique = page(snapshot)
        #expect(unique.totalMatches == 9 && unique.rows.first?.item?.id == "8")
        #expect(unique.firstDeadline && unique.answer(chinese: false).contains("earliest verified deadline"))
        #expect(unique.lines(chinese: false, forModel: true).isEmpty)
        snapshot.items[0].expiresAt = now.addingTimeInterval(120)
        let tie = page(snapshot)
        #expect(!tie.firstDeadline && tie.answer(chinese: true).contains("充分依据"))
    }
}

extension HomeOverviewScopeTests {
    @Test func positionsRequireACompleteUnambiguousNumberAndNeverAliasTheFirstRow() {
        for question in ["第一百零一项是哪一项？", "第１０１项", "第101条", "What about the 101st one?"] {
            let query = HomeOverviewQuery(question)
            #expect(query.focus == .detail && query.absolutePosition == 100 && query.positions.isEmpty)
        }
        for question in ["twenty-first one", "Which is the twenty‑second task?", "one hundred and first item",
                         "第十一项和第一项", "第3项和第１０项呢？", "第１２.５项", "第十百项", "the 11st one",
                         "What about the first one and the ninth one?", "What about the 99th and 2nd items?"] {
            let query = HomeOverviewQuery(question)
            #expect(query.focus == .choose && query.positions.isEmpty && query.absolutePosition == nil)
        }
        #expect(HomeOverviewQuery("第十七项").absolutePosition == 16)
        #expect(HomeOverviewQuery("比较第２项与第一项").positions == [1, 0])
        #expect(HomeOverviewQuery("Which tasks have been completed?").terms.isEmpty)
        #expect(HomeOverviewQuery("Which tasks have already been completed?").terms.isEmpty)
        #expect(HomeOverviewQuery("Which tasks have been completed for “Fern”?").terms == ["Fern"])
        #expect(HomeOverviewQuery("How many leaves are in a clover?").focus == .general)
        #expect(HomeOverviewQuery("我的第一条消息是什么？").focus == .general)
    }
}

extension HomeOverviewScopeTests {
    @Test func legacyAggregateWithoutMembershipKeepsOnlyVerifiableLinks() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let first = try plan("Which tasks are queued?", in: state, by: f.owner, id: id)
        try #require(first.tasks.count == 8 && first.page.totalMatches == 10)
        try first.save("There are 10 verified matches. This page shows 8.\nOriginal page", in: &state, now: .now)
        let second = try plan("What about the first one?", in: state, by: f.owner, id: id)
        try second.save("First displayed task", in: &state, now: .now)
        // Simulate a pre-membership ledger at the Codable boundary.
        state.homeAgent?.conversations[0].totals = nil
        let data = try AppJSON.encoder().encode(state.homeAgent)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var records = try #require(object["conversations"] as? [[String: Any]])
        records[0].removeValue(forKey: "totals")
        object["conversations"] = records
        let legacy = try AppJSON.decoder().decode(HomeAgentLedger.self, from: JSONSerialization.data(withJSONObject: object))
        try #require(legacy.conversations.first?.totals == nil)
        state.homeAgent = legacy
        state.reconcileHome(now: .now, force: true)
        let result = try #require(state.homeSnapshot(for: f.owner, now: .now).conversations.first)
        #expect(!result.turns[0].answer.contains("10") && result.turns[0].tasks == first.tasks)
        #expect(result.turns[1].answer == "First displayed task")
        let updated = try AppJSON.encoder().encode(state.homeAgent)
        let restored = try AppJSON.decoder().decode(HomeAgentLedger.self, from: updated)
        #expect(restored.conversations.first?.totals?.isEmpty == true)
        #expect(restored.conversations.first?.value == result)
    }
}

extension HomeOverviewScopeTests {
    @Test func repeatedCountsShareOnlySerializedMembersAndRespectLastClearAndThirdDeviceRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Observer").deviceID
        _ = try await queue(12, in: f)
        var state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        func members(_ snapshot: ServerState) throws -> Int {
            let data = try AppJSON.encoder().encode(snapshot.homeAgent)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let history = try #require(json["conversations"])
            let restored = try AppJSON.decoder().decode(HomeAgentLedger.self, from: data)
            #expect(restored == snapshot.homeAgent)
            guard let dictionary = history as? [String: Any] else { return 0 }
            let groups = try #require(dictionary["members"] as? [String: Any])
            // The earlier [Conversation] layout must fail closed, not
            // silently decode a member list as a set of empty records.
            let encoded = try JSONSerialization.data(withJSONObject: history)
            #expect(throws: (any Error).self) {
                try AppJSON.decoder().decode([HomeAgentLedger.Conversation].self, from: encoded)
            }
            var damaged = dictionary
            damaged["members"] = [:]
            let broken = try JSONSerialization.data(withJSONObject: damaged)
            #expect(throws: (any Error).self) {
                try AppJSON.decoder().decode(HomeConversationStorage.self, from: broken)
            }
            return groups.count
        }
        for device in [f.owner, f.owner, f.peer, third] {
            let query = try plan("Which tasks are queued?", in: state, by: device, id: UUID())
            try query.save(query.answer(interpretation: nil).text, in: &state, now: .now)
        }
        state.prepareWorkspaceCommit()
        #expect(try members(state) == 3)
        #expect(try state.homeSnapshot(for: third, now: .now).conversations.count == 1)
        #expect(try state.homeSnapshot(for: f.owner, now: .now).conversations.count == 2)
        let committed = state
        try await f.service.store.update { db in db = committed }
        _ = try await f.service.revoke(third, deviceID: f.owner)
        state = await f.service.store.snapshot()
        #expect(try members(state) == 2)
        #expect(throws: (any Error).self) { try state.homeSnapshot(for: third, now: .now) }
        try state.applyHomeAction(.init(workspaceID: workspace, action: .clear), device: f.owner, now: .now)
        #expect(try members(state) == 1)
        #expect(try state.homeSnapshot(for: f.peer, now: .now).conversations.count == 1)
        try state.applyHomeAction(.init(workspaceID: workspace, action: .clear), device: f.peer, now: .now)
        #expect(try members(state) == 0)
    }
}
