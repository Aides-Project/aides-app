import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

struct SideQuestionBoundaryTests {
    private func item(_ text: String, sequence: Int = 1) -> RunFollowUp {
        let receipt = ChatFollowUp(id: UUID(), chatID: UUID(), taskID: UUID(), originMessageID: UUID(),
            attemptID: UUID(), mode: .steer, text: text, sequence: sequence, status: .received, queuedTaskID: nil)
        return RunFollowUp(deviceID: UUID(), requestID: UUID(), digest: "test", display: receipt)
    }

    @Test func separateQuestionKeepsTheOriginalAndAllAdditionalRequirements() {
        let original = item("Keep the section headings.")
        var side = item("Quick question: What is a sonnet? Then continue the outline, keep both examples. End with a date.", sequence: 2)
        side.independentQuestion = true
        #expect(side.questionText == "What is a sonnet?")
        #expect(side.steeringText == "keep both examples. End with a date.")
        let updates = SteeringSnapshot([original, side])
        #expect(updates.entries.map(\.text) == [original.display.text, "keep both examples. End with a date."])
        side.display.status = .unapplied
        #expect(SteeringSnapshot([original, side]) == updates)
        var simple = item("晨星和昏星有什么区别？继续做你之前的清单。")
        simple.independentQuestion = true
        #expect(simple.questionText == "晨星和昏星有什么区别？" && simple.steeringText == nil)
        #expect(item("请翻译“什么是朔月？”继续原任务。").questionText == nil)
        #expect(item("Side question: What is an oak? Resume the list, do not access any documents.").questionText == nil)
    }

    @Test func shortModifiersAreRetainedInTheMainTask() {
        for tail in ["继续用中文。", "继续分行。", "继续用表格，保留注释。",
                     "Then continue briefly.", "Continue formally.", "Resume alphabetically."] {
            var change = item("Side question: How many? " + tail)
            change.questionDelivery = .separate
            #expect(change.questionText == "How many?")
            #expect(change.steeringText == tail)
            #expect(SteeringSnapshot([change]).entries.map(\.text) == [tail])
        }
        for tail in ["继续。", "继续清单。", "继续做你之前的清单。", "Then continue the outline.", "Resume."] {
            var plain = item("Side question: How many? " + tail)
            plain.questionDelivery = .separate
            #expect(plain.questionText == "How many?" && plain.steeringText == nil)
        }
    }

    @Test func onlyUnchangedRequirementsCanReuseADispatchedMainAnswer() {
        let original = "请列出三种配色。首行保留款式代码 WK-95。"
        #expect(RunFollowUp.alreadyRequired("首行保留款式代码 WK-95。", in: original))
        #expect(RunFollowUp.alreadyRequired("Keep both dates.", in: "Draft an invitation. Keep both dates."))
        for change in ["记得第一行的款式代码。", "保留末行的款式代码。", "首行保留款式代码 WK-96。", "保留首行的颜色代码。",
                       "记得第一行的款式代码，换成蓝色。", "只显示款式代码。"] {
            #expect(!RunFollowUp.alreadyRequired(change, in: original))
        }
        let note = "首行保留款式代码 WK-95。"
        #expect(!RunFollowUp.alreadyRequired(note, in: "转述“首行保留款式代码 WK-95。”"))
        #expect(!RunFollowUp.alreadyRequired(note, in: "不要" + note + original))
        #expect(!RunFollowUp.alreadyRequired(note, in: "请勿" + note))
        #expect(!RunFollowUp.alreadyRequired("不要省略最后的编号。", in: "最后一行写上本次入场编号 KD82，必须包含编号。"))
    }

    @Test func quotedProhibitionsAndLaterPermissionCannotChangeTheCeiling() {
        let quoted = item("Include ‘do not use components’ and 『不要搜索文件』 in the title.")
        #expect(!SteeringSnapshot([quoted]).readOnly)
        for text in ["只能用本条消息。请勿使用任何组件。", "Do not search the library.",
                     "不要使用组件。", "Use only this message."] {
            let restricted = SteeringSnapshot([quoted, item(text, sequence: 2), item("Read my files.", sequence: 3)])
            #expect(restricted.noLookup && restricted.blocks(.inspect) && restricted.blocks(.createReport))
        }
    }

