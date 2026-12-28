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
                DesktopSectionHeader(ccText("Current name setting", "称呼的当前状态"))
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
    @ViewState private var hasSavedName = false
    @ViewState private var revealed: AboutMeValue?
    @ViewState private var readingName = false
    @ViewState private var legacyHost = false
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
    // The acknowledgement can be lost even after the host has cleared the
    // field. Remember only the originating scope and version, never its value.
    private struct PendingClear {
        let owner: Owner
        let field: AboutMeField
        let revision: Int
    }
    @ViewState private var pendingClear: PendingClear?
    @ViewState private var problem: String?
    @ViewState private var notice: String?
    @ViewState private var nameNotice: String?
    @ViewState private var saving = false
    @ViewState private var clearing: AboutMeField?
    @ViewState private var retry = 0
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
        ccText("Update the workspace host to manage these settings.", "请更新工作区主机以管理这些设置。")
    }

    var body: some View {
        let key = scope
        Form {
            if let notice {
                Text(notice).foregroundStyle(DesktopSecondary()).accessibilityIdentifier("about-notice")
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
                if usedRevision == nil { scheduleField(profile.scheduleTimeZone) }
                if hasSavedName || legacyHost { savedName(profile.preferredName) }
            } else { ProgressView().controlSize(.small) }
        }
        .formStyle(.desktopSettings)
        .privacySensitive().disabled(saving)
        .preference(key: SettingsDraftKey.self, value: draft?.changed == true)
        .preference(key: SettingsBusyKey.self, value: saving)
        .task(id: key) {
            guard let id = key.workspace, key.session != nil else { profile = nil; return }
            do {
                if pendingClear?.owner != Owner(key) { pendingClear = nil }
                var next = AboutMe(workspace: id)
                let client = try workspace.authenticated()
                let path = ["about-me", id.uuidString]
                var hasName = false
                var oldHost = false
                if usedRevision != nil {
                    // Opening a historical source is an explicit read.
                    next.preferredName = try await client.get(path + ["preferred-name"])
                    hasName = next.preferredName.value != nil
                } else {
                    do {
                        let result: WorkspacePreferences = try await client.get(path + ["preferences"])
                        guard result.workspace == id else { throw ServerError.invalidResponse }
                        next.scheduleTimeZone = result.scheduleTimeZone
                        next.preferredName = AboutMeValue(nil, revision: result.preferredNameRevision)
                        hasName = result.hasSavedName
                    } catch ServerError.response(let code, _) where [404, 405].contains(code) {
                        // Older hosts have only field-specific reads. Do not
                        // fetch the full personal record to open the clock.
                        next.scheduleTimeZone = try await client.get(path + ["schedule-zone"])
                        oldHost = true
                        if pendingClear?.field == .preferredName {
                            // Only the already confirmed clear authorizes this
                            // readback on an older host lacking metadata.
                            let result: AboutMeValue = try await client.get(path + ["preferred-name"])
                            next.preferredName = AboutMeValue(nil, revision: result.revision)
                            hasName = result.value != nil
                        } else if let previous = profile, previous.workspace == id {
                            next.preferredName = previous.preferredName
                        }
                    }
                }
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
                if oldHost || profile?.preferredName.revision != next.preferredName.revision { nameNotice = nil }
                if let pending = pendingClear, pending.owner == Owner(key) {
                    let current = next[pending.field]
                    let present = pending.field == .preferredName ? hasName : current.value != nil
                    guard current.revision > pending.revision || (current.revision == pending.revision && present)
                    else { throw ServerError.invalidResponse }
                    notice = nil
                    if pending.field == .preferredName {
                        let message = present
                            ? ccText("A name is still saved on the workspace host. Review it before clearing again.",
                                     "工作区主机仍有已存称呼，请核对后再决定是否清除。")
                            : ccText("The host has no saved name. No need to clear it again.", "主机上已无称呼，无需再次清除。")
                        if hasName || oldHost { nameNotice = message } else { notice = message }
                    } else {
                        notice = present
                            ? ccText("A default time zone is still set. Review it before trying again.", "仍设有默认时区，请核对后再试。")
                            : ccText("New schedules now use the creating device’s time zone.", "新建任务已使用创建设备的时区。")
                    }
                    revealed = nil
                    pendingClear = nil
                }
                awaitingRefresh = false
                if let clearing, profile?[clearing] != next[clearing] { self.clearing = nil }
                if revealed?.revision != next.preferredName.revision || oldHost {
                    revealed = nil
                    if clearing == .preferredName { clearing = nil }
                }
                legacyHost = oldHost
                hasSavedName = hasName
                profile = next
                problem = nil
            } catch {
                guard !Task.isCancelled, scope == key, !saving else { return }
                revealed = nil
                clearing = nil
                if pendingClear != nil { notice = unconfirmedClear }
                else if draft == nil { notice = nil }
                if case ServerError.response(let status, _) = error, [404,405].contains(status) { problem = needsHost }
                else { problem = ccText("Couldn’t read these settings.", "暂时无法读取这些设置。") }
            }
        }
        .onChange(of: key.session) { _, current in
            profile = nil
            revealed = nil
            hasSavedName = false
            nameNotice = nil
            legacyHost = false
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
            } else {
                draft = nil
                if current != nil, pendingClear?.owner != Owner(key) { pendingClear = nil }
                notice = pendingClear == nil ? nil : unconfirmedClear
            }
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

    private var unconfirmedClear: String {
        ccText("Clear not confirmed. Check the host’s current value. Nothing will be resubmitted.",
               "清除结果尚未确认，请核对主机当前值。不会自动重复提交。")
    }

    private func clearTitle(_ field: AboutMeField) -> String {
        field == .preferredName ? ccText("Clear saved name", "清除称呼")
            : ccText("Use the creating device’s time zone", "改用新建任务时的设备时区")
    }

    private func savedName(_ current: AboutMeValue) -> some View {
        let visible = current.value ?? revealed?.value
        let checkLegacy = legacyHost && visible == nil
        let show = checkLegacy
            ? (nameNotice == nil ? ccText("Check name setting", "检查称呼设置") : ccText("Check again", "重新检查"))
            : ccText("View saved name", "查看已存称呼")
        return Section {
            VStack(alignment: .leading, spacing: 9) {
                if let nameNotice {
                    Text(nameNotice).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .accessibilityIdentifier("about-name-notice")
                } else if checkLegacy {
                    Text(ccText("This older host can’t report whether a name is saved without reading the setting.",
                                "此主机版本需要读取称呼设置，才能确认是否有已存称呼。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                } else {
                    Text(ccText("This version of Aides won’t send the saved name to a model. Clearing it leaves earlier chats unchanged.",
                                "此版本不会再将已存称呼交给模型。清除后，已有对话保持不变。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                if let visible {
                    Text(verbatim: visible).textSelection(.enabled).accessibilityIdentifier("about-saved-name")
                }
                SettingsActions(alignment: .leading) {
                    if usedRevision == nil {
                        Button(visible == nil ? show : ccText("Hide", "隐藏")) {
                            if visible == nil { readName() } else { revealed = nil }
                        }.accessibilityIdentifier("about-view-name")
                    }
                    if visible != nil {
                        Button(clearTitle(.preferredName)) { clearing = .preferredName }
                            .desktopLink().accessibilityIdentifier("about-clear-name")
                    }
                }.disabled(draft != nil || readingName)
            }
        } header: {
            DesktopSectionHeader(checkLegacy ? ccText("Name setting", "称呼设置") : ccText("Saved name", "已存称呼"))
        }
    }

    private func readName() {
        let key = scope
        guard let id = key.workspace, key.session != nil, !readingName, !saving else { return }
        readingName = true
        Task {
            defer { readingName = false }
            do {
                let saved: AboutMeValue = try await workspace.authenticated().get(["about-me", id.uuidString, "preferred-name"])
                guard scope == key, profile?.workspace == id else { return }
                guard legacyHost || profile?.preferredName.revision == saved.revision else {
                    retry += 1
                    return
                }
                if legacyHost { profile?.preferredName = AboutMeValue(nil, revision: saved.revision) }
                revealed = saved
                nameNotice = saved.value == nil ? ccText("No saved name.", "没有已存称呼。") : nil
            } catch {
                guard scope == key else { return }
                nameNotice = ccText("Couldn’t read the name setting.", "暂时无法读取称呼设置。")
            }
        }
    }

    private func scheduleField(_ current: AboutMeValue) -> some View {
        let field = AboutMeField.scheduleTimeZone
        let title = ccText("Time zone for new schedules", "新建定时任务的默认时区")
        return Section {
            VStack(alignment: .leading, spacing: 9) {
                Text(ccText("Applies across this workspace. You can choose a different time zone for each new schedule. Existing rules stay unchanged.",
                            "此设置适用于整个工作区。新建任务时可单独更改时区，已有规则不受影响。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if let active = draft, active.field == field {
                    ScheduleZoneChoice(selected: active.value) { draft?.value = $0 }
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
                    Text(verbatim: current.value ?? ccText("Use the device’s time zone at creation", "使用创建时的设备时区"))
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
        if field == .preferredName {
            guard case .clear = action, let seen = revealed ?? (usedRevision != nil ? stored.preferredName : nil),
                  seen.value != nil, seen.revision == stored.preferredName.revision else { return }
        }
        let edit = AboutMeEdit(workspace: stored.workspace, field: field, revision: stored[field].revision, action: action)
        if case .clear = action {
            guard let owner = Owner(scope) else { return }
            pendingClear = PendingClear(owner: owner, field: field, revision: edit.revision)
        }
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
                if case .clear = action {
                    guard saved.revision > edit.revision, saved.value == nil else { throw ServerError.invalidResponse }
                    pendingClear = nil
                }
                if (profile?[field].revision ?? 0) <= saved.revision { profile?[field] = saved }
                draft = nil
                if field == .preferredName {
                    revealed = nil
                    hasSavedName = false
                    nameNotice = nil
                    notice = ccText("Saved name cleared.", "已清除称呼。")
                } else {
                    notice = saved.value == nil ? ccText("Default time zone cleared.", "已清除默认时区。") : ccText("Saved", "已保存")
                }
            } catch {
                guard scope.session == session, scope.workspace == stored.workspace else { return }
                if case .clear = action {
                    revealed = nil
                    notice = unconfirmedClear
                } else if case ServerError.response(400, _) = error {
                    notice = field == .scheduleTimeZone
                        ? ccText("Choose a valid time zone such as Asia/Tokyo or UTC.",
                                 "请选择有效的时区，如 Asia/Tokyo 或 UTC。")
                        : ccText("Check the saved name before clearing it.", "清除前请核对已存称呼。")
                } else {
                    notice = ccText("Save not confirmed. Check the latest value before retrying.", "尚未确认保存。请核对最新值后再试。")
                }
            }
        }
    }
}
