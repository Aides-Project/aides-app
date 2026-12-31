import AidesCore
import SwiftUI

struct LegacyActivationNotice: View {
    var body: some View {
        Text(L10n.text("Update the App Server to add and enable in one step. Manual setup is still available."))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
    }
}

/// Always present, even before the catalog or the host review arrives.
/// Only an explicit clear action should move focus to the search field.
struct ComponentFeatureSearch: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
            TextField(L10n.text("Find a feature"), text: $text)
                .focused($focused)
                .accessibilityIdentifier("activation-feature-search")
            DesktopClearSearch(text: $text) { focused = true }
        }
        .desktopInput(.search)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("area-features")
        .id("area-features")
        .preference(key: ComponentFeaturesReadyKey.self, value: true)
    }
}

/// Callers are protocol identifiers. Only these display labels are translated.
/// An unknown caller must not borrow the title of a known client or operation.
enum ComponentCallerCaption {
    static func label(_ id: String, language: AppLanguage = DesktopLocalization.shared.language) -> String {
        switch id {
        case "view": L10n.text("Page", language: language)
        case "widget": L10n.text("Widget", language: language)
        case "agent": L10n.text("Agent", id: "component.caller.agent", language: language)
        case "script": L10n.text("Script", id: "component.caller.script", language: language)
        case "automation": L10n.text("Automation", id: "component.caller.automation", language: language)
        default: id
        }
    }
}

struct ComponentActivationSection: View {
    let workspace: Workspace
    let client: ComponentClient
    let item: ComponentJSON
    let target: ComponentSetupTarget
    let open: ((WorkspacePage) -> Void)?
    let services: ComponentCapabilityServices
    let pending: [ComponentJSON]?
    var filter: String? = nil
    var advanced: ((ComponentJSON) -> ComponentEntrySettings?)? = nil

