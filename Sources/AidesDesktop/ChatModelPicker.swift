import AidesCore
import AppKit
import SwiftUI

enum ChatModelSetup { case manage, cloud, local }

struct ChatDocumentRequest: Equatable {
    let document: UUID
    let version: Int
    let chatID: UUID
    var offer: ComponentJSON? = nil
    var offerSession: ChatSession? = nil
    var offerRevision: Int? = nil
    private let nonce = UUID()

    /// A rendered record preview belongs to the exact component read lease.
    /// Never re-label cached text with a fresh permission revision.
    func currentOffer(for target: ChatTurnTarget, options: ContextOptions) -> ComponentJSON? {
        guard target.session == offerSession, target.chatID == chatID, target.area != nil,
              options.revision == offerRevision else { return nil }
        return offer
    }
}

struct ChatSession: Hashable, Identifiable {
    let host: String
    let device: UUID?
    let reset: Int
    let lease: ObjectIdentifier?
    var id: Self { self }

    @MainActor init?(_ workspace: Workspace) {
        guard workspace.isConnected, !workspace.isConnectionBusy, workspace.connectionError == nil,
              !workspace.hasPendingTransition, workspace.isPreview || workspace.deviceID != nil else { return nil }
        host = workspace.address
        device = workspace.deviceID
        reset = workspace.workspaceResetRevision
        lease = (try? workspace.authenticated().requests).map(ObjectIdentifier.init)
    }
}

enum ChatModelProblem: LocalizedError {
    case changed

    var errorDescription: String? { "The model or its connection changed. Choose a model again." }
}

enum ChatSendCheck {
    static func attachments(_ files: [ChatFileAttachment], model: ModelProfile?) -> String? {
        guard !files.isEmpty else { return nil }
        guard model?.supportsLocalFiles == true else { return L10n.text("Choose an available local model to send attachments.") }
        if files.contains(where: { $0.image != nil }), model?.acceptsLocalImages != true {
            return L10n.text("Choose a local model with image input to send pictures.")
        }
        return nil
    }
}

/// Browsing changes only this transient projection. Neither selecting a series
/// nor typing in search invokes a settings, billing or chat mutation.
struct ChatModelCatalog: Equatable {
    enum Series: Hashable {
        case cloud(CloudProvider)
        case local
        var title: String {
            switch self {
            case .cloud(let provider): provider.modelSeries
            case .local: L10n.text("Local Models")
            }
        }
    }

    struct Row: Equatable, Identifiable {
        let route: ChatModelRoute
        let name: String
        let vision: Bool
        let context: Int?
        var id: UUID { route.modelID }
        var series: Series { route.method.map { .cloud($0.provider) } ?? .local }
        var billing: String? {
            guard let method = route.method else { return nil }
            return method.provider.displayLabel + " · " + method.displayLabel
        }
        var capabilities: [String] {
            var values = [String]()
            if vision { values.append(L10n.text("Image input")) }
            if let context, context > 0 {
                let count = context.formatted(.number.locale(L10n.locale))
                values.append(L10n.text("\(count) tokens"))
            }
            return values
        }
    }

    let rows: [Row]
    let series: [Series]
    init(_ state: AppState) {
        let choices = state.chatModels.compactMap { model -> Row? in
            guard let route = ChatModelRoute(model, in: state) else { return nil }
            return Row(route: route, name: model.name, vision: model.acceptsLocalImages, context: model.contextLength)
        }
        let groups = Dictionary(grouping: choices, by: \.series)
        let order = CloudProvider.allCases.map(Series.cloud).filter { groups[$0] != nil } + [.local]
        series = order
        rows = order.flatMap { groups[$0] ?? [] }
    }

    func initial(for id: UUID?) -> Series {
        rows.first { $0.id == id }?.series ?? series.first ?? .local
    }

    func matching(_ query: String, in series: Series) -> [Row] {
        let needle = query.trimmed
        if needle.isEmpty { return rows.filter { $0.series == series } }
        return rows.filter { row in
            [row.name, row.route.model, row.series.title, row.billing ?? ""]
                .contains { $0.localizedStandardContains(needle) }
        }
    }

