import AidesCore
import SwiftUI

struct AboutMeDraft: Equatable {
    let field: AboutMeField
    private(set) var base: AboutMeValue
    var value: String
    private var seenRevision: Int
    init(_ field: AboutMeField, record: AboutMeValue) {
        self.field = field
        base = record
        seenRevision = record.revision
        value = record.value ?? ""
    }
    var changed: Bool { value != (base.value ?? "") }
    var valid: Bool {
        field == .preferredName
            ? (1...40).contains(value.trimmed.count) && value.contains(where: \.isLetter)
            : AboutMeField.validZone(value)
    }
    enum Readback { case unchanged, matching, different, cleared }

    /// A lost receipt says nothing about who wrote the current value. Only
    /// reconcile a fresh read of this field, even across a reconnect.
    mutating func reconcile(_ next: AboutMe, workspace: UUID) throws -> Readback {
        let current = next[field]
        guard next.workspace == workspace, current.revision >= seenRevision else { throw ServerError.invalidResponse }
        if current.revision == base.revision {
            guard current == base else { throw ServerError.invalidResponse }
            return .unchanged
        }
        seenRevision = current.revision
        guard let saved = current.value else { return .cleared }
        let proposed = field == .preferredName ? value.trimmingCharacters(in: .whitespaces) : value
        return saved == proposed ? .matching : .different
    }

    mutating func retain(after latest: AboutMeValue) -> Bool {
        guard latest.revision >= seenRevision, latest.revision > base.revision, latest.value != nil else { return false }
        base = latest
        seenRevision = latest.revision
        return true
    }
}

/// The host accepts valid region aliases even when Foundation omits one from
/// the platform picker. Typing a complete identifier must not select it by accident.
struct ScheduleZoneChoice: View {
    let selected: String
    let choose: @MainActor @Sendable (String) -> Void
    @ViewState private var filter = ""
    private var identifiers: [String] {
        let term = filter.trimmed
        var values = AboutMeField.zones
        if AboutMeField.validZone(selected), !values.contains(selected) { values.insert(selected, at: 0) }
        if term.isEmpty { return values }
        if AboutMeField.validZone(term), !values.contains(term) { values.insert(term, at: 0) }
        return values.filter { $0.localizedCaseInsensitiveContains(term) ||
            TimeZone(identifier: $0)?.localizedName(for: .generic, locale: L10n.locale)?
                .localizedCaseInsensitiveContains(term) == true }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(ccText("Find time zone or enter region/city", "搜索时区或输入地区/城市"), text: $filter)
                .desktopInput(.regular).accessibilityIdentifier("zone-search")
            let ids = identifiers
            if ids.isEmpty {
                Text(ccText("Unknown time zone. Try Asia/Tokyo or UTC.", "没有该时区。可试用 Asia/Tokyo 或 UTC。"))
                    .foregroundStyle(DesktopWarning())
            } else {
                DesktopPicker(ccText("Time zone", "时区"), selection: Binding(get: { selected }, set: choose),
                    options: ids.map { DesktopOption($0, $0) }, placeholder: ccText("Choose time zone", "选择时区"))
                    .accessibilityIdentifier("zone-select")
            }
        }
    }
}

struct AboutMeSourceSheet: View {
    let workspace: Workspace
    let revision: Int
    @ViewState private var exit = ChatSheetExit()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack {
            HStack {
                DesktopSectionHeader(ccText("About me", "关于我"))
                Spacer()
                Button(L10n.text("Done")) { exit.request(dismiss) }.buttonStyle(.desktopFlat)
            }.padding(16)
            Divider()
            AboutMeSettings(workspace: workspace, usedRevision: revision)
        }
        .managementSheetSize()
        .chatSheetExit($exit)
    }
}

struct AboutMeSettings: View {
    let workspace: Workspace
    var usedRevision: Int?
    var navigate: ((SettingsPane) -> Void)?
    @ViewState private var profile: AboutMe?
    @ViewState private var draft: AboutMeDraft?
    @ViewState private var draftOwner: Owner?
    @ViewState private var awaitingRefresh = false

