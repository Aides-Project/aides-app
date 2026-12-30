import AidesCore
import SwiftUI

/// A second window may change the staged turn while this review is open.
/// Compare the complete wire value only when committing. No material leaves memory.
struct ChatReviewBaseline: Equatable {
    private let value: Data?

    init(_ initial: TurnSelection?) {
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = .sortedKeys
        value = try? encoder.encode(initial)
    }

    func matches(_ current: TurnSelection?) -> Bool {
        value != nil && value == Self(current).value
    }
}

/// A short ID appears only when the visible project and Area still collide.
struct ChatReferenceNames {
    private let titles: [UUID: String]

    init(_ state: AppState) {
        let chats = state.chats.filter { $0.archivedAt == nil }
        let byName = Dictionary(grouping: chats, by: chatTitle)
        var result = [UUID: String]()
        for (name, group) in byName where group.count > 1 {
            let scopes = Dictionary(grouping: group) { chat in
                let project = state.projects.first { $0.id == chat.projectID }
                let areaID = project?.areaID ?? chat.areaID
                let area = state.areas.first { $0.id == areaID }?.name
                let root = area ?? (areaID == nil && chat.projectID == nil ? L10n.text("Home") : nil)
                return [root, project?.name].compactMap { $0 }.joined(separator: " / ")
            }
            for (scope, duplicates) in scopes {
                for chat in duplicates {
                    let context = scope.isEmpty ? name : "\(name) (\(scope))"
                    result[chat.id] = duplicates.count > 1 || scope.isEmpty ?
                        context + " #" + chat.id.uuidString.prefix(8) : context
                }
            }
        }
        titles = result
    }

    func title(_ chat: Chat) -> String {
        if chat.title.trimmed.isEmpty { return L10n.text("New Chat") }
        let title = titles[chat.id] ?? chatTitle(chat)
        return ModelContent.classify(title) == .credential ? L10n.text("Chat") : title
    }
}

enum ChatReviewOptions {
    /// A suspended account or an expired permission can change the visible
    /// subset without updating the catalog revision. Ordering is incidental.
    static func unchanged(_ shown: Set<UUID>, from before: ContextOptions, to after: ContextOptions) -> Bool {
        guard before.revision == after.revision else { return false }
        let original = Dictionary(grouping: before.items.filter { shown.contains($0.id) }, by: \.id)
        return original.count == shown.count && original.values.allSatisfy { $0.count == 1 } &&
            original == Dictionary(grouping: after.items.filter { shown.contains($0.id) }, by: \.id)
    }
}

struct UsedContext: View {
    let workspace: Workspace
    let message: Message
    let sources: ChatSources
    @ViewState private var expanded = false
    @ViewState private var hasContext = false
    @ViewState private var sourceCount = 0
    @ViewState private var trace: ContextTrace?
    @ViewState private var failed = false
    @ViewState private var retryID = 0
    @ViewState private var editing: ContextCitation?
    private struct AboutSource: Identifiable {
        let id = UUID()
        let revision: Int
    }
    @ViewState private var aboutSource: AboutSource?
    @ViewState private var hasNameSource = false

    private struct Request: Equatable {
        let message: UUID
        let session: ChatSession?
        let active: ChatSourceScope?
        let revision: Int?
        let retryID: Int
    }

