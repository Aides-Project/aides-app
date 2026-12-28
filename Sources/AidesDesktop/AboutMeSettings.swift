import AidesCore
import SwiftUI

struct AboutMeDraft: Equatable {
    let field: AboutMeField
    var base: AboutMeValue
    var value: String
    init(_ field: AboutMeField, record: AboutMeValue) {
        self.field = field
        base = record
        value = record.value ?? ""
    }
    var changed: Bool { value != (base.value ?? "") }
    var valid: Bool {
        field == .preferredName ? (1...40).contains(value.trimmed.count) : AboutMeField.validZone(value)
    }
    mutating func retain(after latest: AboutMeValue) -> Bool {
        guard latest.revision > base.revision, latest.value != nil else { return false }
        base = latest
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

struct AboutMeSettings: View {
    let workspace: Workspace
    var navigate: ((SettingsPane) -> Void)?
    @ViewState private var profile: AboutMe?
    @ViewState private var draft: AboutMeDraft?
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
                if let notice { Text(notice).foregroundStyle(DesktopSecondary()) }
            }
            if key.session == nil {
                Text(ccText("Reconnect to the workspace host to try again.", "连接工作区主机后再试。"))
            } else if key.workspace == nil {
                Text(needsHost)
            } else if let problem {
                Section {
                    Text(problem).foregroundStyle(DesktopWarning())
                    Button(L10n.text("Retry")) { retry += 1 }
                }
            } else if let profile, profile.workspace == key.workspace {
                field(.preferredName, profile.preferredName)
                field(.scheduleTimeZone, profile.scheduleTimeZone)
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
                let next: AboutMe = try await workspace.authenticated().get(["about-me", id.uuidString])
                guard !Task.isCancelled, scope == key, next.workspace == id else { return }
                if let current = draft, next[current.field].revision > current.base.revision,
                   next[current.field].value == nil {
                    draft = nil
                    notice = ccText("Cleared on another device. Choose Set to enter a new value.",
                                    "已在另一台设备清除。如需重新设置，请输入新值。")
                }
                if let clearing, profile?[clearing] != next[clearing] { self.clearing = nil }
                profile = next
                problem = nil
            } catch {
                guard !Task.isCancelled, scope == key else { return }
                if case ServerError.response(let status, _) = error, [404,405].contains(status) { problem = needsHost }
                else { problem = ccText("Couldn’t read these settings.", "暂时无法读取这些设置。") }
            }
        }
        .onChange(of: key.session) { _, _ in profile = nil; clearing = nil; draft = nil; notice = nil }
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
        field == .preferredName ? ccText("Clear preferred name", "清除称呼") : ccText("Clear default time zone", "清除默认时区")
    }

    private func field(_ field: AboutMeField, _ current: AboutMeValue) -> some View {
        let isName = field == .preferredName
        let title = isName ? ccText("Preferred name", "我的称呼") : ccText("Time zone for new schedules", "新建定时任务的默认时区")
        return Section {
            VStack(alignment: .leading, spacing: 9) {
                Text(ccText(isName ? "For one introduction or draft, choose it in Skills and references. Only the local model on the host receives it for that reply."
                                    : "Choose a different time zone for any new schedule. Existing rules won’t change.",
                            isName ? "起草介绍时，可在聊天的「技能与引用」中选择。仅供主机上的本地模型回复一次。"
                                   : "可为单条定时任务另选时区。更改默认值不影响已有规则。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if let active = draft, active.field == field {
                    let value = Binding(get: { draft?.value ?? "" }, set: { draft?.value = $0 })
                    if isName {
                        TextField(ccText("Nickname, up to 40 characters", "昵称，最多 40 个字符"), text: value)
                            .desktopInput(.name).focused($focused).onAppear { focused = true }
                            .accessibilityIdentifier("about-name-input")
                    } else { ScheduleZoneChoice(selected: active.value) { draft?.value = $0 } }
                    if current != active.base {
                        Text(ccText("Changed on another device", "另一台设备改了这项设置")).foregroundStyle(DesktopWarning())
                        if let latest = current.value { Text(verbatim: latest) }
                        SettingsActions(alignment: .leading) {
                            Button(ccText("Use latest", "使用最新值")) { draft = nil }
                            if current.value != nil {
                                Button(ccText("Keep draft", "保留草稿")) { _ = draft?.retain(after: current) }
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
                            draft = AboutMeDraft(field, record: current)
                        } label: {
                            Label(current.value == nil ? ccText("Set", "设置") : ccText("Change", "更改"), systemImage: "pencil")
                        }.accessibilityIdentifier("about-edit-" + field.rawValue)
                        if current.value != nil {
                            Button(clearTitle(field)) { clearing = field }
                        }
                    }.disabled(draft != nil)
                }
            }
        } header: { DesktopSectionHeader(title) }
    }

    private func write(_ field: AboutMeField, _ action: AboutMeEdit.Action) {
        guard !saving, let session = scope.session, let stored = profile, stored.workspace == scope.workspace,
              draft == nil || (draft?.field == field && draft?.base == stored[field]) else { return }
        let edit = AboutMeEdit(workspace: stored.workspace, field: field, revision: stored[field].revision, action: action)
        saving = true
        notice = nil
        Task {
            defer { saving = false }
            do {
                let saved: AboutMeValue = try await workspace.authenticated().post(["about-me", "edit"], body: edit)
                guard scope.session == session, scope.workspace == stored.workspace else { return }
                if (profile?[field].revision ?? 0) <= saved.revision { profile?[field] = saved }
                draft = nil
                notice = saved.value == nil ? ccText("Cleared", "已清除") : ccText("Saved", "已保存")
                retry += 1
            } catch {
                guard scope.session == session else { return }
                if case ServerError.response(400, _) = error {
                    notice = ccText("Check the value. Use a short name without line breaks or credentials.",
                                    "请检查输入。称呼应简短，不含换行或凭据。")
                } else {
                    notice = ccText("Save not confirmed. Check the latest value before retrying.", "尚未确认保存。请核对最新值后再试。")
                    retry += 1
                }
            }
        }
    }
}
