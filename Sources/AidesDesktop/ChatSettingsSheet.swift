import AidesCore
import SwiftUI

/// A chat sheet may have its own edit and receive draft or busy preferences
/// from embedded component forms. Only explicit discard abandons either edit.
struct ChatSheetExit {
    var dirty = false
    var blocked = false
    var pending: Bool?

    @MainActor mutating func request(_ dismiss: DismissAction) {
        guard !blocked, pending == nil else { return }
        if dirty { pending = true } else { dismiss() }
    }
}

private struct ChatSheetGuard: ViewModifier {
    @Binding var exit: ChatSheetExit
    let dirty: Bool
    let blocked: Bool
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .background {
                Color.clear
                    .preference(key: SettingsDraftKey.self, value: dirty)
                    .preference(key: SettingsBusyKey.self, value: blocked)
            }
            .managementDraftGuard(dirty: $exit.dirty, blocked: $exit.blocked, pending: $exit.pending) { _ in
                if !blocked && !exit.blocked { dismiss() }
            }
            .modalBackdropDismiss(disabled: blocked || exit.blocked || exit.pending != nil) {
                exit.request(dismiss)
            }
    }
}

extension View {
    func chatSheetExit(_ exit: Binding<ChatSheetExit>, dirty: Bool = false, blocked: Bool = false) -> some View {
        modifier(ChatSheetGuard(exit: exit, dirty: dirty, blocked: blocked))
    }
}

/// One scroll owner and persistent actions for short edits initiated from a chat.
struct ChatEditSheet<Content: View>: View {
    let title: String
    let action: String
    let dirty: Bool
    let busy: Bool
    let canSubmit: Bool
    let submit: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typography
    @ViewState private var hasDraft = false
    @ViewState private var blocked = false
    @ViewState private var closing: Bool?

    static func preferred(available: CGSize, font: CGFloat) -> CGSize {
        let extra = max(0, font - 13)
        return CGSize(width: min(available.width, 520 + extra * 15),
                      height: min(available.height, 374 + extra * 18))
    }

    private var preferred: CGSize {
        Self.preferred(available: ManagementLayout.preferred(NSApp?.keyWindow?.sheetParent ?? NSApp?.keyWindow),
                       font: typography.uiSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DesktopSectionHeader(title)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(busy)
                .padding(2)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel"), action: cancel)
                .buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                Button(action) {
                    if canSubmit && !busy && !composing { submit() }
                }
                .buttonStyle(.desktopFlatProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
                .accessibilityIdentifier("chat-editor-submit")
            }
            .disabled(busy)
        }
        .padding(16)
        .desktopUIFont(.body)
        .privacySensitive()
        .preference(key: SettingsDraftKey.self, value: dirty)
        .preference(key: SettingsBusyKey.self, value: busy)
        .managementDraftGuard(dirty: $hasDraft, blocked: $blocked, pending: $closing) { _ in
            if !busy { dismiss() }
        }
        .modalBackdropDismiss(disabled: busy || blocked || closing != nil) { cancel() }
        .managementSheetSize(preferred)
    }

    private func cancel() {
        guard !busy, !blocked, !composing, closing == nil else { return }
        if dirty || hasDraft { closing = true } else { dismiss() }
    }

    private var composing: Bool { (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true }
}

/// Mirrors the server limits, including the byte bound on multi-scalar characters.
enum ChatSettingEdit: Equatable {
    case archive(chat: UUID, area: UUID?, project: UUID?)
    case preference

    var title: String {
        switch self {
        case .archive: L10n.text("Archive chat")
        case .preference: L10n.text("Reply preferences")
        }
    }

    var field: String {
        switch self {
        case .archive: L10n.text("Short report")
        case .preference: L10n.text("Global reply preference")
        }
    }

    var limit: Int { self == .preference ? 2_000 : 3_000 }

    static var preferenceHelp: String {
        ccText("A workspace default. This turn’s source limits can exclude it. Sending it to a cloud model requires approval for this message.",
               "这是工作区的默认偏好。本轮的来源限制可能会排除它。发给云模型前，需单独批准本条消息使用这项偏好。")
    }

    var sizeHelp: String {
        ccText("Use up to \(limit) characters and \(limit * 4) UTF-8 bytes. Some emoji take more space.",
               "请缩短至 \(limit) 个字符、\(limit * 4) 个 UTF-8 字节以内。部分表情符号占用的空间较多。")
    }

    func withinLimit(_ text: String) -> Bool {
        text.utf8.count <= limit * 4 && text.count <= limit
    }

    func accepts(_ draft: SettingsFieldDraft<String>) -> Bool {
        let text = draft.value.trimmed
        return !draft.conflict && withinLimit(text) && (self != .preference || text != draft.latest)
    }

    func active(in state: AppState) -> Bool {
        guard case let .archive(chat, area, project) = self else { return true }
        return state.chats.contains { $0.id == chat && $0.areaID == area && $0.projectID == project && $0.archivedAt == nil }
    }

