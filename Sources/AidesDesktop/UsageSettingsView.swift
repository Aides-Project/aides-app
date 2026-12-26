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
            case .cloud(let method, _): method.provider.displayLabel + " · " + method.displayLabel
            case .local(let kind, _): kind.label + " · " + L10n.text("Local execution")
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
    let canManageModels: Bool
    let manageModels: () -> Void

    var body: some View {
        switch UsagePageState(workspace) {
        case .syncing:
            ProgressView(L10n.text("Syncing workspace usage…"))
        case .disconnected:
            ContentUnavailableView(
                L10n.text("Not connected"), systemImage: "network.slash",
                description: Text(L10n.text("Connect to the workspace to see recorded usage and billing methods."))
            )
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
            Text(L10n.text("Aides records cumulative usage across the workspace, including local models and automations. Some models may not report token counts."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func usageRow(_ title: String, _ number: Int) -> some View {
        let count = Text(WorkspaceUsage.Totals.display(number))
            .desktopUIFont(.body, monospacedDigit: true)
            .textSelection(.enabled)
        return ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).fixedSize()
                Spacer(minLength: 8)
                count.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                count
            }.fixedSize(horizontal: false, vertical: true)
        }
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
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            Text(connection.name).fixedSize()
                            Spacer(minLength: 8)
                            Text(connection.status).desktopUIFont(.callout).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(connection.name)
                            Text(connection.status).desktopUIFont(.callout)
                        }
                    }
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
            if canManageModels {
                Button(L10n.text("Manage models…"), action: manageModels)
                    .accessibilityIdentifier("usage-manage-models")
            }
        } header: {
            DesktopSectionHeader(L10n.text("Current connections and billing methods"))
        } footer: {
            Text(L10n.text("Workspace totals are not split by connection. Check with each provider for your bill."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