    var body: some View {
        let scope = ChatSourceScope(workspace, message.id)
        let blocks = message.presentation?.blocks ?? []
        let inline = blocks.contains(where: \.hasSourcePin)
        let request = Request(message: message.id, session: scope.session, active: expanded || inline ? scope : nil,
                              revision: message.presentation?.revision, retryID: retryID)
        let index = sources.scope == scope ? sources.index : nil
        VStack(alignment: .leading, spacing: 0) {
            if failed, scope.session != nil {
                Button(ccText("Retry loading sources", "重新读取来源")) { retryID += 1 }
                    .desktopLink().desktopUIFont(.callout)
            } else if hasContext, scope.session != nil {
                // The disclosure includes instructions and memories, even
                // though only references receive an inline citation number.
                let count = index?.entries.count ?? sourceCount
                let title = count > 0 ? ccText(count == 1 ? "1 source" : "\(count) sources", "\(count) 个来源")
                    : L10n.text("Context used")
                if hasNameSource {
                    Text(ccText("This local draft stays in the chat and won’t be used for follow-ups.",
                                "这段本地草稿保留在对话中，不会自动带入后续消息。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).padding(.top, 8)
                }
                DisclosureGroup(title, isExpanded: $expanded) {
                    if let trace, let index {
                        VStack(alignment: .leading, spacing: 8) {
                            if let revision = trace.preferredNameRevision {
                                Button(ccText("View current name setting", "查看称呼的当前状态")) {
                                    aboutSource = AboutSource(revision: revision)
                                }
                                    .desktopLink().accessibilityIdentifier("about-name-source")
                                Text(ccText("Provided to the host’s local model for this reply only.",
                                            "仅在这次回复中提供给主机的本地模型。"))
                            }
                            if trace.calls > 0 && !index.entries.isEmpty {
                                Text(ccText("These sources were provided to the model. The list cannot tell which ones shaped the reply.",
                                            "以下来源已提供给模型。清单无法说明模型实际采纳了哪些内容。"))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            ForEach(Array(trace.omissions.enumerated()), id: \.offset) { Text(L10n.lookup($0.element)) }
                            ForEach(index.entries) { entry in
                                ChatSourceButton(workspace: workspace, messageID: message.id, entry: entry) {
                                    Text(verbatim: entry.title)
                                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                }
                                .accessibilityIdentifier("chat-source-list-item")
                                if let owner = entry.displayScope {
                                    Text(verbatim: owner.scopeTitle(in: workspace.state))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                } else if let source = entry.source.location.workspaceSource {
                                    WorkspaceSourceCaption(details: .init(source, in: workspace.state), readOnly: true)
                                }
                                if entry.source.kind == .memory || entry.source.kind == .instruction {
                                    Button(ccText("Review or correct", "查看或更正")) {
                                        guard scope == ChatSourceScope(workspace, message.id),
                                              sources.contains(entry, in: scope) else { return }
                                        editing = entry.source
                                    }.desktopLink().accessibilityIdentifier("chat-source-edit-memory")
                                    .accessibilityLabel(ccText("Review or correct ", "查看或更正") + entry.title)
                                }
                            }
                            if trace.calls > 1 {
                                Text(verbatim: ccText("\(trace.calls) model requests", "调用模型 \(trace.calls) 次"))
                            }
                            ForEach(Array((trace.attachmentLabels ?? []).enumerated()), id: \.offset) { Text(verbatim: $0.element) }
                        }.padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .accessibilityIdentifier("chat-source-list")
                .padding(.top, 10)
            }
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            trace = nil
            sources.clear()
            let generation = sources.generation
            failed = false
            guard request.session != nil, !workspace.isPreview || (inline && request.session?.lease != nil) else {
                hasContext = false
                return
            }
            let value: ChatCitationTrace
            do {
                value = try await workspace.authenticated().get(
                    ["context", "trace", message.id.uuidString], query: [URLQueryItem(name: "display", value: "citation")])
            } catch {
                guard !Task.isCancelled, generation == sources.generation,
                      request.session == ChatSession(workspace) else { return }
                if case ServerError.response(let status, _) = error, [401, 403, 404].contains(status),
                   request.active == ChatSourceScope(workspace, message.id) {
                    workspace.sourceRevocations.record(scope, keys: Set(blocks.compactMap(\.sourcePinKey)))
                }
                hasContext = false
                failed = true
                return
            }
            guard !Task.isCancelled, generation == sources.generation, request.session == ChatSession(workspace) else { return }
            let index: ChatCitationIndex
            if let active = request.active {
                guard active == ChatSourceScope(workspace, message.id) else { return }
                sources.install(value, blocks: blocks, in: workspace, scope: active, generation: generation)
                guard let live = sources.index else { return }
                index = live
                trace = value.trace
            } else {
                // Ordinary collapsed rows keep only presence and count.
                index = ChatCitationIndex(value, blocks: blocks)
            }
            let other = value.trace.preferredNameRevision != nil || !value.trace.omissions.isEmpty || value.trace.calls > 1 ||
                value.trace.attachmentLabels?.isEmpty == false
            sourceCount = index.entries.count
            hasNameSource = value.trace.preferredNameRevision != nil
            hasContext = !index.entries.isEmpty || other
        }
        .sheet(item: $editing) { source in
            MemorySettingsView(workspace: workspace, reveal: source)
                .managementSheetSize().privacySensitive()
        }
        .sheet(item: $aboutSource) { source in
            AboutMeSourceSheet(workspace: workspace, revision: source.revision)
        }
        .onChange(of: scope.session) { editing = nil; hasNameSource = false }
        .onChange(of: workspace.workspaceResetRevision) { aboutSource = nil }
        .onChange(of: message.id) { editing = nil; aboutSource = nil; hasNameSource = false }
        .onDisappear { trace = nil; sources.clear(); expanded = false; editing = nil }
    }
}

extension TurnOption {
    func canChoose(local: Bool, preview: String?, selection: TurnSelection) -> Bool {
        guard selection.acceptsIndividualReference, kind == .reference || kind == .skill else { return false }
        return local || (eligible && (preview != nil || selection.approved.contains(id)))
    }

    var displayTitle: String {
        if kind == .instruction { return L10n.text("Standing instructions") }
        if kind == .memory && label == "latest" { return L10n.text("Latest chat goal") }
        if ModelContent.classify(label) == .credential { return L10n.text("Source") }
        return label.isEmpty ? L10n.text("Memory") : label
    }
}