    @Test func excludedBindingCannotBeReadByASupplement() {
        func operation(_ name: String, selected: Bool) -> ComponentContextRead {
            let binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "list")
            return .init(binding: binding, id: "list", handle: name, title: "List", parameters: "",
                         revision: nil, choiceTitle: name, component: name, searchable: name, effects: "read",
                         descriptor: .object(["effects": .array([.string("read")])]), explicit: selected)
        }
        let allowed = operation("Elm ledger", selected: true)
        let excluded = operation("Oak ledger", selected: false)
        let text = "Read Elm only. Do not read Oak."
        let original = ReadConditions(text, operations: [allowed, excluded])
        #expect(!original.forbidden && !original.blocks(allowed) && original.blocks(excluded))
        let update = SteeringSnapshot([item(text)])
        let resolved = ReadConditions(update.entries[0].direct, operations: [allowed, excluded])
        #expect(resolved.scope == original.scope && resolved.blocks(excluded) && !resolved.blocks(allowed))
        // The authority-free check cannot infer a binding from names alone.
        #expect(update.noLookup && update.blocks(.inspect))
        #expect(ReadConditions(text, operations: [allowed]).forbidden)
    }

    @Test(arguments: [false, true])
    func interruptedMainReservesTheLastSlotEvenAcrossResume(_ sideAlreadyReceived: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let input = NewMessage(text: "Write a welcome.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let first = UUID()
        try await store.update { state in
            try state.reserveCall(first, for: parent, purpose: .reply, modelID: f.model.id)
            state.context.calls[first]?.dispatchedAt = .now
        }
        // An interrupted or legacy reservation has no attestation that it
        // is a plain main reply. A side amendment cannot rely on it.
        let amendment = "Side question: What is a stanza? Resume the welcome, keep the final heading."
        try await f.expectFinalSlotConflict(parent, amendment)
        let simple = "插问：一打有多少个？"
        if sideAlreadyReceived {
            try await f.sendFollowUp(to: parent, mode: .steer, simple)
        }
        try await store.update { try $0.stopReply(parent, status: .waiting, reason: "interrupted") }
        if !sideAlreadyReceived {
            do {
                try await f.sendFollowUp(to: parent, mode: .steer, simple)
                Issue.record("A waiting task spent its final slot on a side question.")
            } catch let error as Abort {
                #expect(error.status == .conflict)
                #expect(error.reason == "Queue the separate question or send it when this task finishes.")
            }
        }
        let queued = try await f.sendFollowUp(to: parent, mode: .queue, "Later, write a second version.")
        _ = try await f.service.resumeTask(parent.run.id, deviceID: f.owner)
        let next = try #require(try await store.claimQueuedReply())
        #expect(next.run.id == parent.run.id && next.owner.attemptID != parent.owner.attemptID)
        if !sideAlreadyReceived { try await f.expectFinalSlotConflict(next, simple) }
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let runtime = AgentRuntime(next, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: f.service.host.directory), useLoop: true)
        try #require(await runtime.run() == .completed)
        let state = await store.snapshot()
        let calls = state.context.calls.filter { $0.value.taskID == parent.run.id && $0.value.purpose == .reply }
        #expect(calls.count == OperationLimits.replies && calls[first]?.receivedAt == nil)
        #expect(calls.values.filter { $0.receivedAt != nil }.count == 1)
        let side = state.context.requests[parent.run.id]?.followUps?.first { $0.display.mode == .steer }
        #expect(side?.sideDispatchID == nil && side?.display.answer == nil)
        #expect(side?.display.status == (sideAlreadyReceived ? .unapplied : nil))
        #expect(try await store.claimQueuedReply()?.run.id == queued.queuedTaskID)
    }
}
