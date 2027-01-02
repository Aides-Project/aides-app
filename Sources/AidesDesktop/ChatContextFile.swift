import AidesCore
import SwiftUI

struct ChatContextFileTarget: Identifiable {
    let owner: ChatMenuTarget
    let id = UUID()
}

/// Navigation only carries identities, never unredacted material or authority.
/// Returning to a summary re-reads its own page against the same revision.
private struct DocumentPosition: Hashable {
    let reply: UUID
    var call: UUID?
    var revision: UUID?
    var page = 0
    var originals: Int?
    var summaryPage = 0
    let generation = UUID()

    var query: [URLQueryItem] {
        var items = [URLQueryItem(name: "task", value: reply.uuidString)]
        if let call { items.append(.init(name: "call", value: call.uuidString)) }
        if let revision {
            items.append(.init(name: "revision", value: revision.uuidString))
            items.append(.init(name: "page", value: String(page)))
        }
        if let originals { items.append(.init(name: "originals", value: String(originals))) }
        return items
    }

    func accepts(_ value: ChatContextDocument, owner: ChatMenuTarget, run: RunSummary) -> Bool {
        guard value.format == ChatContextDocument.version, value.workspaceID == owner.workspace,
              value.chatID == owner.chat, value.modelID == owner.model, value.modelID == run.modelID,
              value.taskID == reply, reply == run.id, value.originID == run.inputMessageID,
              call == nil || call == value.callID, revision == nil || revision == value.revision,
              value.earlier != value.callID, value.later != value.callID, value.ordinal > 0,
              value.originals == originals, value.page == page, page >= 0, value.pageCount > page
        else { return false }
        var last = -1
        for section in value.sections {
            guard section.id > last, (section.state == .original) == (originals != nil),
                  (section.state == .unavailable) == (section.text == nil),
                  !section.hasOriginals || (section.summarized && originals == nil) else { return false }
            last = section.id
        }
        return true
    }
}

private enum DocumentNotice: String {
    case unavailable, denied, changed, disconnected

    init(_ error: Error) {
        switch error {
        case ServerError.response(401, _), ServerError.response(403, _): self = .denied
        case ServerError.response(404, _), ServerError.response(426, _): self = .unavailable
        case ServerError.response(409, _), ServerError.invalidResponse: self = .changed
        default: self = .disconnected
        }
    }

    var text: String {
        switch self {
        case .unavailable: L10n.text("No context is available for this reply. Older hosts may need an update.")
        case .denied: L10n.text("Access to this context is no longer available.")
        case .changed: L10n.text("The context changed. Refresh to check again.")
        case .disconnected: L10n.text("Can’t reach the host. Check the connection and refresh.")
        }
    }
}

struct ChatContextFileSheet: View {
    let workspace: Workspace
    let target: ChatContextFileTarget
    let jump: Binding<ChatMessageJump?>
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ViewState private var selection: DocumentPosition?
    @ViewState private var selectedCall: UUID?
    @ViewState private var document: ChatContextDocument?
    @ViewState private var notice: DocumentNotice?
    @ViewState private var revision: Int?

    private var chat: Chat? {
        guard target.owner.current(in: workspace) else { return nil }
        return workspace.state.chats.first { $0.id == target.owner.chat }
    }

    private var replies: [RunSummary] {
        workspace.state.tasks.filter { $0.isChatReply && $0.chatID == target.owner.chat }
            .sorted { $0.createdAt < $1.createdAt }
    }

    private var backAction: (() -> Void)? {
        guard selection?.originals != nil else { return nil }
        return { returnToSummary() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ReadingHeader(title: L10n.text("Chat context"), symbol: "doc.text", identifier: "context-file",
                          back: backAction, close: { dismiss() })
            if let chat { navigation(chat, replies) }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 354, idealWidth: 560, maxWidth: 780,
               minHeight: 340, idealHeight: 640, maxHeight: 880, alignment: .topLeading)
        .privacySensitive()
        .onAppear {
            if selection == nil, let reply = replies.last { select(.init(reply: reply.id)) }
        }
        .onChange(of: chat != nil, initial: true) { _, current in
            if !current { document = nil; dismiss() }
        }
        .onChange(of: workspace.state.revision) {
            guard revision != workspace.state.revision else { return }
            document = nil
            notice = .changed
        }
        .task(id: selection) {
            if let selection { await read(selection) }
        }
    }

