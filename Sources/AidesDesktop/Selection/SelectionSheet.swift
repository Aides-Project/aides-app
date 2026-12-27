import AidesCore
import SwiftUI

struct SelectionSheet: View {
    @Environment(\.desktopPalette) private var palette
    let request: SelectionRequest
    @Environment(\.dismiss) private var dismiss
    @ViewState private var destination: SelectionDestination?
    @ViewState private var selected: SelectionTarget?
    @ViewState private var result: AppleDictionaryResult?
    @ViewState private var error: String?
    @ViewState private var busy = false
    @ViewState private var truncated = false
    @ViewState private var task: Task<Void,Never>?
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var pendingClose: Bool?

    private var route: SelectionDestination? {
        if let destination { return destination }
        switch request.command {
        case .card: return .flashcards
        case .note: return .notes
        case .translate: return .translator
        case .lookup,.ask: return nil
        }
    }

    private var current: Bool {
        request.allowed && (selected.map { request.targets($0.destination).contains($0) } ?? true)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            if current {
                HStack {
                    Text(verbatim:destination == .flashcards ? SelectionCommand.card.title : request.command.title)
                        .desktopUIFont(.body,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(L10n.text("Close"), action: close)
                        .keyboardShortcut(.cancelAction).disabled(blocked || attaching).buttonStyle(.desktopFlat)
                }
                Divider()
                ScrollView {
                    VStack(alignment:.leading,spacing:12) {
                        if let selected, let context = request.context, let client = context.client {
                            let handoff = SelectionHandoff(client:client,source:request.source,target:selected,
                                connected:{ request.allowed })
                            ReviewField(title: L10n.text("Destination"), value: label(selected))
                            switch selected.destination {
                            case .notes:
                                ComponentNotesPanel(workspace: context.workspace, client: client, binding: selected.page,
                                    alias: client.entryTitle(selected.page), copy: (handoff, request.excerpt))
                                    .environment(\.selectionContext, nil)
                            case .translator:
                                ComponentTranslationPanel(workspace:context.workspace,client:client,binding:selected.page,
                                    alias:client.entryTitle(selected.page),selectedText:request.excerpt.text,selectionSource:request.source)
                                    .environment(\.selectionContext,nil)
                                    .environment(\.selectionSource,nil)
                            case .flashcards:
                                SelectionCardEditor(request:request,handoff:handoff,workspace:context.workspace)
                            case .dictionary:
                                definition
                            }
                        } else if let route {
                            excerpt
                            targets(route)
                        } else if request.command == .ask {
                            excerpt
                            Text(L10n.text("Attach only this selection to your draft. Sending requires a local model that accepts attachments."))
                            Button(L10n.text("Attach to draft")) { attach() }.buttonStyle(.desktopFlatProminent)
                        } else {
                            definition
                            targets(.dictionary)
                        }
                        if busy { ProgressView().controlSize(.small) }
                        if let error { Text(verbatim:error).foregroundStyle(DesktopWarning()) }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
            }
        }
        .desktopUIFont(.body).padding(20)
        .reviewSheetSize(width: 700, height: 640)
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $pendingClose) { _ in dismiss() }
        .modalBackdropDismiss(disabled: blocked || attaching || pendingClose != nil) { close() }
        .privacySensitive().accessibilityIdentifier("selection-review")
        .environment(\.openURL,OpenURLAction { _ in .discarded })
        .task {
            guard current, request.command == .lookup else { return }
            busy = true
            defer { busy = false }
            do {
                let match = try await AppleDictionaryAdapter.lookUpSelection(request.excerpt.text)
                guard current, !Task.isCancelled else { return }
                result = match
            } catch { if !Task.isCancelled { fail(error) } }
        }
        .onChange(of:current,initial:true) { if !current { dismiss() } }
        .onDisappear { task?.cancel(); result = nil }
    }

    private var excerpt: some View {
        Text(verbatim:request.excerpt.text).desktopContentFont()
            .fixedSize(horizontal:false,vertical:true)
            .frame(maxWidth:.infinity,alignment:.leading).padding(10)
            .background(palette.shade.color,in:RoundedRectangle(cornerRadius:8))
    }

    @ViewBuilder private var definition: some View {
        excerpt
        if let match = result {
            Text(verbatim: match.sourceLabel).desktopUIFont(.headline)
            if selected == nil { Text(L10n.text("This Mac")).desktopUIFont(.caption).foregroundStyle(.secondary) }
            Text(verbatim:match.message).desktopContentFont().fixedSize(horizontal:false,vertical:true)
            if truncated && !match.truncated { Text(L10n.text("Only part of this definition is shown.")).foregroundStyle(DesktopSecondary()) }
            if !request.targets(.flashcards).isEmpty {
                Button(SelectionCommand.card.title) {
                    selected = nil
                    destination = .flashcards
                    result = nil
                }.buttonStyle(.desktopFlat)
            }
        }
    }

    @ViewBuilder private func targets(_ kind: SelectionDestination) -> some View {
        let choices = request.targets(kind)
        if !choices.isEmpty {
            Divider()
            Text(kind == .dictionary ? L10n.text("Look up on a connected Mac") : L10n.text("Choose a destination"))
                .desktopUIFont(.headline)
            if kind == .dictionary {
                Text(ccText("The selected text will be sent to the Mac you choose.",
                            "所选文本将发送到你选择的 Mac。")).desktopUIFont(.callout)
            }
            ForEach(choices) { target in
                Button { choose(target) } label: {
                    Label(label(target),systemImage:"chevron.right")
                        .multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                }.buttonStyle(.desktopFlat).disabled(busy).accessibilityIdentifier("selection-target-" + target.id)
            }
        }
    }

    private func label(_ target: SelectionTarget) -> String {
        guard let workspace = request.context?.workspace else { return target.label }
        let apple = AppleBindingSummary.label(target.connector,page:target.page,deviceName:{ workspace.deviceLabel($0) })
        guard let apple, apple != target.label else { return target.label }
        return target.label + "\n" + apple
    }

    private func choose(_ target: SelectionTarget) {
        guard !busy, current, let client = request.context?.client else { return }
        busy = true
        error = nil
        task = Task {
            defer { busy = false }
            let handoff = SelectionHandoff(client:client,source:request.source,target:target,connected:{ request.allowed })
            do {
                if target.destination == .dictionary {
                    let match = try await handoff.lookUp(request.excerpt)
                    guard current, handoff.current, !Task.isCancelled else { return }
                    result = match.0
                    truncated = match.1
                } else { try await handoff.check() }
                guard current, handoff.current, !Task.isCancelled else { return }
                selected = target
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private var attaching: Bool { busy && request.command == .ask }

    private func close() {
        guard !blocked, !attaching, pendingClose == nil else { return }
        if dirty { pendingClose = true } else { dismiss() }
    }

    private func attach() {
        guard !busy, current, let ask = request.context?.ask else { return }
        busy = true
        task = Task {
            defer { busy = false }
            do {
                if let source = request.source, let client = request.context?.client {
                    _ = try await client.pageRequest("page",binding:source)
                }
                guard current, !Task.isCancelled else { return }
                try ask(request.excerpt.attachment)
                dismiss()
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private func fail(_ failure: Error) {
        if let apple = failure as? AppleFailure {
            error = ComponentJSON.object(["appleFailure":.string(apple.rawValue)]).appleGatewayNotice
        } else { error = L10n.error(failure.localizedDescription) }
    }
}

private struct SelectionCardEditor: View {
    let workspace: Workspace
    @ViewState private var card: SelectionCard
    private let original: SelectionCard
    @ViewState private var review: SelectionCardReview

    init(request: SelectionRequest, handoff: SelectionHandoff, workspace: Workspace) {
        self.workspace = workspace
        original = SelectionCard(request.excerpt)
        _card = ViewState(initialValue: original)
        _review = ViewState(initialValue:SelectionCardReview(handoff))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(L10n.text("Only the question and answer below will be added."))
            TextField(L10n.text("Question"),text:$card.question,axis:.vertical)
                .lineLimit(2...6).desktopInput(.multiline).disabled(review.started)
            TextField(L10n.text("Answer"),text:$card.answer,axis:.vertical)
                .lineLimit(3...10).desktopInput(.multiline).disabled(review.started)
            Text(ccText("First review on \(card.nextDate)", "首次复习日期 \(card.nextDate)")).desktopUIFont(.callout)
            if let message = review.message { Text(verbatim:message) }
            if review.busy { ProgressView().controlSize(.small) }
            if !review.started {
                Button(L10n.text("Review flashcard")) { Task { await review.submit(card) } }
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(card.input(revision:review.handoff.target.revision ?? -1) == nil || !review.handoff.current)
            }
        }
        .preference(key: SettingsDraftKey.self, value: !review.started && (card.question != original.question || card.answer != original.answer))
        .preference(key: SettingsBusyKey.self, value: review.busy || review.pending != nil)
        .sheet(isPresented:Binding(get:{ review.pending != nil },set:{ _ in })) {
            if let pending = review.pending {
                ComponentApprovalSheet(source:review.handoff.target.label,summary:pending.text("summary"),
                    detail:pending["review"],devices:DecisionDevices.localReview(in:workspace)) { decision in
                    Task { await review.decide(pending,allow:decision == true) }
                }.interactiveDismissDisabled().task { await review.pickup(pending) }
            }
        }
    }
}
