import AidesCore
import SwiftUI

/// A restricted DTO avoids sending a binding's grant fields back to the server.
struct WidgetLayoutDraft: Identifiable {
    struct Row: Identifiable, Equatable {
        let id: String
        let version: Int
        let installation: String
        let generation: String?
        let title: String
        let source: String
        var size: String
        var name: String
        var hidden: Bool

        var payload: ComponentJSON {
            .object(["id": .string(id), "version": .number(Double(version)), "size": .string(size),
                     "name": .string(name.trimmed), "hidden": .bool(hidden)])
        }
    }

    let id = UUID()
    let area: UUID
    let revision: Int
    let widgetRevision: Int
    var rows: [Row]
    private let original: [Row]
    private weak var session: ComponentClient?
    private let workspace: ComponentJSON?

    @MainActor init?(_ client: ComponentClient) {
        guard let area = client.area, client.project == nil,
              let revision = client.revision, let layout = client.widgetRevision else { return nil }
        self.area = area
        self.revision = revision
        self.widgetRevision = layout
        self.session = client
        self.workspace = client.catalog?["workspaceID"]
        rows = client.displayPages("widget").compactMap { widget in
            guard let version = widget["version"]?.intValue else { return nil }
            let settings = widget["widgetLayout"]
            let installation = widget.text("installation")
            let package = client.installations.first { $0.fieldID == installation }
            let summary = client.pagePresentation(widget).sourceSummary
            return Row(id: widget.fieldID, version: version, installation: installation,
                       generation: package?["generation"]?.stringValue,
                       title: client.entryTitle(widget),
                       source: summary.isEmpty ? (package?.componentName ?? "") : summary,
                       size: widget.widgetSize, name: settings?.text("name") ?? "",
                       hidden: settings?.flag("hidden") == true)
        }
        original = rows
    }

    var changed: Bool { rows != original }
    var valid: Bool {
        !rows.contains { $0.name.count > 80 || $0.name.utf8.count > 512 ||
            $0.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
    }

    @MainActor func belongs(to client: ComponentClient) -> Bool {
        session === client && area == client.area && client.project == nil &&
            workspace == client.catalog?["workspaceID"]
    }

    @MainActor func current(in client: ComponentClient) -> Bool {
        guard belongs(to: client), revision == client.revision, widgetRevision == client.widgetRevision else {
            return false
        }
        return original.allSatisfy { row in
            client.installations.first { $0.fieldID == row.installation }?["generation"]?.stringValue == row.generation
        }
    }

    /// A conflict never replays a save. Overlay only local edits onto the
    /// latest rows for explicit review, without restoring revoked grants.
    @MainActor func reviewingChanges(in client: ComponentClient) -> Self? {
        guard belongs(to: client), var latest = Self(client) else { return nil }
        var order = [Row]()
        var indices = [Int]()
        let reordered = rows.map(\.id) != original.map(\.id)
        for row in rows {
            guard let before = original.first(where: { $0.id == row.id }) else { return nil }
            if row == before && !reordered { continue }
            guard let index = latest.rows.firstIndex(where: { $0.id == row.id }) else { return nil }
            var next = latest.rows[index]
            guard row.installation == next.installation, row.generation == next.generation,
                  row.version == next.version else { return nil }
            if row.name != before.name { next.name = row.name }
            if row.hidden != before.hidden { next.hidden = row.hidden }
            if row.size != before.size { next.size = row.size }
            indices.append(index)
            order.append(next)
        }
        for (index, row) in zip(reordered ? indices.sorted() : indices, order) {
            latest.rows[index] = row
        }
        return latest
    }

    var placed: [Row] { rows.filter { !$0.hidden } }
    var available: [Row] { rows.filter(\.hidden) }

    mutating func place(_ id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id && $0.hidden }) else { return }
        var row = rows.remove(at: index)
        row.hidden = false
        rows.append(row)
    }

    mutating func movePlaced(_ id: String, by step: Int) {
        let visible = rows.indices.filter { !rows[$0].hidden }
        guard let index = visible.firstIndex(where: { rows[$0].id == id }),
              visible.indices.contains(index + step) else { return }
        move(id, to: visible[index + step])
    }

    mutating func move(_ id: String, to destination: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(destination) else { return }
        rows.insert(rows.remove(at: index), at: destination)
    }

    @MainActor func save(to client: ComponentClient) async throws {
        guard valid, changed, current(in: client)
        else { throw ServerError.response(status: 409, message: "Reload before saving.") }
        try await client.change("widgetLayout", [
            "area": .string(area.uuidString), "widgetRevision": .number(Double(widgetRevision)),
            "items": .array(rows.map(\.payload))], at: revision)
        // A successful POST does not mean that its readback survived an
        // interruption or another editor's subsequent save.
        guard belongs(to: client), let saved = client.widgetRevision,
              saved > widgetRevision, saved - 1 == widgetRevision
        else { throw ServerError.response(status: 409, message: "Reload before saving.") }
    }
}