    func hasPendingTask(in state: AppState) -> Bool {
        guard case let .archive(chat, _, _) = self else { return false }
        return state.tasks.contains { $0.chatID == chat && !$0.status.isTerminal }
    }
}

struct ChatSettingRequest: Identifiable {
    let id = UUID()
    let edit: ChatSettingEdit
    let session: ChatSession
    let workspaceID: UUID?

    @MainActor init?(_ edit: ChatSettingEdit, in workspace: Workspace) {
        guard let session = ChatSession(workspace), edit.active(in: workspace.state) else { return nil }
        self.edit = edit
        self.session = session
        workspaceID = workspace.currentWorkspaceID
    }

    @MainActor func current(in workspace: Workspace) -> Bool {
        session == ChatSession(workspace) && workspaceID == workspace.currentWorkspaceID && edit.active(in: workspace.state)
    }
}

struct ChatSettingsSheet: View {
    let workspace: Workspace
    let request: ChatSettingRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typography
    @ViewState private var draft = SettingsFieldDraft("")
    @ViewState private var submitting = false
    @ViewState private var failure: String?

    private var edit: ChatSettingEdit { request.edit }
    private var latest: String { edit == .preference ? workspace.state.settings.preference : "" }
    private var current: Bool { request.current(in: workspace) }
    private var canSubmit: Bool {
        current && !submitting && !workspace.isWorking && !edit.hasPendingTask(in: workspace.state)
            && draft.latest == latest && edit.accepts(draft)
    }

    var body: some View {
        ChatEditSheet(title: edit.title, action: edit == .preference ? L10n.text("Save") : L10n.text("Archive"),
                      dirty: draft.dirty, busy: submitting, canSubmit: canSubmit, submit: submit) {
            if current {
                switch edit {
                case .archive(let id, _, _):
                    if let chat = workspace.state.chats.first(where: { $0.id == id }) {
                        let name = ChatReferenceNames(workspace.state).title(chat)
                        Label(name, systemImage: "bubble.left")
                            .accessibilityLabel(L10n.text("Chat") + ", " + name)
                            .fixedSize(horizontal: false, vertical: true)
                        if let date = chat.messages.last?.createdAt {
                            let value = date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().locale(L10n.locale))
                            Text(verbatim: ccText("Last message on \(value)", "最后一条消息于 \(value)"))
                                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        }
                    }
                    Text(ccText("This chat becomes read-only on all workspace devices. You can include a short report.",
                                "归档后，工作区所有设备上的这段对话都将变为只读。可附上一份简短报告。"))
                        .desktopUIFont(.callout)
                    Text(ccText("Archiving permanently removes Home history that depends on tasks in this chat.",
                                "归档会永久删除主页中依赖本对话任务的历史记录。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    if edit.hasPendingTask(in: workspace.state) {
                        Text(L10n.text("Finish or cancel the chat’s work before archiving.")).foregroundStyle(DesktopWarning())
                    }
                case .preference:
                    Text(ChatSettingEdit.preferenceHelp)
                }
                if edit == .preference {
                    DesktopEditableField(edit.field, text: $draft.value, kind: .multiline, onRevert: { [original = draft] in
                        // A peer may have saved a newer value while this field was unlocked.
                        var restored = original
                        restored.receive(draft.latest)
                        draft = restored
                    })
                    .accessibilityIdentifier("chat-reply-preference")
                } else {
                    TextEditor(text: $draft.value)
                        .frame(height: typography.uiSize * 5)
                        .accessibilityLabel(edit.field)
                        .desktopInput(.multiline, label: ccText("Short report (optional)", "简短报告（可选）"))
                        .accessibilityIdentifier("chat-archive-report")
                }
                if !edit.withinLimit(draft.value.trimmed) {
                    Text(edit.sizeHelp)
                        .foregroundStyle(DesktopWarning())
                }
                SettingsConflictNotice(field: $draft, label: edit.field, summary: draft.latest)
                if let failure { Text(verbatim: failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning()) }
                if submitting { ProgressView().controlSize(.small) }
            }
        }
        .onChange(of: latest, initial: true) { _, value in draft.receive(value) }
        .onChange(of: current, initial: true) { _, valid in if !valid { dismiss() } }
    }

    private func submit() {
        guard canSubmit else { return }
        submitting = true
        failure = nil
        let value = draft.value.trimmed
        let base = SettingsBaseline(workspace.state.settings)
        Task {
            defer { submitting = false }
            guard current, !workspace.isWorking, draft.latest == latest, !draft.conflict,
                  !edit.hasPendingTask(in: workspace.state) else { return }
            let saved: Bool
            switch edit {
            case .archive(let id, _, _): saved = await workspace.archive(id, report: value.isEmpty ? nil : value)
            case .preference: saved = await workspace.saveReplyPreference(value, expected: base)
            }
            guard current else { return }
            if saved { dismiss() }
            else if let message = workspace.error {
                workspace.error = nil
                failure = L10n.error(message)
            }
        }
    }
}
