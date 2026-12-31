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

    /// Only for keeping a source review mounted while it rechecks its catalog.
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

    func supportsSubagents(in options: ContextOptions, continuing: Bool = false) -> Bool {
        guard options.subagentVersion == 1, options.sharedSubagentVersion == (continuing ? 2 : 1) else { return false }
        if route.kind.isLocal {
            return route.kind == .mlx && route.connectionID == nil &&
                route.credentialRevision == nil && route.method == nil
        }
        return route.connectionID != nil && route.credentialRevision != nil && route.method?.kind == route.kind
    }

    func accepts(_ selection: TurnSelection, in options: ContextOptions, continuing: Bool = false) -> Bool {
        // A final review belongs to one submission. Never restore its approved
        // message or audience projection in the source editor.
        guard selection.preferredName == nil, selection.isEditableSubagentSelection else { return false }
        guard !selection.stagesHostTools else { return false }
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
            guard supportsSubagents(in: options, continuing: continuing), selection.lookup,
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

    // Adding a document or Skill cannot silently change the purpose of a
    // restored selection, even when the target is on this Mac.
    var acceptsIndividualReference: Bool {
        !stagesHostTools && !limitedToMessage && reviewedInterval == nil && !requestsChange &&
            canvasSummary == nil && !hasReportChoices && analysisDocuments == nil &&
            subagents != true && isEditableSubagentSelection && preferredName == nil
    }

    mutating func clearSubagentConsent() {
        subagents = nil
        sharedSubagentInput = nil
        delivery = nil
    }

    func requiresCloudLookup(in options: ContextOptions) -> Bool {
        analysisDocuments != nil || options.items.contains { $0.kind == .progress && approved.contains($0.id) }
    }

    mutating func remove(_ id: UUID) {
        if approved.contains(id) || documents.contains(id) || skill == id || reference == id {
            clearSubagentConsent()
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
        clearSubagentConsent()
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
            requestsChange || !approved.isEmpty || !documents.isEmpty ||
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

    static func referenceLabel(_ message: Message) -> String {
        guard mayReference(message), ModelContent.classify(message.text) == .ordinary else {
            return L10n.text("Reference one message")
        }
        let text = message.text.trimmed
        guard !text.isEmpty else { return L10n.text("Reference one message") }
        let prefix = text.prefix(24).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "“" + prefix + (text.count > 24 ? "…" : "") + "”"
    }

    static func availableReference(_ id: UUID?, in state: AppState, chatID: UUID? = nil) -> Bool {
        guard let id else { return true }
        return state.chats.contains { source in
            (chatID == nil || source.id == chatID) && source.archivedAt == nil &&
                source.messages.contains { $0.id == id && mayReference($0) }
        }
    }

    func checked(_ selection: TurnSelection?, for target: ChatTurnTarget?, in state: AppState) -> Bool {
        guard let selection else { return true }
        // Obsolete per-turn tool selections can be inspected as old receipts,
        // but never submitted from a restored draft, even to the original host.
        guard !selection.stagesHostTools, let target, target == loaded, let options,
              target.accepts(selection, in: options),
              WorkspaceLookup.available(selection, from: target.area, in: state) else { return false }
        return Self.availableReference(selection.reference, in: state, chatID: target.chatID)
    }

    /// A mention or document can open only its own current catalog item.
    /// Cloud items still require their individual preview before approval.
    func reviewItem(_ item: TurnOption, mention: ComposerMention? = nil) -> TurnReview? {
        guard let loaded, let options, item.kind == .reference || item.kind == .skill,
              loaded.route.kind.isLocal || item.eligible,
              mention == nil || (mention == self.mention && candidates.contains(item)),
              options.items.filter({ $0.id == item.id }) == [item] else { return nil }
        return TurnReview(id: item.id, revision: options.revision, mention: mention)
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
    let location: ChatReferenceLocation
    let review: (TurnReview) -> Void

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
        guard selection?.stagesHostTools != true,
              selection != nil || incoming != nil || sources.mention != nil else { return nil }
        return Scope(target: target, request: incoming, retry: sources.retry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if workspace.hasChange(in: chat.id), selection?.stagesHostTools != true {
                if !scoped, target != nil, selection?.areaChange != nil, sources.failure == nil {
                    ProgressView().controlSize(.small)
                } else {
                    ChatAreaChangeBar(workspace: workspace, chat: chat, target: target, options: scoped ? sources.options : nil)
                }
            } else if let selection {
                if valid, let items = sources.options?.items {
                    chips(selection, items: items)
                } else if selection.stagesHostTools || scoped || target == nil {
                    if scoped, let issue = sources.options?.unavailableAccounts?.first(where: {
                        selection.approved.contains($0.id) && $0.workspace == workspace.currentWorkspaceID
                    }) {
                        AccountAccessNotice(workspace:workspace,issue:issue)
                    }
                    HStack {
                        Label(invalidSourceMessage(selection), systemImage: "exclamationmark.triangle")
                            .accessibilityIdentifier("chat-review-invalid-sources")
                        Button(selection.stagesHostTools ? ccText("Clear old permissions", "清除旧授权")
                               : workspace.nameDrafts.contains(chat.id) ? ccText("Remove from this message", "从本条移除")
                               : L10n.text("Clear")) {
                            sources.mention = nil
                            sources.failure = nil
                            if incoming != nil { document = nil }
                            workspace.clearSources(in: chat.id)
                        }.accessibilityIdentifier("chat-clear-selection")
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
            } else if sources.mention != nil, target != nil, workspace.canStageReference(in: chat.id) {
                if scoped { suggestions } else { ProgressView().controlSize(.small) }
            }
        }
        .desktopLink()
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(workspace.isWorking)
        .task(id: scope) { await load(scope) }
        .onDisappear {
            sources.loaded = nil
            sources.options = nil
            sources.focusedID = nil
            sources.confirmID = nil
        }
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
                                .accessibilityIdentifier("chat-mention-" + item.id.uuidString)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(3, items.count)) * 34)
                    .onChange(of: sources.focusedID) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
        }
    }

    private func invalidSourceMessage(_ selection: TurnSelection) -> String {
        if selection.stagesHostTools { return TurnSelection.retiredToolsNotice }
        if selection.messageOnly == true && scoped && sources.options?.supportsMessageOnly != true {
            return L10n.text("This host cannot guarantee a reply limited to this message.")
        }
        return ccText("This selection is no longer valid. Clear it and choose the sources again.",
                      "本次选择已失效。请清除后重新选择来源。")
    }

    @ViewBuilder private func chips(_ selection: TurnSelection, items: [TurnOption]) -> some View {
        let picks = selection.workspaceSources ?? []
        if selection.reviewedInterval == nil, !picks.isEmpty {
            workspaceReferences(picks)
        }
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if selection.messageOnly == true {
                    Text(L10n.text("This message only")).accessibilityIdentifier("chat-message-only-review")
                }
                if selection.selectedOnly == true {
                    Text(L10n.text("Use only selected material")).accessibilityIdentifier("chat-selected-only-review")
                }
                if selection.subagents == true {
                    Text(target?.route.kind.isLocal == true
                         ? ccText("Local subtasks for this message", "仅本条允许本地子任务")
                         : ccText("Cloud subtasks for this message", "仅本条允许云端子任务"))
                        .accessibilityIdentifier("chat-subagent-review")
                }
                if let interval = selection.reviewedInterval {
                    Label(interval.summary(in: chat), systemImage: "quote.bubble")
                        .accessibilityIdentifier("chat-interval-review")
                    Button {
                        workspace.clearSources(in: chat.id)
                    } label: {
                        Image(systemName: "xmark").frame(width: 18, height: 18).contentShape(Rectangle())
                    }.accessibilityLabel(ccText("Remove conversation range", "移除这段对话"))
                }
                ForEach(selection.chips(in: items)) { item in
                    let prefix = selection.analysisDocuments?.firstIndex(of: item.id).map { "\($0 + 1). " } ?? ""
                    let owner = item.kind == .memory || item.kind == .instruction ? item.displayScope : nil
                    let name = owner.map { $0.scopeTitle(in: workspace.state) + " · " } ?? ""
                    chip(prefix + name + item.displayTitle, icon: item.kind == .skill ? "sparkles" : "doc.text",
                         id: item.id, request: selection.acceptsIndividualReference ? sources.reviewItem(item) : nil)
                }
                if let assigned = selection.analysisDocuments {
                    Text(ChatAgentProgress.choice(assigned.count))
                }
                if let consent = selection.canvasSummary {
                    Text(consent.canvasLabel)
                }
                if let consent = selection.reportCanvas {
                    chip(consent.projectionLabel, icon: "slider.horizontal.3",
                         id: consent.documentID, reportOnly: true)
                }
                if let id = selection.analysisConnector,
                   let widget = sources.options?.replyWidgets.first(where: { $0.id == id }) {
                    chip(ccText("Display only — ", "仅展示 ") + widget.label, icon: "rectangle.grid.1x2", id: id)
                }
                if selection.record != nil { Label(L10n.text("Selected record"),systemImage:"doc.text") }
                if let id = selection.reference, let message = chat.messages.first(where: { $0.id == id }) {
                    chip(ChatTurnSources.referenceLabel(message), icon: "quote.bubble", id: id,
                         request: workspace.canStageReference(in: chat.id, message: true)
                            ? TurnReview(id: id, revision: selection.revision, mention: nil) : nil)
                        .privacySensitive()
                }
                if target?.route.kind == .mlx && selection.lookup && !selection.stagesHostTools && selection.subagents != true {
                    Text(ccText("Local lookup allowed for this message", "本次允许本地检索"))
                        .accessibilityIdentifier("chat-local-lookup-review")
                }
                if target?.route.kind.isLocal == false && selection.chatBrowse == nil && selection.subagents != true && (selection.lookup || selection.approvePreference == true) {
                    Text(L10n.text("Cloud approval"))
                }
                if selection.limitedToMessage || selection.selectedOnly == true || selection.lookup ||
                    selection.hasReportChoices || selection.canvasSummary != nil || selection.record != nil ||
                    selection.approvePreference == true || selection.analysisDocuments != nil ||
                    selection.approved.count + (selection.reviewedInterval == nil ? picks.count : 0) +
                        (selection.reference == nil ? 0 : 1) > 1 {
                    Button(workspace.nameDrafts.contains(chat.id) ? ccText("Remove from this message", "从本条移除")
                           : selection.messageOnly == true ? ccText("Remove limit", "移除限制")
                           : ccText("Clear all", "全部清除")) { workspace.clearSources(in: chat.id) }
                        .accessibilityIdentifier("chat-clear-selection")
                }
            }.padding(.horizontal, 3)
        }
        .scrollIndicators(.hidden)
        .desktopUIFont(.callout)
    }

    /// Keep the remove action with the label at every width. A locator does
    /// not authorize fetching or showing another conversation's body here.
    private func workspaceReferences(_ picks: [WorkspaceSource]) -> some View {
        let ordered = WorkspaceMessageOrder.resolve(picks, in: workspace.state)
        return ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(ordered ?? picks, id: \.self) { source in
                    let label = source.lookupLabel(in: workspace.state, chronological: ordered)
                    HStack {
                        if ordered == nil, picks.count > 1, let index = picks.firstIndex(of: source) {
                            Text(verbatim: ccText("Pick \(index + 1)", "所选第 \(index + 1) 项"))
                        }
                        Label(label, systemImage: "quote.bubble")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button {
                            guard var next = selection, next.workspaceSources?.contains(source) == true else { return }
                            next.removeWorkspaceSource(source)
                            workspace.turnSelections[chat.id] = next.hasChoices ? next : nil
                        } label: {
                            Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(.rect)
                        }.accessibilityLabel(L10n.text("Remove workspace reference") + " " + label)
                            .accessibilityIdentifier("chat-remove-workspace-" + source.id.uuidString)
                    }
                }
            }
            .padding(.horizontal, 3)
        }
        .fixedSize(horizontal: false, vertical: true).frame(maxHeight: 124)
        .desktopUIFont(.callout)
    }

    private func chip(_ title: String, icon: String, id: UUID, request: TurnReview? = nil,
                      reportOnly: Bool = false) -> some View {
        HStack(spacing: 5) {
            let label = Label(title, systemImage: icon).lineLimit(1).frame(maxWidth: 185).help(title)
            if let request {
                Button {
                    guard valid, let selection, selection.revision == request.revision,
                          selection.reference == id || selection.approved.contains(id) else { return }
                    review(request)
                } label: { label }
            } else {
                label
            }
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
                .accessibilityIdentifier("chat-remove-reference-" + id.uuidString)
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
            if incoming != nil, workspace.nameDrafts.contains(chat.id) || selection?.messageOnly == true {
                sources.failure = L10n.text("Only this message cannot be combined with other sources or actions.")
                return
            }
            if let incoming, incoming.offer != nil, incoming.currentOffer(for:target,options:options) == nil {
                sources.failure = L10n.text("This record is no longer available. Reload to see the latest items.")
                return
            }
            if let incoming, incoming.offer == nil {
                guard workspace.canStageReference(in: chat.id), location.matches(chat, in: workspace) else {
                    sources.failure = ccText("Clear the previous selection before choosing sources again.",
                                             "请先清除之前的选择，再重新选择来源。")
                    return
                }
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
        guard location.matches(chat, in: workspace), workspace.canStageReference(in: chat.id),
              scoped, let target, let options = sources.options, valid,
              ChatSession(workspace) == target.session, target.revision == workspace.state.revision,
              target.route.available(in: workspace.state), !workspace.isWorking else { return }
        let mention = incoming == nil ? sources.mention : nil
        guard let request = sources.reviewItem(item, mention: mention) else { return }
        let conflict = ccText("Clear the previous selection before choosing sources again.",
                              "请先清除之前的选择，再重新选择来源。")
        if !target.route.kind.isLocal {
            review(request)
        } else {
            var next = selection ?? target.initialSelection(options.revision)
            next.includeLocal(item)
            guard next.withinLimits else {
                sources.failure = L10n.text("Use up to 8 documents and 64 approved sources.")
                return
            }
            guard target.accepts(next, in: options) else {
                sources.failure = conflict
                return
            }
            workspace.turnSelections[chat.id] = next
            if let mention { editor.consume(mention) }
        }
        if incoming != nil { document = nil }
        sources.mention = nil
    }
}
