#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Compare the actual desktop grant, the stored user bubble, the Markdown
/// reader and archived host progress. No server or model is involved.
@MainActor
struct InlineMaterialIdentifierTests {
    private struct Offer {
        let name: String
        let total: Int
        var source: String { "Quote \(name): Atlas print order.\nTotal \(total) including delivery." }
    }

    private func reopened<T: Codable>(_ value: T) throws -> T {
        try AppJSON.decoder().decode(T.self, from: AppJSON.encoder().encode(value))
    }

    private func approve(_ pair: [Offer], target: ChatTurnTarget, separate: Bool) throws -> ChatComparisonGrant {
        let lead = ["Compare both offers.", "Check rule 704.", "Check rule 211.", "Memo Cedar719."]
        let originals = pair.enumerated().map { "I\($0.offset + 1): \($0.element.source)" }
        let text = (lead + originals).joined(separator: "\n")
        let draft = try #require(ComparisonDraft.inline(text))
        try #require(draft.originals == originals && draft.slots == lead)
        var selection = target.initialSelection(7)
        selection.lookup = true
        selection.subagents = true
        let review = ChatComparisonReview(draft: draft, target: target, approval: .init(version: nil, draft: nil),
            recipient: "Synthetic", supportsSeparateChecks: true, selection: ChatReviewBaseline(selection),
            originalDigest: ChatComparisonReview.digest(text))
        var edited = draft
        edited.separateChecks = separate
        edited.choices = [.main, .firstAndMain, .secondAndMain, .withheld]
        let grant = try #require(ChatComparisonGrant(review, edited: edited))
        selection.delivery = grant.delivery
        let wire = try reopened(selection)
        let delivery = try #require(wire.delivery)
        #expect(delivery.separateChecks == separate)
        #expect(grant.matchesOriginal(text))
        #expect(delivery.originals == originals)
        #expect(delivery.question(for: .answer) == grant.text)
        let first = delivery.question(for: .first), second = delivery.question(for: .second)
        #expect(first.hasSuffix("[I1]\n" + originals[0]) && first.contains(lead[1]))
        #expect(second.hasSuffix("[I2]\n" + originals[1]) && second.contains(lead[2]))
        #expect(!first.contains("I2") && !first.contains(lead[2]) && !first.contains(originals[1]))
        #expect(!second.contains("I1") && !second.contains(lead[1]) && !second.contains(originals[0]))
        for part in [first, second, grant.text, delivery.question(for: .planning)] {
            #expect(!part.contains(lead[3]))
        }
        let reversed = Array(originals.reversed())
        var changed = ComparisonDraft(question: draft.question, originals: reversed, mode: .inline)
        changed.choices = edited.choices
        changed.separateChecks = separate
        #expect(ChatComparisonGrant(review, edited: changed) == nil)
        #expect(!delivery.isValid(question: grant.text, originals: reversed, mode: .inline))
        return grant
    }