    @ViewBuilder
    private func navigation(_ chat: Chat, _ runs: [RunSummary]) -> some View {
        HStack {
            Text(verbatim: chatTitle(chat)).desktopUIFont(.body, weight: .medium)
                .lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 4)
            actionButton(L10n.text("Refresh"), symbol: "arrow.clockwise", enabled: !runs.isEmpty) {
                guard let id = selection?.reply ?? runs.last?.id else { return }
                select(.init(reply: id, call: selectedCall))
            }
            .labelStyle(.iconOnly).buttonStyle(.desktopFlat).help(L10n.text("Refresh"))
            .accessibilityIdentifier("context-file-refresh")
        }
        if runs.isEmpty {
            Text(L10n.text("This chat has no reply records yet."))
        } else if let selection, let index = runs.firstIndex(where: { $0.id == selection.reply }) {
            if runs.count > 1 {
                controls(previous: L10n.text("Previous reply"), next: L10n.text("Next reply"),
                         name: "reply", first: index == 0, last: index + 1 == runs.count) { step in
                    guard runs.indices.contains(index + step) else { return }
                    select(.init(reply: runs[index + step].id))
                } label: {
                    VStack(spacing: 3) {
                        Text(L10n.text("Reply \(number(index + 1))"))
                        timestamp(runs[index].createdAt).desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            contents(selection, chat: chat)
        } else if selection != nil {
            warning(.changed)
        }
    }

    private func select(_ position: DocumentPosition) {
        document = nil
        notice = nil
        selectedCall = position.call
        revision = workspace.state.revision
        selection = position
    }

    private func returnToSummary() {
        guard let selection else { return }
        select(.init(reply: selection.reply, call: selection.call, revision: selection.revision,
                     page: selection.summaryPage))
    }

    private func read(_ position: DocumentPosition) async {
        func current() -> Bool {
            !Task.isCancelled && position == selection && revision == workspace.state.revision &&
                target.owner.current(in: workspace)
        }
        guard current(), let run = replies.first(where: { $0.id == position.reply }) else { return }
        do {
            let client = try workspace.authenticated()
            let started = ContinuousClock.now
            let value: ChatContextDocument = try await client.get(
                ["threads", target.owner.chat.uuidString, "context-document"], query: position.query)
            guard current() else { return }
            guard position.accepts(value, owner: target.owner, run: run) else {
                notice = .changed
                return
            }
            // An initial task-only read resolves to a specific request.
            // Keep that identity even when the page becomes unavailable.
            selectedCall = value.callID
            if let lifetime = value.validForMilliseconds {
                let expiry = started.advanced(by: .milliseconds(lifetime))
                guard lifetime > 0, .now < expiry else { notice = .changed; return }
                document = value
                try await Task.sleep(until: expiry, tolerance: .zero, clock: .continuous)
                guard current() else { return }
                document = nil
                notice = .changed
            } else {
                document = value
            }
        } catch {
            guard current() else { return }
            notice = DocumentNotice(error)
        }
    }

    private func warning(_ value: DocumentNotice) -> some View {
        Text(verbatim: value.text).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("context-file-" + value.rawValue)
    }

    @ViewBuilder
    private func contents(_ position: DocumentPosition, chat: Chat) -> some View {
        if revision != workspace.state.revision {
            warning(.changed)
        } else if let notice {
            warning(notice)
        } else if let doc = document {
            if doc.originals == nil {
                controls(previous: L10n.text("Previous request record"), next: L10n.text("Next request record"),
                         name: "call", first: doc.earlier == nil, last: doc.later == nil) { step in
                    if let call = step < 0 ? doc.earlier : doc.later { select(.init(reply: doc.taskID, call: call)) }
                } label: {
                    Text(L10n.text("Request record \(number(doc.ordinal))"))
                }
            } else {
                Text(L10n.text("Corresponding originals")).desktopUIFont(.callout, weight: .semibold)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        timestamp(doc.sentAt)
                        if let model = workspace.state.models.first(where: { $0.id == doc.modelID }) {
                            Text(verbatim: model.localPickerName)
                        }
                        if doc.originals == nil {
                            Text(L10n.text("This shows what can be verified for this request. It may not include the full input."))
                        } else {
                            Text(L10n.text("These are the originals behind the summary. They may differ from what was sent in this request."))
                        }
                    }
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                    if doc.sections.isEmpty { Text(L10n.text("No sections to display.")) }
                    ForEach(doc.sections) { section in
                        Divider()
                        sectionView(section, in: doc, chat: chat)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)
            }
            .id(position)
            if doc.pageCount > 1 {
                controls(previous: L10n.text("Previous page"), next: L10n.text("Next page"), name: "page",
                         first: doc.page == 0, last: doc.page == doc.pageCount - 1) { step in
                    select(.init(reply: doc.taskID, call: doc.callID, revision: doc.revision,
                                 page: doc.page + step, originals: doc.originals, summaryPage: position.summaryPage))
                } label: {
                    Text(L10n.text("Page \(number(doc.page + 1)) of \(number(doc.pageCount))"))
                }
            }
        } else {
            ProgressView(L10n.text("Loading…")).controlSize(.small)
        }
    }

    private func timestamp(_ date: Date) -> some View {
        Text(verbatim: date.formatted(.dateTime.year().month().day().hour().minute().second().locale(locale)))
            .monospacedDigit()
    }

    private func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }

