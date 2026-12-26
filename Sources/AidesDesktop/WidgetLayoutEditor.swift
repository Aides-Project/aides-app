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
            return Row(id: widget.fieldID, version: version, installation: installation,
                       generation: package?["generation"]?.stringValue,
                       title: client.entryTitle(widget), source: client.pagePresentation(widget).label,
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
    let configure: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var failure: String?
    @ViewState private var submitting = false
    @FocusState private var selectedRow: String?
    @ViewState private var frames: [String: CGRect] = [:]
    @GestureState private var dropTarget: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var outdated: Bool {
        client.revision != draft.revision || client.widgetRevision != draft.widgetRevision
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(L10n.text("Edit Dashboard"), description:
                L10n.text("Removing a widget hides it here. Bindings, permissions and data stay unchanged."))
            if outdated || failure != nil {
                Label(failure ?? L10n.text("Dashboard changed. Reload to continue."), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DesktopWarning())
                Button(L10n.text("Reload")) {
                    Task {
                        await client.refresh(force: true)
                        if let fresh = WidgetLayoutDraft(client) { draft = fresh; failure = nil }
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach($draft.rows) { $row in
                            if let index = draft.rows.firstIndex(where: { $0.id == row.id }) {
                                controls($row, index: index)
                            }
                        }
                    }.padding(4).coordinateSpace(name: draft.id)
                }
                if !draft.valid { Text(L10n.text("Use up to 80 characters.")).foregroundStyle(DesktopWarning()) }
            }
            HStack {
                Button(L10n.text("Configure widgets…")) { dismiss(); configure(nil) }
                    .disabled(draft.changed || outdated)
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Save")) { save() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(!draft.changed || outdated || !draft.valid || failure != nil)
            }
        }
        .padding(24)
        .frame(width: 600, height: 450)
        .disabled(submitting)
        .interactiveDismissDisabled(submitting || draft.changed)
        .background {
            if !outdated, failure == nil, !submitting {
                Button(L10n.text("Move up")) { moveSelected(by: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .frame(width: 0,height: 0).clipped().accessibilityHidden(true)
                Button(L10n.text("Move down")) { moveSelected(by: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .frame(width: 0,height: 0).clipped().accessibilityHidden(true)
            }
        }
        .onAppear { selectedRow = draft.rows.first(where: { !$0.hidden })?.id }
    }

    private func moveSelected(by step: Int) {
        guard let selectedRow, let index = draft.rows.firstIndex(where: { $0.id == selectedRow }) else { return }
        draft.move(selectedRow, to: index + step)
        self.selectedRow = selectedRow
    }

    private func controls(_ row: Binding<WidgetLayoutDraft.Row>, index: Int) -> some View {
        let item = row.wrappedValue
        let coordinateSpace = draft.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(.rect)
                    .gesture(reorder(item.id))
                    .accessibilityLabel(L10n.text("Drag to reorder"))
                Text(item.title).desktopUIFont(.headline).lineLimit(1).help(item.title)
                Spacer()
                Button { draft.move(item.id, to: index - 1) } label: {
                    Label(L10n.text("Move up"), systemImage: "arrow.up")
                }.labelStyle(.iconOnly).disabled(index == 0)
                Button { draft.move(item.id, to: index + 1) } label: {
                    Label(L10n.text("Move down"), systemImage: "arrow.down")
                }.labelStyle(.iconOnly).disabled(index == draft.rows.count - 1)
                Button(L10n.text(item.hidden ? "Add" : "Remove")) { row.hidden.wrappedValue.toggle() }
            }
            Text(item.source).desktopUIFont(.caption).foregroundStyle(.secondary)
                .lineLimit(2).help(item.source)
            if !item.hidden {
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
                HStack {
                    Picker(L10n.text("Size"), selection: row.size) {
                        ForEach(["small", "medium", "large"], id: \.self) { key in
                            Text(L10n.lookup(key.capitalized)).tag(key)
                        }
                    }.pickerStyle(.segmented).desktopSelectionControl()
                    Spacer()
                    Button(L10n.text("Change data source…")) { dismiss(); configure(item.installation) }
                        .disabled(draft.changed)
                        .help(L10n.text("Review the binding and permissions in Area Settings."))
                }
            }
        }
        .padding(14)
        .background(.primary.opacity(0.045), in: .rect(cornerRadius: 12))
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
        draft.rows.first { row in frames[row.id]?.insetBy(dx: 0, dy: -6).contains(point) == true }?.id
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
                failure = L10n.error(error.localizedDescription)
                await client.refresh(force: true)
            }
        }
    }
}