    /// An interrupted draft stays only in the presenting window. Reopening
    /// the editor requires a live read for the same workspace and device.
    private struct Owner: Equatable {
        let workspace: UUID
        let host: String
        let device: UUID
        let reset: Int
        init?(_ key: Scope) {
            guard let id = key.workspace, let peer = key.session, let device = peer.device else { return nil }
            workspace = id
            host = peer.host
            self.device = device
            reset = peer.reset
        }
    }
    @ViewState private var problem: String?
    @ViewState private var notice: String?
    @ViewState private var saving = false
    @ViewState private var clearing: AboutMeField?
    @ViewState private var retry = 0
    @FocusState private var focused: Bool
    private struct Scope: Equatable {
        let session: ChatSession?
        let workspace: UUID?
        let revision: Int
        let attempt: Int
    }
    private var scope: Scope {
        Scope(session: ChatSession(workspace), workspace: workspace.currentWorkspaceID,
              revision: workspace.state.revision, attempt: retry)
    }
    private var needsHost: String {
        ccText("Update the workspace host to use About me.", "请更新工作区主机以使用「关于我」。")
    }

    var body: some View {
        let key = scope
        Form {
            Section {
                Text(ccText("Optional. Saved on this workspace’s host. Paired devices can view and edit these details.",
                            "选填。保存在此工作区的主机上，已配对的设备可以查看和修改。"))
                if let notice { Text(notice).foregroundStyle(DesktopSecondary()).accessibilityIdentifier("about-notice") }
            }
            if key.session == nil {
                Text(ccText("Reconnect to the workspace host. This page will refresh automatically.", "请连接工作区主机。连接后此页会自动刷新。"))
            } else if key.workspace == nil {
                Text(needsHost)
            } else if let problem {
                Section {
                    Text(problem).foregroundStyle(DesktopWarning())
                    Button(problem == needsHost ? ccText("Check again after updating", "更新后重新检查") : ccText("Read again", "重新读取")) {
                        retry += 1
                    }.accessibilityIdentifier("about-read-retry")
                }
            } else if let profile, profile.workspace == key.workspace {
                if let usedRevision {
                    if profile.preferredName.value == nil {
                        Text(ccText("Your preferred name has since been cleared. The original reply stays in the chat.",
                                    "称呼已清除，原回复仍保留在聊天中。"))
                    } else if profile.preferredName.revision != usedRevision {
                        Text(ccText("Changed since this reply. This page shows the current name.",
                                    "称呼已更改。这里显示的是现在的称呼。"))
                    } else {
                        Text(ccText("This name was provided to the host’s local model for that reply only.",
                                    "此称呼仅在那次回复中提供给主机的本地模型。"))
                    }
                }
                field(.preferredName, profile.preferredName)
                if usedRevision == nil { field(.scheduleTimeZone, profile.scheduleTimeZone) }
                if let navigate {
                    Section {
                        Text(ccText("Manage remembered facts and standing instructions separately. Your account name and email signature won’t change.",
                                    "记忆和常驻指令单独管理。这里的设置不会更改账户姓名或邮件署名。"))
                        SettingsActions(alignment: .leading) {
                            Button(L10n.text("Memory & Instructions")) { navigate(.memory) }
                            Button(L10n.text("Global reply preference")) { navigate(.models) }
                        }
                    }
                }
            } else { ProgressView().controlSize(.small) }
        }
        .formStyle(.desktopSettings)
        .privacySensitive().disabled(saving)
        .preference(key: SettingsDraftKey.self, value: draft?.changed == true)
        .preference(key: SettingsBusyKey.self, value: saving)
        .task(id: key) {
            guard let id = key.workspace, key.session != nil else { profile = nil; return }
            do {
                let next: AboutMe
                if usedRevision != nil {
                    var nameOnly = AboutMe(workspace: id)
                    nameOnly.preferredName = try await workspace.authenticated().get(["about-me", id.uuidString, "preferred-name"])
                    next = nameOnly
                } else { next = try await workspace.authenticated().get(["about-me", id.uuidString]) }
                guard !Task.isCancelled, scope == key, !saving else { return }
                guard next.workspace == id else { throw ServerError.invalidResponse }
                if let profile, profile.workspace == id {
                    for field in AboutMeField.allCases where next[field] != profile[field] {
                        guard next[field].revision > profile[field].revision else { throw ServerError.invalidResponse }
                        if draft == nil { notice = nil }
                    }
                }
                if draft != nil, draftOwner == nil || draftOwner != Owner(key) {
                    draft = nil
                    notice = ccText("The workspace or device changed. The unsaved edit was discarded.",
                                    "工作区或设备已变更，未保存的修改已丢弃。")
                } else if var current = draft {
                    switch try current.reconcile(next, workspace: id) {
                    case .matching:
                        draft = nil
                        notice = ccText("Your draft matches the value on the host. No need to save again.",
                                        "当前值已一致，无需再次保存。")
                    case .cleared:
                        draft = nil
                        notice = ccText("This value has been cleared. Choose Set to enter a new value.",
                                        "此项已清除。如需重新设置，请输入新值。")
                    case .different:
                        draft = current
                        notice = nil
                    case .unchanged:
                        if awaitingRefresh {
                            notice = ccText("Reconnected. Review your draft before saving.",
                                            "已重新连接。请核对草稿后再保存。")
                        }
                    }
                }
                awaitingRefresh = false
                if let clearing, profile?[clearing] != next[clearing] { self.clearing = nil }
                profile = next
                problem = nil
            } catch {
                guard !Task.isCancelled, scope == key, !saving else { return }
                if draft == nil { notice = nil }
                if case ServerError.response(let status, _) = error, [404,405].contains(status) { problem = needsHost }
                else { problem = ccText("Couldn’t read these settings.", "暂时无法读取这些设置。") }
            }
        }
        .onChange(of: key.session) { _, current in
            profile = nil
            clearing = nil
            problem = nil
            if draft?.changed == true {
                awaitingRefresh = true
                notice = ccText("Reconnect to this workspace to check your draft. It won’t be sent automatically.",
                                "重新连接此工作区后可核对草稿，草稿不会自动提交。")
                if current != nil && draftOwner != Owner(key) {
                    draft = nil
                    notice = ccText("The workspace or device changed. The unsaved edit was discarded.",
                                    "工作区或设备已变更，未保存的修改已丢弃。")
                }
            } else { draft = nil; notice = nil }
        }
        .alert(clearTitle(clearing ?? .preferredName), isPresented: Binding(
            get: { clearing != nil }, set: { if !$0 { clearing = nil } }), presenting: clearing) { field in
                Button(L10n.text("Cancel"), role: .cancel) {}
                Button(clearTitle(field), role: .destructive) { write(field, .clear) }
        } message: { field in
            Text(field == .preferredName
                ? ccText("Clears this setting on all paired devices. Existing chats, separate memories and reply preferences remain.",
                         "所有配对设备都会清除此设置。已有对话、单独保存的记忆和回复偏好仍会保留。")
                : ccText("New schedules will use the creating device’s time zone. Existing rules won’t change.",
                         "新建定时任务将使用创建设备的时区，已有规则不变。"))
        }
    }

