import AidesCore
import SwiftUI

func canvasLabel(_ english: String, _ chinese: String) -> String {
    DesktopLocalization.shared.language.resolved == .simplifiedChinese ? chinese : english
}

struct ChatCanvasVersions: View {
    let context: ChatBlockContext
    let document: CanvasDocument
    let state: ComponentJSON
    @ViewState private var presented = false

    var body: some View {
        Button {
            presented = true
        } label: {
            let version = "v\(context.block.artifact?.revision ?? 1)"
            let title = document.isIndependentExample ? canvasLabel("Versions", "版本") : canvasLabel("Sources", "来源")
            Text(verbatim: title + "  " + version)
        }
        .help(document.isIndependentExample ? canvasLabel("Edit and manage canvas versions", "修改和管理画布版本") :
                canvasLabel("Review sources", "重新审阅来源"))
        .accessibilityLabel(document.isIndependentExample ? canvasLabel("Canvas versions", "画布版本") :
                                canvasLabel("Review sources", "重新审阅来源"))
        .accessibilityValue("v\(context.block.artifact?.revision ?? 1)")
        .accessibilityIdentifier("canvas-versions")
        .disabled(!context.isCurrent || context.chat.archivedAt != nil)
        .sheet(isPresented: $presented) {
            CanvasVersionSheet(context: context, document: document, liveState: state)
        }
    }
}

/// A source review belongs to one visible artifact and one model route. The
/// review only stages a choice for the next turn. It never resends the snapshot.
struct CanvasSourceReview: Identifiable {
    let id = UUID()
    let scope: ChatBlockScope
    let target: ChatTurnTarget

    func matches(_ current: ChatBlockScope, target: ChatTurnTarget?) -> Bool {
        scope == current && self.target == target
    }
}

private struct CanvasVersionSheet: View {
    let context: ChatBlockContext
    let document: CanvasDocument
    let liveState: ComponentJSON
    @Environment(\.dismiss) private var dismiss
    @ViewState private var revision: Int?
    @ViewState private var original: ArtifactAccess?
    @ViewState private var comparedVersion: Int?
    @ViewState private var loaded: CanvasDocument?
    @ViewState private var comparison: CanvasDocument?
    @ViewState private var parent: ArtifactAccess?
    @ViewState private var name = ""
    @ViewState private var question = ""
    @ViewState private var chosen = Set<String>()
    @ViewState private var failure: String?
    @ViewState private var retryID = 0

    private struct LoadKey: Equatable {
        let source: ArtifactAccess?
        let retry: Int
    }
    @ViewState private var needsVerification = false
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var sourceReview: CanvasSourceReview?
    @ViewState private var inspectSource = false
    @ViewState private var departure: Departure?
    @ViewState private var dirty = false
    @ViewState private var blocked = false

    private enum Departure: Equatable {
        case close
        case version(Int)
        case original(ArtifactAccess)
    }

    private var hasDraft: Bool {
        guard let loaded else { return false }
        return name != loaded.work.title || !question.isEmpty || !chosen.isEmpty
    }

    private func leave(_ target: Departure, discard: Bool = false) {
        guard pending == nil, sourceReview == nil, context.isCurrent else { return }
        guard !hasDraft || discard else { departure = target; return }
        departure = nil
        switch target {
        case .close:
            dismiss()
            return
        case .version(let value):
            guard history.contains(where: { $0.reference.revision == value }) else { return }
            revision = value
        case .original(let value):
            guard value == originalHead else { return }
            original = value
            revision = value.reference.revision
        }
        loaded = nil
        question = ""
        chosen = []
        name = ""
    }

