import AidesCore
import SwiftUI

struct LegacyActivationNotice: View {
    var body: some View {
        Text(ccText("Update the App Server to add and enable in one step. Manual setup is still available.",
                    "更新 App Server 后即可一次加入并启用。仍可使用手动设置。"))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
    }
}

struct ComponentActivationSection: View {
    let workspace: Workspace
    let client: ComponentClient
    let item: ComponentJSON
    let target: ComponentSetupTarget
    let open: ((WorkspacePage) -> Void)?

    @Environment(\.componentSetupFooter) private var pinned
    @Environment(\.isEnabled) private var enabled
    @ViewState private var intent = ComponentJSON.object([:])
    @ViewState private var review: ComponentActivationReview?
    @ViewState private var loading = true
    @ViewState private var writing = false
    @ViewState private var changed = false
    @ViewState private var failure: String?
    @ViewState private var saved: Int?
    @ViewState private var expanded = false
    @ViewState private var retry = UUID()
    @ViewState private var source: ComponentActivationSource?
    @ViewState private var account: Account?
    @ViewState private var draftRevision: Int?
    @ViewState private var fields = [String: ComponentJSON]()
    @ViewState private var writeFailure: String?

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
        let available: Bool
    }
    private var key: Key {
        Key(epoch: client.epoch, connection: workspace.connectionRevision, intent: intent, retry: retry, writing: writing,
            available: valid && !client.busy)
    }
    private var journal: ComponentActivationJournal {
        ComponentActivationJournal(client: client, target: target, store: workspace.isPreview ? nil : .standard)
    }
    private var joined: Bool { client.isMember(item) }
    private var dirty: Bool { intent != .object([:]) || hasEdits }
    private var hasEdits: Bool {
        fields.contains { key, value in value != (intent["configurations"]?[key] ?? .object([:])) }
    }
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
        if joined, let open, valid, !dirty, !writing, !loading, failure == nil, writeFailure == nil,
           let review, review.epoch == client.epoch {
            ComponentNextStep(client: client, target: target, open: open, ready: rows)
        }
        Section {
            if writing { ProgressView(ccText("Saving setup…", "正在保存设置…")).controlSize(.small) }
            if let failure = writeFailure ?? failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { writeFailure = nil; retry = UUID() }.disabled(writing || loading)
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
        .fixedSize(horizontal: false, vertical: true)
        .preference(key: ActivationMembershipKey.self, value: joined)
        .preference(key: ActivationFooterKey.self, value: footer)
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
                .managementSheetSize()
        }
        if valid, review?.epoch == client.epoch, !changed {
            ForEach(rows, id: \.activationKey) { row in
                configuration(row)
            }
        }
    }

    private func canConfirm(_ selection: ComponentActivationReview) -> Bool {
        enabled && valid && !loading && !writing && !changed && !client.busy &&
            source == nil && account == nil && failure == nil && writeFailure == nil && !hasEdits &&
            review === selection && !selection.consumed && selection.fields["intent"] == proposed &&
            selection.epoch == client.epoch && selection.revision == client.revision
    }

    private func confirm(_ selection: ComponentActivationReview) {
        Task {
            guard canConfirm(selection) else { return }
            try? await save(selection)
        }
    }

    private var footer: ActivationFooterAction? {
        guard pinned, let area = client.area, let review, needsSave, valid, review.epoch == client.epoch,
              let id = review.fields["requestID"]?.stringValue else { return nil }
        return ActivationFooterAction(area: area, target: target, request: id, title: action, disabled: !canConfirm(review)) {
            confirm(review)
        }
    }

    private var proposed: ComponentJSON {
        var result = intent.updating("timeZone", .string(TimeZone.current.identifier))
        if joined { result = result.updating("repair", .bool(true)) }
        return result
    }

    private func reset() {
        intent = .object([:])
        fields = [:]
        writeFailure = nil
        draftRevision = nil
        changed = false
        failure = nil
        review = nil
        retry = UUID()
    }

    private func load(_ stamp: Key) async {
        guard valid, !writing, !client.busy, writeFailure == nil else { return }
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
            writeFailure = ComponentActivationError.message(error)
            review = nil
            throw error
        }
    }

    @ViewBuilder private func summary(_ review: ComponentActivationReview) -> some View {
        let effects = ComponentActivationCopy.effects(rows)
        if item.serviceEntries.count > 1 {
            Text(ccText("Set up one source at a time. You can connect the others later. Turning off a source here affects only this Area.",
                        "可先设置一个来源，稍后再连接其他来源。在这里关闭来源只影响当前领域。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if !effects.isEmpty {
            Text(verbatim: ccText("Requested actions", "请求的操作") + " · " + effects)
                .desktopUIFont(.body, weight: .medium)
        }
        if rows.contains(where: { $0.text("history") == "legacy" && !$0.flag("unchanged") }) {
            Text(ccText("Recommended repairs are shown below. Review new permissions before saving.",
                        "下方列出推荐补齐项。请在保存前核对新增权限。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        ForEach(rows, id: \.activationKey) { row in
            rowSummary(row)
        }
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(rows, id: \.activationKey) { row in permissions(row) }
        } label: {
            Text(ccText("Adjust permissions", "调整权限"))
                .accessibilityIdentifier("activation-permissions")
        }
        if needsSave {
            Text(ccText("This saves only the available features. Actions still require the original approvals. No automation or cloud sharing is started.",
                        "仅保存可用功能。执行操作仍需原有审批，不会启动自动化或开启云端共享。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if !pinned {
                Button(action) { confirm(review) }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("activation-confirm")
                    .disabled(!canConfirm(review))
            }
        }
    }

    @ViewBuilder private func rowSummary(_ row: ComponentJSON) -> some View {
        let name = ComponentActivationCopy.title(row, item: item)
        let pending = row.text("status") != "ready" || !row.items("pendingOperations").isEmpty
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: name + " · " + ComponentActivationCopy.status(row))
            if let binding = client.bindings.first(where: { $0["id"] == row["binding"] }) {
                let detail = client.bindingSource(binding, workspace: workspace)
                if !detail.isEmpty { Text(verbatim: detail).desktopUIFont(.callout).foregroundStyle(DesktopSecondary()) }
                let prior = Set(binding.strings("operations"))
                let current = Set(row.strings("operations"))
                if row.text("kind") == "connector", row.text("status") == "ready" || row.flag("shouldDisable") {
                    let added = current.subtracting(prior)
                    let removed = prior.subtracting(current)
                    if !added.isEmpty { delta(added, row: row, prefix: ccText("New access", "新增权限")) }
                    if !removed.isEmpty { delta(removed, row: row, prefix: ccText("Turn off", "将关闭")) }
                }
            }
            if !row.items("pendingOperations").isEmpty {
                Text(verbatim: ccText("Pending connection", "待连接") + " · " + ComponentActivationCopy.reason(row.text("reason")))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            let unavailable = ComponentActivationCopy.unavailable(row, item: item)
            if !unavailable.isEmpty {
                Text(verbatim: unavailable).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if !row.strings("limited").isEmpty {
                Text(verbatim: ccText("Unavailable actions", "不可用操作") + " · " + row.strings("limited").joined(separator: ", "))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            ForEach(row.items("resources"), id: \.activationResourceKey) { resource in
                resourcePicker(row, resource: resource)
            }
            if row.text("reason") == "binding" || intent["bindings"]?[row.activationKey] != nil {
                bindingPicker(row)
            }
            if row.text("kind") == "connector", item.serviceEntries.count > 1,
               item.serviceEntries.contains(row.text("entry")) {
                sourceChoice(row, name: name)
            }
            if pending, joined, row.text("kind") == "connector",
               ["account","device","resource","file","directory","authorization"].contains(row.text("reason")) {
                sourceActions(row)
            }
        }
    }

    @ViewBuilder private func sourceChoice(_ row: ComponentJSON, name: String) -> some View {
        let key = row.activationKey
        if intent["enabled"]?[key] == .bool(false) {
            Button(ccText("Undo turning off this source", "撤销关闭此来源")) {
                edit("enabled", key: key, value: nil)
            }.accessibilityIdentifier("activation-restore-" + key).accessibilityHint(name)
        } else if GroupSourceChoice.canSkip(row, entries: item.serviceEntries) {
            Button(row["binding"] == nil ? ccText("Skip this source", "跳过此来源") :
                        ccText("Turn off in this Area", "在当前领域关闭")) {
                edit("enabled", key: key, value: .bool(false))
            }.accessibilityIdentifier("activation-skip-" + key).accessibilityHint(name)
        } else if row.text("status") == "disabled", !row.flag("shouldDisable") {
            if row["binding"] == nil {
                Button(ccText("Choose permissions…", "选择权限…")) { expanded = true }
                    .accessibilityHint(name)
            } else {
                Text(ccText("To turn this source back on, edit its binding under Connectors.",
                            "如需重新开启，请在下方「连接器」中编辑此来源的绑定。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
    }

    private func delta(_ ids: Set<String>, row: ComponentJSON, prefix: String) -> some View {
        let names = ids.sorted().map { id in
            row.items("options").first { $0.fieldID == id }.map { item.componentCopy.resolve($0.fieldName) } ?? id
        }
        return Text(verbatim: prefix + " · " + names.joined(separator: ", "))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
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
        if name == "operations", value == .array([]), intent["datasets"]?[key] != nil {
            let sets = intent["datasets"]?.updating(key, nil)
            intent = intent.updating("datasets", sets == .object([:]) ? nil : sets)
        }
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
        let editable = (row.text("kind") != "connector" || intent["enabled"]?[row.activationKey] != .bool(false)) &&
            (row.flag("shouldDisable") || row["binding"] == nil ||
             !["disabled","expired","projectRestricted"].contains(row.text("reason")))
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
                    Text(ComponentActivationCopy.reason(reason)).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                if !option.strings("availability").isEmpty {
                    let callers = option.strings("availability").map { L10n.lookup($0 == "view" ? "Page" : $0.capitalized) }
                    Text(verbatim: callers.joined(separator: " · ")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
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
        DesktopPicker(ccText("Source", "来源"), selection: Binding(get: { row.text("binding") }, set: { id in
            let value = choices.first { $0.fieldID == id }.map { choice in
                ComponentJSON.object((choice.objectValue ?? [:]).filter { ["id","version"].contains($0.key) })
            }
            edit("bindings", key: row.activationKey, value: value)
        }), options: [DesktopOption("", L10n.text("None"))] + choices.map { choice in
            let title = client.entryTitle(choice) + " · " + client.bindingSource(choice, workspace: workspace)
            return DesktopOption(choice.fieldID, title + " · " + String(choice.fieldID.prefix(8)))
        }, placeholder: L10n.text("Unavailable"))
    }

    @ViewBuilder private func configuration(_ row: ComponentJSON) -> some View {
        let key = row.activationKey
        if row["binding"] == nil, row.text("reason") == "configuration" || intent["configurations"]?[key] != nil,
           let schema = ComponentSettingsEntry.configuration(item, kind: row.text("kind"), entry: row.text("entry")) {
            let original = intent["configurations"]?[key] ?? ComponentJSON.object([:])
            let value = fields[key] ?? original
            let references = references(row)
            Text(verbatim: ComponentActivationCopy.title(row, item: item)).desktopUIFont(.body, weight: .semibold)
            ComponentConfiguration(schema: schema, value: Binding(get: { fields[key] ?? original }, set: {
                fields[key] = $0
                draftRevision = client.revision
            }), references: references, copy: item.componentCopy)
            Button(ccText("Review these settings", "预览这些设置")) {
                edit("configurations", key: key, value: value)
            }
            .disabled(writing || loading || original == value ||
                      !ComponentConfiguration.validReferences(schema: schema, value: value, references: references))
        }
    }

    private func references(_ row: ComponentJSON) -> [String:[ComponentJSON]] {
        let connector = row.text("kind") == "connector" ? row.text("entry") : row.text("connector")
        let accounts = client.availableAccounts.filter {
            $0["installation"] == item["id"] && $0.text("entry") == connector
        }.map { $0.updating("name", .string(client.accountLabel($0))) }
        let provider = rows.first { $0.text("kind") == "connector" && $0.text("entry") == connector }
        let resources = client.bindings.first { $0["id"] == provider?["binding"] && $0["installation"] == item["id"] }?
            .strings("resources").map { ComponentJSON.object(["id": .string($0)]) } ?? []
        return ["account": accounts, "connection": accounts, "credential": accounts,
                "resource": resources, "dataset": client.datasets.filter { !$0.flag("quarantined") }]
    }

    @ViewBuilder private func resourcePicker(_ row: ComponentJSON, resource: ComponentJSON) -> some View {
        let entry = row.text("entry")
        let slot = resource.text("key")
        let spec = item["connectors"]?[entry]?.items("datasets").first { $0.fieldID == slot }
        let choices = client.datasets.compactMap {
            ComponentActivationData($0, area: client.area, item: item, spec: spec, documents: resource.text("type") == "documents")
        }
        let area = workspace.state.areas.first { $0.id == client.area }?.name ?? ""
        let selected = intent["datasets"]?[entry]?[slot]
        let change = resource.flag("create") ? ccText("New empty collection", "新建空集合") : ccText("Use", "使用")
        let access = resource.strings("permissions").contains("manage") ? ccText("Read and manage", "读取和管理") : ccText("Read only", "只读")
        Text(verbatim: [change, resource.fieldName, access].joined(separator: " · ")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        if resource.flag("ordinaryRecordLookup") {
            Text(ccText("The host can search ordinary records. Use depends on the selected model and this turn’s permissions.",
                        "主机可检索普通记录，使用范围取决于所选模型和本轮许可。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if let projection = resource["fields"]?.objectValue {
            DisclosureGroup(L10n.text("Read-only fields")) {
                ForEach(projection.keys.sorted(), id: \.self) { key in
                    Text(verbatim: key + " · " + (resource["fields"]?.strings(key).joined(separator: ", ") ?? ""))
                        .desktopUIFont(.caption)
                }
            }
        }
        if (resource.flag("create") || selected != nil) && !choices.isEmpty {
            DesktopPicker(ccText("Use existing data", "使用已有数据"), selection: Binding(get: { selected?.fieldID ?? "" }, set: { id in
                let pick = choices.first { $0.id == id }?.request
                let values = (intent["datasets"]?[entry] ?? .object([:])).updating(slot, pick)
                edit("datasets", key: entry, value: values == .object([:]) ? nil : values)
            }), options: [DesktopOption("", ccText("Create new", "新建"))] + choices.map { choice in
                DesktopOption(choice.id, choice.title(area: area, managers: client.installations, alternatives: choices))
            }, placeholder: L10n.text("Unavailable"))
        }
    }
}

private extension ComponentJSON {
    var activationResourceKey: String { text("key") }
}
