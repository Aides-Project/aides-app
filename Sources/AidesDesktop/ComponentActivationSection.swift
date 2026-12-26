import AidesCore
import SwiftUI

struct LegacyActivationNotice: View {
    var body: some View {
        Text(ccText("Update the App Server to add and enable in one step. Manual setup is still available.",
                    "更新 App Server 后即可一次加入并启用。仍可使用手动设置。"))
            .desktopUIFont(.callout).foregroundStyle(.secondary)
    }
}

struct ComponentActivationSection: View {
    let workspace: Workspace
    let client: ComponentClient
    let item: ComponentJSON
    let target: ComponentSetupTarget
    let open: ((WorkspacePage) -> Void)?

    @ViewState private var intent = ComponentJSON.object([:])
    @ViewState private var review: ComponentActivationReview?
    @ViewState private var loading = false
    @ViewState private var writing = false
    @ViewState private var changed = false
    @ViewState private var failure: String?
    @ViewState private var saved: Int?
    @ViewState private var expanded = false
    @ViewState private var retry = UUID()
    @ViewState private var source: ComponentActivationSource?
    @ViewState private var account: Account?
    @ViewState private var draftRevision: Int?

    private struct Account: Identifiable {
        let id = UUID()
        let entry: ComponentJSON
        let revision: Int
    }

    private struct Key: Equatable {
        let epoch: UUID
        let connection: Int
        let intent: ComponentJSON
        let retry: UUID
        let writing: Bool
    }
    private var key: Key {
        Key(epoch: client.epoch, connection: workspace.connectionRevision, intent: intent, retry: retry, writing: writing)
    }
    private var journal: ComponentActivationJournal {
        ComponentActivationJournal(client: client, target: target, store: workspace.isPreview ? nil : .standard)
    }
    private var joined: Bool { client.isMember(item) }
    private var dirty: Bool { intent != .object([:]) }
    private var valid: Bool {
        target.valid(in: workspace) && client.areaEnabled && client.supportsActivation &&
            client.installations.contains(item) && target.matches(item)
    }
    private var rows: [ComponentJSON] { review?.plan.items("entries") ?? [] }
    private var action: String {
        if !joined { return ccText("Add and enable", "加入并启用") }
        if dirty { return L10n.text("Save") }
        if rows.contains(where: { $0["binding"] != nil }) {
            return ccText("Repair " + item.componentName, "修复" + item.componentName)
        }
        return ccText("Finish setup", "完成设置")
    }
    private var needsSave: Bool {
        !joined || dirty || rows.contains { $0.text("status") == "ready" && !$0.flag("unchanged") }
    }

