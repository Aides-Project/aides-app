import AidesCore
import SwiftUI

extension CloudProvider {
    var displayLabel: String { name }

    var modelSeries: String {
        switch self {
        case .openAI: "ChatGPT"
        case .xAI: "Grok"
        case .anthropic: "Claude"
        case .google: "Gemini"
        case .deepSeek, .qwen, .miniMax: name
        }
    }
}

extension CloudConnectionMethod {
    var displayLabel: String { displayLabel(in: DesktopLocalization.shared.language) }

    func displayLabel(in language: AppLanguage) -> String {
        let key = switch self {
        case .chatGPTSubscription: "ChatGPT Subscription"
        case .geminiKey: "Gemini API key"
        case .qwenTokenPlan: "Qwen Token Plan"
        case .miniMaxMPlan: "MiniMax M Plan"
        default: "API Key"
        }
        return L10n.lookup(key, language: language)
    }

    fileprivate var addLabel: String {
        switch self {
        case .chatGPTSubscription: L10n.text("Sign in with ChatGPT")
        case .qwenTokenPlan: L10n.text("Add Token Plan Key")
        case .miniMaxMPlan: L10n.text("Add M Plan Key")
        default: L10n.text("Add API Key")
        }
    }

    fileprivate var keyLabel: String {
        switch self {
        case .qwenTokenPlan: L10n.text("Token Plan Key")
        case .miniMaxMPlan: L10n.text("M Plan Key")
        default: L10n.text("API Key")
        }
    }

    fileprivate var connectionNote: String {
        switch self {
        case .chatGPTSubscription:
            L10n.text("Eligible requests can use your ChatGPT plan or credits balance.")
        case .qwenTokenPlan:
            L10n.text("Use this plan for eligible chats.")
        case .miniMaxMPlan:
            L10n.text("Use the subscription key for your MiniMax M Plan.")
        default:
            L10n.text("Usage is billed by the provider to the account associated with this key.")
        }
    }
}

enum CloudProviderDialog: Identifiable, Equatable {
    case add
    case replace(CloudConnection)

    var id: String {
        switch self {
        case .add: "add"
        case .replace(let connection): connection.id.uuidString
        }
    }

    var replacement: CloudConnection? {
        if case .replace(let connection) = self { return connection }
        return nil
    }

    var replacing: Bool { replacement != nil }
}

/// Use the same eligibility test as chat. A cached catalog count does not
/// mean a disabled connection or one without credentials can run a model.
enum CloudModelAvailability: Equatable {
    case saved, unavailable, ready(Int)

    init(_ connection: CloudConnection, in state: AppState) {
        guard connection.isEnabled else { self = .saved; return }
        let count = state.chatModels.filter { $0.connectionID == connection.id }.count
        self = count > 0 ? .ready(count) : .unavailable
    }
}

struct CloudEnableReview: Equatable {
    let selected: CloudConnection
    let previous: CloudConnection?

    init(_ selected: CloudConnection, in connections: [CloudConnection]) {
        self.selected = selected
        previous = connections.first {
            $0.id != selected.id && $0.isEnabled && $0.method.provider == selected.method.provider
        }
    }

    func isCurrent(in connections: [CloudConnection]) -> Bool {
        guard !selected.isEnabled, connections.contains(selected) else { return false }
        return self == Self(selected, in: connections)
    }

    var message: String {
        let provider = selected.method.provider.displayLabel
        let method = selected.method.displayLabel
        var lines = [ccText("Enable \(method) for \(provider) on all workspace devices?",
                            "在工作区的所有设备上启用 \(provider) 的\(method)？")]
        if let previous {
            let before = previous.method.displayLabel
            lines.append(ccText("This turns off \(before). Chats using it will need another model.",
                                "这会停用\(before)。使用它的聊天需要重新选择模型。"))
        }
        lines.append(selected.method.connectionNote)
        return lines.joined(separator: "\n")
    }
}

enum CloudConnectionNotice {
    static func removal(_ connection: CloudConnection) -> String {
        let method = connection.method
        let summary = L10n.text("Remove \(method.displayLabel) for \(method.provider.displayLabel) on all workspace devices? Existing chats are kept.")
        let impact = L10n.text("Chats using this connection will need another model.")
        return [summary, impact].joined(separator: " ")
    }
}