extension ComponentJSON {
    var widgetSize: String {
        let size = self["widgetLayout"]?["size"]?.stringValue ?? text("size")
        return ["small", "medium", "large"].contains(size) ? size : "medium"
    }
}

struct WidgetLayoutEditor: View {
    @Environment(\.desktopPalette) private var palette
    let client: ComponentClient
    @ViewState var draft: WidgetLayoutDraft
    let configure: ((ContextInstallation?) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var failure: String?
    @ViewState private var submitting = false
    @FocusState private var selectedRow: String?
    @ViewState private var frames: [String: CGRect] = [:]
    @GestureState private var dropTarget: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Departure: Equatable {
        case close, reload, configure(String?)
    }

    @ViewState private var pending: Departure?
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    private var outdated: Bool { !draft.current(in: client) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(L10n.text("Edit Dashboard"))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if outdated {
                        conflict
                    } else {
                        if let failure {
                            Label(failure, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(DesktopWarning())
                        }
                        editor
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
                .coordinateSpace(name: draft.id)
            }
            if !outdated && !draft.valid {
                Text(L10n.text("Use up to 80 characters.")).foregroundStyle(DesktopWarning())
            }
            Divider()
            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { leave(.close) }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Save")) { save() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(!draft.changed || outdated || !draft.valid)
            }
        }
        .desktopUIFont(.body)
        .padding(16)
        .disabled(submitting)
        .background {
            if !outdated, !submitting {
                Button(L10n.text("Move up")) { moveSelected(by: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .frame(width: 0,height: 0).clipped().accessibilityHidden(true)
                Button(L10n.text("Move down")) { moveSelected(by: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .frame(width: 0,height: 0).clipped().accessibilityHidden(true)
            }
        }
        .preference(key: SettingsDraftKey.self, value: draft.changed)
        .preference(key: SettingsBusyKey.self, value: submitting)
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $pending) { leave($0, discarding: true) }
        .managementSheetSize(preferredSize)
    }

    private var preferredSize: CGSize {
        let size = ManagementLayout.preferred(NSApp?.keyWindow?.sheetParent ?? NSApp?.keyWindow)
        return CGSize(width: min(680, size.width), height: min(620, size.height))
    }

    private var conflict: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(client.message ?? L10n.text("Dashboard changed. Reload to continue."),
                  systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
            if draft.changed, draft.reviewingChanges(in: client) != nil {
                Text(L10n.text("Review your edits on the latest layout. Your edits take priority where both layouts changed."))
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Review my edits")) {
                    if let latest = draft.reviewingChanges(in: client) {
                        draft = latest
                        failure = nil
                    }
                }
            }
            Button(L10n.text("Reload")) {
                if client.catalog == nil {
                    // Reconnect before asking whether to discard any local edits.
                    submitting = true
                    Task {
                        defer { submitting = false }
                        await client.refresh(force: true)
                    }
                } else {
                    leave(.reload)
                }
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(ccText("Saving changes the dashboard for this Area on all devices. Hiding a widget keeps access and data.",
                        "保存后，所有设备上的此领域仪表板都会更新。隐藏小组件会保留授权和数据。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            DesktopSettingsGroups {
                if !draft.placed.isEmpty {
                    DesktopSettingsGroup(L10n.text("On the dashboard")) {
                        ForEach($draft.rows) { $row in
                            if !row.hidden { controls($row) }
                        }
                    }
                }
                if !draft.available.isEmpty {
                    DesktopSettingsGroup(L10n.text("Available widgets")) {
                        ForEach(draft.available) { item in
                            SettingsActions {
                                widgetLabel(item)
                                Button(L10n.text("Add to Dashboard")) { draft.place(item.id) }
                                    .accessibilityIdentifier("add-widget-" + item.id)
                                    .accessibilityHint(item.title)
                            }
                        }
                    }
                }
            }
            if configure != nil {
                Button(L10n.text("Configure widgets…")) { leave(.configure(nil)) }
            }
        }
    }

    private func leave(_ target: Departure, discarding: Bool = false) {
        guard !submitting else { return }
        if draft.changed && !discarding { pending = target; return }
        pending = nil
        switch target {
        case .close: dismiss()
        case .configure(let installation):
            guard !outdated, let configure else { return }
            var target: ContextInstallation?
            if let installation {
                guard let row = draft.rows.first(where: { $0.installation == installation }) else { return }
                target = .init(id: installation, generation: row.generation ?? "")
            }
            dismiss()
            configure(target)
        case .reload:
            submitting = true
            Task {
                defer { submitting = false }
                await client.refresh(force: true)
                guard draft.belongs(to: client), let latest = WidgetLayoutDraft(client) else { return }
                draft = latest
                failure = nil
            }
        }
    }

    private func moveSelected(by step: Int) {
        guard let selectedRow else { return }
        draft.movePlaced(selectedRow, by: step)
        self.selectedRow = selectedRow
    }

    private func widgetLabel(_ item: WidgetLayoutDraft.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: item.title).desktopUIFont(.body, weight: .semibold)
            if !item.source.isEmpty, item.source != item.title {
                Text(verbatim: item.source).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func controls(_ row: Binding<WidgetLayoutDraft.Row>) -> some View {
        let item = row.wrappedValue
        let coordinateSpace = draft.id
        return VStack(alignment: .leading, spacing: 10) {
            widgetLabel(item)
            HStack {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(DesktopSecondary())
                    .frame(width: 26, height: 26)
                    .contentShape(.rect)
                    .gesture(reorder(item.id))
                    .accessibilityLabel(L10n.text("Drag to reorder"))
                Button { draft.movePlaced(item.id, by: -1) } label: {
                    Label(L10n.text("Move up"), systemImage: "arrow.up")
                }.labelStyle(.iconOnly).disabled(draft.placed.first?.id == item.id)
                    .accessibilityIdentifier("move-widget-up-" + item.id)
                Button { draft.movePlaced(item.id, by: 1) } label: {
                    Label(L10n.text("Move down"), systemImage: "arrow.down")
                }.labelStyle(.iconOnly).disabled(draft.placed.last?.id == item.id)
                    .accessibilityIdentifier("move-widget-down-" + item.id)
                Spacer()
                Button(ccText("Hide", "隐藏")) { row.hidden.wrappedValue = true }
                    .accessibilityHint(item.title)
                    .accessibilityIdentifier("hide-widget-" + item.id)
            }
            DesktopEditableValue(L10n.text("Display name"), value: item.name, onRevert: {
                // The widget may have moved while its name was being edited.
                if let index = draft.rows.firstIndex(where: { $0.id == item.id }) {
                    draft.rows[index].name = item.name
                }
            }) {
                TextField(L10n.text("Display name"), text: row.name, prompt: Text(item.title))
                    .desktopInput()
                    .focused($selectedRow, equals: item.id)
                    .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                        guard key.modifiers.isSuperset(of: [.command, .option]),
                              (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                        else { return .ignored }
                        moveSelected(by: key.key == .upArrow ? -1 : 1)
                        return .handled
                    }
            }
            SettingsActions {
                DesktopPicker(L10n.text("Size"), selection: row.size,
                              options: ["small", "medium", "large"].map { DesktopOption($0, L10n.lookup($0.capitalized)) })
                if configure != nil {
                    Button(ccText("Manage features…", "管理功能…")) { leave(.configure(item.installation)) }
                        .help(L10n.text("Review the binding and permissions in Area Settings."))
                }
            }
        }
        .padding(.vertical, 4)
        .overlay {
            if dropTarget == item.id {
                RoundedRectangle(cornerRadius: 12).strokeBorder(palette.focus, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(coordinateSpace)) } action: {
            frames[item.id] = $0
        }
    }

    // Local drags never publish a binding identifier to a system pasteboard.
    private func reorder(_ id: String) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(draft.id))
            .updating($dropTarget) { event, target, _ in
                target = self.target(at: event.location)
            }
            .onEnded { event in
                guard let destination = target(at: event.location),
                      let index = draft.rows.firstIndex(where: { $0.id == destination }) else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { draft.move(id, to: index) }
            }
    }

    private func target(at point: CGPoint) -> String? {
        draft.placed.first { row in frames[row.id]?.insetBy(dx: 0, dy: -6).contains(point) == true }?.id
    }

    private func save() {
        guard !submitting else { return }
        submitting = true
        Task {
            defer { submitting = false }
            do {
                try await draft.save(to: client)
                dismiss()
            } catch {
                // ComponentClient.change already reconciles a lost reply on
                // the original lease. Never refresh a replacement session.
                failure = L10n.error(error.localizedDescription)
            }
        }
    }
}
