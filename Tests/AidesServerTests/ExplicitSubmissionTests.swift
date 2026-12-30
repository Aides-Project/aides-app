import AidesCore
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct ExplicitSubmissionTests {
    // Even if an old host replaces the advertised host after the state read,
    // ignoring unknown keys cannot turn this into its old unwrapped request.
    private func verify<Value: Codable>(_ input: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        let bare = try encoder.encode(input)
        let wire = try encoder.encode(["explicitInput": input])
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Value.self, from: wire)
        }
        let unwrapped = try decoder.decode(ExplicitSubmission<Value>.self, from: wire)
        let roundTrip = try encoder.encode(unwrapped.value)
        #expect(roundTrip == bare)

        var both = try #require(JSONSerialization.jsonObject(with: bare) as? [String: Any])
        both["explicitInput"] = try JSONSerialization.jsonObject(with: bare)
        let mixed = try JSONSerialization.data(withJSONObject: both)
        #expect(throws: Abort.self) {
            _ = try decoder.decode(ExplicitSubmission<Value>.self, from: mixed)
        }
    }

    @Test func currentHostOnlyEnvelopeSurvivesReencoding() throws {
        let workspace = UUID(), chat = UUID()
        let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "mock")
        var app = AppState()
        app.models = [model]
        let route = try #require(ChatModelRoute(model, in: app))
        let original = "Inspect report.md. 只作文字答复。"
        try verify(NewMessage(text: original, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID()))
        for mode in ChatFollowUpMode.allCases {
            try verify(ChatFollowUpRequest(workspaceID: workspace, chatID: chat, taskID: UUID(),
                originMessageID: UUID(), attemptID: UUID(), requestID: UUID(), mode: mode, text: original,
                expectedRoute: route, approveCloud: false))
        }
        var ask = HomeAgentAction(workspaceID: workspace, action: .ask)
        ask.question = original
        try verify(ask)
        let proposal = HomeResearchProposal(workspaceID: workspace, requestID: UUID(), chatID: chat,
                                            modelID: model.id, question: original)
        try verify(proposal)
        try verify(HomeResearchReview(proposal: proposal, token: UUID(), chatTitle: "Synthetic",
                                      route: route, contextRevision: 1, preferenceRevision: 2))
    }
}
