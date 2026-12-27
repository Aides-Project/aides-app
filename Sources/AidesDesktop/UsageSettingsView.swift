import AidesCore
import SwiftUI

/// Read the current session on each update. In particular, never render the
/// initial empty AppState or a previous host's snapshot during a transition.
enum UsagePageState: Equatable {
    case syncing, disconnected
    case loaded(WorkspaceUsage)

    @MainActor init(_ workspace: Workspace) {
        if workspace.isConnectionBusy {
            self = .syncing
        } else if !workspace.isConnected || workspace.connectionError != nil || workspace.hasPendingTransition ||
                    (!workspace.isPreview && workspace.deviceID == nil) {
            self = .disconnected
        } else {
            self = .loaded(WorkspaceUsage(workspace.state,
                         allowProviderLinks: !workspace.isPreview && workspace.previewHost == nil))
        }
    }
}

/// The journal only carries cumulative totals. Connection rows deliberately
/// contain no usage, account, endpoint, model name or credential information.
struct WorkspaceUsage: Equatable {
    struct Totals: Equatable {
        let requests, inputTokens, outputTokens: Int

        init?(_ metrics: UsageMetrics) {
            guard metrics.requests > 0 || metrics.inputTokens > 0 || metrics.outputTokens > 0 else { return nil }
            requests = metrics.requests
            inputTokens = metrics.inputTokens
            outputTokens = metrics.outputTokens
        }

        static func display(_ number: Int, locale: Locale = L10n.locale) -> String {
            // A provider may have omitted the count, accumulated as zero.
            number > 0 ? number.formatted(.number.locale(locale)) : L10n.text("Not recorded")
        }
    }

    enum Connection: Equatable {
        case cloud(CloudConnectionMethod, enabled: Bool)
        case local(ProviderKind, available: Bool)

        var name: String {
            switch self {
            case .cloud(let method, _): method.provider.displayLabel
            case .local(let kind, _): kind.label
            }
        }

        var method: String {
            switch self {
            case .cloud(let method, _): method.displayLabel
            case .local: L10n.text("Local execution")
            }
        }

        var billing: String {
            switch self {
            case .cloud(.chatGPTSubscription, _):
                L10n.text("Eligible requests can use your ChatGPT plan or credits balance.")
            case .cloud(.qwenTokenPlan, _), .cloud(.miniMaxMPlan, _):
                L10n.text("Your provider plan covers eligible requests.")
            case .cloud:
                L10n.text("Usage is billed by the provider to the account associated with this key.")
            case .local:
                L10n.text("Runs on the workspace host.")
            }
        }

        var status: String {
            switch self {
            case .cloud(_, let enabled): enabled ? L10n.text("Enabled") : L10n.text("Disabled")
            case .local(_, let available): available ? L10n.text("Available") : L10n.text("Unavailable")
            }
        }
    }

    let totals: Totals?
    let connections: [Connection]
    let hasLegacyCloudModels: Bool
    private let allowProviderLinks: Bool

    init(_ state: AppState, allowProviderLinks: Bool) {
        self.allowProviderLinks = allowProviderLinks
        totals = Totals(state.metrics)
        let cloud = (state.cloudConnections ?? []).map { Connection.cloud($0.method, enabled: $0.isEnabled) }
        let local = [ProviderKind.mlx, .ollama].compactMap { kind -> Connection? in
            let models = state.models.filter { $0.kind == kind }
            guard !models.isEmpty else { return nil }
            return .local(kind, available: models.contains(where: \.canRun))
        }
        connections = cloud + local
        hasLegacyCloudModels = state.cloudConnections == nil && state.models.contains { !$0.kind.isLocal }
    }

    func usageLink(for connection: Connection) -> URL? {
        guard allowProviderLinks, case .cloud(.chatGPTSubscription, _) = connection,
              connections.contains(connection) else { return nil }
        return ChatGPTLinks.usage
    }
}

struct UsageSettingsView: View {
    let workspace: Workspace
    @Environment(\.desktopPalette) private var palette
    let openServer: (() -> Void)?
    let manageModels: (() -> Void)?

    var body: some View {
        switch UsagePageState(workspace) {
        case .syncing:
            ProgressView(L10n.text("Syncing workspace usage…"))
        case .disconnected:
            ContentUnavailableView {
                Label(L10n.text("Not connected"), systemImage: "network.slash")
            } description: {
                Text(L10n.text("Connect to the workspace to see recorded usage and billing methods."))
            } actions: {
                if let openServer {
                    Button(L10n.text("Server"), action: openServer)
                        .buttonStyle(.desktopFlatProminent)
                        .accessibilityIdentifier("usage-open-server")
                }
            }
        case .loaded(let usage):
            Form {
                recordedUsage(usage.totals)
                connections(usage)
            }
            .formStyle(.desktopSettings)
        }
    }

    private func recordedUsage(_ totals: WorkspaceUsage.Totals?) -> some View {
        Section {
            if let totals {
                usageRow(L10n.text("Requests"), totals.requests)
                usageRow(L10n.text("Input tokens"), totals.inputTokens)
                usageRow(L10n.text("Output tokens"), totals.outputTokens)
            } else {
                Text(L10n.text("No usage recorded yet.")).foregroundStyle(palette.secondary.color)
            }
        } header: {
            DesktopSectionHeader(L10n.text("Recorded workspace usage"))
        } footer: {
            if totals != nil {
                Text(ccText(
                    "Cumulative totals include all connections, local models and automations. Some models omit token counts. Check your provider’s bill for charges.",
                    "工作区累计用量包含本地模型和自动化，不按连接拆分。部分模型未返回 Token 数，费用以服务商账单为准。"
                ))
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func usageRow(_ title: String, _ number: Int) -> some View {
        SettingsPairLayout {
            Text(title)
            Text(WorkspaceUsage.Totals.display(number))
                .desktopUIFont(.body, monospacedDigit: true)
                .textSelection(.enabled)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func connections(_ usage: WorkspaceUsage) -> some View {
        Section {
            if usage.connections.isEmpty && !usage.hasLegacyCloudModels {
                Text(L10n.text("No cloud connections or local models.")).foregroundStyle(palette.secondary.color)
            }
            ForEach(usage.connections.indices, id: \.self) { index in
                let connection = usage.connections[index]
                VStack(alignment: .leading, spacing: 5) {
                    SettingsPairLayout {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(connection.name)
                            Text(connection.method).desktopUIFont(.callout)
                        }
                        Text(connection.status).desktopUIFont(.callout)
                    }
                    .accessibilityElement(children: .combine)
                    Text(connection.billing).desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                    if let url = usage.usageLink(for: connection) {
                        Link(L10n.text("Manage ChatGPT plan usage"), destination: url).desktopLink()
                            .desktopUIFont(.callout)
                            .disabled(workspace.isWorking)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if usage.hasLegacyCloudModels {
                Text(L10n.text("Older model records have no cloud connection details."))
                    .foregroundStyle(palette.secondary.color)
            }
        } header: {
            SettingsPairLayout {
                DesktopSectionHeader(L10n.text("Current connections and billing methods"))
                if let manageModels {
                    Button(L10n.text("Manage models…"), action: manageModels)
                        .buttonStyle(.desktopFlat)
                        .desktopUIFont(.body, weight: .regular)
                        .accessibilityIdentifier("usage-manage-models")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
