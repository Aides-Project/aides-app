import AidesCore
import AppKit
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
    var displayLabel: String {
        switch self {
        case .chatGPTSubscription: L10n.text("ChatGPT Subscription")
        case .geminiKey: L10n.text("Gemini API key")
        case .qwenTokenPlan: L10n.text("Qwen Token Plan")
        case .miniMaxMPlan: L10n.text("MiniMax M Plan")
        default: L10n.text("API Key")
        }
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

struct CloudProviderSettings: View {
    let workspace: Workspace
    @Binding var dialog: CloudProviderDialog?
    @ViewState private var removal: CloudConnection?

    private var connections: [CloudConnection] { workspace.state.cloudConnections ?? [] }
    private var legacyModels: [ModelProfile] {
        workspace.state.models.filter { $0.kind == .codex || $0.kind == .claudeCode }
    }

    var body: some View {
        Section {
            if let error = workspace.cloudError, dialog == nil {
                ModelSettingsError(message: error)
            }
            Text(workspace.cloudCredentialLocation)
                .desktopUIFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if connections.isEmpty {
                Text(L10n.text("Add a cloud provider to make its models available for chats."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
        .onChange(of: workspace.cloudSession) { removal = nil }
        .confirmationDialog(
            L10n.text("Remove cloud connection?"),
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible,
            presenting: removal
        ) { connection in
            Button(L10n.text("Remove connection"), role: .destructive) {
                Task { _ = await workspace.removeCloudConnection(connection) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { connection in
            Text(L10n.text("Remove \(connection.method.displayLabel) for \(connection.method.provider.displayLabel) on all workspace devices? Existing chats are kept."))
        }
    }

    private func providerGroup(_ provider: CloudProvider, connections: [CloudConnection]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                CloudSeriesLogo(provider: provider)
                CloudSeriesTitle(provider: provider, prominence: .body)
            }
            .accessibilityAddTraits(.isHeader)
            ForEach(connections) { connection in
                Divider()
                connectionRow(connection)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    private func connectionRow(_ connection: CloudConnection) -> some View {
        let method = connection.method
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                connectionDetail(connection)
                Spacer(minLength: 10)
                connectionActions(connection)
            }
            VStack(alignment: .leading, spacing: 8) {
                connectionDetail(connection)
                connectionActions(connection)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud-connection-\(method.rawValue)")
    }

    private func connectionDetail(_ connection: CloudConnection) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(connection.method.displayLabel).desktopUIFont(.callout, weight: .medium)
            if let account = connection.account, !account.isEmpty {
                Text(account).textSelection(.enabled)
            }
            let count = connection.modelCount
            Text(count == 1 ? L10n.text("1 available model") : L10n.text("\(count) available models"))
        }
        .desktopUIFont(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func connectionActions(_ connection: CloudConnection) -> some View {
        let method = connection.method
        return HStack(spacing: 10) {
            if connection.isEnabled {
                Label(L10n.text("Enabled"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.primary)
                    .desktopUIFont(.caption, weight: .medium)
                    .accessibilityIdentifier("cloud-enabled-\(method.rawValue)")
            } else {
                Button(L10n.text("Enable")) {
                    Task { _ = await workspace.enableCloudConnection(connection) }
                }
                .buttonStyle(.desktopFlat)
                .accessibilityIdentifier("cloud-enable-\(method.rawValue)")
            }
            Menu {
                if method == .chatGPTSubscription {
                    Button(L10n.text("Sign in again")) { openReplacement(for: connection) }
                    if !workspace.isPreview {
                        Button(L10n.text("Refresh models")) { Task { await workspace.refreshChatGPTModels(connection) } }
                        Link(L10n.text("Manage usage"), destination: ChatGPTLinks.usage).desktopLink()
                    }
                } else {
                    Button(L10n.text("Replace key")) { openReplacement(for: connection) }
                }
                Divider()
                Button(L10n.text("Remove connection"), role: .destructive) { removal = connection }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 17))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L10n.text("Manage \(method.displayLabel)"))
        }
        .fixedSize(horizontal: true, vertical: false)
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
                .foregroundStyle(.secondary)
            ForEach(legacyModels) { model in
                Text("\(model.name) · \(model.kindLabel)")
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
    @ViewState private var signInTask: Task<Void, Never>?
    private var signInStarted: Bool { signInTask != nil }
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

    private var title: String {
        guard dialog.replacing, let method else { return L10n.text("Connect provider") }
        return method == .chatGPTSubscription ? L10n.text("Sign in again") : L10n.text("Replace key")
    }

    private var connections: [CloudConnection] { workspace.state.cloudConnections ?? [] }

    var body: some View {
        ModelsModalCard(preferredHeight: { cardWidth in
            let needsRoom = cardWidth < 518 || typography.uiSize > 16
            if dialog.replacing { return needsRoom ? 535 : 390 }
            return provider == nil ? (needsRoom ? 450 : 365) : 515
        }, dismiss: close) {
            VStack(spacing: 0) {
                header
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if dialog.replacing, let provider {
                            HStack(spacing: 9) {
                                CloudSeriesLogo(provider: provider)
                                Text(provider.displayLabel).desktopUIFont(.headline, weight: .semibold)
                            }
                        } else {
                            providerPicker.disabled(signInStarted)
                        }
                        if let provider, !dialog.replacing || method == .chatGPTSubscription {
                            methodPicker(for: provider).disabled(signInStarted)
                        }
                        if let method {
                            connectionForm(for: method)
                        }
                        if let error = workspace.cloudError {
                            ModelSettingsError(message: error)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
                .scrollBounceBehavior(.basedOnSize)
                Divider()
                footer
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("cloud-provider-modal")
        }
        .onExitCommand(perform: close)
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
            signInTask?.cancel()
        }
        .onChange(of: workspace.cloudSession) {
            key = ""
            signInTask?.cancel()
            dismiss()
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).desktopUIFont(.title2, weight: .semibold)
                if !dialog.replacing {
                    Text(L10n.text("Choose a provider and how you want to connect."))
                        .desktopUIFont(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button(action: close) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 20))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Close"))
            .disabled(workspace.isWorking)
        }
        .padding(20)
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
                                             weight: provider == item ? .medium : .regular)
                            Spacer(minLength: 0)
                            Image(systemName: "checkmark").imageScale(.small)
                                .foregroundStyle(palette.focus)
                                .opacity(provider == item ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(provider == item ? palette.selection.background : .primary.opacity(0.04),
                                    in: .rect(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(provider == item ? palette.focus : .primary.opacity(0.08))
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

    private func methodPicker(for provider: CloudProvider) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L10n.text("Connection method")).desktopUIFont(.headline)
            if dialog.replacing, let method {
                Text(method.displayLabel).foregroundStyle(.secondary)
            } else {
                Menu {
                    ForEach(CloudConnectionMethod.allCases.filter { $0.provider == provider }, id: \.self) { option in
                        let added = isAdded(option)
                        Button(added ? L10n.text("\(option.displayLabel) · Added") : option.displayLabel) {
                            selectMethod(option)
                        }
                        .disabled(added)
                        .accessibilityIdentifier("cloud-method-\(option.rawValue)")
                    }
                } label: {
                    Text(method?.displayLabel ?? L10n.text("Choose a connection method"))
                }
                .accessibilityIdentifier("cloud-connection-method")
                .disabled(workspace.isWorking)
                if !CloudConnectionMethod.allCases.contains(where: { $0.provider == provider && !isAdded($0) }) {
                    Text(L10n.text("All connection methods for this provider are already added."))
                        .desktopUIFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func connectionForm(for method: CloudConnectionMethod) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if method != .chatGPTSubscription {
                Text(method.keyLabel).desktopUIFont(.headline)
                SecureField(method.keyLabel, text: $key)
                    .desktopInput()
                    .accessibilityIdentifier("cloud-api-key")
                    .disabled(workspace.isWorking)
            }
            Text(workspace.cloudCredentialLocation)
                .desktopUIFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(method.connectionNote)
                .desktopUIFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if method == .chatGPTSubscription {
                if signInStarted {
                    Text(L10n.text("Finish signing in in your browser. Aides will return to the provider list when sign-in succeeds."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(dialog.replacing ? L10n.text("Sign in using the browser on this Mac.") :
                            L10n.text("Sign in using the browser on this Mac. Enable the connection separately to use its models."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if workspace.isWorking || signInStarted { ProgressView().controlSize(.small) }
            Spacer(minLength: 0)
            Button(L10n.text("Cancel"), action: close)
                .keyboardShortcut(.cancelAction)
                .disabled(workspace.isWorking)
            if let method {
                Button(dialog.replacing && method != .chatGPTSubscription ? L10n.text("Replace key") : method.addLabel) {
                    submit(method)
                }
                .buttonStyle(.desktopFlatProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(workspace.isWorking || signInStarted || workspace.cloudSession == nil ||
                          (!dialog.replacing && isAdded(method)) || (method != .chatGPTSubscription && key.trimmed.isEmpty))
                .accessibilityIdentifier("cloud-submit-credential")
            }
        }
        .padding(16)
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
        guard !workspace.isWorking else { return }
        if key.isEmpty {
            signInTask?.cancel()
            dismiss()
        } else { departure = .close }
    }

    private func submit(_ method: CloudConnectionMethod) {
        guard !signInStarted, !workspace.isWorking, let session = workspace.cloudSession else { return }
        if method == .chatGPTSubscription {
            signInTask = Task {
                defer { signInTask = nil }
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
            Task {
                guard workspace.cloudSession == session else { return }
                if await workspace.saveCloudKey(method: method, form: form), workspace.cloudSession == session { dismiss() }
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
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            DesktopSectionHeader(title)
            Spacer(minLength: 8)
            Button(action: add) {
                Label(actionTitle, systemImage: "plus")
            }
            .buttonStyle(.desktopFlat)
            .accessibilityIdentifier(accessibilityID)
        }
    }
}

struct ModelsModalCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let preferredHeight: (CGFloat) -> CGFloat
    let dismiss: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geometry in
            let cardWidth = max(1, min(575, geometry.size.width - 36))
            let cardHeight = max(1, min(preferredHeight(cardWidth), geometry.size.height - 36))
            ZStack {
                DesktopSurface.modalBackdrop(in: colorScheme)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismiss)
                    .accessibilityHidden(true)
                content()
                    .frame(width: cardWidth, height: cardHeight)
                    .desktopModalCard(in: colorScheme)
            }
        }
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
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if let image = Self.images[provider] {
                Image(nsImage: image)
                    .renderingMode(provider == .openAI || provider == .xAI ? .template : .original)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.primary)
                    .frame(width: size * 0.76, height: size * 0.76)
            } else {
                Image(systemName: "cpu")
                    .font(.system(size: 15))
                    .foregroundStyle(.gray)
            }
        }
        .frame(width: size, height: size)
        .background(.primary.opacity(scheme == .dark ? 0.08 : 0.035), in: .rect(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }

    @MainActor private static let images: [CloudProvider: NSImage] = {
        let packaged = Bundle.main.url(forResource: "Aides_AidesDesktop", withExtension: "bundle")
            .flatMap(Bundle.init(url:))
        let resources = packaged ?? Bundle.module
        return Dictionary(uniqueKeysWithValues: CloudProvider.allCases.compactMap { provider in
            let fileName = "provider-\(provider.rawValue.lowercased())"
            guard let file = resources.url(forResource: fileName, withExtension: "png"),
                  let image = NSImage(contentsOf: file) else { return nil }
            return (provider, image)
        })
    }()
}

#if DEBUG
#Preview("Add cloud provider") {
    CloudProviderModal(workspace: CanvasExamples.makeWorkspace(), dialog: .add, dismiss: {})
        .aidesCanvasFrame()
}
#endif
