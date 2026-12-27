import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatCitationLeaseTests {
    private let summary = MessageBlock(id: "src1:R1:pin:summary", kind: "markdown", fallback: "280 minutes", text: "280 minutes")
    private let quote = MessageBlock(id: "src1:R2:pin:excerpt", kind: "markdown", fallback: "Keep this quote", text: "> Keep this quote")
    private let code = MessageBlock(id: "src1:R1:pin:example", kind: "code", fallback: "print(280)", text: "print(280)")
    private let math = MessageBlock(id: "src1:R1:pin:mean", kind: "math", fallback: "280/7", text: "280/7")
    private let groups = MessageBlock(id: "src1:R1:pin:groups", kind: "markdown", fallback: "Weekend 110", text: "Weekend 110")
    private let table = MessageBlock(id: "src1:R1:pin:weekly-table", kind: "table", fallback: "Week")
    private let old = MessageBlock(id: "plain", kind: "markdown", fallback: "Old text", text: "Old text")
    private let first = ContextCitation(id: "R1", kind: .reference, location: .init(UUID()), label: "Week")
    private let second = ContextCitation(id: "R2", kind: .reference, location: .init(UUID()), label: "Notes")

    private var blocks: [MessageBlock] { [summary, quote, code, math, groups, table, old] }
    private func response(authorized: Bool) -> ChatCitationTrace {
        var trace = ContextTrace()
        trace.sources = authorized ? [first, second] : [second]
        var pins = [quote.id: second.id]
        if authorized {
            for item in [summary, code, math, groups, table] { pins[item.id] = first.id }
        }
        return ChatCitationTrace(trace: trace, anchors: pins.filter { $0.key == quote.id || $0.key == summary.id },
                                 displayPins: pins)
    }

    @Test func deniedFirstReadCannotFallBackToMarkdownOrFullCopy() throws {
        let workspace = Workspace(preview: true)
        let message = Message("280 minutes", role: .assistant, presentation: .init(blocks: blocks))
        let scope = ChatSourceScope(workspace, message.id)
        let row = ChatSources()
        #expect(!row.allowsCopy(message, in: workspace))
        #expect(row.allowsCopy(Message("Old text", role: .assistant, presentation: .init(blocks: [old])), in: workspace))
        row.install(response(authorized: false), blocks: blocks, in: workspace, scope: scope, generation: row.generation)
        let index = try #require(row.index)
        #expect(blocks.filter(index.withdrawn) == [summary, code, math, groups, table])
        #expect(index[summary] == nil)
        #expect(index[quote]?.excerpt == quote.fallback)
        #expect(!row.allowsCopy(message, in: workspace))
        row.clear()
        #expect(!row.allowsCopy(message, in: workspace))
        let remount = ChatSources()
        remount.install(response(authorized: true), blocks: blocks, in: workspace, scope: scope, generation: remount.generation)
        #expect(!remount.allowsCopy(message, in: workspace))
        #expect(remount.index?.entries.map(\.id) == ["R2"])
    }

    @Test func staleResponsesAndOpenControlsCannotOutlivePanelDenialOrScope() throws {
        let workspace = Workspace(preview: true)
        let message = Message("280 minutes", role: .assistant, presentation: .init(blocks: blocks))
        var chat = Chat(title: "Report", role: .task)
        chat.messages = [message]
        workspace.state.chats = [chat]
        let scope = ChatSourceScope(workspace, message.id)
        let row = ChatSources()
        let other = ChatSources()
        let oldRequest = row.generation
        row.clear()
        row.install(response(authorized: true), blocks: blocks, in: workspace, scope: scope, generation: oldRequest)
        #expect(row.index == nil)
        row.install(response(authorized: true), blocks: blocks, in: workspace, scope: scope, generation: row.generation)
        let context = ChatBlockContext(workspace: workspace, chat: chat, message: message, block: code,
                                       scope: .init(workspace, chat, message, code), lifetime: ChatBlockLifetime(), sources: row)
        #expect(context.isCurrent)
        #expect(row.allowsCopy(message, in: workspace))
        let index = try #require(row.index)
        let entry = try #require(index[summary])
        workspace.sourceRevocations.record(scope, keys: index.keys(for: entry))
        other.install(response(authorized: true), blocks: blocks, in: workspace, scope: scope, generation: other.generation)
        #expect(!context.isCurrent && !context.isVisible)
        for source in [row, other] {
            #expect(!source.allowsCopy(message, in: workspace))
            #expect(!source.contains(entry, in: scope))
            #expect(source.index?[quote]?.excerpt == quote.fallback)
            #expect(source.index?.withdrawn(math) == true)
        }
        workspace.state.revision += 1
        let fresh = ChatSourceScope(workspace, message.id)
        #expect(!row.allowsCopy(message, in: workspace))
        row.install(response(authorized: true), blocks: blocks, in: workspace, scope: fresh, generation: row.generation)
        #expect(row.allowsCopy(message, in: workspace))
        #expect(!context.isCurrent)
    }

    @Test func anchorAndPinMustBothMatchAndLegacyMessagesRemainReadable() {
        let live = response(authorized: true)
        let missing = ChatCitationIndex(.init(trace: live.trace, anchors: [:], displayPins: live.displayPins), blocks: blocks)
        #expect(missing.withdrawn(summary) && missing.withdrawn(quote))
        let wrong = ChatCitationIndex(.init(trace: live.trace, anchors: live.anchors, displayPins: [code.id: second.id]), blocks: blocks)
        #expect(wrong.withdrawn(code) && wrong.withdrawn(summary))
        let legacy = ChatCitationIndex(.init(trace: live.trace, anchors: live.anchors), blocks: blocks)
        #expect(legacy[summary] != nil && !legacy.withdrawn(old))
        #expect(legacy.withdrawn(code))
        let plain = ChatCitationIndex(.init(trace: live.trace, anchors: [:]), blocks: blocks)
        #expect(plain.withdrawn(summary) && !plain.withdrawn(old))
    }

    @Test func openingOneSourceAlsoInvalidatesAReplacedNeighbourBeforeSync() throws {
        let workspace = Workspace(preview: true)
        let message = Message("280 minutes", role: .assistant, presentation: .init(blocks: blocks))
        let scope = ChatSourceScope(workspace, message.id)
        let row = ChatSources()
        row.install(response(authorized: true), blocks: blocks, in: workspace, scope: scope, generation: row.generation)
        let entry = try #require(row.index?[quote])
        var trace = response(authorized: true).trace
        trace.sources[0] = .init(id: first.id, kind: .reference, location: .init(first.location.id, version: 2),
                                 label: first.label)
        row.check(trace, in: scope)
        #expect(row.contains(entry, in: scope))
        #expect(row.index?.withdrawn(summary) == true)
        #expect(!row.allowsCopy(message, in: workspace))
        row.check(response(authorized: true).trace, in: scope)
        #expect(row.index?.withdrawn(code) == true)
    }
}
