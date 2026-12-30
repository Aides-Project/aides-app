import AidesCore
import SwiftUI

/// An explicitly typed trigger at a word boundary. A paste, programmatic
/// draft restoration or an edit inside a path never starts completion.
struct ComposerMention: Equatable {
    let kind: ContextKind
    let range: NSRange
    let query: String

    static func parse(_ text: String, caret: NSRange, typed: String?, prior: Self?) -> Self? {
        guard caret.length == 0, let cursor = Range(caret, in: text)?.lowerBound,
              cursor == text.endIndex || text[cursor].isWhitespace else { return nil }
        let prefix = text[..<cursor]
        let start = prefix.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        let token = text[start..<cursor]
        guard let first = token.first, first == "/" || first == "@", token.count <= 100 else { return nil }
        let range = NSRange(start..<cursor, in: text)
        if prior?.range.location != range.location {
            guard typed == String(first), token.count == 1 else { return nil }
        }
        let query = String(token.dropFirst())
        guard !query.contains(where: { "/@:\\".contains($0) }) else { return nil }
        return Self(kind: first == "/" ? .skill : .reference, range: range, query: query)
    }

    func isCurrent(in text: String) -> Bool {
        guard let range = Range(range, in: text) else { return false }
        return text[range] == (kind == .skill ? "/" : "@") + query
    }
}

struct ChatTurnTarget: Equatable {
    let session: ChatSession
    let workspaceID: UUID?
    let route: ChatModelRoute
    let chatID: UUID
    let area: UUID?
    let project: UUID?
    let revision: Int
    let preference: Int?

    @MainActor init?(_ workspace: Workspace, chat: Chat, model: ModelProfile?) {
        guard let session = ChatSession(workspace), let model,
              let route = ChatModelRoute(model, in: workspace.state), route.available(in: workspace.state) else { return nil }
        self.session = session
        workspaceID = workspace.currentWorkspaceID
        self.route = route
        chatID = chat.id
        area = chat.projectID.flatMap { id in workspace.state.projects.first { $0.id == id }?.areaID } ?? chat.areaID
        project = chat.projectID
        revision = workspace.state.revision
        preference = workspace.state.settings.preferenceRevision
    }

    /// Only for keeping the picker mounted while it rechecks its catalog.
    /// Other users (including page offers) still require the full revision.
    func sameReview(as other: Self?) -> Bool {
        guard let other else { return false }
        return session == other.session && workspaceID == other.workspaceID && chatID == other.chatID &&
            area == other.area && project == other.project && route == other.route && preference == other.preference
    }

    func initialSelection(_ revision: Int) -> TurnSelection {
        var selection = TurnSelection(revision: revision)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = preference
        return selection
    }

    /// Start fresh rather than carrying over a previous document, skill or grant.
    func messageOnlySelection(_ revision: Int) -> TurnSelection {
        var selection = initialSelection(revision)
        selection.messageOnly = true
        return selection
    }

    func supportsSubagents(in options: ContextOptions) -> Bool {
        guard options.subagentVersion == 1, options.sharedSubagentVersion == 1 else { return false }
        if route.kind.isLocal {
            return route.kind == .mlx && route.connectionID == nil &&
                route.credentialRevision == nil && route.method == nil
        }
        return route.connectionID != nil && route.credentialRevision != nil && route.method?.kind == route.kind
    }

    func supportsCloudSubagents(in options: ContextOptions) -> Bool {
        !route.kind.isLocal && supportsSubagents(in: options)
    }

