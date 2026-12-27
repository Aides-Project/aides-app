import AidesCore
import SwiftUI

/// Decide once per row. Message has already checked the structural limits at
/// construction/decoding time; never re-encode a presentation during layout.
enum ChatReplyBody: Equatable {
    case literal(String)
    case markdown(String, transient: Bool)
    case blocks(MessagePresentation)

    init(_ message: Message, streaming: Bool) {
        guard ChatPresentationMode.enabled else {
            self = .literal(ChatPresentationMode.durableText(message))
            return
        }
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

    /// An inline table can be several times taller than a generic placeholder.
    /// Starting near its final size prevents a long lazy history from estimating
    /// the bottom beyond the last row. Count inline rows without decoding them
    /// or retrieving a source before the block has actually become visible.
    func estimatedHeight(for block: MessageBlock, typography: DesktopTypography) -> CGFloat {
        guard self == .table, block.artifact == nil, let count = block.payload?["rows"]?.arrayValue?.count else {
            return estimatedHeight
        }
        let viewport = ChatTableLayout.viewportHeight(rows: count, metrics: ChatReadingMetrics(typography))
        // Reading frame control, row count and compact actions, with their gaps.
        return viewport + 30 + 12 + max(44, ceil(typography.uiSize * 3))
    }

    /// Only expand blocks that can use the extra space. Canvas keeps a
    /// single player and presents its own sheet. Task controls stay on the run.
    var usesReadingFrame: Bool {
        switch self {
        case .gallery, .table, .mermaid, .file, .chart, .component: true
        case .markdown, .code, .math, .citation, .plan, .agents, .diff, .command, .tests, .canvas: false
        }
    }

    var requiresLiveScope: Bool {
        switch self {
        case .file, .gallery, .component, .canvas, .diff, .command, .tests, .plan, .agents, .citation: true
        default: false
        }
    }
}

/// A kept projection consumes only its exact attachment ID. Two attachments
/// with the same filename may have different retention decisions.
struct ChatAttachmentRows {
    let labels: [ChatAttachmentLabel]
    let snapshots: MessagePresentation?