    private var workspace: Workspace { context.workspace }
    private var history: [ArtifactAccess] { ChatCanvasRevision.history(context: context, original: original) }
    private var number: Int { revision ?? context.block.artifact?.revision ?? 1 }
    private var source: ArtifactAccess? { history.first { $0.reference.revision == number } }
    private var latest: ArtifactAccess? { history.first }
    private var originalHead: ArtifactAccess? {
        guard let parent else { return nil }
        return ChatCanvasRevision.history(context: context, original: parent).first
    }
    private var model: ModelProfile? { workspace.state.chatModels.first { $0.id == context.chat.modelID } }
    private var target: ChatTurnTarget? {
        guard let value = ChatTurnTarget(workspace, chat: context.chat, model: model),
              workspace.chatRoutesSeen[context.chat.id] == value.route else { return nil }
        return value
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validName: Bool { (1...256).contains(trimmed.utf8.count) }
    private var request: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ReadingHeader(title: document.isIndependentExample ? canvasLabel("Canvas versions", "画布版本") :
                            canvasLabel("Review sources", "重新审阅来源"), symbol: "clock.arrow.circlepath",
                          identifier: "canvas-versions", busy: pending != nil) { leave(.close) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: loaded?.work.title ?? document.work.title).desktopUIFont(.headline)
                    if document.isIndependentExample {
                        if !history.isEmpty { versionPicker.disabled(needsVerification) }
                        if source == nil {
                            Text(canvasLabel("This version is missing from chat history. Open the latest canvas in the chat.",
                                             "聊天记录中找不到这个版本。请从聊天中打开最新画布。"))
                                .foregroundStyle(DesktopWarning())
                        } else if let loaded, let source, context.isCurrent {
                            controls(loaded, source: source)
                        } else if failure == nil {
                            ProgressView(L10n.text("Loading canvas preview…")).controlSize(.small)
                        } else {
                            Button(L10n.text("Retry loading")) { retryID += 1 }
                        }
                    } else {
                        reviewSources
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(3)
                .disabled(pending != nil)
            }
            if let failure {
                Text(verbatim: failure).foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                if needsVerification {
                    Button(canvasLabel("Return to chat to verify", "返回聊天核对")) { leave(.close) }
                }
            }
        }
        .padding(16)
        .desktopUIFont(.body)
        .privacySensitive()
        .managementSheetSize()
        .preference(key: SettingsDraftKey.self, value: hasDraft)
        .preference(key: SettingsBusyKey.self, value: pending != nil)
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $departure) {
            leave($0, discard: true)
        }
        .interactiveDismissDisabled(pending != nil || departure != nil)
        .modalBackdropDismiss(disabled: pending != nil || departure != nil || sourceReview != nil) { leave(.close) }
        .task(id: LoadKey(source: source, retry: retryID)) { await load() }
        .onChange(of: context.isCurrent) {
            if !context.isCurrent { sourceReview = nil; dismiss() }
        }
        .onDisappear { pending?.cancel() }
    }

    @ViewBuilder private var reviewSources: some View {
        Text(canvasLabel("To make a new canvas, review and select the CSV summary again in Skills and references. The previous snapshot stays private.",
                         "如需生成新画布，请在「技能与引用」中重新审阅并选择 CSV 汇总。旧快照不会转发。"))
        if target == nil {
            Text(canvasLabel("Choose a model in this chat to review sources.", "请先在本聊天中选择模型，再审阅来源。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
        Button(canvasLabel("Review sources…", "重新审阅来源…")) {
            guard let target, context.isCurrent, context.chat.archivedAt == nil else { return }
            sourceReview = CanvasSourceReview(scope: context.scope, target: target)
        }
        .disabled(target == nil || !context.isCurrent || context.chat.archivedAt != nil)
        .accessibilityIdentifier("canvas-review-sources")
        .sheet(item: $sourceReview) { review in
            if let model, review.matches(context.scope, target: target), context.isCurrent {
                ChatContextPicker(workspace: workspace, chat: context.chat, model: model,
                    target: review.target, consume: { _ in },
                    origin: document.work.title + " (v" + String(review.scope.artifactRevision ?? 1) + ")",
                    sourceIsCurrent: { context.isCurrent && review.matches(context.scope, target: target) })
            } else {
                Text(L10n.text("Review sources after a model or permission change."))
                    .padding().onAppear { sourceReview = nil }
            }
        }
    }

    @ViewBuilder private var versionPicker: some View {
        DesktopPicker(canvasLabel("Version to edit", "选择版本"), selection: Binding(get: { number }, set: {
            if $0 != number { leave(.version($0)) }
        }), options: history.map { item in
            let suffix = item == latest ? canvasLabel(" (Latest)", "（最新）") : ""
            return DesktopOption(item.reference.revision, "v\(item.reference.revision)" + suffix)
        })
        if let latest, latest.reference.revision != number {
            Text(canvasLabel("A newer revision exists. Edit the latest, restore this version, or save a separate copy.",
                             "已有新版本。可以切换到最新版继续修改，也可恢复这个版本或另存副本。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private func controls(_ current: CanvasDocument, source: ArtifactAccess) -> some View {
        Text(verbatim: current.work.summary).desktopContentFont()
        if let comparison {
            DisclosureGroup(canvasLabel("Compare v\(comparedVersion ?? 1) → v\(number)", "比较 v\(comparedVersion ?? 1) → v\(number)")) {
                VStack(alignment: .leading, spacing: 6) {
                    let difference = CanvasComparison.between(comparison, current)
                    Text(verbatim: comparison.work.title + " → " + current.work.title)
                    Text(verbatim: comparison.work.summary + " → " + current.work.summary)
                    ForEach(difference, id: \.self) { row in Text(verbatim: row) }
                }.frame(maxWidth: .infinity, alignment: .leading).desktopUIFont(.callout)
            }
        }
        DesktopEditableField(canvasLabel("Canvas name", "画布名称"), text: $name)
        if !validName {
            Text(canvasLabel("Enter a name up to 256 UTF-8 bytes.", "请输入名称，最多 256 个 UTF-8 字节。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
        let values = source.reference == context.block.artifact ? liveState : current.savedState ?? current.work.initialState
        let controls = current.work.controls.filter { $0.kind != .button }
        if !controls.isEmpty {
            Text(canvasLabel("Include these current values when saving or asking for changes", "保存或请求修改时带入以下当前参数"))
                .desktopUIFont(.callout, weight: .medium)
            ForEach(controls) { control in
                Toggle(isOn: Binding(get: { chosen.contains(control.id) }, set: { on in
                    if on { chosen.insert(control.id) } else { chosen.remove(control.id) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: control.label)
                        Text(verbatim: CanvasComparison.value(values[control.id]))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    .accessibilityElement(children: .combine)
                }
                .toggleStyle(.checkbox)
            }
        }
        let parameters = (values.objectValue ?? [:]).filter { chosen.contains($0.key) }
        Text(canvasLabel("Saving runs a safety check in the isolated player and adds a new message. Restore uses the exact saved version.",
                         "保存时会在隔离环境中试运行，通过后新增一条消息。恢复会使用原版本的完整内容。"))
            .foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
        Text(verbatim: workspace.workspaceHostLabel).desktopUIFont(.callout)
        saveButtons(source: source, parameters: parameters)
            .disabled(needsVerification)
        Divider()
        editForm(current, source: source, parameters: parameters)
    }

    @ViewBuilder private func saveButtons(source: ArtifactAccess, parameters: [String: ComponentJSON]) -> some View {
        if let parent, latest == source {
            if let originalHead, originalHead != parent {
                Text(canvasLabel("The original changed after you requested this draft. Start again from the latest version or save the draft separately.",
                                 "生成草稿后原作已有更新。请从最新版重新修改，或另存草稿。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                Button(canvasLabel("Edit latest original", "基于原作最新版修改")) {
                    leave(.original(originalHead))
                }.accessibilityIdentifier("canvas-rebase")
            } else {
                Button(canvasLabel("Test and apply to original v\(parent.reference.revision)", "试运行并应用到原作 v\(parent.reference.revision)")) {
                    save(.adopt, source: source, base: parent, parameters: parameters)
                }.disabled(!validName).buttonStyle(.desktopFlatProminent).accessibilityIdentifier("canvas-adopt")
            }
        }
        SettingsActions { actions(source, parameters: parameters) }
    }

    @ViewBuilder private func actions(_ source: ArtifactAccess, parameters: [String: ComponentJSON]) -> some View {
        if source == latest {
            Button(canvasLabel("Save new version", "保存为新版本")) {
                save(.save, source: source, base: source, parameters: parameters)
            }.disabled(!validName).accessibilityIdentifier("canvas-save")
        } else if let latest {
            Button(canvasLabel("Restore as a new version", "恢复为新版本")) {
                save(.restore, source: source, base: latest, parameters: [:])
            }.accessibilityIdentifier("canvas-restore")
        }
        Button(canvasLabel("Save a copy", "另存副本")) {
            save(.branch, source: source, base: nil, parameters: parameters)
        }.disabled(!validName).accessibilityIdentifier("canvas-branch")
    }

    @ViewBuilder private func editForm(_ current: CanvasDocument, source: ArtifactAccess,
                                       parameters: [String: ComponentJSON]) -> some View {
        Text(canvasLabel("Ask for changes", "让助手修改")).desktopUIFont(.headline)
        if let target, let model {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: model.localPickerName)
                Text(verbatim: workspace.state.billingLabel(for: model))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            .accessibilityElement(children: .combine)
            Text(canvasLabel("Send this version’s complete source, checked values and request to this model once. Preview the draft before applying it.",
                             "本次只向该模型发送所选版本的完整源码、勾选的参数和修改要求。请预览新草稿后再应用。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DisclosureGroup(canvasLabel("Review source", "查看源码"), isExpanded: $inspectSource) {
                if inspectSource {
                    let encoder = JSONEncoder()
                    let data = try? encoder.encode(current.work)
                    Text(verbatim: String(decoding: data ?? Data(), as: UTF8.self))
                        .desktopCodeFont().textSelection(.enabled)
                }
            }
            TextField(canvasLabel("Describe the change", "输入修改要求"), text: $question, axis: .vertical)
                .lineLimit(2...6).desktopInput(.multiline)
                .accessibilityIdentifier("canvas-follow-up")
            Button(model.kind.isLocal ? canvasLabel("Send to local model", "发送给本地模型") :
                       canvasLabel("Allow once and send to cloud", "仅本次允许并发送到云端")) {
                perform {
                    try await ChatCanvasRevision.ask(request, source: source, parameters: parameters,
                                                      target: target, context: context)
                }
            }
            .disabled(needsVerification || request.isEmpty || request.count > 20_000 || workspace.isWorking ||
                      workspace.state.tasks.contains { $0.chatID == context.chat.id && $0.isPendingReply })
            .accessibilityIdentifier("canvas-request-edit")
            if request.count > 20_000 {
                Text(canvasLabel("Shorten the request to 20,000 characters.", "请将修改要求缩短到 20,000 字以内。"))
                    .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
            }
        } else {
            Text(canvasLabel("Choose a model in this chat to request changes.", "请在本聊天中选择用于修改的模型。"))
        }
    }

    private func load() async {
        guard document.isIndependentExample, let source else { return }
        failure = nil
        loaded = nil
        comparison = nil
        parent = nil
        inspectSource = false
        chosen = []
        do {
            let item = try await ChatCanvasRevision.read(source, context: context)
            let original = try await ChatCanvasRevision.origin(source, context: context)
            let other = original ?? history.first(where: { $0 != source })
            let previous: CanvasDocument?
            if let other { previous = try await ChatCanvasRevision.read(other, context: context) }
            else { previous = nil }
            try Task.checkCancellation()
            guard context.isCurrent, source == self.source else { return }
            parent = original
            comparedVersion = other?.reference.revision
            comparison = previous
            name = item.work.title
            loaded = item
        } catch {
            if !Task.isCancelled { failure = canvasLabel("This version is unavailable.", "此版本不可用。") }
        }
    }

    private func save(_ action: CanvasRevisionRequest.Action, source: ArtifactAccess,
                      base: ArtifactAccess?, parameters: [String: ComponentJSON]) {
        perform {
            _ = try await ChatCanvasRevision.write(action, workspace: workspace, chat: context.chat,
                                                    source: source, base: base, name: action == .restore ? nil : trimmed,
                                                    parameters: parameters)
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard pending == nil, departure == nil, !needsVerification, context.isCurrent else { return }
        failure = nil
        pending = Task {
            defer { pending = nil }
            do {
                try Task.checkCancellation()
                guard context.isCurrent else { return }
                try await operation()
                dismiss()
            } catch {
                if Task.isCancelled || !context.isCurrent { return }
                switch CanvasWriteIssue(error) {
                case .conflict:
                    failure = canvasLabel("Version conflict. Open the latest original to edit again, or save a copy.",
                                          "版本冲突。请打开原作最新版重新修改，或另存副本。")
                case .declined:
                    failure = canvasLabel("The host declined the request. Check access and version history before retrying.",
                                          "主机拒绝了请求，请核对权限和版本记录后再试。")
                case .unknown:
                    needsVerification = true
                    failure = canvasLabel("Result unconfirmed. Check for a new message or version in this chat before submitting again.",
                                          "结果尚未确认。请先回到聊天核对是否已新增消息或版本，以免重复提交。")
                }
            }
        }
    }
}