    /// The same two names appear in consecutive turns in the opposite order.
    /// The synthetic answer mentions I2 first in both prose and a table.
    @Test func numberingRestartsWithEachReviewedPairAndSurvivesReopening() throws {
        let workspace = Workspace(preview: true)
        let connection = try #require(workspace.state.cloudConnections?.first { $0.method == .chatGPTSubscription })
        let enabled = workspace.state.enableCloudConnection(connection.id)
        try #require(enabled)
        let model = try #require(workspace.state.chatModels.first { $0.connectionID == connection.id })
        var chat = Chat(title: "Synthetic", role: .task)
        chat.modelID = model.id
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let a = Offer(name: "A", total: 448), b = Offer(name: "B", total: 510)
        let pairs = [[a, b], [b, a]]
        for (index, pair) in pairs.enumerated() {
            let grant = try approve(pair, target: target, separate: index == 1)
            let answer = """
            **[I2]** Quote \(pair[1].name), **[I1]** Quote \(pair[0].name).

            | Source | Total |
            | --- | --- |
            | [I2] | \(pair[1].total) |
            | [I1] | \(pair[0].total) |
            """
            let rich = MessagePresentation(revision: 1, blocks: [
                MessageBlock(id: "comparison", kind: "markdown", fallback: answer, text: answer)
            ])
            chat.messages.append(Message(grant.text, role: .user))
            chat.messages.append(Message(answer, role: .assistant, presentation: index == 0 ? nil : rich))
        }
        let restored = try reopened(chat)
        try #require(restored.messages.map(\.id) == chat.messages.map(\.id))
        for (index, pair) in pairs.enumerated() {
            let original = restored.messages[2 * index], reply = restored.messages[2 * index + 1]
            let suffix = "[I1]\nI1: \(pair[0].source)\n[I2]\nI2: \(pair[1].source)"
            #expect(original.role == .user && original.text.hasSuffix(suffix))
            #expect(!original.text.contains("Cedar719"))
            let source: String
            switch ChatReplyBody(reply, streaming: false) {
            case .markdown(let text, let transient):
                #expect(index == 0 && !transient)
                source = text
            case .blocks(let blocks):
                try #require(index == 1 && blocks.blocks.map(\.kind) == ["markdown"])
                source = try #require(blocks.blocks.first?.text)
            case .literal(let text):
                #expect(!ChatPresentationMode.enabled)
                source = text
            }
            #expect(source == chat.messages[2 * index + 1].text)
            let sections = ChatMarkdownDocument(source).sections
            guard case .block(let paragraph) = sections.first, case .table(let table) = sections.last else {
                Issue.record("Expected comparison text and a table after Markdown parsing")
                return
            }
            #expect(String(paragraph.text.characters) == "[I2] Quote \(pair[1].name), [I1] Quote \(pair[0].name).")
            #expect(paragraph.text.runs.allSatisfy { $0.link == nil })
            let rows = table.rows.filter { !$0.isHeader }
            try #require(rows.count == 2)
            for (row, number) in zip(rows, [2, 1]) {
                let marker = try #require(row.cells[0]), total = try #require(row.cells[1])
                #expect(String(marker.characters) == "[I\(number)]")
                #expect(String(total.characters) == String(pair[number - 1].total))
                #expect(marker.runs.allSatisfy { $0.link == nil })
            }
        }
    }

    /// Dedicated pairs use fixed assignment order. A generic progress
    /// snapshot can also carry assignments in the opposite source order.
    @Test(arguments: [[1, 2], [2, 1]])
    func completionOrderDoesNotRenameMaterials(_ numbers: [Int]) throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let room = UUID(), origin = UUID(), workspace = UUID(), attempt = UUID()
        var task = RunSummary(title: "Reply", chatID: room, now: now, id: UUID(), inputMessageID: origin)
        task.status = .completed
        let turn = ChatTurnIdentity(workspaceID: workspace, areaID: nil, projectID: nil, chatID: room,
                                    originMessageID: origin, taskID: task.id, attemptID: attempt)
        var one = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .message, sourceOrdinal: numbers[0])
        var two = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .message, sourceOrdinal: numbers[1])
        one.start(at: now)
        two.start(at: now)
        two.finish(.completed, at: now.addingTimeInterval(1))
        one.finish(.completed, at: now.addingTimeInterval(2))
        var end = TaskProgress(workspaceID: workspace, taskID: task.id, chatID: room, originMessageID: origin,
                               attemptID: attempt, sequence: 7, status: .completed, phase: .completed,
                               verified: 0, missing: 0, date: now.addingTimeInterval(3))
        end.subagents = [one, two]
        let page = try reopened(TaskProgressPage(summary: end, events: [], reset: true, hasMore: false))
        var history = ReplyHistory()
        try history.append(page, for: task, origin: origin, turn: turn)
        let items = try #require(history.events.last?.validatedSubagents(for: task))
        #expect(items.map(\.id) == [one.id, two.id])
        #expect(items.compactMap(\.sourceOrdinal) == numbers)
        for (item, number) in zip(items, numbers) {
            let digits = ChatSubagentProgress.title(item).compactMap(\.wholeNumberValue)
            #expect(digits == [item.ordinal, number])
        }
        var unrelated = ReplyHistory()
        #expect(throws: (any Error).self) {
            try unrelated.append(page, for: task, origin: UUID(), turn: turn)
        }
    }
}
#endif