    private func actionButton(_ title: String, symbol: String? = nil, enabled: Bool = true,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if let symbol { Label(title, systemImage: symbol) }
            else { Text(verbatim: title).underline() }
        }
        .focusable(enabled)
        .onKeyPress(keys: [.return, .space], phases: .down) { press in
            guard press.modifiers.isEmpty, enabled else { return .ignored }
            action()
            return .handled
        }
        .disabled(!enabled)
    }

    private func controls<Label: View>(previous: String, next: String, name: String, first: Bool, last: Bool,
                                      step: @escaping (Int) -> Void, @ViewBuilder label: () -> Label) -> some View {
        HStack(spacing: 8) {
            if !(first && last) {
                actionButton(previous, symbol: "chevron.backward", enabled: !first) { step(-1) }
                    .help(previous).accessibilityIdentifier("context-file-previous-" + name)
            }
            label().frame(maxWidth: .infinity).multilineTextAlignment(.center)
            if !(first && last) {
                actionButton(next, symbol: "chevron.forward", enabled: !last) { step(1) }
                    .help(next).accessibilityIdentifier("context-file-next-" + name)
            }
        }
        .buttonStyle(.desktopFlat).labelStyle(.iconOnly).desktopUIFont(.callout)
    }

    private func sectionView(_ section: ChatContextDocument.Section, in doc: ChatContextDocument, chat: Chat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: section.title).desktopUIFont(.callout, weight: .semibold)
            if let date = section.date { timestamp(date).desktopUIFont(.caption).foregroundStyle(.secondary) }
            if section.summarized { Text(L10n.text("Model summary")).desktopUIFont(.callout, weight: .medium) }
            if let state = section.status {
                Text(verbatim: state).desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            if section.continued {
                Text(L10n.text("This section continues from the previous page.")).desktopUIFont(.caption)
            }
            if let text = section.text {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if section.hasOriginals {
                actionButton(L10n.text("View originals")) {
                    select(.init(reply: doc.taskID, call: doc.callID, revision: doc.revision,
                                 originals: section.id, summaryPage: doc.page))
                }.accessibilityIdentifier("context-file-originals-\(section.id)")
            }
            if let id = section.messageID, let message = chat.messages.first(where: { $0.id == id }),
               target.owner.current(in: workspace, message: message), message.role == section.role {
                actionButton(L10n.text("Locate in chat")) {
                    guard revision == workspace.state.revision, target.owner.current(in: workspace, message: message)
                    else { return }
                    jump.wrappedValue = .init(link: .init(chat: chat.id, message: id))
                    dismiss()
                }.accessibilityIdentifier("context-file-locate-\(section.id)")
            }
        }
        .buttonStyle(.link)
    }
}

private extension ChatContextDocument.Section {
    var title: String {
        if let detail {
            return switch detail {
            case .windowUsage: L10n.text("Window and usage")
            case .toolMenu: L10n.text("Tools offered")
            case .runtime: L10n.text("Request stage and options")
            case .toolResult: L10n.text("Tool result")
            case .temporarySummary: L10n.text("Temporary model summary")
            }
        }
        if role == .user { return L10n.text("Your message") }
        if role == .assistant { return L10n.text("Assistant reply") }
        return switch kind {
        case .instruction: L10n.text("Instructions")
        case .input: L10n.text("Your message")
        case .skill: L10n.text("Skill")
        case .history: L10n.text("History")
        case .memory: L10n.text("Memory")
        case .reference: L10n.text("Source material")
        case .progress: L10n.text("Task progress")
        }
    }

    var status: String? {
        switch state {
        case .retained: L10n.text("Sent in this request")
        case .available: L10n.text("Available, not sent in this request")
        case .unavailable: sentWhenUnavailable == true
            ? L10n.text("Sent in this request. The content can’t be verified.")
            : L10n.text("Cannot verify this section")
        case .original: nil
        }
    }
}