    func accepts(_ selection: TurnSelection, in options: ContextOptions) -> Bool {
        // A final review belongs to one submission. Never restore its approved
        // message or audience projection in the source editor.
        guard selection.preferredName == nil, selection.isEditableSubagentSelection else { return false }
        if let browse = selection.chatBrowse {
            guard selection.agentTools == nil, selection.permitsChatBrowse,
                  route.kind == .openAI || route.kind == .chatGPT,
                  options.chatBrowse == browse.offer, browse.offer.version == 1,
                  browse.offer.workspace == workspaceID, browse.offer.host == session.device else { return false }
        }
        if let tools = selection.agentTools {
            guard selection.permitsAgentTools, tools.web || tools.terminal, options.agentTools == tools.offer,
                  tools.matchesTerminalOffer(options), tools.offer.version == 1, tools.offer.workspace == workspaceID,
                  tools.offer.host == session.device else { return false }
        }
        if let interval = selection.reviewedInterval {
            guard interval.route == route, interval.chat == chatID else { return false }
        }
        guard selection.messageOnly != true ||
                (options.supportsMessageOnly == true && selection.compatibleWithMessageOnly) else { return false }
        let approved = Set(selection.approved)
        let allowed = options.items.filter { route.kind.isLocal || $0.eligible }
        let documents = Set(allowed.filter { $0.kind == .reference }.map(\.id))
        guard route.kind.isLocal || selection.lookup || !selection.requiresCloudLookup(in: options) else { return false }
        if selection.subagents == true {
            guard supportsSubagents(in: options), selection.lookup,
                  selection.permitsSubagents(local: route.kind.isLocal) else { return false }
        }
        guard selection.selectedOnly != true || (options.supportsSelectedOnly == true &&
              selection.compatibleWithSelectedOnly && !selection.lookup && selection.approvePreference != true &&
              approved.allSatisfy { selection.documents.contains($0) || selection.skill == $0 }),
              selection.acceptsCanvas(in: allowed),
              selection.acceptsReport(in: options, local: route.kind.isLocal),
              WorkspaceLookup.accepts(selection, in: options, workspace: workspaceID, local: route.kind.isLocal),
              selection.analysisDocuments == nil || options.supportsAnalysis(count: selection.documents.count),
              selection.acceptsAnalysis(local: route.kind.isLocal),
              selection.revision == options.revision, selection.modelID == route.modelID,
              selection.connectionID == route.connectionID, selection.credentialRevision == route.credentialRevision,
              selection.preferenceRevision == preference, selection.withinLimits,
              approved.isSubset(of: Set(allowed.map(\.id))), Set(selection.documents).isSubset(of: documents),
              route.kind.isLocal || (selection.reference == nil && Set(selection.documents).isSubset(of: approved))
        else { return false }
        if let skill = selection.skill {
            guard allowed.contains(where: { $0.kind == .skill && $0.id == skill }),
                  route.kind.isLocal || approved.contains(skill) else { return false }
        }
        return true
    }
}

extension ChatDocumentRequest {
    func find(in options: ContextOptions, for target: ChatTurnTarget) -> TurnOption? {
        guard target.chatID == chatID, target.area != nil else { return nil }
        return options.items.first { $0.kind == .reference && $0.id == document && $0.version == version }
    }
}

extension TurnSelection {
    var withinLimits: Bool { approved.count <= 64 && documents.count <= 8 }

    var isEditableSubagentSelection: Bool { delivery == nil && sharedSubagentInput == nil }

    /// A local lookup flag is part of the subtask choice. A cloud lookup
    /// is a separate user decision and survives disabling subtasks.
    mutating func clearSubagentConsent(local: Bool) {
        if local && subagents == true { lookup = false }
        subagents = nil
        sharedSubagentInput = nil
        delivery = nil
    }

    func grantingSubagents(local: Bool) -> TurnSelection? {
        guard isEditableSubagentSelection, local || lookup else { return nil }
        var next = self
        next.subagents = true
        next.lookup = true
        return next.permitsSubagents(local: local) ? next : nil
    }

    func requiresCloudLookup(in options: ContextOptions) -> Bool {
        analysisDocuments != nil || options.items.contains { $0.kind == .progress && approved.contains($0.id) }
    }

    mutating func useOnlyMaterial(_ on: Bool) {
        guard handoffChatID == nil else { return }
        selectedOnly = on ? true : nil
        guard on else { return }
        messageOnly = nil
        lookup = false
        clearSubagentConsent(local: connectionID == nil)
        approvePreference = nil
        reference = nil
        record = nil
        approveRecord = nil
        reviewedInterval = nil
        let files = (workspaceSources ?? []).filter { $0.kind == .document || $0.kind == .file }
        workspaceSources = files.isEmpty ? nil : files
        analysisConnector = nil
        analysisDocuments = nil
        reportCanvas = nil
        canvasRevision = nil
        canvasSummary = nil
        let allowed = Set(documents + [skill].compactMap { $0 })
        approved.removeAll { !allowed.contains($0) }
    }

