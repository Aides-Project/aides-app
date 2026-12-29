import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// In-memory admission only. No provider, account, host storage or model.
private struct GrantFixture {
    var state = ServerState()
    let device = PairedDevice(name: "Synthetic")
    let model: ModelProfile

    init(cloud: Bool) {
        if cloud {
            let connection = CloudConnection(method: .chatGPTSubscription, isEnabled: true, credentialRevision: 7)
            state.app.cloudConnections = [connection]
            model = ModelProfile(name: "Fixture", kind: .chatGPT, endpoint: "", model: "synthetic",
                                 hasCredential: true, connectionID: connection.id)
        } else {
            model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "local", downloadAvailable: true)
        }
        state.workspaceID = UUID()
        state.contextRevision = 0
        state.app.devices = [device]
        state.app.models = [model]
        state.app.chats = [Chat(title: "Fixture", role: .task)]
    }

    func selection() -> TurnSelection {
        var choice = TurnSelection(revision: 0)
        choice.modelID = model.id
        choice.connectionID = model.connectionID
        choice.credentialRevision = state.app.cloudConnection(for: model)?.credentialRevision
        choice.preferenceRevision = state.app.settings.preferenceRevision
        choice.lookup = true
        choice.subagents = true
        return choice
    }

    mutating func admit(_ choice: TurnSelection? = nil, text: String = "Compare the milestones.",
                        route: Bool = true, target: UUID? = nil) throws -> ContextRequest {
        let message = Message(text, role: .user)
        let run = UUID()
        let input = NewMessage(text: text, modelID: model.id, approveCloud: !model.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, targetDevice: target,
            expectedRoute: route ? ChatModelRoute(model, in: state.app) : nil)
        state.app.chats[0].messages.append(message)
        let scope = try state.resolve(state.app.chats[0])
        try state.enqueueMessage(message, input: input, replyID: run, deviceID: device.id,
                                 scope: scope, model: model, hostInfo: .init(family: .mini))
        let pin = try #require(state.context.requests[run])
        try pin.validateFormat()
        return pin
    }
}

struct SubagentGrantTests {
    @Test func localOrdinaryTurnsOnlyAndNoImplicitUpgradeOnRestore() throws {
        var f = GrantFixture(cloud: false)
        let fresh = try f.admit()
        #expect(fresh.deviceTurn != nil)
        #expect(fresh.permitsSubagents)
        #expect(fresh.basisVersion == 1)
        var prior = fresh
        prior.basis?.subagentVersion = nil
        let old = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(prior))
        try old.validateFormat()
        #expect(!old.permitsSubagents)
        let sensitive = try f.admit(text: "Summarize a medical record.")
        #expect(!sensitive.permitsSubagents)
        let targeted = try f.admit(target: f.device.id)
        #expect(!targeted.permitsSubagents)
        var limited = f.selection()
        limited.lookup = false
        limited.subagents = nil
        limited.messageOnly = true
        let isolated = try f.admit(limited)
        #expect(!isolated.permitsSubagents)
        let narrow = try f.admit(text: "Use only this message. Translate the previous paragraph about “Copper Path”.")
        #expect(!narrow.permitsSubagents)
    }

    @Test func cloudLookupConsentIsSeparateAndExplicitPermissionExpiresWithTurn() throws {
        var f = GrantFixture(cloud: true)
        let choice = f.selection()
        let pinned = try f.admit(choice)
        #expect(pinned.basisVersion == 5)
        #expect(pinned.basis?.subagentVersion == 1)
        #expect(pinned.permitsSubagents)
        let restored = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(pinned))
        try restored.validateFormat()
        #expect(restored.permitsSubagents)
        var lookupOnly = choice
        lookupOnly.subagents = nil
        let next = try f.admit(lookupOnly)
        #expect(!next.permitsSubagents)
        #expect(next.basis?.subagentVersion == nil)
        let plain = try f.admit()
        #expect(!plain.permitsSubagents)
        var revoked = restored
        revoked.needsNewApproval = true
        try revoked.validateFormat()
        #expect(!revoked.permitsSubagents)
    }

    @Test func cloudGrantCannotSurviveRecipientOrConsentChanges() throws {
        var f = GrantFixture(cloud: true)
        let pin = try f.admit(f.selection())
        let run = try #require(f.state.runs.first)
        try f.state.validateRequest(run, model: f.model)
        f.state.app.cloudConnections?[0].credentialRevision = 8
        #expect(throws: StorageError.self) { try f.state.validateRequest(run, model: f.model) }
        for variation in 0...5 {
            var altered = pin
            switch variation {
            case 0: altered.basis?.subagentVersion = nil
            case 1: altered.basis?.subagentVersion = 2
            case 2: altered.selection?.subagents = nil
            case 3: altered.selection?.lookup = false
            case 4: altered.selection?.connectionID = UUID()
            default: altered.basisVersion = 1
            }
            #expect(!altered.permitsSubagents)
            #expect(throws: StorageError.self) { try altered.validateFormat() }
        }
    }

    @Test func dedicatedModesAndStaleOrMissingCloudReviewsAreRejected() {
        for variation in 0...9 {
            var f = GrantFixture(cloud: true)
            var choice = f.selection()
            switch variation {
            case 0: choice.lookup = false
            case 1: choice.selectedOnly = true
            case 2: choice.messageOnly = true
            case 3: choice.record = UUID()
            case 4: choice.analysisDocuments = [UUID(), UUID()]
            case 5: choice.workspaceSources = []
            case 6: choice.credentialRevision = 6
            case 7: choice.handoffChatID = UUID()
            case 8: choice.preferenceRevision = nil
            default: break
            }
            #expect(throws: (any Error).self) { _ = try f.admit(choice, route: variation != 9) }
        }
    }

    @Test func oldHostAndSelectionCarryNoAdditionalCapability() throws {
        let legacy = Data(#"{"revision":1,"items":[]}"#.utf8)
        let options = try AppJSON.decoder().decode(ContextOptions.self, from: legacy)
        #expect(options.subagentVersion == nil)
        let oldChoice = Data(#"{"revision":1,"lookup":true,"approved":[],"documents":[]}"#.utf8)
        let choice = try AppJSON.decoder().decode(TurnSelection.self, from: oldChoice)
        #expect(choice.subagents == nil)
        let wire = String(decoding: try AppJSON.encoder().encode(choice), as: UTF8.self)
        #expect(!wire.contains("subagents"))
    }
}
