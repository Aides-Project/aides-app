import AidesCore
import SwiftUI

/// Decide once per row. Message has already checked the structural limits at
/// construction/decoding time; never re-encode a presentation during layout.
enum ChatReplyBody: Equatable {
    case markdown(String, transient: Bool)
    case blocks(MessagePresentation)

    init(_ message: Message, streaming: Bool) {
        let transient = streaming || message.privateReplyExpiry != nil
        if !transient, message.role == .assistant, let presentation = message.presentation {
            self = .blocks(presentation)
        } else {
            self = .markdown(message.text, transient: transient)
        }
    }
}

/// Only recognized block kinds have a renderer. Never interpret a fallback as
/// Markdown, a command, a path or a new rich-message proposal.
enum ChatBlockKind: String, CaseIterable {
    case markdown, code, math, gallery, table, mermaid, file, citation
    case plan, agents, diff, command, tests, chart, component, canvas

    var estimatedHeight: CGFloat {
        switch self {
        case .gallery, .mermaid, .chart, .canvas: 272
        case .table, .plan, .agents, .diff, .command, .tests, .component: 144
        case .file, .citation, .math, .code: 64
        case .markdown: 28
        }
    }

    var requiresLiveScope: Bool {
        switch self {
        case .file, .gallery, .component, .canvas, .diff, .command, .tests, .plan, .agents, .citation: true
        default: false
        }
    }
}

struct ChatMessageBlocks: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let presentation: MessagePresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(presentation.blocks) { block in
                if block.kind == "markdown", let source = block.text, !source.isEmpty, block.artifact == nil {
                    ChatMarkdownView(source: source)
                } else if let kind = ChatBlockKind(rawValue: block.kind), kind != .markdown {
                    let scope = ChatBlockScope(workspace, chat, message, block)
                    ChatBlockSlot(workspace: workspace, chat: chat, message: message,
                                  block: block, kind: kind, scope: scope)
                        .id(scope)
                } else {
                    ChatBlockFallback(block: block)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ChatBlockFallback: View {
    let block: MessageBlock

    var body: some View {
        SelectionText(block.fallback, style: .message)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A row can survive an in-place projection refresh. Tear down any old
/// selection, previews, sheet and requests if its owner or read lease changes.
struct ChatBlockScope: Hashable {
    let session: ChatSession?
    let workspaceID: UUID?
    let chatID: UUID
    let areaID: UUID?
    let projectID: UUID?
    let messageID: UUID
    let revision: Int?
    let blockID: String
    let kind: String
    let artifactID: UUID?
    let artifactRevision: Int?
    let accessRevision: Int?

    @MainActor init(_ workspace: Workspace, _ chat: Chat, _ message: Message, _ block: MessageBlock) {
        session = ChatSession(workspace)
        workspaceID = workspace.currentWorkspaceID
        chatID = chat.id
        areaID = chat.areaID
        projectID = chat.projectID
        messageID = message.id
        revision = message.presentation?.revision
        blockID = block.id
        kind = block.kind
        artifactID = block.artifact?.id
        artifactRevision = block.artifact?.revision
        let restricted = block.artifact != nil || ChatBlockKind(rawValue: kind)?.requiresLiveScope == true
        accessRevision = restricted ? workspace.state.revision : nil
    }
}

@MainActor
struct ChatBlockContext {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let block: MessageBlock
    let scope: ChatBlockScope
    let lifetime: ChatBlockLifetime
    private(set) var isExpanded = false

    init(workspace: Workspace, chat: Chat, message: Message, block: MessageBlock,
         scope: ChatBlockScope, lifetime: ChatBlockLifetime) {
        self.workspace = workspace
        self.chat = chat
        self.message = message
        self.block = block
        self.scope = scope
        self.lifetime = lifetime
    }

    var expanded: Self {
        var copy = self
        copy.isExpanded = true
        return copy
    }

    var fallback: some View { ChatBlockFallback(block: block) }
    var isVisible: Bool { lifetime.visible }

    /// A client-side stale-result guard, never a substitute for host checks.
    var isCurrent: Bool {
        guard isVisible, scope.session != nil, scope == ChatBlockScope(workspace, chat, message, block),
              let owner = workspace.state.chats.first(where: { $0.id == chat.id }),
              owner.areaID == chat.areaID, owner.projectID == chat.projectID,
              owner.archivedAt == chat.archivedAt,
              let item = owner.messages.last(where: { $0.id == message.id }),
              item.role == .assistant, item.privateReplyExpiry == nil,
              let current = item.presentation, current.revision == scope.revision else { return false }
        return current.blocks.first(where: { $0.id == block.id }) == block
    }
}

@MainActor @Observable
final class ChatBlockLifetime {
    private(set) var visible = true

    func invalidate() { visible = false }
}

/// A tall message may span several viewports. Keep a measured placeholder so
/// scrolling past it can release expensive resources without collapsing the row.
private struct ChatBlockSlot: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let block: MessageBlock
    let kind: ChatBlockKind
    let scope: ChatBlockScope

    @ViewState private var inWindow = false
    @ViewState private var inViewport = false
    @ViewState private var height: CGFloat?
    @ViewState private var lifetime: ChatBlockLifetime?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let lifetime {
                let context = ChatBlockContext(workspace: workspace, chat: chat, message: message, block: block,
                                               scope: scope, lifetime: lifetime)
                ChatBlockRenderer(context: context)
                    .id(ObjectIdentifier(lifetime))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured in
                        if measured.isFinite, measured > 0 { height = measured }
                    }
            } else {
                Color.clear.frame(height: height ?? kind.estimatedHeight)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: block.fallback))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { MonitorWindowVisibility { inWindow = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        .onScrollVisibilityChange(threshold: 0.001) { inViewport = $0 }
        .onChange(of: inWindow && inViewport, initial: true) { _, visible in
            if visible {
                lifetime = ChatBlockLifetime()
            } else {
                hide()
            }
        }
        .onDisappear {
            inViewport = false
            hide()
        }
    }

    private func hide() {
        lifetime?.invalidate()
        lifetime = nil
    }
}

struct ChatBlockRenderer: View {
    let context: ChatBlockContext

    var body: some View {
        context.fallback
    }
}
