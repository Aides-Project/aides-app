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

enum ChatModelPrompt: Equatable {
    case disconnected
    case setup(replacing: Bool)
    case choose
    case replace(legacy: Bool)
    case changed
    case ready

    init(state: AppState, selected: UUID?, connected: Bool, changed: Bool) {
        guard connected else { self = .disconnected; return }
        let choices = state.chatModels
        guard !choices.isEmpty else { self = .setup(replacing: selected != nil); return }
        guard let selected else { self = .choose; return }
        guard choices.contains(where: { $0.id == selected }) else {
            self = .replace(legacy: state.models.contains { $0.id == selected && $0.needsMLXReplacement })
            return
        }
        self = changed ? .changed : .ready
    }

    var showsPicker: Bool {
        switch self {
        case .setup, .disconnected: false
        default: true
        }
    }
}

enum ChatSendCheck {
    static func attachments(_ files: [ChatFileAttachment], model: ModelProfile?) -> String? {
        guard !files.isEmpty else { return nil }
        guard model?.supportsLocalFiles == true else { return L10n.text("Choose an available local model to send attachments.") }
        if let model, files.compactMap(\.reviewRecipient).contains(where: { $0 != .init(model) }) {
            return L10n.text("The receiving model changed. Remove and review the affected files again.")
        }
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
        func title(in language: AppLanguage) -> String {
            switch self {
            case .cloud(let provider): provider.modelSeries
            case .local: L10n.lookup("Local Models", language: language)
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
        func billing(in language: AppLanguage) -> String? {
            guard let method = route.method else { return nil }
            return method.chatBillingLabel(in: language)
        }
        var capabilities: [String] { capabilities(in: DesktopLocalization.shared.language) }
        func capabilities(in language: AppLanguage) -> [String] {
            var values = [String]()
            if vision { values.append(L10n.lookup("Image input", language: language)) }
            if let context, context > 0 {
                let capacity = route.method == .chatGPTSubscription
                    ? L10n.plural("chat.model.estimatedCapacity", count: context, language: language)
                    : L10n.plural("chat.model.capacity", count: context, language: language)
                values.append(capacity)
            }
            return values
        }
    }

    let rows: [Row]
    let series: [Series]
    init(_ state: AppState) {
        let choices = state.chatModels.compactMap { model -> Row? in
            guard let route = ChatModelRoute(model, in: state) else { return nil }
            return Row(route: route, name: model.localPickerName, vision: model.acceptsLocalImages, context: model.contextLength)
        }
        let groups = Dictionary(grouping: choices, by: \.series)
        let order = CloudProvider.allCases.map(Series.cloud).filter { groups[$0] != nil } + [.local]
        series = order
        rows = order.flatMap { groups[$0] ?? [] }
    }

    func initial(for id: UUID?) -> Series {
        rows.first { $0.id == id }?.series ?? series.first ?? .local
    }

    func matching(_ query: String, in series: Series,
                  language: AppLanguage = DesktopLocalization.shared.language) -> [Row] {
        let needle = query.trimmed
        if needle.isEmpty { return rows.filter { $0.series == series } }
        return rows.filter { row in
            [row.name, row.route.model, row.series.title(in: language), row.billing(in: language) ?? ""]
                .contains { $0.localizedStandardContains(needle) }
        }
    }

    func detail(for row: Row, searching: Bool,
                language: AppLanguage = DesktopLocalization.shared.language) -> String {
        var parts = [String]()
        if searching {
            parts.append(row.billing(in: language) ?? row.series.title(in: language))
        }
        let matches = rows.filter { $0.id != row.id && $0.name == row.name && $0.series == row.series }
        if !matches.isEmpty {
            if row.route.model != row.name { parts.append(row.route.model) }
            if matches.contains(where: { $0.route.model == row.route.model }) {
                parts.append(String(row.id.uuidString.prefix(8)))
            }
        }
        let capabilities = row.capabilities(in: language)
        if let first = capabilities.first {
            parts.append(capabilities.dropFirst().reduce(first) { list, value in
                L10n.text("\(list), \(value)", id: "chat.model.capabilities", language: language)
            })
        }
        return parts.joined(separator: "\n")
    }
}

struct ChatModelPicker: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let session: ChatSession
    @Environment(\.desktopTypography) private var typography
    private enum Target {
        case chat(Chat, ChatView.Composition?)
        case draft(Binding<ChatModelRoute?>)
    }
    private let target: Target
    private var embedded: Bool {
        if case .draft = target { return true }
        return false
    }
    let setup: (ChatModelSetup) -> Void
    @Environment(\.dismiss) private var dismiss
    // SwiftUI may lay out the drawer or rerender focus outside the presenting
    // task. Keep the window's observable localization, never a frozen language.
    private let localization = DesktopLocalization.shared
    private var language: AppLanguage { localization.language }
    private func text(_ key: String) -> String { L10n.lookup(key, language: language) }
    @ViewState private var drawer = false
    @ViewState private var compact = false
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
    private enum Focus { case series, openSeries, search, models, cloud, local, manage, cancel }

    init(workspace: Workspace, session: ChatSession, chat: Chat, composition: ChatView.Composition?,
         setup: @escaping (ChatModelSetup) -> Void) {
        self.init(workspace: workspace, session: session, target: .chat(chat, composition),
                  initial: chat.modelID, setup: setup)
    }

    /// In a setup page the checkmark is only a draft. It must pin the same
    /// connection and billing route as the row the user actually reviewed.
    init(workspace: Workspace, session: ChatSession, selection: Binding<ChatModelRoute?>,
         setup: @escaping (ChatModelSetup) -> Void) {
        self.init(workspace: workspace, session: session, target: .draft(selection),
                  initial: selection.wrappedValue?.modelID, setup: setup)
    }

    private init(workspace: Workspace, session: ChatSession, target: Target, initial: UUID?,
                 setup: @escaping (ChatModelSetup) -> Void) {
        self.workspace = workspace
        self.session = session
        self.target = target
        self.setup = setup
        let catalog = ChatModelCatalog(workspace.state)
        _catalog = ViewState(initialValue: catalog)
        let group = catalog.initial(for: initial)
        _series = ViewState(initialValue: group)
        _current = ViewState(initialValue: initial)
        _highlighted = ViewState(initialValue: catalog.rows.first { $0.id == initial }?.id ??
            catalog.rows.first { $0.series == group }?.id)
    }

    private var searchActive: Bool { !search.trimmed.isEmpty }
    private var results: [ChatModelCatalog.Row] { catalog.matching(search, in: series, language: language) }
    private var host: String { ModelHost.label(workspace, language: language) }
    private var activeID: UUID? {
        switch target {
        case .chat(let chat, let composition):
            if composition != nil { return chat.modelID }
            return workspace.state.chats.first { $0.id == chat.id }?.modelID
        case .draft(let selection):
            return selection.wrappedValue?.modelID
        }
    }

    private func toolbar(_ layout: ManagementLayout) -> some View {
        header(layout)
            .onChange(of: layout.compact, initial: true) { _, value in
                compact = value
                if value && focus == .series { focus = .openSeries }
                if !value && focus == .openSeries { focus = .series }
                if !value { drawer = false }
            }
    }

    /// Same controls as the modal picker, without sheet sizing, backdrop,
    /// rounded mask, dismissal or a window-wide Tab loop. Narrow pages switch
    /// the list in place, keeping the page title and step controls mounted.
    private var inlinePicker: some View {
        GeometryReader { geometry in
            let layout = ManagementLayout(size: geometry.size, font: typography.uiSize)
            HStack(spacing: 0) {
                if !layout.compact {
                    seriesList.frame(width: layout.sidebar)
                    Divider()
                }
                VStack(spacing: 0) {
                    toolbar(layout)
                    Divider()
                    if layout.compact && drawer {
                        seriesList
                    } else {
                        choices
                    }
                }
            }
        }
        .onExitCommand {
            guard !Self.composing else { return }
            if drawer { drawer = false } else { escape() }
        }
    }

    var body: some View {
        Group {
            if embedded {
                inlinePicker
            } else {
                ManagementShell(drawer: $drawer, onEscape: escape) { _ in
                    seriesList
                } toolbar: { layout in
                    toolbar(layout)
                    Divider()
                } content: { layout in
                    choices
                    Divider()
                    footer.padding(.horizontal, layout.inset).padding(.vertical, 10)
                }
                .managementSheetSize()
                .interactiveDismissDisabled(busy)
                .modalBackdropDismiss(disabled: busy || drawer)
            }
        }
        .desktopUIFont(.body)
        .disabled(busy)
        .onAppear { focus = .search }
        .onChange(of: drawer) { _, shown in
            if !shown && compact && (focus == nil || focus == .series) { focus = .openSeries }
        }
        .onChange(of: ChatSession(workspace)) { _, latest in if !embedded && latest != session { dismiss() } }
        .onChange(of: activeID) { _, live in
            guard !busy, current != live else { return }
            if embedded {
                // The parent owns authorization changes and its message
                // persists even when the picker is offscreen on the name step.
                current = live
                highlighted = preferredRow
                error = nil
            } else { refresh() }
        }
        .onChange(of: ChatModelCatalog(workspace.state)) { previous, updated in
            catalog = updated
            if embedded {
                // Local is always offered, even when only a cloud account was
                // just connected. Show the first available series, not a blank
                // local category. This does not select a model.
                if previous.rows.isEmpty || !catalog.series.contains(series) {
                    series = catalog.initial(for: current)
                }
                if !results.contains(where: { $0.id == highlighted }) { highlighted = preferredRow }
            } else if !busy { refresh() }
        }
        .onChange(of: language) {
            if searchActive && !results.contains(where: { $0.id == highlighted }) {
                highlighted = results.first?.id
            }
        }
        .onChange(of: search) { old, new in
            if embedded && drawer { drawer = false }
            if old.trimmed.isEmpty && !new.trimmed.isEmpty { savedPosition = firstVisible ?? highlighted }
            highlighted = searchActive ? results.first?.id : preferredRow
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-model-picker")
    }

    private func escape() {
        guard !busy, !Self.composing else { return }
        if !search.isEmpty { search = ""; focus = .search }
        else if !embedded { dismiss() }
    }

    private func openSetup(_ destination: ChatModelSetup) {
        guard !busy, (!drawer || embedded), !Self.composing, ChatSession(workspace) == session else { return }
        setup(destination)
    }

    private var manage: some View {
        Button(text("Manage models…")) { openSetup(.manage) }
            .desktopLink()
            .focusable().focused($focus, equals: .manage)
            .onKeyPress(.return) { openSetup(.manage); return .handled }
            .accessibilityIdentifier("chat-model-manage")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            manage
            Spacer(minLength: 0)
            if busy {
                ProgressView().controlSize(.small).accessibilityLabel(text("Chat model"))
            }
            Button(text("Cancel")) { dismiss() }
                .focusable().focused($focus, equals: .cancel)
                .onKeyPress(.return) { dismiss(); return .handled }
                .accessibilityIdentifier("chat-model-cancel")
        }
    }

    private var preferredRow: UUID? {
        results.first { $0.id == current }?.id ?? results.first?.id
    }

    private func moveFocus(backwards: Bool) {
        guard !busy else { return }
        if drawer { focus = .series; return }
        var stops: [Focus] = [.search, compact ? .openSeries : .series]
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
            Text(text("Model series"))
                .desktopUIFont(.sidebarGroup, weight: .regular).foregroundStyle(DesktopSecondary())
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 18).padding(.top, 20)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(catalog.series, id: \.self) { item in
                            if item == .local && catalog.series.count > 1 { Divider().padding(6) }
                            Button {
                                browse(item)
                                if drawer { showResults() }
                            } label: {
                                HStack(spacing: 8) {
                                    if case .cloud(let provider) = item { CloudSeriesLogo(provider: provider, size: 25) }
                                    else { Image(systemName: workspace.serverDeviceSymbol).frame(width: 25, height: 25) }
                                    Text(item.title(in: language))
                                        .desktopUIFont(.sidebar, weight: .regular).fontWeight(.regular)
                                        .lineLimit(2).multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                    Image(systemName: "checkmark").foregroundStyle(palette.focus)
                                        .opacity(series == item ? 1 : 0).accessibilityHidden(true)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .foregroundStyle(series == item ? palette.selection.foreground : palette.text.color)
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
                .onAppear { proxy.scrollTo(series); if drawer { focus = .series } }
                .onChange(of: series) { _, id in proxy.scrollTo(id) }
            }
            .focusable().focusEffectDisabled().focused($focus, equals: .series)
            .accessibilityLabel(text("Model series"))
            .accessibilityValue(series.title(in: language))
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                let values = catalog.series
                let index = values.firstIndex(of: series) ?? 0
                browse(values[max(0, min(values.count - 1, index + (key.key == .upArrow ? -1 : 1)))])
                return .handled
            }
            .onKeyPress(.rightArrow) { showResults(); return .handled }
            .onKeyPress(.return) { showResults(); return .handled }
            if embedded { manage.padding(.horizontal, 18).padding(.vertical, 8) }
        }
    }