    mutating func remove(_ id: UUID) {
        if approved.contains(id) || documents.contains(id) || skill == id || reference == id {
            clearSubagentConsent(local: connectionID == nil)
        }
        if analysisDocuments?.contains(id) == true { analysisDocuments = nil }
        if skill == id { skill = nil }
        if reference == id { reference = nil }
        if canvasSummary?.documentID == id { canvasSummary = nil }
        if reportCanvas?.documentID == id { reportCanvas = nil }
        if analysisConnector == id { analysisConnector = nil }
        approved.removeAll { $0 == id }
        documents.removeAll { $0 == id }
    }

    mutating func includeLocal(_ item: TurnOption) {
        guard messageOnly != true else { return }
        clearSubagentConsent(local: true)
        if analysisDocuments?.contains(item.id) == false { analysisDocuments = nil }
        if item.kind == .skill {
            if let skill { remove(skill) }
            skill = item.id
        } else if item.kind == .reference, !documents.contains(item.id) { documents.append(item.id) }
        if !approved.contains(item.id) { approved.append(item.id) }
    }

    /// Number the visible chips in assignment order, independent of
    /// catalog sorting. The task journal retains ordinals, never file names.
    func chips(in items: [TurnOption]) -> [TurnOption] {
        guard let analysisDocuments, analysisDocuments == documents,
              AnalysisWorkerProgress.supportedCounts.contains(analysisDocuments.count) else {
            return items.filter { approved.contains($0.id) }
        }
        return analysisDocuments.compactMap { id in items.first { $0.id == id && $0.kind == .reference } }
    }

    var hasChoices: Bool {
        stagesHostTools || limitedToMessage || selectedOnly == true || hasReportChoices || workspaceSources != nil ||
            handoffChatID != nil || !approved.isEmpty || !documents.isEmpty ||
            skill != nil || reference != nil || record != nil || lookup || approvePreference == true
    }
}

@MainActor
@Observable
final class ChatTurnSources {
    var mention: ComposerMention? {
        didSet { if mention != oldValue { focusedID = nil } }
    }
    var focusedID: UUID?
    var confirmID: UUID?
    var options: ContextOptions?
    var loaded: ChatTurnTarget?
    var failure: String?
    var retry = 0

    var candidates: [TurnOption] {
        guard let mention, let loaded else { return [] }
        return (options?.items ?? []).filter { item in
            item.kind == mention.kind && (loaded.route.kind.isLocal || item.eligible) &&
                (mention.query.isEmpty || item.displayTitle.localizedStandardContains(mention.query))
        }
    }

    func move(_ direction: Int) -> Bool {
        let items = candidates
        guard !items.isEmpty else { return false }
        let index = items.firstIndex { $0.id == focusedID } ?? (direction > 0 ? -1 : items.count)
        focusedID = items[max(0, min(items.count - 1, index + direction))].id
        return true
    }

    func chooseFocused() -> Bool {
        guard let focusedID, candidates.contains(where: { $0.id == focusedID }) else { return false }
        confirmID = focusedID
        return true
    }

    static func mayReference(_ message: Message) -> Bool {
        message.role != .system && message.privateReplyExpiry == nil && message.handoff == nil &&
            ModelContent.classify(message.text) != .credential
    }

    static func availableReference(_ id: UUID?, in state: AppState) -> Bool {
        guard let id else { return true }
        return state.chats.contains { source in
            source.archivedAt == nil && source.messages.contains { $0.id == id && mayReference($0) }
        }
    }

    func checked(_ selection: TurnSelection?, for target: ChatTurnTarget?, in state: AppState) -> Bool {
        guard let selection else { return true }
        guard let target, target == loaded, let options, target.accepts(selection, in: options),
              WorkspaceLookup.available(selection, from: target.area, in: state) else { return false }
        return Self.availableReference(selection.reference, in: state)
    }
}

struct TurnReview: Equatable {
    let id: UUID
    let revision: Int
    let mention: ComposerMention?
}

