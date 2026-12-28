import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewFilterTests {
    private func ask(_ question: String, on service: AidesService, as device: UUID, zh: Bool = false,
                     conversation: UUID = UUID(), item: HomeAgentItem? = nil) async throws -> HomeAgentConversation.Turn {
        let snapshot = try await service.homeSnapshot(device)
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: item)
        action.conversationID = conversation
        action.question = question
        action.language = zh ? "zh" : "en"
        let result = try await service.homeAction(action, device: device)
        return try #require(result.conversations.first { $0.id == conversation }?.turns.last)
    }

    private func submit(_ name: String, in f: OperationFixture, by device: UUID, target: UUID? = nil) async throws -> UUID {
        let chat = UUID()
        _ = try await f.service.createChat(.init(title: name, role: .task, projectID: nil, areaID: nil, id: chat),
                                           deviceID: device)
        let input = NewMessage(text: "Private body A589", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, targetDevice: target)
        _ = try await f.service.message(in: chat, input: input, deviceID: device)
        return chat
    }

    @Test func aStateQuestionDoesNotPreselectAnAffirmativeAnswerByName() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.service.store.update { state in
            var board = state.devices ?? DeviceBoard()
            board.aliases = [DeviceAlias(f.owner, value: "Desk"), DeviceAlias(f.peer, value: "Tablet")]
            state.devices = board
            state.revise()
        }
        let local = try await submit("Atlas", in: f, by: f.owner)
        let remote = try await submit("Atlas", in: f, by: f.peer)
        _ = try await submit("Another task", in: f, by: f.peer)
        for (first, source) in [("Has “Atlas” finished?", "The job from Tablet, please."),
                                ("“Atlas”完成了吗？", "我问的是 Tablet 上发起的那个。")] {
            let conversation = UUID()
            let record = try await ask(first, on: f.service, as: f.owner, conversation: conversation)
            #expect(Set(record.tasks?.map(\.chatID) ?? []) == [local, remote])
            let matched = try await ask(source, on: f.service, as: f.owner, conversation: conversation)
            #expect(matched.tasks?.map(\.chatID) == [remote])
        }
        let selected = try await ask("Which completed tasks are called “Atlas”?", on: f.service, as: f.owner)
        #expect(selected.tasks == nil)
    }

    @Test func deviceIdentityIsSeparateFromTitleAndHost() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.service.store.update { state in
            var board = state.devices ?? DeviceBoard()
            board.host = f.owner
            var host = DeviceProfile(f.owner, alias: "Studio", enabled: false)
            host.verifiedHost = true
            board.profiles = [host, DeviceProfile(f.peer, alias: "MacBook", enabled: false)]
            board.aliases = [DeviceAlias(f.owner, value: "Studio"), DeviceAlias(f.peer, value: "MacBook")]
            state.devices = board
            state.revise()
        }
        let remote = try await submit("演示稿", in: f, by: f.peer)
        let mine = try await submit("演示稿", in: f, by: f.owner, target: f.peer)
        let other = try await submit("MacBook", in: f, by: f.peer)
        let here = try await ask("这台设备发起的任务有哪些？", on: f.service, as: f.owner, zh: true)
        #expect(here.tasks?.map(\.chatID) == [mine])
        let fromPeer = try await ask("Which tasks started from this device?", on: f.service, as: f.peer)
        #expect(Set(fromPeer.tasks?.map(\.chatID) ?? []) == [remote, other])
        for question in ["来自 MacBook 的“演示稿”任务进度", "来自 MacBook 的‘演示稿’任务进度",
                         "How is the “演示稿” task from MacBook progressing?"] {
            let result = try await ask(question, on: f.service, as: f.owner)
            #expect(result.tasks?.map(\.chatID) == [remote])
            #expect(!result.answer.contains("A589"))
        }
        let title = try await ask("Which tasks are called “MacBook”?", on: f.service, as: f.owner)
        #expect(title.tasks?.map(\.chatID) == [other])
        let target = try await ask("目标设备是 MacBook 的任务有哪些？", on: f.service, as: f.peer, zh: true)
        #expect(target.tasks?.map(\.chatID) == [mine])
        let onHost = try await ask("主机执行的任务有哪些？", on: f.service, as: f.peer, zh: true)
        #expect(Set(onHost.tasks?.map(\.chatID) ?? []) == [remote, other])
        let fromHost = try await ask("由主机发起的任务有哪些？", on: f.service, as: f.peer, zh: true)
        #expect(fromHost.tasks?.map(\.chatID) == [mine])
        let unknown = try await ask("Tasks from Imaginary", on: f.service, as: f.owner)
        #expect(unknown.tasks == nil && !unknown.answer.contains("演示稿"))

        try await f.service.store.update { state in
            state.devices?.aliases = [DeviceAlias(f.owner, value: "MacBook"), DeviceAlias(f.peer, value: "macbook")]
            state.revise()
        }
        let ambiguous = try await ask("来自 MacBook 的任务有哪些？", on: f.service, as: f.owner, zh: true)
        #expect(ambiguous.tasks == nil && ambiguous.answer.contains("设备") && !ambiguous.answer.contains("演示稿"))
        let byID = try await ask("Which tasks were initiated by this device?", on: f.service, as: f.owner)
        #expect(byID.tasks?.map(\.chatID) == [mine])
    }

    @Test func aDeviceNameEndsBeforeThePredicateAndNeverInsideAnotherName() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.service.store.update { state in
            var board = state.devices ?? DeviceBoard()
            board.host = f.owner
            board.aliases = [DeviceAlias(f.owner, value: "Harbor"), DeviceAlias(f.peer, value: "Harbor East")]
            state.devices = board
            state.revise()
        }
        let a = try await submit("Draw", in: f, by: f.owner, target: f.peer)
        let b = try await submit("Print", in: f, by: f.peer, target: f.owner)
        for question in ["Which tasks from Harbor East are still queued?", "从 Harbor East 提交的任务中哪些还在排队？",
                         "How many queued tasks were submitted by Harbor East?"] {
            let result = try await ask(question, on: f.service, as: f.owner)
            #expect(result.tasks?.map(\.chatID) == [b], "\(question) → \(result.answer)")
        }
        for targetName in ["Harbor East", "Harbor", "Harbor West"] {
            for question in ["Show task “Draw” from Harbor targeted at \(targetName).",
                             "目标设备为 \(targetName)，由 Harbor 发起的「Draw」任务。"] {
                let result = try await ask(question, on: f.service, as: f.owner)
                if targetName == "Harbor East" {
                    #expect(result.tasks?.map(\.chatID) == [a], "\(question) → \(result.answer)")
                } else {
                    #expect(result.tasks?.isEmpty != false && result.itemVersions == nil, "\(question) → \(result.answer)")
                }
            }
        }
        let originOnly = try await ask("Show task “Draw” from Harbor.", on: f.service, as: f.owner)
        #expect(originOnly.tasks?.map(\.chatID) == [a])
        let target = try await ask("Which queued tasks are targeted at Harbor East?", on: f.service, as: f.owner)
        #expect(target.tasks?.map(\.chatID) == [a])
        for question in ["Which tasks from Harbor West are queued?", "Which tasks from Harbor-East-2 are queued?",
                         "来自 Harbor 西门的排队任务", "Which jobs were not submitted by Harbor?",
                         "Which queued jobs are from Harbor or Harbor East?"] {
            let result = try await ask(question, on: f.service, as: f.owner)
            #expect(result.tasks?.isEmpty != false, "\(question) → \(result.answer)")
        }
        let c = try await submit("Draw", in: f, by: f.owner, target: f.owner)
        let d = try await submit("Draw", in: f, by: f.peer, target: f.peer)
        for (sender, targetName, expected) in [("Harbor", "Harbor East", a), ("Harbor", "Harbor", c),
                                               ("Harbor East", "Harbor East", d)] {
            for question in ["Show task “Draw” from \(sender) targeted at \(targetName).",
                             "Check the status of “Draw” assigned to run on \(targetName), submitted by \(sender)."] {
                let result = try await ask(question, on: f.service, as: f.owner)
                #expect(result.tasks?.map(\.chatID) == [expected], "\(question) → \(result.answer)")
            }
        }
    }

    @Test func assignmentAndOriginApplyToOneRecordEvenWithoutAName() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.service.store.update { state in
            var board = state.devices ?? DeviceBoard()
            board.host = f.owner
            board.aliases = [DeviceAlias(f.owner, value: "Orchid"), DeviceAlias(f.peer, value: "Dahlia")]
            state.devices = board
            state.revise()
        }
        let first = try await submit("Proof", in: f, by: f.owner, target: f.peer)
        let second = try await submit("Proof", in: f, by: f.peer, target: f.owner)
        let third = try await submit("Etching", in: f, by: f.owner, target: f.owner)
        for (question, expected) in [
            ("What is the status of the Etching task?", [third]),
            ("Which tasks came from Orchid and were assigned to Dahlia?", [first]),
            ("列出由 Dahlia 发起、目标设备为 Orchid 的任务。", [second]),
            ("Show task “Proof” submitted by Orchid and assigned to Dahlia", [first]),
            ("「Proof」任务由 Dahlia 发起且目标为 Dahlia 吗？", []),
            ("Which tasks are assigned to Orchid?", [second, third]),
            ("分配给 Dahlia 的任务有哪些？", [first]),
            ("List the tasks from Orchid", [first, third])
        ] {
            let turn = try await ask(question, on: f.service, as: f.owner)
            #expect(Set(turn.tasks?.map(\.chatID) ?? []) == Set(expected), "\(question) → \(turn.answer)")
            if expected.isEmpty { #expect(turn.answer.contains("couldn’t verify a task")) }
        }
        for question in ["Which jobs came from Orchid and were assigned to Dahlia South?",
                         "列出不是 Orchid 发起但目标设备为 Dahlia 的任务。"] {
            let turn = try await ask(question, on: f.service, as: f.owner)
            #expect(turn.tasks?.isEmpty != false, "\(question) → \(turn.answer)")
        }
    }

    @Test func identicalTargetsCannotProveThatTheInitiatingDevicesMatch() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.service.store.update { state in
            var board = state.devices ?? DeviceBoard()
            board.host = f.owner
            board.aliases = [DeviceAlias(f.owner, value: "Tower"), DeviceAlias(f.peer, value: "Tablet")]
            state.devices = board
            state.revise()
        }
        let a = try await submit("Draw", in: f, by: f.owner, target: f.peer)
        let b = try await submit("Print", in: f, by: f.peer, target: f.peer)
        let id = UUID()
        let first = try await ask("Which queued tasks are targeted at Tablet?", on: f.service, as: f.owner, conversation: id)
        #expect(Set(first.tasks?.map(\.chatID) ?? []) == [a, b])
        let next = try await ask("Which tasks did I launch on Tablet that are still queued?", on: f.service, as: f.owner, conversation: id)
        #expect(next.tasks?.map(\.chatID) == [b])
        let local = try await ask("How many tasks did I start on this computer that are still in the queue?",
                                  on: f.service, as: f.owner, conversation: id)
        #expect(local.tasks?.map(\.chatID) == [a])
        let named = UUID()
        _ = try await ask("Show task “Draw”", on: f.service, as: f.owner, conversation: named)
        let across = try await ask("Has every entry from Tablet received an assistant reply?",
                                   on: f.service, as: f.owner, conversation: named)
        #expect(across.tasks?.map(\.chatID) == [b] && across.answer.contains("no confirmed reply"))
        let nextGap = try await ask("Only the exceptions", on: f.service, as: f.owner, conversation: named)
        #expect(nextGap.tasks?.map(\.chatID) == [b])
        let thread = UUID()
        _ = try await ask("List all tasks", on: f.service, as: f.owner, conversation: thread)
        let subset = try await ask("Which of those from Tablet are waiting for an assistant reply?",
                                   on: f.service, as: f.owner, conversation: thread)
        #expect(subset.tasks?.map(\.chatID) == [b] && subset.answer.contains("no confirmed reply"))
        let author = try await ask("Did each entry receive an answer from the assistant?",
                                   on: f.service, as: f.owner, conversation: thread)
        #expect(author.tasks?.map(\.chatID) == [b] && author.answer.contains("no confirmed reply"))
        let other = try await ask("Have those from Tablet South received replies?",
                                  on: f.service, as: f.owner, conversation: thread)
        #expect(other.tasks?.isEmpty != false && !other.answer.contains("no confirmed reply"))
    }

    @Test func verifiedCalendarLinkHasBothInstantsAndElapsedTimeOnlyForItsAudience() async throws {
        let f = try await HomeLinksTests.Fixture(localOnly: true)
        defer { f.approval.base.cleanup() }
        let missing = try await ask("有哪些跨领域依赖？", on: f.service, as: f.owner, zh: true)
        #expect(missing.itemVersions == nil && missing.answer.contains("核实") && !missing.answer.contains("模型"))
        _ = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        try await f.move("pinned", time: "15:30")
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let event = try #require(snapshot.items.first { $0.kind == .meeting })
        let id = UUID()
        let links = try await ask("有哪些跨领域依赖？", on: f.service, as: f.owner, zh: true, conversation: id)
        #expect(links.itemVersions == [event.version] && links.answer.contains("审批"))
        let delta = try await ask("提前了多久？", on: f.service, as: f.owner, zh: true, conversation: id)
        #expect(delta.itemVersions == [event.version] && delta.answer.contains("1 小时 30 分钟"))
        #expect(delta.answer.contains("17:00") && delta.answer.contains("15:30"))
        let length = try await ask("这次提前了多少分钟？", on: f.service, as: f.owner, zh: true, conversation: id)
        #expect(length.itemVersions == [event.version] && !length.answer.contains("匹配项"))
        #expect(length.answer.contains("1 小时 30 分钟"))
        let details = try await ask("How much earlier is the event?", on: f.service, as: f.owner, item: event)
        #expect(details.answer.contains("1 hour 30 minutes") && !details.answer.contains("Presentation"))
        let peer = try await ask("Which dependencies span multiple areas?", on: f.service, as: f.peer)
        #expect(peer.itemVersions == nil && peer.answer.contains("verify") && !peer.answer.contains("15:30"))
        let owner = try await ask("What are the cross-area dependencies?", on: f.service, as: f.owner)
        #expect(owner.itemVersions == [event.version])
        try await f.move("pinned", time: "18:00", version: 2)
        let changed = try await f.service.homeSnapshot(f.owner)
        #expect(!changed.conversations.contains { $0.id == id })
        let gone = try await ask("日程提前了多久？", on: f.service, as: f.owner, zh: true)
        #expect(gone.itemVersions == nil && !gone.answer.contains("15:30"))
    }

    @Test func twoAutomationsAloneDoNotProveACrossAreaDependency() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let account = try await f.connect()
        for (name, area) in [("First", f.area), ("Second", f.area), ("Third", f.second)] {
            let (binding, _) = try await f.bind(account, in: area)
            _ = try await f.manage("automate", ["binding": .id(binding.id), "name": .string(name),
                "operation": .string("refresh"), "network": .bool(true), "budget": .int(8),
                "trigger": .string("schedule"), "schedule": .string("14:00"),
                "input": .object([:]), "timeZone": .string("UTC")], as: f.remote.id)
        }
        try await f.service.store.update { state in
            _ = try state.requireReauthorization(account.id, retired: false)
            state.revise()
        }
        let both = try await ask("有哪些跨领域依赖？", on: f.service, as: f.owner.id, zh: true)
        #expect(both.itemVersions?.count == 1 && both.answer.contains("Third"))
        try await f.service.store.update { state in
            let index = try #require(state.bindings?.firstIndex { $0.area == f.second.id && $0.kind == .connector })
            state.bindings?[index].enabled = false
            state.revise()
        }
        let narrowed = try await ask("有哪些跨领域依赖？", on: f.service, as: f.owner.id, zh: true)
        #expect(narrowed.itemVersions == nil && !narrowed.answer.contains("First"))
        let same = try await ask("哪些任务有关联？", on: f.service, as: f.owner.id, zh: true)
        #expect(same.itemVersions?.count == 1 && same.answer.contains("First") && !same.answer.contains("Third"))
    }
}