    @Environment(\.areaJoinCompletion) private var areaJoinCompletion
    @Environment(\.componentSetupFooter) private var pinned
    @Environment(\.isEnabled) private var enabled
    @ViewState private var intent = ComponentJSON.object([:])
    @ViewState private var review: ComponentActivationReview?
    @ViewState private var loading = true
    @ViewState private var writing = false
    @ViewState private var changed = false
    @ViewState private var failure: String?
    @ViewState private var incompatiblePreview = false
    @ViewState private var saved: Int?
    @ViewState private var search = ""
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
        let switchVersion: ComponentJSON?
    }
    private var key: Key {
        Key(epoch: client.epoch, connection: workspace.connectionRevision, intent: intent, retry: retry, writing: writing,
            available: valid && !client.busy, switchVersion: client.catalog?["featureSwitchVersion"])
    }
    private var journal: ComponentActivationJournal {
        ComponentActivationJournal(client: client, target: target, store: workspace.isPreview ? nil : .standard)
    }
    private var query: String { (filter ?? search).trimmingCharacters(in: .whitespacesAndNewlines) }
    private var joined: Bool { client.isMember(item) }
    private var dirty: Bool { intent.updating("bindings", nil) != .object([:]) || hasEdits }
    private var hasEdits: Bool {
        fields.contains { key, value in value != (intent["configurations"]?[key] ?? .object([:])) }
    }
    private var valid: Bool {
        target.valid(in: workspace) && client.canUseComponents(for: item) && client.supportsActivation &&
            client.installations.contains(item) && target.matches(item)
    }
    private var allowsSwitching: Bool {
        client.supportsFeatureSwitches && review?.supported(by: client) == true
    }
    private var rows: [ComponentJSON] { review?.plan.items("entries") ?? [] }
    private var action: String {
        if !joined { return ComponentFeatureChoices.joinAction(rows) }
        if dirty { return L10n.text("Save") }
        if rows.contains(where: { $0["binding"] != nil }) {
            return L10n.text("Repair \(item.componentName)")
        }
        return L10n.text("Finish setup")
    }
    private var needsSave: Bool {
        !joined || dirty || rows.contains { $0.text("status") == "ready" && !$0.flag("unchanged") }
    }

    private var capabilities: ComponentCapabilitySummary {
        ComponentCapabilitySummary(rows: rows, item: item, client: client, services: services, pending: pending)
    }

    private var unresolved: [ComponentJSON] {
        ComponentFeatureChoices.unresolved(rows, intent: intent)
    }

    var body: some View {
        let stamp = key
        if filter == nil {
            ComponentFeatureSearch(text: $search)
        }
        VStack(alignment: .leading, spacing: 12) {
            if !client.supportsFeatureSwitches || incompatiblePreview {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: L10n.text("Update Aides on the workspace host (\(workspace.componentHostName)) to change individual features safely."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    Link(L10n.text("Aides releases"), destination: AidesSite.repository.appending(path: "releases/latest"))
                        .desktopLink().accessibilityIdentifier("activation-update-host")
                    if !joined, let review, review.supported(by: client) {
                        Text(L10n.text("You can still review and add the full setup below."))
                            .desktopUIFont(.callout)
                    } else {
                        Button(L10n.text("Reload")) {
                            Task { await client.refresh(force: true); retry = UUID() }
                        }.disabled(loading || writing)
                    }
                }
            }
            if writing { ProgressView(L10n.text("Saving setup…")).controlSize(.small) }
            if let failure = writeFailure ?? failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { writeFailure = nil; retry = UUID() }.disabled(writing || loading)
            }
            if changed {
                Text(L10n.text("This Area changed on another device. Your choices are still here. Review them again."))
                    .foregroundStyle(DesktopWarning())
                Button(L10n.text("Review changes", id: "componentActivationSection.reviewChanges")) {
                    changed = false
                    draftRevision = client.revision
                    retry = UUID()
                }
            }
            if saved != nil && saved == client.revision {
                Label(L10n.text("Choices saved in this Area"), systemImage: "checkmark.circle")
            }
            if loading { ProgressView(L10n.text("Checking setup…")).controlSize(.small) }
            if dirty {
                SettingsPairLayout {
                    Text(L10n.text("Unsaved changes")).foregroundStyle(DesktopSecondary())
                    Button(L10n.text("Reset choices")) { reset() }.disabled(writing)
                }
            }
            if let review, valid, client.epoch == review.epoch, review.supported(by: client) {
                summary(review, projection: capabilities).disabled(loading || writing || changed || failure != nil)
            } else if valid, joined, !loading, !writing, !changed, writeFailure == nil,
                      !client.supportsFeatureSwitches || incompatiblePreview || failure != nil {
                ComponentFeatureGroups(item: item, rows: nil, query: query) { row, _ in
                    VStack(alignment: .leading, spacing: 8) {
                        ReadOnlyComponentFeatureRow(item: item, client: client, workspace: workspace, row: row, query: query)
                        expansion(row)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .preference(key: ActivationMembershipKey.self, value: joined)
        .preference(key: ActivationFooterKey.self, value: footer)
        .preference(key: SettingsDraftKey.self, value: dirty)
        .preference(key: SettingsBusyKey.self, value: writing || source != nil || account != nil)
        .task(id: stamp) { await load(stamp) }
        .onChange(of: workspace.connectionRevision) { reset(); source = nil; account = nil }
        .onChange(of: client.epoch) {
            if !writing {
                source = nil
                account = nil
                if !dirty, intent["bindings"] != nil { reset() }
            }
        }
        .sheet(item: $account) { choice in
            ComponentAccountEditor(workspace: workspace, client: client, revision: choice.revision, item: item, entry: choice.entry)
                .componentSettingsStyle()
                .buttonStyle(.desktopFlat)
        }
        .sheet(item: $source) { selection in
            ComponentBindingEditor(workspace: workspace, client: client, revision: selection.revision,
                item: item, entry: selection.entry, draft: selection.draft,
                activation: selection.editor(client: client, item: item, target: target, intent: proposed, pending: pending, confirm: save))
                .buttonStyle(.desktopFlat)
                .managementSheetSize()
        }
    }

    private func expansion(_ row: ComponentJSON) -> ComponentFeatureExpansion? {
        guard let settings = advanced?(row), let draft = settings.storedDraft,
              let title = settings.disclosureTitle else { return nil }
        return ComponentFeatureExpansion(settings: settings, draft: draft, title: title,
                                         name: ComponentActivationCopy.title(row, item: item), key: row.activationKey)
    }

    private func canConfirm(_ selection: ComponentActivationReview) -> Bool {
        enabled && valid && !loading && !writing && !changed && !client.busy &&
            source == nil && account == nil && failure == nil && writeFailure == nil && !hasEdits && unresolved.isEmpty &&
            review === selection && !selection.consumed && selection.fields["intent"] == proposed &&
            selection.epoch == client.epoch && selection.revision == client.revision && selection.supported(by: client)
    }

    private func confirm(_ selection: ComponentActivationReview) {
        Task {
            guard canConfirm(selection) else { return }
            try? await save(selection)
        }
    }

    private var footer: ActivationFooterAction? {
        guard pinned, let area = client.area, let review, review.supported(by: client), needsSave, valid, review.epoch == client.epoch,
              let id = review.fields["requestID"]?.stringValue else { return nil }
        return ActivationFooterAction(area: area, target: target, request: id, title: action, disabled: !canConfirm(review)) {
            confirm(review)
        }
    }

    private var proposed: ComponentJSON {
        var result = intent.updating("timeZone", .string(TimeZone.current.identifier))
        if joined && client.supportsFeatureSwitches { result = result.updating("repair", .bool(true)) }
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
        incompatiblePreview = false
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
                // Recovery refreshes the catalog and can supersede this task.
                // The owner validates its Area, installation and join request
                // before accepting a verified receipt from the previous epoch.
                if let receipt, target.valid(in: workspace) {
                    areaJoinCompletion?.verified(receipt, target)
                }
                guard !Task.isCancelled, key == stamp else { return }
                saved = receipt?["revision"]?.intValue
            }
            let next = try await ComponentActivationReview.preview(client, target: target, intent: proposed)
            guard !Task.isCancelled, key == stamp, valid else { return }
            guard !ComponentFeatureGrouping(item: item, rows: next.plan.items("entries"), query: "").hasUnsupportedRows else {
                throw ComponentActivationError.upgrade
            }
            review = next
        } catch ComponentActivationError.changed {
            guard !Task.isCancelled, key == stamp else { return }
            review = nil
            failure = L10n.text("Setup changed or could not be verified. Reload or update Aides on both devices.")
        } catch ComponentActivationError.upgrade {
            guard !Task.isCancelled, key == stamp else { return }
            review = nil
            source = nil
            account = nil
            incompatiblePreview = true
        } catch {
            guard !Task.isCancelled, key == stamp else { return }
            failure = ComponentActivationError.message(error)
        }
    }

    private func save(_ selection: ComponentActivationReview) async throws {
        guard valid, selection.supported(by: client), !writing, !loading, !changed else { throw ComponentActivationError.changed }
        writing = true
        failure = nil
        saved = nil
        defer { writing = false }
        do {
            let receipt = try await selection.commit(client, journal: journal)
            guard target.valid(in: workspace) else { throw ComponentActivationError.changed }
            areaJoinCompletion?.verified(receipt, target)
            saved = receipt["revision"]?.intValue
            reset()
            search = ""
        } catch {
            writeFailure = ComponentActivationError.message(error)
            review = nil
            throw error
        }
    }

    @ViewBuilder private func summary(_ review: ComponentActivationReview, projection: ComponentCapabilitySummary) -> some View {
        if !unresolved.isEmpty {
            Text(L10n.text("Check access before saving. Existing permissions are unchanged."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            Text(verbatim: unresolved.map { ComponentActivationCopy.name($0, item: item) }.joined(separator: L10n.text(", ", id: "list.separator")))
        }
        if needsSave { reviewChanges }
        ComponentFeatureGroups(item: item, rows: rows, query: query, summary: projection) { row, sharedReason in
            featureRow(row, query: query, projection: projection, sharedReason: sharedReason)
        }
        if joined, let open, !dirty, !writing, !loading, failure == nil, writeFailure == nil, query.isEmpty {
            let destinations = projection.active.filter { ["view", "widget"].contains($0.text("kind")) }
            if !destinations.isEmpty {
                ComponentNextStep(client: client, target: target, open: open, ready: destinations)
            }
        }
        if needsSave && !pinned {
            Button(action) { confirm(review) }
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("activation-confirm")
                .disabled(!canConfirm(review))
        }
    }

    @ViewBuilder private var reviewChanges: some View {
        let changes = ComponentActivationReceiptImpact.changing(rows)
        VStack(alignment: .leading, spacing: 6) {
            if areaJoinCompletion == nil, let area = workspace.state.areas.first(where: { $0.id == client.area }) {
                SettingsDetail(L10n.text("Area"), value: area.name)
            }
            if !workspace.isLocalMode {
                SettingsDetail(L10n.text("Workspace host"), value: workspace.componentHostName)
            }
            if let notice = ComponentActivationReceiptImpact.notice(preview: changes, item: item, client: client, pending: pending) {
                Text(verbatim: notice).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("activation-unconfirmed-impact")
            }
            ForEach(changes, id: \.activationKey) { row in
                changeImpact(row)
            }
            if changes.isEmpty {
                Text(L10n.text("This saves your choices without granting new access."))
            } else {
                Text(L10n.text("Only ready features are enabled. Actions still require approval. No automation or cloud sharing starts."))
            }
        }
        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
    }

    @ViewBuilder private func changeImpact(_ row: ComponentJSON) -> some View {
        let choice = ComponentFeatureChoices(row: row, item: item)
        let binding = client.bindings.first { $0["id"] == row["binding"] && $0["installation"] == item["id"] }
        let prior = Set(row.flag("restoring") ? [] : binding?.strings("operations") ?? [])
        let current = Set(row.strings("operations"))
        let added = current.subtracting(prior)
        let removed = prior.subtracting(current)
        if choice.isSource {
            if let binding {
                let source = client.bindingSource(binding, workspace: workspace)
                if !source.isEmpty { SettingsDetail(choice.name, value: source) }
            }
            if !added.isEmpty {
                if joined || binding != nil {
                    delta(added, model: choice, status: L10n.text("New access", id: "componentActivationSection.newAccess"))
                }
                let effects = Set(choice.options.filter { added.contains($0.fieldID) }.flatMap { $0.strings("effects") })
                if !effects.isEmpty {
                    SettingsDetail(L10n.text("Actions"), value: ComponentImpact.labels(effects.sorted()).joined(separator: L10n.text(", ", id: "list.separator")))
                }
                ForEach(choice.targets(for: added), id: \.self) { target in
                    SettingsDetail(L10n.text("Destination", id: "componentActivationSection.destination"), value: target)
                }
            }
            if !removed.isEmpty {
                delta(removed, model: choice, status: L10n.text("Turn off", id: "componentActivationCopy.turnOff"))
                Text(L10n.text("Dependent features may stop in this Area."))
            }
            if let notice = ComponentActivationRuleImpact.notice(row, item: item, client: client) {
                Text(verbatim: notice).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("activation-automation-impact-" + row.activationKey)
            }
            ForEach(row.items("resources"), id: \.activationResourceKey) { resource in
                resourcePicker(row, resource: resource)
            }
        } else if joined || row.flag("shouldDisable") {
            SettingsDetail(ComponentActivationCopy.title(row, item: item), value: ComponentActivationCopy.status(row))
        }
    }

    private func delta(_ ids: Set<String>, model: ComponentFeatureChoices, status: String) -> some View {
        // Keep the operation and the outcome in the same columns as other feature changes.
        let known = model.options.map(\.fieldID).filter(ids.contains)
        let ordered = known + ids.subtracting(known).sorted()
        return ForEach(ordered, id: \.self) { id in
            let name = model.options.first { $0.fieldID == id }.map(model.label) ?? id
            SettingsDetail(name, value: status)
        }
    }

    @ViewBuilder private func featureRow(_ row: ComponentJSON, query: String, projection: ComponentCapabilitySummary, sharedReason: Bool) -> some View {
        let model = ComponentFeatureChoices(row: row, item: item)
        let group = projection.group(for: row)
        let selectSource = row.text("reason") == "binding" || intent["bindings"]?[row.activationKey] != nil
        let disclosure = expansion(row)
        let inline = !model.isSource && row.text("reason") != "binding"
        VStack(alignment: .leading, spacing: 8) {
            // One shared reason under the source. Other features carry their own
            // status beside the switch, so the name always precedes the reason.
            if model.isSource || row.text("reason") == "binding" {
                VStack(alignment: .leading, spacing: 4) {
                    ComponentSettingText(model.inlineName(servicePending: group?.id == "approval"), .source)
                        .accessibilityAddTraits(.isHeader)
                    if let group { ComponentSettingText(group.title, .detail) }
                }
            }
            if inline {
                ComponentFeatureRow(choices: model, summary: projection, query: query,
                                    allowsSwitching: allowsSwitching, update: edit, disclosure: disclosure,
                                    sharedReason: sharedReason)
            }
            if let group {
                if group.id == "pendingApproval", let open, !dirty {
                    Button(L10n.text("Open Activity")) { open(.activity) }
                }
                if ["unknown", "serviceUnknown"].contains(group.id) {
                    Button(L10n.text("Reload")) { retry = UUID(); client.activityChanged() }
                }
            }
            if allowsSwitching && selectSource { bindingPicker(row) }
            if let group, allowsSwitching, joined, model.isSource, group.canConnect(row) || group.canChooseSource(row) {
                sourceActions(row, group: group)
            }
            if intent["enabled"]?[row.activationKey] == .bool(false) && model.isSource {
                Button(L10n.text("Undo turning off this source")) {
                    edit("enabled", key: row.activationKey, value: nil)
                }.accessibilityIdentifier("activation-restore-" + row.activationKey)
            } else if model.isSource {
                ComponentFeatureRow(choices: model, summary: projection, query: query,
                                    allowsSwitching: allowsSwitching, update: edit)
            }
            if row["binding"] != nil, model.switchedOff, !model.editable {
                Text(L10n.text("Check the source settings. Older hosts may need an App Server update to resume."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if model.isSource, !model.options.isEmpty {
                permissions(model, group: group, query: query)
            }
            if !row.strings("limited").isEmpty {
                let source = rows.first { $0.text("kind") == "connector" && $0["entry"] == row["connector"] }
                if let source {
                    delta(Set(row.strings("limited")), model: ComponentFeatureChoices(row: source, item: item),
                          status: L10n.text("Unavailable actions"))
                }
            }
            if allowsSwitching { configuration(row) }
            if inline { disclosure?.details } else { disclosure }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func permissions(_ model: ComponentFeatureChoices, group: ComponentCapabilityGroup?, query: String) -> some View {
        let row = model.row
        let options = model.visibleOptions(query)
        let sourceName = model.inlineName(servicePending: group?.id == "approval")
        let hasImpact = options.contains { option in
            !option.strings("effects").isEmpty || !option.strings("availability").isEmpty ||
                !model.targets(for: [option.fieldID]).isEmpty
        }
        let title = hasImpact ? L10n.text("Permissions and impact") :
                                L10n.text("Operation IDs")
        return DisclosureGroup {
            ForEach(options, id: \.fieldID) { option in
                let effects = ComponentImpact.labels(option.strings("effects"))
                let callers = option.strings("availability").map { ComponentCallerCaption.label($0) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: model.label(option)).desktopUIFont(.body, weight: .medium)
                    if !option.fieldName.hasPrefix(ComponentMessages.marker), model.label(option) != option.fieldName {
                        Text(verbatim: option.fieldName).desktopUIFont(.caption).textSelection(.enabled)
                    }
                    Text(verbatim: option.fieldID).desktopUIFont(.caption, design: .monospaced)
                        .foregroundStyle(DesktopSecondary()).textSelection(.enabled)
                    if !effects.isEmpty { SettingsDetail(L10n.text("Actions"), value: effects.joined(separator: L10n.text(", ", id: "list.separator"))) }
                    if !callers.isEmpty { SettingsDetail(L10n.text("Used by"), value: callers.joined(separator: L10n.text(", ", id: "list.separator"))) }
                    ForEach(model.targets(for: [option.fieldID]), id: \.self) { target in
                        SettingsDetail(L10n.text("Destination", id: "componentActivationSection.destination"), value: target)
                    }
                }
            }
            if allowsSwitching, group?.serviceBlocked != true, GroupSourceChoice.canSkip(row, entries: item.serviceEntries) {
                Button(row["binding"] == nil ? L10n.text("Skip this source") :
                            L10n.text("Turn off in this Area")) {
                    edit("enabled", key: row.activationKey, value: .bool(false))
                }.accessibilityIdentifier("activation-skip-" + row.activationKey).accessibilityHint(sourceName)
            }
        } label: {
            Text(verbatim: title).accessibilityLabel(Text(verbatim: title + ", " + sourceName))
        }
        .componentSecondaryDisclosure(identifier: "activation-permissions-" + row.activationKey)
    }

    @ViewBuilder private func sourceActions(_ row: ComponentJSON, group: ComponentCapabilityGroup) -> some View {
        let entry = row.text("entry")
        SettingsActions {
            if group.canConnect(row), services.canConnect(entry: entry), workspace.componentAccountChannel != nil,
               let definition = item["manifest"]?.items("connectors").first(where: { $0.fieldID == entry }),
               let revision = client.revision {
                Button(L10n.text("Connect account…")) { account = Account(entry: definition, revision: revision) }
                    .accessibilityIdentifier("activation-connect-" + entry)
            }
            if group.canChooseSource(row) {
                Button(L10n.text("Choose source…")) {
                    source = ComponentActivationSource(workspace: workspace, client: client, item: item, row: row)
                    if source == nil { failure = ComponentActivationError.access.localizedDescription }
                }.accessibilityIdentifier("activation-source-" + entry)
                    .disabled(hasEdits)
            }
        }
    }

    private func edit(_ name: String, key: String, value: ComponentJSON?) {
        guard allowsSwitching, !writing, !loading, !changed else { return }
        if name == "operations", value == .array([]), intent["datasets"]?[key] != nil {
            let sets = intent["datasets"]?.updating(key, nil)
            intent = intent.updating("datasets", sets == .object([:]) ? nil : sets)
        }
        let map = (intent[name] ?? .object([:])).updating(key, value)
        intent = intent.updating(name, map == .object([:]) ? nil : map)
        draftRevision = client.revision
        saved = nil
    }

    @ViewBuilder private func bindingPicker(_ row: ComponentJSON) -> some View {
        let choices = client.bindings.filter { $0["installation"] == item["id"] && $0.activationKey == row.activationKey }
        DesktopPicker(L10n.text("Source"), selection: Binding(get: { row.text("binding") }, set: { id in
            let selected = choices.first { $0.fieldID == id }
            guard allowsSwitching, selected?["id"] != row["binding"] else { return }
            let model = ComponentFeatureChoices(row: row, item: item)
            intent = model.selectingBinding(selected, in: intent)
            fields[row.activationKey] = nil
            draftRevision = client.revision
            saved = nil
        }), options: [DesktopOption("", L10n.text("None"))] + choices.map { choice in
            let source = client.bindingSource(choice, workspace: workspace)
            let name = source.isEmpty ? client.entryTitle(choice) : source
            let duplicate = choices.contains { other in
                other.fieldID != choice.fieldID && client.bindingSource(other, workspace: workspace) == source
            }
            let short = String(choice.fieldID.prefix(8))
            let identity = choices.contains { $0.fieldID != choice.fieldID && $0.fieldID.hasPrefix(short) } ? choice.fieldID : short
            return DesktopOption(choice.fieldID, duplicate ? name + " (" + identity + ")" : name)
        }, placeholder: L10n.text("Unavailable"))
    }

    @ViewBuilder private func configuration(_ row: ComponentJSON) -> some View {
        let key = row.activationKey
        if row["binding"] == nil, row.text("reason") == "configuration" || intent["configurations"]?[key] != nil,
           let schema = ComponentSettingsEntry.configuration(item, kind: row.text("kind"), entry: row.text("entry")) {
            let original = intent["configurations"]?[key] ?? ComponentJSON.object([:])
            let value = fields[key] ?? original
            let references = references(row)
            ComponentConfiguration(schema: schema, value: Binding(get: { fields[key] ?? original }, set: {
                fields[key] = $0
                draftRevision = client.revision
            }), references: references, copy: item.componentCopy,
               applyInitialDefaults: fields[key] == nil && intent["configurations"]?[key] == nil)
            Button(L10n.text("Review these settings")) {
                edit("configurations", key: key, value: value)
            }
            .accessibilityIdentifier("activation-review-configuration-" + key)
            .disabled(writing || loading || original == value ||
                      !ComponentConfiguration.validFields(schema: schema, value: value) ||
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
        let change = resource.flag("create") ? L10n.text("New empty collection") : L10n.text("Use")
        let access = resource.strings("permissions").contains("manage") ? L10n.text("Read and manage") : L10n.text("Read only")
        SettingsDetail(change, value: resource.fieldName)
        SettingsDetail(L10n.text("Access", id: "componentActivationSection.access"), value: access)
        if resource.flag("ordinaryRecordLookup") {
            Text(L10n.text("The host can search ordinary records. Use depends on the selected model and this turn’s permissions."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if let projection = resource["fields"]?.objectValue {
            DisclosureGroup(L10n.text("Read-only fields")) {
                ForEach(projection.keys.sorted(), id: \.self) { key in
                    SettingsDetail(key, value: resource["fields"]?.strings(key).joined(separator: ", ") ?? "")
                }
            }
        }
        if allowsSwitching, (resource.flag("create") || selected != nil) && !choices.isEmpty {
            DesktopPicker(L10n.text("Use existing data"), selection: Binding(get: { selected?.fieldID ?? "" }, set: { id in
                let pick = choices.first { $0.id == id }?.request
                let values = (intent["datasets"]?[entry] ?? .object([:])).updating(slot, pick)
                edit("datasets", key: entry, value: values == .object([:]) ? nil : values)
            }), options: [DesktopOption("", L10n.text("Create new"))] + choices.map { choice in
                DesktopOption(choice.id, choice.title(area: area, managers: client.installations, alternatives: choices))
            }, placeholder: L10n.text("Unavailable"))
        }
    }
}

private extension ComponentJSON {
    var activationResourceKey: String { text("key") }
}
