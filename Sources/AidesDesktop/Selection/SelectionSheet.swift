import AidesCore
import SwiftUI

struct SelectionSheet: View {
    let request: SelectionRequest
    @Environment(\.dismiss) private var dismiss
    @ViewState private var destination: SelectionDestination?
    @ViewState private var selected: SelectionTarget?
    @ViewState private var result: AppleDictionaryResult?
    @ViewState private var error: String?
    @ViewState private var busy = false
    @ViewState private var truncated = false
    @ViewState private var task: Task<Void,Never>?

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
                        .desktopUIFont(.title2,weight:.semibold)
                    Spacer()
                    Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                }
                Divider()
                ScrollView {
                    VStack(alignment:.leading,spacing:12) {
                        if let selected, let context = request.context, let client = context.client {
                            let handoff = SelectionHandoff(client:client,source:request.source,target:selected,
                                connected:{ request.allowed })
                            Text(verbatim:label(selected)).desktopUIFont(.callout).foregroundStyle(.secondary)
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
        .frame(minWidth:340,idealWidth:540,minHeight:280,idealHeight:450)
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
            .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:8))
    }

    @ViewBuilder private var definition: some View {
        excerpt
        if let match = result {
            Text(verbatim:match.sourceLabel + (selected == nil ? " · " + L10n.text("This Mac") : ""))
                .desktopUIFont(.headline)
            Text(verbatim:match.message).desktopContentFont().fixedSize(horizontal:false,vertical:true)
            if truncated { Text(L10n.text("Only part of this definition is shown.")).foregroundStyle(.secondary) }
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
            ForEach(choices) { target in
                Button { choose(target) } label: {
                    Label(label(target),systemImage:"chevron.right")
                        .multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                }.buttonStyle(.desktopFlat).accessibilityIdentifier("selection-target-" + target.id)
            }
        }
    }

    private func label(_ target: SelectionTarget) -> String {
        guard let workspace = request.context?.workspace else { return target.label }
        let apple = AppleBindingSummary.label(target.connector,page:target.page,deviceName:{ workspace.deviceLabel($0) })
        return [target.label,apple].compactMap { $0 }.joined(separator:" · ")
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
                    result = match.0
                    truncated = match.1
                } else { try await handoff.check() }
                guard current, handoff.current, !Task.isCancelled else { return }
                selected = target
            } catch { if !Task.isCancelled { fail(error) } }
        }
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
    @ViewState private var review: SelectionCardReview

    init(request: SelectionRequest, handoff: SelectionHandoff, workspace: Workspace) {
        self.workspace = workspace
        _card = ViewState(initialValue:SelectionCard(request.excerpt))
        _review = ViewState(initialValue:SelectionCardReview(handoff))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(L10n.text("Only the question and answer below will be added."))
            TextField(L10n.text("Question"),text:$card.question,axis:.vertical)
                .lineLimit(2...6).desktopInput(.multiline).disabled(review.started)
            TextField(L10n.text("Answer"),text:$card.answer,axis:.vertical)
                .lineLimit(3...10).desktopInput(.multiline).disabled(review.started)
            Text(verbatim:card.nextDate).desktopUIFont(.callout)
            if let message = review.message { Text(verbatim:message) }
            if review.busy { ProgressView().controlSize(.small) }
            if !review.started {
                Button(L10n.text("Review flashcard")) { Task { await review.submit(card) } }
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(card.input(revision:review.handoff.target.revision ?? -1) == nil || !review.handoff.current)
            }
        }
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