struct CloudProviderSettings: View {
    let workspace: Workspace
    @Environment(\.desktopPalette) private var palette
    @Binding var dialog: CloudProviderDialog?
    @ViewState private var removal: CloudConnection?
    @ViewState private var activation: CloudEnableReview?
    @ViewState private var changing = false

    private var connections: [CloudConnection] { workspace.state.cloudConnections ?? [] }
    private var legacyModels: [ModelProfile] {
        workspace.state.models.filter { $0.kind == .codex || $0.kind == .claudeCode }
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                if let error = workspace.cloudError, dialog == nil {
                    ModelSettingsError(message: error)
                }
                Text(workspace.cloudCredentialLocation)
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                if connections.isEmpty && workspace.cloudSession != nil {
                    Text(L10n.text("Add a cloud provider to make its models available for chats."))
                        .foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(CloudProvider.allCases, id: \.self) { provider in
                let methods = CloudConnectionMethod.allCases.compactMap { method in
                    connections.first { $0.method == method && method.provider == provider }
                }
                if !methods.isEmpty {
                    providerGroup(provider, connections: methods)
                }
            }
            if !legacyModels.isEmpty {
                legacyConnections
            }
        } header: {
            ModelsSectionHeading(title: L10n.text("Cloud Models"), actionTitle: L10n.text("Connect provider"), accessibilityID: "cloud-add-models") {
                workspace.cloudError = nil
                dialog = .add
            }
            .disabled(workspace.cloudSession == nil)
        }
        .disabled(changing)
        .preference(key: SettingsBusyKey.self, value: changing)
        .onChange(of: workspace.cloudSession) { removal = nil; activation = nil }
        .confirmationDialog(
            ccText("Enable this connection?", "启用此连接？"),
            isPresented: Binding(get: { activation != nil }, set: { if !$0 { activation = nil } }),
            titleVisibility: .visible,
            presenting: activation
        ) { review in
            Button(L10n.text("Enable")) {
                perform {
                    guard review.isCurrent(in: connections) else {
                        workspace.cloudError = "The connection changed. Refresh the list and try again."
                        return
                    }
                    _ = await workspace.enableCloudConnection(review.selected)
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { review in
            Text(verbatim: review.message)
        }
        .confirmationDialog(
            L10n.text("Remove cloud connection?"),
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible,
            presenting: removal
        ) { connection in
            Button(L10n.text("Remove connection"), role: .destructive) {
                perform { _ = await workspace.removeCloudConnection(connection) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { connection in
            Text(CloudConnectionNotice.removal(connection))
        }
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        guard !changing, !workspace.isWorking, let session = workspace.cloudSession else { return }
        changing = true
        Task {
            defer { changing = false }
            guard workspace.cloudSession == session else { return }
            await action()
        }
    }

    private func providerGroup(_ provider: CloudProvider, connections: [CloudConnection]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                CloudSeriesLogo(provider: provider)
                CloudSeriesTitle(provider: provider, prominence: .body)
            }
            .accessibilityAddTraits(.isHeader)
            DesktopSettingsGroup {
                ForEach(connections) { connection in
                    connectionRow(connection)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    private func connectionRow(_ connection: CloudConnection) -> some View {
        let method = connection.method
        let availability = CloudModelAvailability(connection, in: workspace.state)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                connectionDetail(connection, availability)
                Spacer(minLength: 10)
                connectionActions(connection, availability)
            }
            VStack(alignment: .leading, spacing: 8) {
                connectionDetail(connection, availability)
                connectionActions(connection, availability)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud-connection-\(method.rawValue)")
    }

    private func connectionDetail(_ connection: CloudConnection, _ state: CloudModelAvailability) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(connection.method.displayLabel).desktopUIFont(.body).foregroundStyle(palette.text.color)
            if let account = connection.account, !account.isEmpty {
                Text(account).textSelection(.enabled)
            }
            switch state {
            case .saved:
                Text(ccText("Saved, not enabled", "已保存，尚未启用"))
            case .unavailable:
                Text(ccText("Enabled, but no chat models are available.", "已启用，暂无可用聊天模型。"))
                    .foregroundStyle(DesktopWarning())
            case .ready(let count):
                Label(count == 1 ? L10n.text("1 available model") : L10n.text("\(count) available models"),
                      systemImage: "checkmark.circle")
                    .accessibilityIdentifier("cloud-enabled-\(connection.method.rawValue)")
            }
        }
        .desktopUIFont(.caption)
        .foregroundStyle(palette.secondary.color)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func connectionActions(_ connection: CloudConnection, _ state: CloudModelAvailability) -> some View {
        let method = connection.method
        return SettingsActions(alignment: .trailing) {
            if state == .saved {
                Button(L10n.text("Enable")) {
                    activation = CloudEnableReview(connection, in: connections)
                }
                .accessibilityIdentifier("cloud-enable-\(method.rawValue)")
            } else if state == .unavailable {
                Button(method == .chatGPTSubscription ? L10n.text("Sign in again") : L10n.text("Replace key")) {
                    openReplacement(for: connection)
                }
            }
            DesktopActionMenu(ccText("Manage", "管理")) {
                if state != .unavailable {
                    Button(method == .chatGPTSubscription ? L10n.text("Sign in again") : L10n.text("Replace key")) {
                        openReplacement(for: connection)
                    }
                }
                if method == .chatGPTSubscription, !workspace.isPreview {
                    Button(L10n.text("Refresh models")) {
                        perform { await workspace.refreshChatGPTModels(connection) }
                    }
                    Link(L10n.text("Manage usage"), destination: ChatGPTLinks.usage)
                }
                if state != .unavailable || (method == .chatGPTSubscription && !workspace.isPreview) {
                    Divider()
                }
                Button(L10n.text("Remove connection"), role: .destructive) { removal = connection }
            }
            .accessibilityLabel(L10n.text("Manage \(method.displayLabel)"))
            .help(L10n.text("Manage \(method.displayLabel)"))
            .accessibilityIdentifier("cloud-manage-\(method.rawValue)")
        }
        .disabled(workspace.isWorking || workspace.cloudSession == nil)
    }

    private func openReplacement(for connection: CloudConnection) {
        workspace.cloudError = nil
        dialog = .replace(connection)
    }

    private var legacyConnections: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L10n.text("Legacy CLI connections")).desktopUIFont(.body, weight: .semibold)
            Text(L10n.text("Existing history is still available. To run new requests, add and enable a direct model connection for OpenAI or Anthropic."))
                .foregroundStyle(palette.secondary.color)
            ForEach(legacyModels) { model in
                SettingsDetail(model.localPickerName, value: model.kindLabel)
            }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
    }
}

struct CloudProviderModal: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let dialog: CloudProviderDialog
    let dismiss: () -> Void
    @ViewState private var provider: CloudProvider?
    @ViewState private var method: CloudConnectionMethod?
    @Environment(\.desktopTypography) private var typography
    @ViewState private var key = ""
    @ViewState private var submission: Task<Void, Never>?
    private var signInStarted: Bool { submission != nil && method == .chatGPTSubscription }
    private var busy: Bool { submission != nil || workspace.isWorking }
    @ViewState private var departure: Departure?
    private enum Departure { case close, provider(CloudProvider), method(CloudConnectionMethod) }

    init(workspace: Workspace, dialog: CloudProviderDialog, dismiss: @escaping () -> Void) {
        self.workspace = workspace
        self.dialog = dialog
        self.dismiss = dismiss
        if let method = dialog.replacement?.method {
            _provider = ViewState(initialValue: method.provider)
            _method = ViewState(initialValue: method)
        }
    }

    private var connections: [CloudConnection] { workspace.state.cloudConnections ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if dialog.replacing, let provider {
                        HStack(spacing: 9) {
                            CloudSeriesLogo(provider: provider)
                            DesktopSectionHeader(provider.displayLabel)
                        }
                    } else {
                        Text(L10n.text("Choose a provider and how you want to connect."))
                            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        providerPicker.disabled(busy)
                    }
                    if let provider, !dialog.replacing || method == .chatGPTSubscription {
                        methodPicker(for: provider).disabled(busy)
                    }
                    if let method {
                        connectionForm(for: method)
                    }
                    if let error = workspace.cloudError {
                        ModelSettingsError(message: error)
                        if let method, method != .chatGPTSubscription, key.isEmpty {
                            Text(ccText("The key field was cleared for privacy. Check the connection before entering a key again.",
                                        "为保护隐私，密钥输入框已清空。请先核对连接状态，再重新输入密钥。"))
                                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider().overlay(palette.edge.color)
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud-provider-modal")
        .preference(key: SettingsDraftKey.self, value: !key.isEmpty)
        .preference(key: SettingsBusyKey.self, value: submission != nil)
        .alert(L10n.text("Discard unsaved changes?"), isPresented: Binding(
            get: { departure != nil }, set: { if !$0 { departure = nil } }
        ), presenting: departure) { target in
            Button(L10n.text("Keep editing"), role: .cancel) { departure = nil }
            Button(L10n.text("Discard changes"), role: .destructive) {
                key = ""
                switch target {
                case .close: dismiss()
                case .provider(let next): selectProvider(next)
                case .method(let next): selectMethod(next)
                }
            }
        }
        .onDisappear {
            key = ""
            submission?.cancel()
        }
        .onChange(of: workspace.cloudSession) {
            key = ""
            submission?.cancel()
            dismiss()
        }
    }

    private var providerPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Provider")).desktopUIFont(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: max(152, typography.uiSize * 10)), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(CloudProvider.allCases, id: \.self) { item in
                    Button {
                        selectProvider(item)
                    } label: {
                        HStack(spacing: 8) {
                            CloudSeriesLogo(provider: item, size: 25)
                            CloudSeriesTitle(provider: item, prominence: .sidebar,
                                             weight: .regular)
                            Spacer(minLength: 0)
                            Image(systemName: "checkmark").imageScale(.small)
                                .foregroundStyle(palette.focus)
                                .opacity(provider == item ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(provider == item ? palette.selection.foreground : palette.text.color)
                        .background(provider == item ? palette.selection.background : palette.shade.color,
                                    in: .rect(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(provider == item ? palette.focus : palette.edge.color)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(provider == item ? .isSelected : [])
                    .accessibilityIdentifier("cloud-provider-\(item.displayLabel)")
                    .disabled(workspace.isWorking)
                }
            }
        }
    }

    @ViewBuilder
    private func methodPicker(for provider: CloudProvider) -> some View {
        if dialog.replacing, let method {
            SettingsDetail(L10n.text("Connection method"), value: method.displayLabel)
        } else {
            let options = CloudConnectionMethod.allCases.filter { $0.provider == provider }.map { option in
                let added = isAdded(option)
                return DesktopOption<CloudConnectionMethod?>(
                    option, option.displayLabel, detail: added ? ccText("Added", "已添加") : nil,
                    disabled: added, accessibilityIdentifier: "cloud-method-\(option.rawValue)")
            }
            VStack(alignment: .leading, spacing: 7) {
                DesktopPicker(L10n.text("Connection method"),
                              selection: Binding(get: { method }, set: selectMethod),
                              options: options, placeholder: L10n.text("Choose a connection method"))
                    .accessibilityIdentifier("cloud-connection-method")
                    .disabled(workspace.isWorking)
                if options.allSatisfy(\.disabled) {
                    Text(L10n.text("All connection methods for this provider are already added."))
                        .desktopUIFont(.caption)
                        .foregroundStyle(palette.secondary.color)
                }
            }
        }
    }

    private func connectionForm(for method: CloudConnectionMethod) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if method != .chatGPTSubscription {
                DesktopEditableField(method.keyLabel, text: $key, secure: true)
                    .id(method)
                    .accessibilityIdentifier("cloud-api-key")
                    .disabled(busy)
            }
            Text(workspace.cloudCredentialLocation)
                .desktopUIFont(.callout)
                .foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            Text(method.connectionNote)
                .desktopUIFont(.callout)
                .foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            if dialog.replacing {
                Text(ccText("This replaces the credentials for all workspace devices.",
                            "这会替换工作区所有设备使用的凭据。"))
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            } else if method != .chatGPTSubscription {
                Text(ccText("After saving, enable this connection to use its models.",
                            "保存后，启用此连接即可使用它的模型。"))
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if method == .chatGPTSubscription {
                if signInStarted {
                    Text(L10n.text("Finish signing in in your browser. Aides will return to the provider list when sign-in succeeds."))
                        .foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(dialog.replacing ? L10n.text("Sign in using the browser on this Mac.") :
                            L10n.text("Sign in using the browser on this Mac. Enable the connection separately to use its models."))
                        .foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if submission != nil {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(method?.displayLabel ?? L10n.text("Connect provider"))
            }
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel"), action: close)
                    .disabled(busy && !signInStarted)
                    .accessibilityIdentifier("cloud-cancel-credential")
                if let method {
                    Button(dialog.replacing && method != .chatGPTSubscription ? L10n.text("Replace key") : method.addLabel) {
                        submit(method)
                    }
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(!canSubmit(method))
                    .accessibilityIdentifier("cloud-submit-credential")
                }
            }
        }
        .padding(12)
    }

    private func canSubmit(_ method: CloudConnectionMethod) -> Bool {
        guard !busy, workspace.cloudSession != nil, self.method == method,
              dialog.replacing || !isAdded(method) else { return false }
        return method == .chatGPTSubscription || !key.trimmed.isEmpty
    }

    private func isAdded(_ method: CloudConnectionMethod) -> Bool {
        connections.contains { $0.method == method }
    }

    private func selectProvider(_ item: CloudProvider) {
        guard item != provider else { return }
        guard key.isEmpty else { departure = .provider(item); return }
        provider = item
        let choices = CloudConnectionMethod.allCases.filter { $0.provider == item }
        selectMethod(choices.count == 1 && !isAdded(choices[0]) ? choices[0] : nil)
    }

    private func selectMethod(_ item: CloudConnectionMethod?) {
        if let item, !key.isEmpty {
            if method != item { departure = .method(item) }
            return
        }
        method = item
        key = ""
        workspace.cloudError = nil
    }

    private func close() {
        guard !busy || signInStarted else { return }
        if key.isEmpty {
            submission?.cancel()
            dismiss()
        } else { departure = .close }
    }

    private func submit(_ method: CloudConnectionMethod) {
        guard canSubmit(method), let session = workspace.cloudSession else { return }
        if method == .chatGPTSubscription {
            submission = Task {
                defer { submission = nil }
                guard !Task.isCancelled, workspace.cloudSession == session else { return }
                let saved: Bool
                if workspace.isPreview {
                    saved = await workspace.completePreviewChatGPTSignIn(replacing: dialog.replacing)
                } else {
                    saved = await workspace.signInToChatGPT(replacing: dialog.replacement)
                }
                if saved, !Task.isCancelled, workspace.cloudSession == session { dismiss() }
            }
        } else {
            let form = CloudKeyForm(taking: &key, replacing: dialog.replacement)
            submission = Task {
                defer { submission = nil }
                guard !Task.isCancelled, workspace.cloudSession == session else { return }
                if await workspace.saveCloudKey(method: method, form: form),
                   !Task.isCancelled, workspace.cloudSession == session { dismiss() }
            }
        }
    }
}

struct ModelsSectionHeading: View {
    let title: String
    let actionTitle: String
    let accessibilityID: String
    let add: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                DesktopSectionHeader(title)
                Spacer(minLength: 8)
                action
            }
            VStack(alignment: .leading, spacing: 8) {
                DesktopSectionHeader(title)
                action
            }
        }
    }

    private var action: some View {
        Button(action: add) { Label(actionTitle, systemImage: "plus") }
            .buttonStyle(.desktopFlat)
            .accessibilityIdentifier(accessibilityID)
    }
}

private struct CloudSeriesTitle: View {
    let provider: CloudProvider
    let prominence: DesktopTypography.UIStyle
    var weight: Font.Weight = .semibold

    var body: some View {
        Text(provider.modelSeries)
            .desktopUIFont(prominence, weight: weight)
            .lineLimit(2).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .help(provider.modelSeries)
    }
}

struct CloudSeriesLogo: View {
    let provider: CloudProvider
    var size: CGFloat = 29
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        let source = CloudProviderLogos.shared
        let side = size * 0.76
        ArtworkView(
            references: source.reference(for: provider).map { [$0] } ?? [],
            source: source, size: CGSize(width: side, height: side),
            template: provider == .openAI || provider == .xAI, interpolation: nil
        ) {
            Image(systemName: "cpu")
                .desktopUIFont(.title3)
                .foregroundStyle(palette.secondary.color)
        }
        .foregroundStyle(palette.text.color)
        .frame(width: size, height: size)
        .background(palette.shade.color, in: .rect(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }
}

#if DEBUG
#Preview("Add cloud provider") {
    CloudProviderModal(workspace: CanvasExamples.makeWorkspace(), dialog: .add, dismiss: {})
        .aidesCanvasFrame()
}
#endif
