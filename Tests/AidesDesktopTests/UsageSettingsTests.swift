import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct UsageSettingsTests {
    private func local(_ kind: ProviderKind = .mlx, ready: Bool) -> ModelProfile {
        ModelProfile(name: "Private local model", kind: kind, endpoint: "private-endpoint",
                     model: "private-model-id", downloadAvailable: ready)
    }

    @Test func emptyUsageAndConnectionsAreIndependent() {
        var state = AppState()
        state.metrics.storageBytes = 100
        state.metrics.processMemoryBytes = 2048
        state.metrics.networkBytes = 123
        let empty = WorkspaceUsage(state, allowProviderLinks: true)
        #expect(empty.totals == nil)
        #expect(empty.connections.isEmpty)
        state.cloudConnections = [CloudConnection(method: .openAIKey)]
        let connected = WorkspaceUsage(state, allowProviderLinks: true)
        #expect(connected.totals == nil)
        #expect(connected.connections == [.cloud(.openAIKey, enabled: false)])
        state.cloudConnections = []
        state.metrics.requests = 7
        let recorded = WorkspaceUsage(state, allowProviderLinks: true)
        #expect(recorded.totals?.requests == 7)
        #expect(recorded.connections.isEmpty)
        #expect(recorded.usageLink(for: .cloud(.chatGPTSubscription, enabled: true)) == nil)
    }

    @Test func missingTokensAreNotReportedAsZeroCost() throws {
        var metrics = UsageMetrics()
        metrics.requests = 4
        let incomplete = try #require(WorkspaceUsage.Totals(metrics))
        #expect(WorkspaceUsage.Totals.display(incomplete.inputTokens) == L10n.text("Not recorded"))
        #expect(WorkspaceUsage.Totals.display(incomplete.outputTokens) == L10n.text("Not recorded"))
        metrics.outputTokens = 12_345
        let partial = try #require(WorkspaceUsage.Totals(metrics))
        #expect(WorkspaceUsage.Totals.display(partial.inputTokens) == L10n.text("Not recorded"))
        #expect(WorkspaceUsage.Totals.display(partial.outputTokens, locale: Locale(identifier: "en_US")) == "12,345")
        #expect(WorkspaceUsage.Totals.display(partial.outputTokens, locale: Locale(identifier: "zh_Hans_CN")) == "12,345")
        metrics.requests = 0
        #expect(WorkspaceUsage.Totals(metrics)?.outputTokens == 12_345)
    }

    @Test func connectionMethodsNeverInheritCountsOrAccountDetails() {
        var state = AppState()
        state.metrics.requests = 298
        state.chatGPTAccount = "private-account@example.test"
        state.chats = [Chat(title: "Private chat", role: .task)]
        state.cloudConnections = CloudConnectionMethod.allCases.map { method in
            CloudConnection(method: method, isEnabled: method == .openAIKey,
                            account: "private-account@example.test", credentialRevision: 88519)
        }
        state.models = [local(ready: true), local(ready: false)]
        let usage = WorkspaceUsage(state, allowProviderLinks: true)
        #expect(usage.totals?.requests == 298)
        #expect(usage.connections.count == CloudConnectionMethod.allCases.count + 1)
        #expect(usage.connections.last == .local(.mlx, available: true))
        let expectedMethods: [CloudConnectionMethod: String] = [
            .openAIKey: "API Key", .chatGPTSubscription: "ChatGPT Subscription",
            .geminiKey: "Gemini API key", .qwenTokenPlan: "Qwen Token Plan", .miniMaxMPlan: "MiniMax M Plan"
        ]
        for method in CloudConnectionMethod.allCases {
            let row = WorkspaceUsage.Connection.cloud(method, enabled: method == .openAIKey)
            #expect(usage.connections.contains(row))
            #expect(row.name == method.provider.name)
            #expect(row.method == L10n.lookup(expectedMethods[method] ?? "API Key"))
            #expect(row.status == (method == .openAIKey ? L10n.text("Enabled") : L10n.text("Disabled")))
            #expect(usage.usageLink(for: row) == (method == .chatGPTSubscription ? ChatGPTLinks.usage : nil))
        }
        let preview = WorkspaceUsage(state, allowProviderLinks: false)
        #expect(preview.connections.allSatisfy { preview.usageLink(for: $0) == nil })
        state.metrics.requests = 999
        state.metrics.outputTokens = 9000
        #expect(WorkspaceUsage(state, allowProviderLinks: true).connections == usage.connections)
        let log = String(reflecting: usage)
        for secret in ["private-account", "Private chat", "88519", "Private local model", "private-model-id", "private-endpoint"] {
            #expect(!log.contains(secret))
        }
    }

    @Test func localOnlyAndLegacyModelsNeverImplyACloudPlan() {
        var state = AppState()
        state.models = [local(ready: false), local(.ollama, ready: true)]
        let localOnly = WorkspaceUsage(state, allowProviderLinks: true)
        #expect(localOnly.connections == [.local(.mlx, available: false), .local(.ollama, available: false)])
        #expect(localOnly.connections.map(\.name) == [ProviderKind.mlx.label, ProviderKind.ollama.label])
        #expect(localOnly.connections.allSatisfy { $0.method == L10n.text("Local execution") })
        #expect(!localOnly.hasLegacyCloudModels)
        state.models.append(ModelProfile(name: "ChatGPT Subscription", kind: .chatGPT, endpoint: "", model: "Legacy"))
        state.chatGPTAccount = "private-account@example.test"
        let legacy = WorkspaceUsage(state, allowProviderLinks: true)
        #expect(legacy.connections == localOnly.connections)
        #expect(legacy.hasLegacyCloudModels)
        #expect(legacy.usageLink(for: .cloud(.chatGPTSubscription, enabled: true)) == nil)
        #expect(state.cloudConnections == nil)
    }

    @Test func loadingDisconnectionAndWorkspaceReplacementHidePreviousTotals() {
        let booting = Workspace()
        #expect(UsagePageState(booting) == .syncing)
        let workspace = Workspace(preview: true)
        workspace.state.metrics.requests = 872
        let before = WorkspaceUsage(workspace.state, allowProviderLinks: false)
        #expect(UsagePageState(workspace) == .loaded(before))
        workspace.connectionError = "Temporary outage"
        #expect(UsagePageState(workspace) == .disconnected)
        workspace.connectionError = nil
        workspace.isConnected = false
        #expect(UsagePageState(workspace) == .disconnected)
        workspace.state = AppState()
        workspace.isConnected = true
        #expect(UsagePageState(workspace) == .loaded(WorkspaceUsage(AppState(), allowProviderLinks: false)))
        #expect(UsagePageState(workspace) != .loaded(before))
    }

    @Test func syncedTotalsReplaceRatherThanAccumulateOnTheClient() throws {
        let workspace = Workspace(preview: true)
        workspace.state.metrics.requests = 49
        let id = UUID(), generation = UUID()
        let baseline = SyncBootstrap(state: workspace.state,
            cursor: SyncCursor(workspaceID: id, generation: generation, position: 0), progress: [])
        let revision = workspace.state.revision
        var latest = UsageMetrics()
        latest.requests = 50
        latest.inputTokens = 345
        latest.outputTokens = 76
        let commit = SyncCommit(position: 1, previousRevision: revision, revision: revision + 1,
                                events: [], patches: [], metrics: latest, invalidate: false)
        let page = SyncPage(cursor: SyncCursor(workspaceID: id, generation: generation, position: 1),
                            revision: revision + 1, hasMore: false, reset: false, commits: [commit])
        let merged = try WorkspaceSync(baseline).merging(page, into: workspace.state)
        workspace.state = try #require(merged.state)
        guard case .loaded(let usage) = UsagePageState(workspace) else {
            Issue.record("Expected an active workspace")
            return
        }
        #expect(usage.totals == WorkspaceUsage.Totals(latest))
        #expect(try merged.sync.merging(page, into: workspace.state).state == nil)
    }
}
