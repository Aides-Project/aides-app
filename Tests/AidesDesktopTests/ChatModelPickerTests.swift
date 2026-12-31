import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatModelPickerTests {
    private func local(_ kind: ProviderKind = .mlx, downloaded: Bool = true, vision: Bool = false) -> ModelProfile {
        ModelProfile(name: "Cloud Example", kind: kind, endpoint: "", model: "local-example",
                     supportsVision: vision, downloadAvailable: downloaded, contextLength: 65_536)
    }

    @Test func localAlwaysLastEvenWhenUnavailable() {
        var state = AppState()
        #expect(ChatModelCatalog(state).series == [.local])
        state.models = [local(.codex), local(.claudeCode), local(.ollama), local(downloaded: false)]
        #expect(ChatModelCatalog(state).rows.isEmpty)
        let vision = local(vision: true)
        state.models += [vision, local()]
        let localOnly = ChatModelCatalog(state)
        #expect(localOnly.series == [.local])
        #expect(localOnly.rows.count == 2)
        #expect(localOnly.rows.first?.capabilities.count == 2)
        #expect(localOnly.detail(for: localOnly.rows[0], searching: false) != localOnly.detail(for: localOnly.rows[1], searching: false))
        let cloud = CloudPreviewData.save(.anthropicKey, to: &state)
        #expect(state.enableCloudConnection(cloud) == true)
        state.models.removeAll { $0.kind == .mlx }
        let cloudOnly = ChatModelCatalog(state)
        #expect(cloudOnly.series == [.cloud(.anthropic), .local])
        #expect(cloudOnly.matching("", in: .local).isEmpty)
        #expect(cloudOnly.initial(for: nil) == .cloud(.anthropic))
    }

    @Test func chatGPTListsAnEstimatedAllowanceOnlyWhenKnown() throws {
        var state = AppState()
        let id = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        let enabled = state.enableCloudConnection(id)
        try #require(enabled)
        let index = try #require(state.models.firstIndex { $0.connectionID == id })
        state.models[index].contextLength = nil
        let model = state.models[index].id
        let unknown = try #require(ChatModelCatalog(state).rows.first { $0.id == model })
        #expect(unknown.capabilities(in: .english).isEmpty)
        state.models[index].contextLength = 62_260
        let known = try #require(ChatModelCatalog(state).rows.first { $0.id == model })
        #expect(known.capabilities(in: .english).contains("Estimated usable context of 62,260 tokens"))
        #expect(known.capabilities(in: .simplifiedChinese).contains("估算可用上下文为 62,260 个 token"))
    }

    @Test func localizedCapacityRespectsSingularAndMissingCountsWithoutChangingTheRoute() throws {
        var state = AppState()
        state.models = [local(vision: true)]
        let catalog = ChatModelCatalog(state)
        let row = try #require(catalog.rows.first)
        let single = ChatModelCatalog.Row(route: row.route, name: row.name, vision: true, context: 1)
        #expect(catalog.detail(for: single, searching: false, language: .english) == "Image input, 1 token")
        #expect(catalog.detail(for: single, searching: false, language: .simplifiedChinese) == "图像输入，1 个 token")
        let empty = ChatModelCatalog.Row(route: row.route, name: row.name, vision: true, context: 0)
        #expect(catalog.detail(for: empty, searching: false, language: .english) == "Image input")
        #expect(single.route == row.route && catalog.rows == [row])
    }

    @Test func modelSeriesUseActiveConnectionAndSearchAcrossGroupsWithoutMutation() throws {
        var state = AppState()
        for method in CloudConnectionMethod.allCases.reversed() {
            let id = CloudPreviewData.save(method, to: &state)
            #expect(state.enableCloudConnection(id) == true)
        }
        let mlx = local()
        state.models.insert(mlx, at: 0)
        let originalConnections = state.cloudConnections
        let originalDefault = state.settings.defaultModelID
        let catalog = ChatModelCatalog(state)
        #expect(catalog.series == CloudProvider.allCases.map(ChatModelCatalog.Series.cloud) + [.local])
        #expect(catalog.initial(for: mlx.id) == .local)
        #expect(catalog.matching("gRoK", in: .local).map(\.series) == [.cloud(.xAI)])
        #expect(catalog.matching("", in: .cloud(.openAI)).count == 2)
        #expect(catalog.rows.allSatisfy { $0.route.available(in: state) })
        #expect(state.cloudConnections == originalConnections)
        #expect(state.settings.defaultModelID == originalDefault)
        let old = try #require(catalog.rows.first { $0.route.method == .openAIKey })
        let plan = try #require(state.cloudConnections?.first { $0.method == .chatGPTSubscription })
        #expect(state.enableCloudConnection(plan.id) == true)
        #expect(!old.route.available(in: state))
        let refreshed = ChatModelCatalog(state)
        let rows = refreshed.matching("", in: .cloud(.openAI))
        #expect(!rows.isEmpty && rows.allSatisfy { $0.route.method == .chatGPTSubscription })
        #expect(refreshed.series == catalog.series)
        let replacement = try #require(rows.first)
        let index = try #require(state.cloudConnections?.firstIndex { $0.id == plan.id })
        state.cloudConnections?[index].credentialRevision = 42
        #expect(!replacement.route.available(in: state))
    }

    @Test func disconnectedOrStaleConfirmationKeepsOriginalChatAndBilling() async throws {
        let workspace = Workspace(preview: true)
        var state = CloudPreviewData.initialState()
        let chat = Chat(title: "Sample", role: .task)
        state.chats = [chat]
        workspace.state = state
        let model = try #require(ChatModelCatalog(state).rows.first)
        let session = try #require(ChatSession(workspace))
        workspace.isConnected = false
        #expect(ChatSession(workspace) != session)
        await #expect(throws: ChatModelProblem.self) {
            try await workspace.selectModel(model.id, in: chat.id, expecting: model.route, previous: nil)
        }
        workspace.isConnected = true
        #expect(workspace.state.chats.first?.modelID == nil)
        try await workspace.selectModel(model.id, in: chat.id, expecting: model.route, previous: nil)
        #expect(workspace.state.chats.first?.modelID == model.id)
        #expect(workspace.state.cloudConnections == state.cloudConnections)
        #expect(workspace.state.settings.defaultModelID == state.settings.defaultModelID)
        let other = try #require(ChatModelCatalog(state).rows.last)
        await #expect(throws: ChatModelProblem.self) {
            try await workspace.selectModel(other.id, in: chat.id, expecting: other.route, previous: nil)
        }
        #expect(workspace.state.chats.first?.modelID == model.id)
    }

    @Test func attachmentsRemainLocalAndImagesRequireVision() throws {
        let state = CloudPreviewData.initialState()
        let cloud = try #require(state.chatModels.first { !$0.kind.isLocal })
        let image = ChatFileAttachment(name: "synthetic.png", image: Data([1, 2]))
        let text = ChatFileAttachment(name: "sample.md", text: "Synthetic")
        #expect(ChatSendCheck.attachments([image], model: cloud) != nil)
        #expect(ChatSendCheck.attachments([text], model: cloud) != nil)
        #expect(ChatSendCheck.attachments([text], model: local()) == nil)
        #expect(ChatSendCheck.attachments([image], model: local()) != nil)
        #expect(ChatSendCheck.attachments([image], model: local(vision: true)) == nil)
        var reviewed = text
        var recipient = local()
        reviewed.reviewRecipient = .init(recipient)
        #expect(ChatSendCheck.attachments([reviewed],model:recipient) == nil)
        recipient.contextLength = recipient.contextLength == 4096 ? 8192 : 4096
        #expect(ChatSendCheck.attachments([reviewed],model:recipient) != nil)
    }
}