    private func clearTitle(_ field: AboutMeField) -> String {
        field == .preferredName ? ccText("Clear preferred name", "清除称呼")
            : ccText("Use the creating device’s time zone", "恢复为创建时的设备时区")
    }

    private func field(_ field: AboutMeField, _ current: AboutMeValue) -> some View {
        let isName = field == .preferredName
        let title = isName ? ccText("Preferred name", "我的称呼") : ccText("Time zone for new schedules", "新建定时任务的默认时区")
        return Section {
            VStack(alignment: .leading, spacing: 9) {
                Text(ccText(isName ? "In chat, open “Context for next message” and choose “Preferred name for a local draft”. Only the host’s local model receives it for that reply."
                                    : "Choose a different time zone for any new schedule. Existing rules won’t change.",
                            isName ? "在聊天中打开「下一条消息的上下文」，选「用我的称呼在本地起草」。仅供主机上的本地模型回复一次。"
                                   : "可为单条定时任务另选时区。更改默认值不影响已有规则。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if let active = draft, active.field == field {
                    let value = Binding(get: { draft?.value ?? "" }, set: { draft?.value = $0 })
                    if isName {
                        TextField(ccText("Up to 40 characters, including a letter", "最多 40 个字符，含汉字或字母"), text: value)
                            .desktopInput(.name).focused($focused).onAppear { focused = true }
                            .accessibilityIdentifier("about-name-input")
                        if !active.value.isEmpty && !active.valid {
                            Text(ccText("Enter 1–40 characters, including at least one letter.",
                                        "请输入 1 至 40 个字符，至少含一个汉字或字母。"))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        }
                    } else { ScheduleZoneChoice(selected: active.value) { draft?.value = $0 } }
                    if current != active.base {
                        Text(ccText("The saved value changed. Compare it with your draft.", "保存的值已变化，请与草稿核对。")).foregroundStyle(DesktopWarning())
                        if let latest = current.value { Text(verbatim: latest) }
                        SettingsActions(alignment: .leading) {
                            Button(ccText("Use latest", "使用最新值")) { draft = nil }
                            if current.value != nil {
                                Button(ccText("Keep draft", "保留草稿")) { _ = draft?.retain(after: current) }
                                    .accessibilityIdentifier("about-keep-draft")
                            }
                        }
                    } else {
                        SettingsActions(alignment: .leading) {
                            Button(L10n.text("Cancel")) { draft = nil; notice = nil }
                            Button(L10n.text("Save")) { write(field, .set(active.value)) }
                                .disabled(!active.changed || !active.valid).buttonStyle(.desktopFlatProminent)
                                .accessibilityIdentifier("about-save")
                        }
                    }
                } else {
                    Text(verbatim: current.value ?? (isName ? ccText("Not set", "未设置")
                            : ccText("Use the device’s time zone at creation", "使用创建时的设备时区")))
                        .textSelection(.enabled)
                    SettingsActions(alignment: .leading) {
                        Button {
                            notice = nil
                            draftOwner = Owner(scope)
                            draft = AboutMeDraft(field, record: current)
                        } label: {
                            Label(current.value == nil ? ccText("Set", "设置") : ccText("Change", "更改"), systemImage: "pencil")
                        }.accessibilityIdentifier("about-edit-" + field.rawValue)
                        if current.value != nil {
                            Button(clearTitle(field)) { clearing = field }.desktopLink()
                        }
                    }.disabled(draft != nil)
                }
            }
        } header: { DesktopSectionHeader(title) }
    }

    private func write(_ field: AboutMeField, _ action: AboutMeEdit.Action) {
        guard !saving, !awaitingRefresh, problem == nil, let session = scope.session,
              let stored = profile, stored.workspace == scope.workspace, draft == nil || draftOwner == Owner(scope),
              draft == nil || (draft?.field == field && draft?.base == stored[field]) else { return }
        let edit = AboutMeEdit(workspace: stored.workspace, field: field, revision: stored[field].revision, action: action)
        saving = true
        notice = nil
        Task {
            // A sync event may arrive while the edit is in flight. Always
            // read once the request settles, without ever repeating the write.
            defer { saving = false; retry += 1 }
            guard scope.session == session, scope.workspace == stored.workspace else { return }
            do {
                let saved: AboutMeValue = try await workspace.authenticated().post(["about-me", "edit"], body: edit)
                guard scope.session == session, scope.workspace == stored.workspace else { return }
                if (profile?[field].revision ?? 0) <= saved.revision { profile?[field] = saved }
                draft = nil
                notice = saved.value == nil ? ccText("Cleared", "已清除") : ccText("Saved", "已保存")
            } catch {
                guard scope.session == session, scope.workspace == stored.workspace else { return }
                if case ServerError.response(400, _) = error {
                    notice = field == .scheduleTimeZone
                        ? ccText("Choose a valid time zone such as Asia/Tokyo or UTC.",
                                 "请选择有效的时区，如 Asia/Tokyo 或 UTC。")
                        : ccText("Use a short name without line breaks or credentials.",
                                 "请使用简短的称呼，不含换行或凭据。")
                } else {
                    notice = ccText("Save not confirmed. Check the latest value before retrying.", "尚未确认保存。请核对最新值后再试。")
                }
            }
        }
    }
}