struct ChatTurnBar: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let chat: Chat
    let target: ChatTurnTarget?
    let sources: ChatTurnSources
    let editor: ChatComposerFocus
    @Binding var document: ChatDocumentRequest?
    var sharedConfirmed = false
    let review: (TurnReview?) -> Void

    private var selection: TurnSelection? { workspace.turnSelections[chat.id] }
    private var incoming: ChatDocumentRequest? { document?.chatID == chat.id ? document : nil }
    private var scoped: Bool { target != nil && target == sources.loaded }
    private var valid: Bool { sources.checked(selection, for: target, in: workspace.state) }

    private struct Scope: Equatable {
        let target: ChatTurnTarget?
        let request: ChatDocumentRequest?
        let retry: Int
    }

    private var scope: Scope? {
        guard selection != nil || incoming != nil || sources.mention != nil else { return nil }
        return Scope(target: target, request: incoming, retry: sources.retry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let selection {
                if let destination = selection.handoffChatID {
                    unavailableRequest(selection, destination: destination)
                } else if valid, let items = sources.options?.items {
                    chips(selection, items: items)
                    if sharedConfirmed && selection.subagents == true {
                        Text(ccText("Full-message sharing is allowed for this turn. You can change it in Sources.",
                                    "本条已允许整条分工，可在来源中更改。"))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("chat-shared-checks-allowed")
                    }
                } else if scoped || target == nil {
                    if scoped, let issue = sources.options?.unavailableAccounts?.first(where: {
                        selection.approved.contains($0.id) && $0.workspace == workspace.currentWorkspaceID
                    }) {
                        AccountAccessNotice(workspace:workspace,issue:issue)
                    }
                    HStack {
                        Label(invalidSourceMessage(selection), systemImage: "exclamationmark.triangle")
                            .accessibilityIdentifier("chat-review-invalid-sources")
                        Button(L10n.text("Review sources")) { review(nil) }.disabled(target == nil)
                        Button(workspace.nameDrafts.contains(chat.id) ? ccText("Remove from this message", "从本条移除")
                    : L10n.text("Clear")) { workspace.clearSources(in: chat.id) }
                    }.desktopUIFont(.callout)
                } else if sources.failure == nil { ProgressView().controlSize(.small) }
            }
            if let failure = sources.failure {
                HStack {
                    Text(failure).fixedSize(horizontal: false, vertical: true)
                    if scope != nil {
                        Button(L10n.text("Retry")) { sources.retry += 1 }
                    }
                    if sources.mention == nil && document == nil && selection != nil && !scoped {
                        Button(ccText("Clear sources", "清除来源")) {
                            workspace.clearSources(in: chat.id)
                            sources.failure = nil
                        }
                    } else {
                        Button(L10n.text("Close")) {
                            sources.failure = nil
                            sources.mention = nil
                            document = nil
                            if selection != nil && !scoped { sources.retry += 1 }
                        }
                    }
                }.foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
            } else if let incoming, scoped, let target, let options = sources.options,
                      let offer = incoming.currentOffer(for:target,options:options) {
                VStack(alignment:.leading,spacing:6) {
                    Text(offer.text("label")).desktopUIFont(.callout,weight:.medium)
                    Text(offer.text("details")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).textSelection(.enabled)
                    ScrollView {
                        Text(offer.text("preview")).desktopContentFont().textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(maxHeight:125)
                    if !target.route.kind.isLocal {
                        Label(ccText("Cloud model \(target.route.model)", "云端模型 \(target.route.model)"),
                              systemImage: "cloud").desktopUIFont(.callout)
                    }
                    SettingsActions {
                        if !workspace.nameDrafts.contains(chat.id) && selection?.stagesHostTools != true && selection?.messageOnly != true && selection?.canvasSummary == nil && selection?.analysisDocuments == nil && selection?.hasReportChoices != true &&
                            selection?.workspaceSources == nil && selection?.subagents != true &&
                            (target.route.kind.isLocal || offer.flag("eligible")) {
                            Button(target.route.kind.isLocal ? L10n.text("Use in a Chat") : ccText("Allow once with the next message", "允许随下一条消息发送一次")) {
                                guard ChatSession(workspace) == target.session, target.route.available(in:workspace.state),
                                      target.revision == workspace.state.revision, valid else { return }
                                var choice = selection ?? target.initialSelection(options.revision)
                                choice.record = incoming.document
                                choice.approveRecord = !target.route.kind.isLocal
                                workspace.turnSelections[chat.id] = choice
                                document = nil
                            }
                        } else { Text(L10n.text("Permission denied.")) }
                        Button(L10n.text("Cancel")) { document = nil }
                    }
                }
            } else if incoming != nil && target == nil {
                HStack {
                    Text(L10n.text("Choose a model to review the selected document."))
                    Button(L10n.text("Cancel")) { document = nil }
                }.desktopUIFont(.callout)
            } else if sources.mention != nil, target != nil {
                if scoped { suggestions } else { ProgressView().controlSize(.small) }
            }
        }
        .desktopLink()
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(workspace.isWorking)
        .task(id: scope) { await load(scope) }
        .onChange(of: sources.confirmID) { _, id in
            sources.confirmID = nil
            if let item = sources.candidates.first(where: { $0.id == id }) { choose(item) }
        }
    }

    private var suggestions: some View {
        let items = sources.candidates
        return Group {
            if items.isEmpty {
                Text(L10n.text("No matching sources in this chat.")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(items) { item in
                                Button { choose(item) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: item.kind == .skill ? "sparkles" : "doc.text")
                                        Text(item.displayTitle).desktopUIFont(.body, weight: .regular).lineLimit(1)
                                        Spacer()
                                        if target?.route.kind.isLocal == false {
                                            Text(L10n.text("Review content")).desktopUIFont(.caption)
                                        }
                                    }
                                    .fontWeight(.regular)
                                    .padding(.horizontal, 8).frame(height: 32)
                                    .background(sources.focusedID == item.id ? palette.selection.background : .clear,
                                                in: .rect(cornerRadius: 7))
                                    .contentShape(.rect)
                                }.buttonStyle(.plain).help(item.displayTitle).id(item.id)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(3, items.count)) * 34)
                    .onChange(of: sources.focusedID) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
        }
    }

    private func unavailableRequest(_ selection: TurnSelection, destination: UUID) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let source = selection.workspaceSources?.first, source.workspace == workspace.currentWorkspaceID {
                let chats = WorkspaceLookup.destinations(for: source, from: target?.area, in: workspace.state)
                if let chat = chats.first(where: { $0.id == destination }) {
                    Text(verbatim: WorkspaceLookup.destinationTitle(chat, in: chats))
                }
            }
            Text(verbatim: WorkspaceLookup.unavailableRequest)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(DesktopWarning())
            Button(ccText("Remove change request", "移除更改请求")) {
                guard var current = workspace.turnSelections[chat.id],
                      ChatReviewBaseline(selection).matches(current) else { return }
                current.removeLegacyHandoff()
                workspace.turnSelections[chat.id] = current.hasChoices ? current : nil
            }
            .accessibilityIdentifier("workspace-remove-change-request")
        }
        .desktopUIFont(.callout)
    }

    private func invalidSourceMessage(_ selection: TurnSelection) -> String {
        if selection.subagents == true, scoped, let target, let options = sources.options,
           !target.supportsSubagents(in: options) { return ChatSubagentConsent.unavailable }
        if selection.messageOnly == true && scoped && sources.options?.supportsMessageOnly != true {
            return L10n.text("This host cannot guarantee a reply limited to this message.")
        }
        return L10n.text("Review sources after a model or permission change.")
    }

    private func chips(_ selection: TurnSelection, items: [TurnOption]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if let browse = selection.chatBrowse {
                    Button(browse.desktopLabel) { review(nil) }
                        .accessibilityIdentifier("chat-browse-review")
                }
                if let grant = selection.agentTools {
                    Button(grant.desktopLabel) { review(nil) }
                        .accessibilityIdentifier("chat-agent-tool-review")
                }
                if selection.messageOnly == true {
                    Button(L10n.text("This message only")) { review(nil) }
                        .accessibilityIdentifier("chat-message-only-review")
                }
                if selection.selectedOnly == true {
                    Button(L10n.text("Use only selected material")) { review(nil) }
                        .accessibilityIdentifier("chat-selected-only-review")
                }
                if selection.subagents == true {
                    let local = target?.route.kind.isLocal == true
                    let label = local ? ccText("Local subtasks for this message", "仅本条允许本地子任务")
                                      : ccText("Cloud subtasks for this message", "仅本条允许云端子任务")
                    let short = local ? ccText("Local subtasks", "本地子任务") : ccText("Cloud subtasks", "云端子任务")
                    Button(sharedConfirmed ? short : label) { review(nil) }
                        .padding(.trailing, sharedConfirmed ? 10 : 0)
                        .accessibilityLabel(label)
                        .accessibilityIdentifier("chat-subagent-review")
                }
                let picks = selection.workspaceSources ?? []
                if let interval = selection.reviewedInterval {
                    Button {
                        review(nil)
                    } label: {
                        Label(interval.summary(in: chat), systemImage: "quote.bubble")
                    }.accessibilityIdentifier("chat-interval-review")
                    Button {
                        workspace.clearSources(in: chat.id)
                    } label: {
                        Image(systemName: "xmark").frame(width: 18, height: 18).contentShape(Rectangle())
                    }.accessibilityLabel(ccText("Remove conversation range", "移除这段对话"))
                }
                let individual = selection.reviewedInterval == nil ? picks : []
                let ordered = WorkspaceMessageOrder.resolve(individual, in: workspace.state)
                ForEach(ordered ?? individual, id: \.self) { source in
                    let label = source.lookupLabel(in: workspace.state, chronological: ordered)
                    Button { review(nil) } label: {
                        Label(label, systemImage: "quote.bubble")
                            .lineLimit(1).frame(maxWidth: 220)
                    }.help(label)
                    Button {
                        var next = selection
                        next.removeWorkspaceSource(source)
                        workspace.turnSelections[chat.id] = next.hasChoices ? next : nil
                    } label: {
                        Image(systemName: "xmark").frame(width: 18, height: 18).contentShape(.rect)
                    }.accessibilityLabel(L10n.text("Remove workspace reference") + " " + label)
                }
                ForEach(selection.chips(in: items)) { item in
                    let prefix = selection.analysisDocuments?.firstIndex(of: item.id).map { "\($0 + 1). " } ?? ""
                    let owner = item.kind == .memory || item.kind == .instruction ? item.displayScope : nil
                    let name = owner.map { $0.scopeTitle(in: workspace.state) + " · " } ?? ""
                    chip(prefix + name + item.displayTitle, icon: item.kind == .skill ? "sparkles" : "doc.text", id: item.id)
                }
                if let assigned = selection.analysisDocuments {
                    Button(ChatAgentProgress.choice(assigned.count)) { review(nil) }
                }
                if let consent = selection.canvasSummary {
                    Button(ChatCanvasConsent.label(export: consent.allowExport)) {
                        review(TurnReview(id: consent.documentID, revision: selection.revision, mention: nil))
                    }
                }
                if let consent = selection.reportCanvas {
                    chip(ChatReportCanvasConsent.label(export: consent.allowExport), icon: "slider.horizontal.3",
                         id: consent.documentID, reportOnly: true)
                }
                if let id = selection.analysisConnector,
                   let widget = sources.options?.replyWidgets.first(where: { $0.id == id }) {
                    chip(ccText("Display only — ", "仅展示 ") + widget.label, icon: "rectangle.grid.1x2", id: id)
                }
                if selection.record != nil { Label(L10n.text("Selected record"),systemImage:"doc.text") }
                if let id = selection.reference {
                    chip(L10n.text("Reference one message"), icon: "quote.bubble", id: id)
                }
                if target?.route.kind.isLocal == false && selection.chatBrowse == nil && selection.subagents != true && (selection.lookup || selection.approvePreference == true) {
                    Button(L10n.text("Cloud approval")) { review(nil) }
                }
                Button(workspace.nameDrafts.contains(chat.id) ? ccText("Remove from this message", "从本条移除")
                    : L10n.text("Clear")) { workspace.clearSources(in: chat.id) }
            }.padding(.horizontal, 3)
        }
        .scrollIndicators(.hidden)
        .desktopUIFont(.callout)
    }

    private func chip(_ title: String, icon: String, id: UUID, reportOnly: Bool = false) -> some View {
        HStack(spacing: 5) {
            Button {
                // A widget can share an ID with a tool. Never open the tool
                // preview when reviewing the separate display-only choice.
                if selection?.analysisConnector == id { review(nil) }
                else { review(TurnReview(id: id, revision: selection?.revision ?? 0, mention: nil)) }
            } label: {
                Label(title, systemImage: icon).lineLimit(1).frame(maxWidth: 185)
            }.help(title)
            Button {
                guard var next = selection else { return }
                if reportOnly {
                    guard next.reportCanvas?.documentID == id else { return }
                    next.reportCanvas = nil
                } else {
                    next.remove(id)
                }
                workspace.turnSelections[chat.id] = next.hasChoices ? next : nil
            } label: {
                Image(systemName: "xmark").frame(width: 18, height: 18).contentShape(.rect)
            }.accessibilityLabel(L10n.text("Remove \(title)"))
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4).padding(.leading, 9).padding(.trailing, 5)
        .background(palette.shade.color, in: .rect(cornerRadius: 8))
    }

    private func load(_ requested: Scope?) async {
        sources.failure = nil
        sources.loaded = nil
        sources.options = nil
        guard let requested, let target = requested.target else { return }
        do {
            let options: ContextOptions
            if workspace.isPreview {
                options = ContextOptions(revision: 0, items: [])
            } else {
                options = try await workspace.authenticated().post(
                    ["context", "options"], body: OptionsRequest(chat, locale: ccText("en", "zh-Hans")))
            }
            guard !Task.isCancelled, requested == scope, ChatSession(workspace) == target.session else { return }
            sources.options = options
            sources.loaded = target
            if incoming != nil, selection?.stagesHostTools == true {
                sources.failure = ChatAgentToolReview.incompatible
                return
            }
            if incoming != nil, workspace.nameDrafts.contains(chat.id) || selection?.messageOnly == true {
                sources.failure = L10n.text("Only this message cannot be combined with other sources or actions.")
                return
            }
            if let incoming, incoming.offer != nil, incoming.currentOffer(for:target,options:options) == nil {
                document = nil
                sources.failure = L10n.text("This record is no longer available. Reload to see the latest items.")
                return
            }
            if let incoming, incoming.offer == nil {
                guard let item = incoming.find(in: options, for: target),
                      target.route.kind.isLocal || item.eligible else {
                    sources.failure = L10n.text("Document unavailable for this model. Check access and the document version.")
                    return
                }
                choose(item)
            }
        } catch {
            guard !Task.isCancelled, requested == scope else { return }
            sources.failure = L10n.error(error.localizedDescription)
        }
    }

    private func choose(_ item: TurnOption) {
        guard !workspace.nameDrafts.contains(chat.id) && selection?.stagesHostTools != true && selection?.messageOnly != true, scoped, let target, let options = sources.options, valid,
              ChatSession(workspace) == target.session, target.revision == workspace.state.revision,
              target.route.available(in: workspace.state), !workspace.isWorking else { return }
        if let consent = selection?.canvasSummary, item.id != consent.documentID {
            review(TurnReview(id: consent.documentID, revision: options.revision, mention: nil))
            return
        }
        if !target.route.kind.isLocal {
            guard item.eligible else { return }
            review(TurnReview(id: item.id, revision: options.revision, mention: sources.mention))
        } else {
            var next = selection ?? target.initialSelection(options.revision)
            next.includeLocal(item)
            guard next.acceptsReport(in: options, local: true) else {
                review(TurnReview(id: item.id, revision: options.revision, mention: sources.mention))
                return
            }
            guard next.withinLimits else {
                sources.failure = L10n.text("Use up to 8 documents and 64 approved sources.")
                return
            }
            workspace.turnSelections[chat.id] = next
            if let mention = sources.mention { editor.consume(mention) }
        }
        if incoming != nil { document = nil }
        sources.mention = nil
    }
}