    var body: some View {
        let stamp = key
        Group {
            if joined, let open, valid, !dirty, !writing {
                ComponentNextStep(client: client, target: target, open: open)
            }
            Section {
                if writing { ProgressView(ccText("Saving setup…", "正在保存设置…")).controlSize(.small) }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
                    Button(L10n.text("Retry")) { retry = UUID() }.disabled(writing || loading)
                }
                if changed {
                    Text(ccText("This Area changed on another device. Your choices are still here. Review them again.",
                                "其他设备更改了此领域，已保留你的选择，请重新核对。"))
                        .foregroundStyle(DesktopWarning())
                    Button(ccText("Review changes", "复核变更")) {
                        changed = false
                        draftRevision = client.revision
                        retry = UUID()
                    }
                }
                if saved != nil && saved == client.revision {
                    Label(ccText("Saved in this Area", "已在此领域保存"), systemImage: "checkmark.circle")
                }
                if loading { ProgressView(ccText("Checking setup…", "正在检查设置…")).controlSize(.small) }
                if let review, valid, client.epoch == review.epoch {
                    summary(review).disabled(loading || writing || changed)
                }
                if dirty {
                    Button(ccText("Reset choices", "重置本次选择")) { reset() }.disabled(writing)
                }
            } header: {
                DesktopSectionHeader(ccText("Setup and access", "设置与权限"))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .preference(key: ActivationMembershipKey.self, value: joined)
        .preference(key: SettingsDraftKey.self, value: dirty)
        .preference(key: SettingsBusyKey.self, value: writing || source != nil || account != nil)
        .task(id: stamp) { await load(stamp) }
        .onChange(of: workspace.connectionRevision) { reset(); source = nil; account = nil }
        .onChange(of: client.epoch) {
            if !writing { source = nil; account = nil }
        }
        .sheet(item: $account) { choice in
            ComponentAccountEditor(workspace: workspace, client: client, revision: choice.revision, item: item, entry: choice.entry)
        }
        .sheet(item: $source) { selection in
            ComponentBindingEditor(workspace: workspace, client: client, revision: selection.revision,
                item: item, entry: selection.entry, draft: selection.draft,
                activation: selection.editor(client: client, item: item, target: target, intent: proposed, confirm: save))
        }
    }

    private var proposed: ComponentJSON {
        var result = intent.updating("timeZone", .string(TimeZone.current.identifier))
        if joined { result = result.updating("repair", .bool(true)) }
        return result
    }

    private func reset() {
        intent = .object([:])
        draftRevision = nil
        changed = false
        failure = nil
        review = nil
        retry = UUID()
    }

    private func load(_ stamp: Key) async {
        guard valid, !writing, !client.busy else { return }
        if dirty, let draftRevision, draftRevision != client.revision {
            changed = true
            review = nil
            loading = false
            return
        }
        loading = true
        failure = nil
        defer { if key == stamp { loading = false } }
        do {
            if journal.hasPending {
                let receipt = try await journal.recover(client, target: target)
                guard !Task.isCancelled, key == stamp else { return }
                saved = receipt?["revision"]?.intValue
            }
            let next = try await ComponentActivationReview.preview(client, target: target, intent: proposed)
            guard !Task.isCancelled, key == stamp, valid else { return }
            review = next
        } catch {
            guard !Task.isCancelled, key == stamp else { return }
            failure = ComponentActivationError.message(error)
        }
    }

    private func save(_ selection: ComponentActivationReview) async throws {
        guard valid, !writing, !loading, !changed else { throw ComponentActivationError.changed }
        writing = true
        failure = nil
        saved = nil
        defer { writing = false }
        do {
            let receipt = try await selection.commit(client, journal: journal)
            guard target.valid(in: workspace) else { throw ComponentActivationError.changed }
            saved = receipt["revision"]?.intValue
            reset()
            expanded = false
        } catch {
            failure = ComponentActivationError.message(error)
            review = nil
            throw error
        }
    }

    @ViewBuilder private func summary(_ review: ComponentActivationReview) -> some View {
        let effects = ComponentActivationCopy.effects(rows)
        if !effects.isEmpty {
            Text(verbatim: effects).desktopUIFont(.body, weight: .medium)
        }
        ForEach(rows, id: \.activationKey) { row in
            rowSummary(row)
        }
        DisclosureGroup(ccText("Adjust permissions", "调整权限"), isExpanded: $expanded) {
            ForEach(rows, id: \.activationKey) { row in permissions(row) }
        }.accessibilityIdentifier("activation-permissions")
        if needsSave {
            Text(ccText("This saves only the available features. Actions still require the original approvals. No automation or cloud sharing is started.",
                        "仅保存可用功能。执行操作仍需原有审批，不会启动自动化或开启云端共享。"))
                .desktopUIFont(.callout).foregroundStyle(.secondary)
            Button(action) { Task { try? await save(review) } }
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("activation-confirm")
                .disabled(failure != nil || review.consumed || client.busy || review.fields["intent"] != proposed)
        }
    }

    @ViewBuilder private func rowSummary(_ row: ComponentJSON) -> some View {
        let name = ComponentActivationCopy.title(row, item: item)
        let pending = row.text("status") != "ready" || !row.items("pendingOperations").isEmpty
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: name + " · " + ComponentActivationCopy.status(row))
            if !row.items("pendingOperations").isEmpty {
                Text(verbatim: ccText("Pending connection", "待连接") + " · " + ComponentActivationCopy.reason(row.text("reason")))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            if !row.strings("limited").isEmpty {
                Text(verbatim: ccText("Unavailable actions", "不可用操作") + " · " + row.strings("limited").joined(separator: ", "))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            ForEach(row.items("resources"), id: \.activationResourceKey) { resource in
                resourcePicker(row, resource: resource)
            }
            if row.text("reason") == "binding" || intent["bindings"]?[row.activationKey] != nil {
                bindingPicker(row)
            }
            if pending, joined, row.text("kind") == "connector",
               ["account","device","resource","file","directory","authorization"].contains(row.text("reason")) {
                sourceActions(row)
            }
        }
    }

    @ViewBuilder private func sourceActions(_ row: ComponentJSON) -> some View {
        let entry = row.text("entry")
        SettingsActions {
            if item["connectors"]?[entry]?.items("connections").isEmpty == false,
               let definition = item["manifest"]?.items("connectors").first(where: { $0.fieldID == entry }),
               let revision = client.revision {
                Button(L10n.text("Connect account…")) { account = Account(entry: definition, revision: revision) }
                    .disabled(workspace.componentAccountChannel == nil)
            }
            Button(ccText("Choose source…", "选择来源…")) {
                source = ComponentActivationSource(workspace: workspace, client: client, item: item, row: row)
                if source == nil { failure = ComponentActivationError.access.localizedDescription }
            }.accessibilityIdentifier("activation-source-" + entry)
        }
    }

    private func edit(_ name: String, key: String, value: ComponentJSON?) {
        let map = (intent[name] ?? .object([:])).updating(key, value)
        intent = intent.updating(name, map == .object([:]) ? nil : map)
        draftRevision = client.revision
        saved = nil
    }

    @ViewBuilder private func permissions(_ row: ComponentJSON) -> some View {
        let name = ComponentActivationCopy.title(row, item: item)
        let options = row.items("options")
        let selected = Set(row.strings("selected"))
        let ids = options.map(\.fieldID)
        let editable = !(row["binding"] != nil && ["disabled","expired","projectRestricted"].contains(row.text("reason")))
        if !options.isEmpty {
            Toggle(name + " · " + ccText("Select all", "全选"), isOn: Binding(get: { selected == Set(ids) }, set: { on in
                edit("operations", key: row.text("entry"), value: .array(on ? ids.map(ComponentJSON.string) : []))
            })).toggleStyle(.switch).disabled(!editable)
            ForEach(options, id: \.fieldID) { option in
                let label = item.componentCopy.resolve(option.fieldName)
                let effects = ComponentImpact.labels(option.strings("effects")).joined(separator: " · ")
                Toggle([label, effects].filter { !$0.isEmpty }.joined(separator: " · "), isOn: Binding(
                    get: { selected.contains(option.fieldID) }, set: { on in
                        var next = selected
                        if on { next.insert(option.fieldID) } else { next.remove(option.fieldID) }
                        edit("operations", key: row.text("entry"), value: .array(next.sorted().map(ComponentJSON.string)))
                    })).toggleStyle(.switch).disabled(!editable)
                    .accessibilityIdentifier("activation-" + row.activationKey + "-" + option.fieldID)
                if let reason = option["reason"]?.stringValue {
                    Text(ComponentActivationCopy.reason(reason)).desktopUIFont(.caption).foregroundStyle(.secondary)
                }
            }
        } else if row.text("kind") != "connector" {
            Toggle(name, isOn: Binding(get: { row.text("status") != "disabled" }, set: {
                edit("enabled", key: row.activationKey, value: .bool($0))
            })).toggleStyle(.switch).disabled(!editable)
        }
    }

    @ViewBuilder private func bindingPicker(_ row: ComponentJSON) -> some View {
        let choices = client.bindings.filter { $0["installation"] == item["id"] && $0.activationKey == row.activationKey }
        Picker(ccText("Source", "来源"), selection: Binding(get: { row.text("binding") }, set: { id in
            let value = choices.first { $0.fieldID == id }.map { choice in
                ComponentJSON.object((choice.objectValue ?? [:]).filter { ["id","version"].contains($0.key) })
            }
            edit("bindings", key: row.activationKey, value: value)
        })) {
            Text(L10n.text("None")).tag("")
            ForEach(choices, id: \.fieldID) { choice in
                Text(verbatim: client.entryTitle(choice) + " · " + client.bindingSource(choice, workspace: workspace) +
                     " · " + String(choice.fieldID.prefix(8))).tag(choice.fieldID)
            }
        }.desktopSelectionControl()
    }

    @ViewBuilder private func resourcePicker(_ row: ComponentJSON, resource: ComponentJSON) -> some View {
        let entry = row.text("entry")
        let slot = resource.text("key")
        let spec = item["connectors"]?[entry]?.items("datasets").first { $0.fieldID == slot }
        let choices = client.datasets.filter { value in
            !value.flag("quarantined") && value["manager"] == item["id"] &&
                (resource.text("type") == "documents" ? value.flag("documents") : spec != nil && value["definition"] == spec)
        }
        let selected = intent["datasets"]?[entry]?[slot]
        let change = resource.flag("create") ? ccText("New empty collection", "新建空集合") : ccText("Use", "使用")
        Text(verbatim: change + " · " + resource.fieldName).desktopUIFont(.callout).foregroundStyle(.secondary)
        if (resource.flag("create") || selected != nil) && !choices.isEmpty {
            Picker(ccText("Use existing data", "使用已有数据"), selection: Binding(get: { selected?.fieldID ?? "" }, set: { id in
                let pick = choices.first { $0.fieldID == id }.map { choice in
                    ComponentJSON.object((choice.objectValue ?? [:]).filter { ["id","revision"].contains($0.key) })
                }
                let values = (intent["datasets"]?[entry] ?? .object([:])).updating(slot, pick)
                edit("datasets", key: entry, value: values == .object([:]) ? nil : values)
            })) {
                Text(ccText("Create new", "新建")).tag("")
                ForEach(choices, id: \.fieldID) { choice in
                    Text(verbatim: choice.fieldName + " · " + item.componentName + " · " + String(choice.fieldID.prefix(8)))
                        .tag(choice.fieldID)
                }
            }.desktopSelectionControl()
        }
    }
}

private extension ComponentJSON {
    var activationResourceKey: String { text("key") }
}