    func detail(for row: Row, searching: Bool) -> String {
        var parts = [String]()
        if searching { parts.append([row.series.title, row.billing].compactMap { $0 }.joined(separator: " · ")) }
        if rows.contains(where: { $0.id != row.id && $0.name == row.name }) {
            parts.append(row.route.model)
            if let connection = row.route.connectionID {
                parts.append(String(connection.uuidString.prefix(8)))
            }
            if rows.contains(where: { $0.id != row.id && $0.route.model == row.route.model &&
                $0.route.connectionID == row.route.connectionID }) {
                parts.append(String(row.id.uuidString.prefix(8)))
            }
        }
        return (parts + row.capabilities).joined(separator: " · ")
    }
}

struct ChatModelPicker: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let session: ChatSession
    let chat: Chat
    let composition: ChatView.Composition?
    let setup: (ChatModelSetup) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typography
    @ViewState private var catalog: ChatModelCatalog
    @ViewState private var series: ChatModelCatalog.Series
    @ViewState private var highlighted: UUID?
    @ViewState private var savedPosition: UUID?
    @ViewState private var firstVisible: UUID?
    @ViewState private var hovered: UUID?
    @ViewState private var search = ""
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var current: UUID?
    @FocusState private var focus: Focus?
    private enum Focus { case series, search, models, cloud, local, manage, cancel }

    init(workspace: Workspace, session: ChatSession, chat: Chat, composition: ChatView.Composition?,
         setup: @escaping (ChatModelSetup) -> Void) {
        self.workspace = workspace
        self.session = session
        self.chat = chat
        self.composition = composition
        self.setup = setup
        let catalog = ChatModelCatalog(workspace.state)
        _catalog = ViewState(initialValue: catalog)
        let group = catalog.initial(for: chat.modelID)
        _series = ViewState(initialValue: group)
        _current = ViewState(initialValue: chat.modelID)
        _highlighted = ViewState(initialValue: catalog.rows.first { $0.id == chat.modelID }?.id ??
            catalog.rows.first { $0.series == group }?.id)
    }

    private var searchActive: Bool { !search.trimmed.isEmpty }
    private var results: [ChatModelCatalog.Row] { catalog.matching(search, in: series) }
    private var host: String { workspace.isLocalMode ? L10n.text("This Mac") : session.host }
    private var activeID: UUID? {
        if composition != nil { return chat.modelID }
        return workspace.state.chats.first { $0.id == chat.id }?.modelID
    }

    var body: some View {
        HStack(spacing: 0) {
            seriesList
                .frame(width: 179 + max(0, typography.uiSize - 13) * 5)
                .frame(maxHeight: .infinity)
                .background(.primary.opacity(0.045))
            Divider()
            VStack(spacing: 0) {
                header
                Divider()
                if results.isEmpty { empty } else { choices }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        .lineLimit(3).help(error)
                        .padding(.horizontal, 18).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                HStack {
                    Button(L10n.text("Manage models…")) { setup(.manage) }
                        .desktopLink()
                        .focusable().focused($focus, equals: .manage)
                        .onKeyPress(.return) { setup(.manage); return .handled }
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button(L10n.text("Cancel")) { dismiss() }
                        .focusable().focused($focus, equals: .cancel)
                        .onKeyPress(.return) { dismiss(); return .handled }
                }.padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .desktopUIFont(.body)
        .frame(width: 648 + max(0, typography.uiSize - 13) * 12, height: 424)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onAppear { focus = .search }
        .onExitCommand {
            guard !busy, !Self.composing else { return }
            if !search.isEmpty { search = "" } else { dismiss() }
        }
        .onChange(of: ChatSession(workspace)) { _, latest in if latest != session { dismiss() } }
        .onChange(of: activeID) { _, live in
            if !busy && current != live { refresh() }
        }
        .onChange(of: ChatModelCatalog(workspace.state)) { _, updated in
            catalog = updated
            if !busy { refresh() }
        }
        .onChange(of: search) { old, new in
            if old.trimmed.isEmpty && !new.trimmed.isEmpty { savedPosition = firstVisible ?? highlighted }
            highlighted = searchActive ? results.first?.id : preferredRow
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-model-picker")
    }

    private var preferredRow: UUID? {
        results.first { $0.id == current }?.id ?? results.first?.id
    }

    private func moveFocus(backwards: Bool) {
        guard !busy else { return }
        var stops: [Focus] = [.search, .series]
        if !results.isEmpty { stops.append(.models) }
        else if !searchActive {
            if catalog.rows.isEmpty { stops.append(.cloud) }
            stops.append(.local)
        }
        stops += [.manage, .cancel]
        let index = focus.flatMap { stops.firstIndex(of: $0) } ?? 0
        let next = stops[(index + (backwards ? -1 : 1) + stops.count) % stops.count]
        if next == .models, highlighted == nil, error == nil { highlighted = preferredRow }
        focus = next
    }

    private static var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    private var seriesList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Model series"))
                .desktopUIFont(.sidebarGroup, weight: .medium).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 18).padding(.top, 20)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(catalog.series, id: \.self) { item in
                            if item == .local && catalog.series.count > 1 { Divider().padding(6) }
                            Button { browse(item) } label: {
                                HStack(spacing: 8) {
                                    if case .cloud(let provider) = item { CloudSeriesLogo(provider: provider, size: 25) }
                                    else { Image(systemName: "desktopcomputer").frame(width: 25, height: 25) }
                                    Text(item.title)
                                        .desktopUIFont(.sidebar, weight: series == item ? .medium : .regular)
                                        .lineLimit(2).multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(series == item ? palette.selection.background : .clear, in: .rect(cornerRadius: 8))
                                .overlay { rowFocus(series == item && focus == .series) }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain).focusable(false)
                            .accessibilityAddTraits(series == item ? .isSelected : [])
                            .id(item)
                        }
                    }.padding(.horizontal, 9).padding(.vertical, 6)
                }
                .onAppear { proxy.scrollTo(series) }
                .onChange(of: series) { _, id in proxy.scrollTo(id) }
            }
            .focusable().focusEffectDisabled().focused($focus, equals: .series)
            .accessibilityLabel(L10n.text("Model series"))
            .accessibilityValue(series.title)
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                let values = catalog.series
                let index = values.firstIndex(of: series) ?? 0
                browse(values[max(0, min(values.count - 1, index + (key.key == .upArrow ? -1 : 1)))])
                return .handled
            }
            .onKeyPress(.rightArrow) { focus = .models; return .handled }
            .onKeyPress(.return) { focus = .models; return .handled }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(searchActive ? L10n.text("Search results") : series.title)
                    .desktopUIFont(.title2, weight: .semibold).lineLimit(1)
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L10n.text("Search models"), text: $search)
                        .textFieldStyle(.plain).focused($focus, equals: .search)
                        .accessibilityIdentifier("chat-model-search")
                        .background(ModelPickerKeyboard(moveFocus: moveFocus))
                        .onSubmit { if !Self.composing { confirmHighlighted() } }
                        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                            guard !Self.composing else { return .ignored }
                            move(key.key == .upArrow ? -1 : 1)
                            return .handled
                        }
                    if !search.isEmpty {
                        Button { search = ""; focus = .search } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(L10n.text("Clear"))
                    }
                }
                .desktopInput(.search)
                .frame(width: max(175, typography.uiSize * 11))
            }
            let billing = results.first?.billing
            Text(searchActive ? L10n.text("All model series") : billing ?? host)
                .desktopUIFont(.callout).foregroundStyle(.secondary).lineLimit(2)
            if !workspace.isLocalMode && (billing != nil || searchActive) {
                Text(host).desktopUIFont(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    private var choices: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(results) { row in modelRow(row).id(row.id) }
                }.scrollTargetLayout().padding(9)
            }
            .scrollPosition(id: $firstVisible, anchor: .top)
            .onAppear { if let highlighted { proxy.scrollTo(highlighted, anchor: .center) } }
            .onChange(of: highlighted) { _, id in if let id { proxy.scrollTo(id) } }
            .onChange(of: searchActive) { _, active in
                if !active, let savedPosition { proxy.scrollTo(savedPosition, anchor: .top) }
            }
        }
        .focusable().focusEffectDisabled().focused($focus, equals: .models)
        .accessibilityLabel(L10n.text("Chat model"))
        .accessibilityValue(results.first { $0.id == highlighted }?.name ?? L10n.text("Not selected"))
        .onKeyPress(.leftArrow) { focus = .series; return .handled }
        .onKeyPress(.return) { confirmHighlighted(); return .handled }
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            move(key.key == .upArrow ? -1 : 1)
            return .handled
        }
    }

    @ViewBuilder private func rowFocus(_ visible: Bool) -> some View {
        if visible {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.focus, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
    }

    private func modelRow(_ row: ChatModelCatalog.Row) -> some View {
        let details = catalog.detail(for: row, searching: searchActive)
        let active = highlighted == row.id && (focus == .models || searchActive)
        return Button { confirm(row) } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").foregroundStyle(palette.focus)
                    .fontWeight(.semibold).opacity(current == row.id ? 1 : 0)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.name).desktopUIFont(.body, weight: .medium)
                    if !details.isEmpty {
                        Text(verbatim: details).desktopUIFont(.callout).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 10)
            .background(active ? palette.selection.background : Color.primary.opacity(hovered == row.id ? 0.06 : 0),
                        in: .rect(cornerRadius: 8))
            .overlay { rowFocus(active && focus == .models) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain).focusable(false)
        .help([row.name, row.route.model, row.billing ?? host].joined(separator: " · "))
        .accessibilityAddTraits(current == row.id ? .isSelected : [])
        .accessibilityIdentifier("chat-model-" + row.id.uuidString)
        .onHover { inside in if inside { hovered = row.id } else if hovered == row.id { hovered = nil } }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Label(searchActive ? L10n.text("No matching models") : L10n.text("No local models available"),
                  systemImage: searchActive ? "magnifyingglass" : "desktopcomputer")
                .foregroundStyle(.secondary)
            if !searchActive {
                if catalog.rows.isEmpty {
                    Button(L10n.text("Connect a cloud provider")) { setup(.cloud) }.buttonStyle(.desktopFlatProminent)
                        .focusable().focused($focus, equals: .cloud)
                        .onKeyPress(.return) { setup(.cloud); return .handled }
                }
                Button(L10n.text("Download a local model")) { setup(.local) }.buttonStyle(.desktopFlat)
                    .focusable().focused($focus, equals: .local)
                    .onKeyPress(.return) { setup(.local); return .handled }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func browse(_ item: ChatModelCatalog.Series) {
        search = ""
        savedPosition = nil
        focus = .series
        series = item
        highlighted = preferredRow
    }

    private func move(_ direction: Int) {
        let values = results
        guard !values.isEmpty else { return }
        focus = .models
        let index = values.firstIndex { $0.id == highlighted } ?? 0
        highlighted = values[max(0, min(values.count - 1, index + direction))].id
    }

    private func confirmHighlighted() {
        if let row = results.first(where: { $0.id == highlighted }) { confirm(row) }
    }

    private func refresh() {
        current = activeID
        if !catalog.series.contains(series) { series = catalog.initial(for: current) }
        highlighted = nil
        error = L10n.error(ChatModelProblem.changed.localizedDescription)
    }

    private func confirm(_ row: ChatModelCatalog.Row) {
        guard !busy, !workspace.isWorking, ChatSession(workspace) == session else { return }
        guard row.route.available(in: workspace.state), current == activeID else { refresh(); return }
        if let composition {
            workspace.chatRoutesSeen[chat.id] = row.route
            composition.selectModel(row.id)
            dismiss()
            return
        }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                guard ChatSession(workspace) == session else { return }
                try await workspace.selectModel(row.id, in: chat.id, expecting: row.route, previous: current)
                if ChatSession(workspace) == session { dismiss() }
            } catch {
                guard ChatSession(workspace) == session else { return }
                current = activeID
                self.error = L10n.error(error.localizedDescription)
            }
        }
    }
}

/// AppKit handles Tab and sheet cancellation before SwiftUI's key commands
/// in some editor configurations. Keep both changes local to this sheet.
private struct ModelPickerKeyboard: NSViewRepresentable {
    let moveFocus: (Bool) -> Void
    final class Coordinator {
        var monitor: Any?
        var moveFocus: ((Bool) -> Void)?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak coordinator = context.coordinator] event in
            guard let window = view?.window, event.window === window,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return event }
            if event.keyCode == 48 {
                guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                      let moveFocus = coordinator?.moveFocus else { return event }
                moveFocus(event.modifierFlags.contains(.shift))
                return nil
            }
            guard event.keyCode == 53, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
                  editor.hasMarkedText() else { return event }
            let range = editor.markedRange()
            if range.location != NSNotFound {
                editor.insertText("", replacementRange: range)
                editor.inputContext?.discardMarkedText()
            }
            return nil
        }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.moveFocus = moveFocus
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
        coordinator.moveFocus = nil
    }
}