    private func showResults() {
        drawer = false
        focus = results.isEmpty ? .search : .models
    }

    private func header(_ layout: ManagementLayout) -> some View {
        HStack(spacing: 8) {
            if layout.compact {
                Button { drawer.toggle() } label: {
                    Image(systemName: "sidebar.leading").desktopUIFont(.title3, weight: .light)
                }
                .buttonStyle(DesktopIconButtonStyle())
                .focusable().focused($focus, equals: .openSeries)
                .onKeyPress(.return) { drawer.toggle(); return .handled }
                .accessibilityIdentifier("chat-model-series")
                .accessibilityLabel(text("Model series"))
                .help(text("Model series"))
            } else {
                DesktopSectionHeader(text("Chat model"))
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(text("Search models"), text: $search)
                    .textFieldStyle(.plain).focused($focus, equals: .search)
                    .accessibilityIdentifier("chat-model-search")
                    .background { if !embedded { ModelPickerKeyboard(moveFocus: moveFocus) } }
                    .onSubmit { if !Self.composing { confirmHighlighted() } }
                    .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                        guard !Self.composing else { return .ignored }
                        move(key.key == .upArrow ? -1 : 1)
                        return .handled
                    }
                DesktopClearSearch(text: $search) { focus = .search }
            }
            .desktopInput(.search)
            .frame(maxWidth: layout.compact ? .infinity : layout.bodyWidth * 0.62)
            .background {
                Button("") { focus = .search }
                    .keyboardShortcut("f")
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, layout.inset).padding(.vertical, 12)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 5) {
            DesktopSectionHeader(searchActive ? text("Search results") : series.title(in: language))
            let billing = results.first?.billing(in: language)
            Text(searchActive ? text("All model series") : billing ?? host)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if !workspace.isLocalMode && searchActive && results.contains(where: { $0.series == .local }) {
                Text(host).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if let error { ModelSettingsError(message: error) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9).padding(.vertical, 10)
        .accessibilityIdentifier("chat-model-summary")
    }

    private var choices: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    summary.id("summary")
                    if results.isEmpty {
                        empty.padding(12)
                    } else {
                        ForEach(results) { row in modelRow(row).id(row.id) }
                    }
                }.scrollTargetLayout().padding(9)
            }
            .scrollPosition(id: $firstVisible, anchor: .top)
            .onAppear {
                if let highlighted, highlighted != results.first?.id { proxy.scrollTo(highlighted, anchor: .center) }
            }
            .onChange(of: error) { _, value in if value != nil { proxy.scrollTo("summary", anchor: .top) } }
            .onChange(of: series) { proxy.scrollTo("summary", anchor: .top) }
            .onChange(of: highlighted) { _, id in if let id { proxy.scrollTo(id) } }
            .onChange(of: searchActive) { _, active in
                if !active, let savedPosition { proxy.scrollTo(savedPosition, anchor: .top) }
            }
        }
        .focusable().focusEffectDisabled().focused($focus, equals: .models)
        .accessibilityLabel(text("Chat model"))
        .accessibilityValue(results.first { $0.id == highlighted }?.name ?? text("Not selected"))
        .onKeyPress(.leftArrow) {
            if compact { drawer = true } else { focus = .series }
            return .handled
        }
        .onKeyPress(.return) { confirmHighlighted(); return .handled }
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            move(key.key == .upArrow ? -1 : 1)
            return .handled
        }
    }

    @ViewBuilder private func rowFocus(_ visible: Bool) -> some View {
        if visible {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.focus, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func modelRow(_ row: ChatModelCatalog.Row) -> some View {
        let details = catalog.detail(for: row, searching: searchActive, language: language)
        let active = highlighted == row.id && (focus == .models || searchActive)
        return Button { confirm(row) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.name).desktopUIFont(.body, weight: .regular).fontWeight(.regular)
                    if !details.isEmpty {
                        Text(verbatim: details).desktopUIFont(.callout, weight: .regular).foregroundStyle(palette.secondary.color)
                    }
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "checkmark").foregroundStyle(palette.focus)
                    .fontWeight(.regular).opacity(current == row.id ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9).padding(.vertical, 10)
            .foregroundStyle(palette.text.color)
            .background(current == row.id ? palette.selection.background :
                        active || hovered == row.id ? palette.hover.background : .clear, in: .rect(cornerRadius: 8))
            .overlay { rowFocus(active && focus == .models) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain).focusable(false)
        .help([row.name, row.route.model == row.name ? nil : row.route.model, row.billing(in: language) ?? host]
            .compactMap { $0 }.joined(separator: "\n"))
        .accessibilityAddTraits(current == row.id ? .isSelected : [])
        .accessibilityIdentifier("chat-model-" + row.id.uuidString)
        .onHover { inside in if inside { hovered = row.id } else if hovered == row.id { hovered = nil } }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Label(searchActive ? text("No matching models") :
                    catalog.rows.isEmpty ? text("Choose how to get started") : text("No local models available"),
                  systemImage: searchActive ? "magnifyingglass" : workspace.serverDeviceSymbol)
                .foregroundStyle(DesktopSecondary())
            if !searchActive {
                if catalog.rows.isEmpty {
                    Button(text("Connect a cloud provider")) { openSetup(.cloud) }.buttonStyle(.desktopFlatProminent)
                        .accessibilityIdentifier("chat-model-connect")
                        .focusable().focused($focus, equals: .cloud)
                        .onKeyPress(.return) { openSetup(.cloud); return .handled }
                }
                Button(text("Download a local model")) { openSetup(.local) }.buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("chat-model-download")
                    .focusable().focused($focus, equals: .local)
                    .onKeyPress(.return) { openSetup(.local); return .handled }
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
        error = L10n.error(ChatModelProblem.changed.localizedDescription, language: language)
    }

    private func confirm(_ row: ChatModelCatalog.Row) {
        guard !busy, !drawer, !workspace.isWorking, ChatSession(workspace) == session else { return }
        guard row.route.available(in: workspace.state), current == activeID else { refresh(); return }
        if case .draft(let selection) = target {
            guard !Self.composing else { return }
            current = row.id
            highlighted = row.id
            error = nil
            selection.wrappedValue = row.route
            return
        }
        guard case .chat(let chat, let composition) = target else { return }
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
                self.error = L10n.error(error.localizedDescription, language: language)
            }
        }
    }
}

/// AppKit handles Tab before SwiftUI in some field editor configurations.
/// Leave all marked text, Escape and candidate selection to the input method.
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
            guard event.keyCode == 48,
                  (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                  let moveFocus = coordinator?.moveFocus else { return event }
            moveFocus(event.modifierFlags.contains(.shift))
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