    init(message: Message, streaming: Bool) {
        let retained = ChatPresentationMode.enabled && !streaming && message.role == .user ? message.presentation : nil
        let ids = Set(retained?.blocks.map(\.id) ?? [])
        labels = (message.attachments ?? []).filter { !ids.contains($0.id.uuidString) }
        snapshots = retained
    }
}

struct ChatMessageBlocks: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let presentation: MessagePresentation
    var results: ChatReplyResultSlot? = nil
    @ViewState private var reportDraft = ChatReportDraft()
    @Environment(\.chatSources) private var sources
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        if ChatPresentationMode.enabled {
            blocks
                .environment(\.chatReportDraft, reportDraft)
                .onChange(of: workspace.state.revision) { reportDraft.reset() }
                .onChange(of: ChatSession(workspace)) { reportDraft.reset() }
                .onChange(of: message.id) { reportDraft.reset() }
                .onChange(of: presentation.revision) { reportDraft.reset() }
                .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
                    reportDraft.schedule()
                }
                .onDisappear { reportDraft.reset() }
        } else {
            ChatDurableText(text: ChatPresentationMode.durableText(message))
        }
    }

    private var blocks: some View {
        let rows = ChatGallerySequence.rows(presentation.blocks).filter { ChatCitation($0) == nil }
        let boundary = ChatReplyResultSlot.boundary(in: rows)
        return ChatReadingStack(metrics: ChatReadingMetrics(typography)) {
            ForEach(rows.prefix(boundary)) { row($0) }
            if let results { results }
            ForEach(rows.dropFirst(boundary)) { row($0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func row(_ block: MessageBlock) -> some View {
        let index = block.hasSourcePin && sources?.scope == ChatSourceScope(workspace, message.id) ? sources?.index : nil
        if block.hasSourcePin && index?.withdrawn(block) != false {
            Text(index == nil ? ccText("Source not verified.", "尚未核验来源。") :
                L10n.text("This source is no longer available.")).foregroundStyle(.secondary)
                .accessibilityIdentifier("chat-source-withheld")
        } else if block.kind == "markdown", let source = block.text, !source.isEmpty, block.artifact == nil {
            if let entry = index?[block] {
                ChatSourceButton(workspace: workspace, messageID: message.id, entry: entry, inline: true) {
                    ChatCitedParagraph(block: block) {
                        sources?.scope == ChatSourceScope(workspace, message.id) &&
                            sources?.index?.withdrawn(block) == false
                    }
                }
                .id(ChatBlockScope(workspace, chat, message, block))
                .chatReadingEdges(first: block.id.hasSuffix(":excerpt") ? .rich : .paragraph,
                                  last: block.id.hasSuffix(":excerpt") ? .rich : .paragraph)
            } else {
                ChatMarkdownView(source: source)
                    .id(ChatBlockScope(workspace, chat, message, block))
            }
        } else if let kind = ChatBlockKind(rawValue: block.kind), kind != .markdown {
            let scope = ChatBlockScope(workspace, chat, message, block)
            ChatBlockSlot(workspace: workspace, chat: chat, message: message,
                          block: block, kind: kind, scope: scope)
                .id(scope)
        } else {
            ChatBlockFallback(block: block)
                .chatReadingEdges(first: .paragraph, last: .paragraph)
        }
    }
}

/// The emergency reader never parses old Markdown into active affordances.
struct ChatDurableText: View {
    let text: String

    @Environment(\.desktopTypography) private var typography

    var body: some View {
        let metrics = ChatReadingMetrics(typography)
        let spacing = ChatReadingMetrics.extraLineSpacing(font: .systemFont(ofSize: metrics.bodySize),
                                                          target: metrics.bodyLineHeight)
        Text(verbatim: text)
            .desktopContentFont()
            .lineSpacing(spacing)
            .padding(.vertical, spacing / 2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("chat-durable-text")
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
        if let project = chat.projectID {
            areaID = workspace.state.projects.first(where: { $0.id == project })?.areaID
        } else {
            areaID = chat.areaID
        }
        projectID = chat.projectID
        messageID = message.id
        revision = message.presentation?.revision
        blockID = block.id
        kind = block.kind
        artifactID = block.artifact?.id
        artifactRevision = block.artifact?.revision
        let restricted = block.hasSourcePin || block.artifact != nil || ChatBlockKind(rawValue: kind)?.requiresLiveScope == true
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
    private let sources: ChatSources?
    private(set) var isExpanded = false

    init(workspace: Workspace, chat: Chat, message: Message, block: MessageBlock,
         scope: ChatBlockScope, lifetime: ChatBlockLifetime, sources: ChatSources? = nil) {
        self.sources = sources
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

    /// Do not accept a path, URL, client-selected artifact ID, or a second
    /// reference from the payload. Even an export of the displayed data needs
    /// a separate host check using its actual purpose.
    func artifact(for purpose: ArtifactPurpose) async throws -> ArtifactDownload {
        try Task.checkCancellation()
        guard isCurrent, purpose.allowsClientDownload, let reference = block.artifact,
              let workspaceID = scope.workspaceID else { throw CancellationError() }
        let access = ArtifactAccess(workspaceID: workspaceID, areaID: scope.areaID, chatID: chat.id,
                                    messageID: message.id, reference: reference, purpose: purpose)
        let result = try await workspace.artifact(access)
        try Task.checkCancellation()
        guard isCurrent, result.access == access else { throw CancellationError() }
        lifetime.limit(to: result.expiresAt)
        guard isVisible else { throw CancellationError() }
        return result
    }

    var fallback: some View { ChatBlockFallback(block: block) }
    var isVisible: Bool {
        guard lifetime.visible else { return false }
        guard block.hasSourcePin else { return true }
        return sources?.scope == ChatSourceScope(workspace, message.id) &&
            sources?.index?.withdrawn(block) == false
    }

    /// A client-side stale-result guard, never a substitute for host checks.
    var isCurrent: Bool {
        guard ChatPresentationMode.enabled, isVisible, scope.session != nil, scope == ChatBlockScope(workspace, chat, message, block),
              let owner = workspace.state.chats.first(where: { $0.id == chat.id }),
              owner.areaID == chat.areaID, owner.projectID == chat.projectID,
              owner.archivedAt == chat.archivedAt,
              let item = owner.messages.last(where: { $0.id == message.id }),
              item.role == message.role, item.privateReplyExpiry == nil,
              item.role == .assistant || (item.role == .user && ["file", "gallery"].contains(block.kind)
                                           && block.artifact != nil),
              let current = item.presentation, current.revision == scope.revision else { return false }
        return current.blocks.first(where: { $0.id == block.id }) == block
    }
}

@MainActor @Observable
final class ChatBlockLifetime {
    private var active = true
    private(set) var expiresAt: Date?

    var visible: Bool { active && (expiresAt.map { $0 > .now } ?? true) }

    func invalidate() { active = false }

    /// Neither a later export nor a second read may extend a preview lease.
    func limit(to date: Date?) {
        guard let date, expiresAt.map({ date < $0 }) ?? true else { return }
        expiresAt = date
        checkClock()
    }

    func checkClock() {
        if let expiresAt, expiresAt <= .now { invalidate() }
    }

    func waitForExpiry() async {
        guard let expiresAt else { return }
        do {
            while active, !Task.isCancelled {
                let remaining = expiresAt.timeIntervalSinceNow
                guard remaining > 0 else { invalidate(); return }
                try await Task.sleep(for: .seconds(min(remaining, 3_600)))
            }
        } catch { return }
    }
}

/// A tall message may span several viewports. Keep a measured placeholder so
/// scrolling past it can release expensive resources without collapsing the row.
private struct ChatBlockSlot: View {
    @Environment(\.chatSources) private var sources
    @Environment(\.desktopTypography) private var typography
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
                                               scope: scope, lifetime: lifetime, sources: sources)
                Group {
                    if !context.isVisible || (scope.accessRevision != nil && !context.isCurrent) {
                        VStack(alignment: .leading, spacing: 4) {
                            if !block.hasSourcePin {
                                let pages = ChatGallerySequence.items(from: block, in: message)
                                ForEach(pages.isEmpty ? [block] : pages) { ChatBlockFallback(block: $0) }
                            }
                            Text(scope.session == nil ? ccText("Check the workspace connection.", "请检查工作区连接。") :
                                ccText("Content unavailable. Check access or expiry.", "内容不可用，请检查权限或有效期。"))
                                .desktopUIFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if kind.usesReadingFrame {
                        ChatBlockFrame(context: context) { child in
                            ChatBlockRenderer(context: child)
                        }
                    } else {
                        ChatBlockRenderer(context: context)
                    }
                }
                    .id(ObjectIdentifier(lifetime))
                    .task(id: lifetime.expiresAt) { await lifetime.waitForExpiry() }
                    .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
                        lifetime.checkClock()
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured in
                        if measured.isFinite, measured > 0 { height = measured }
                    }
            } else {
                Color.clear.frame(height: height ?? kind.estimatedHeight(for: block, typography: typography))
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
        switch ChatBlockKind(rawValue: context.block.kind) {
        case .code: ChatCodeBlock(context: context)
        case .math: ChatMathBlock(context: context)
        case .gallery: ChatGalleryBlock(context: context)
        case .table: ChatTableBlock(context: context)
        case .mermaid: ChatMermaidBlock(context: context)
        case .file: ChatFileBlock(context: context)
        case .citation: ChatCitationBlock(context: context)
        case .plan: ChatPlanBlock(context: context)
        case .agents: ChatAgentsBlock(context: context)
        case .diff: ChatDiffBlock(context: context)
        case .command: ChatCommandBlock(context: context)
        case .tests: ChatTestsBlock(context: context)
        case .chart: ChatChartBlock(context: context)
        case .component: ChatComponentBlock(context: context)
        case .canvas: ChatCanvasBlock(context: context)
        case .markdown, nil: context.fallback
        }
    }
}
