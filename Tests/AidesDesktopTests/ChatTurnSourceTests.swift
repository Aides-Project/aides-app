import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatTurnSourceTests {
    @Test func ordinaryDraftNeedsNoCatalogAndGrantsNothing() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task)
        let sources = ChatTurnSources()
        #expect(sources.checked(nil, for: nil, in: workspace.state))
        #expect(sources.options == nil && sources.loaded == nil)
        for local in [true, false] {
            let model = try #require(workspace.state.chatModels.first { $0.kind.isLocal == local })
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
            let selection = target.initialSelection(1)
            #expect(!selection.hasChoices && !selection.lookup && !selection.stagesHostTools)
            #expect(selection.subagents == nil && selection.approvePreference == nil)
            #expect(sources.checked(nil, for: target, in: workspace.state))
            #expect(workspace.turnSelections[chat.id] == nil)
        }
    }

    @Test func historicalReviewNoticesRemainLocalized() {
        for key in [
            "The cloud model received earlier exchanges from this chat in place of some recent ones.",
        ] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }

    @Test func reviewTargetsOnlyTheInvokedCurrentDocumentOrSkill() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task)
        let cloud = try #require(workspace.state.chatModels.first { !$0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: cloud))
        let sources = ChatTurnSources()
        let file = TurnOption(UUID(), .reference, "Same", "", eligible: true, version: 3)
        let skill = TurnOption(UUID(), .skill, "Same", "", eligible: true)
        let unavailable = TurnOption(UUID(), .reference, "Private", "", eligible: false)
        let tool = TurnOption(UUID(), .progress, "Same", "", eligible: true)
        let items = [file, skill, unavailable, tool]
        sources.options = ContextOptions(revision: 8, items: items)
        #expect(sources.reviewItem(file) == nil)
        sources.loaded = target
        #expect(sources.reviewItem(file) == TurnReview(id: file.id, revision: 8, mention: nil))
        #expect(sources.reviewItem(tool) == nil)
        #expect(sources.reviewItem(unavailable) == nil)
        let stale = TurnOption(file.id, .reference, "Same", "", eligible: true, version: 2)
        #expect(sources.reviewItem(stale) == nil)
        for (trigger, item, other) in [("@", file, skill), ("/", skill, file)] {
            let mention = try #require(ComposerMention.parse(trigger, caret: NSRange(location: 1, length: 0),
                                                            typed: trigger, prior: nil))
            sources.mention = mention
            #expect(sources.reviewItem(item, mention: mention) == TurnReview(id: item.id, revision: 8, mention: mention))
            #expect(sources.reviewItem(other, mention: mention) == nil)
            #expect(!item.canChoose(local: false, preview: nil, selection: target.initialSelection(8)))
            #expect(item.canChoose(local: false, preview: "Reviewed", selection: target.initialSelection(8)))
            let changed = ComposerMention(kind: mention.kind, range: NSRange(location: 0, length: 6), query: "Other")
            sources.mention = changed
            #expect(sources.reviewItem(item, mention: changed) == nil)
            sources.mention = nil
            #expect(sources.reviewItem(item, mention: mention) == nil)
        }
        sources.options = ContextOptions(revision: 8, items: items + [stale])
        #expect(sources.reviewItem(file) == nil)
        #expect(workspace.turnSelections[chat.id] == nil)
    }

    @Test func directMessageMustBelongToTheActiveLocalChat() throws {
        let workspace = Workspace(preview: true)
        var chat = Chat(title: "Same", role: .task)
        var other = Chat(title: "Same", role: .task)
        chat.messages = [Message("Shared wording", role: .user), Message("Rule", role: .system)]
        other.messages = [Message("Shared wording", role: .user)]
        workspace.state.chats = [chat, other]
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        let sources = ChatTurnSources()
        sources.loaded = target
        sources.options = ContextOptions(revision: 8, items: [])
        var selection = target.initialSelection(8)
        selection.reference = other.messages[0].id
        #expect(ChatTurnSources.availableReference(selection.reference, in: workspace.state))
        #expect(!sources.checked(selection, for: target, in: workspace.state))
        selection.reference = chat.messages[1].id
        #expect(!sources.checked(selection, for: target, in: workspace.state))
        selection.reference = chat.messages[0].id
        #expect(sources.checked(selection, for: target, in: workspace.state))
        workspace.state.chats[0].archivedAt = .now
        #expect(!sources.checked(selection, for: target, in: workspace.state))
    }

    #if DEBUG
    @Test func restoredToolsCannotBeReusedEvenWhenTheOldOfferStillMatches() throws {
        let workspace = Workspace(preview: true)
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        let device = UUID()
        let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53127"),
                                credential: .init(token: "synthetic", deviceID: device),
                                requests: ConnectionRequests(revoked: {}))
        workspace.previewPeer(peer, cursor: cursor)
        var chat = Chat(title: "Draft", role: .task)
        chat.messages = [Message("Question", role: .user), Message("Answer", role: .assistant)]
        workspace.state.chats = [chat]
        let cloud = try #require(workspace.state.chatModels.first { $0.kind == .openAI })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: cloud))
        let offer = AgentToolOffer(host: device, account: "test", searchProvider: "test", workspace: cursor.workspaceID)
        var options = ContextOptions(revision: 8, items: [])
        options.agentTools = offer
        options.chatBrowse = offer
        let sources = ChatTurnSources()
        sources.loaded = target
        sources.options = options
        var tools = target.initialSelection(8)
        tools.agentTools = AgentToolGrant(offer: offer, web: true, terminal: false)
        var browse = target.initialSelection(8)
        let range = try #require(ChatBrowseSelection(chat: chat, firstUser: chat.messages[0].id,
                                                     lastReply: chat.messages[1].id, in: workspace.state))
        browse.chatBrowse = ChatBrowseGrant(offer: offer, chats: [range], reviewer: workspace.state.settings.reviewModelID)
        browse.lookup = true
        for choice in [tools, browse] {
            let data = try AppJSON.encoder().encode(choice)
            let restored = try AppJSON.decoder().decode(TurnSelection.self, from: data)
            #expect(!target.accepts(restored, in: options))
            #expect(!WorkspaceLookup.available(restored, from: target.area, in: workspace.state))
            workspace.turnSelections[chat.id] = restored
            #expect(!sources.checked(workspace.turnSelections[chat.id], for: target, in: workspace.state))
            #expect(ChatReviewBaseline(choice).matches(workspace.turnSelections[chat.id]))
            workspace.clearSources(in: chat.id)
            #expect(workspace.turnSelections[chat.id] == nil)
            #expect(sources.checked(nil, for: target, in: workspace.state))
        }
    }
    #endif

    @Test func helpOnlyBeginsFromTypedWordBoundaries() throws {
        func mention(_ line: String, typed: String?, prior: ComposerMention? = nil) -> ComposerMention? {
            .parse(line, caret: NSRange(location: line.utf16.count, length: 0), typed: typed, prior: prior)
        }
        #expect(mention("a@", typed: "@") == nil)
        #expect(mention("~/", typed: "/") == nil)
        #expect(mention("https://", typed: "/") == nil)
        #expect(mention("a /", typed: nil) == nil)
        #expect(mention("a /skill", typed: "/") == nil)
        let marker = try #require(mention("你好 🌍 /", typed: "/"))
        let name = try #require(mention("你好 🌍 /整理", typed: "理", prior: marker))
        #expect(name.query == "整理" && name.kind == .skill)
        #expect(name.isCurrent(in: "你好 🌍 /整理"))
        #expect(!name.isCurrent(in: "你好 🌍 /其他"))
        #expect(mention("你好 🌍 /资料/", typed: "/", prior: name) == nil)
        #expect(mention("找 @", typed: "@")?.kind == .reference)
    }

    @Test func messageOnlyNeedsHostSupportAndNoOtherSourceOrAction() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task)
        let model = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let empty = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
        let old = ContextOptions(revision: 8, items: [], supportsSelectedOnly: true)
        let file = TurnOption(UUID(), .reference, "Sample", "", eligible: true)
        let choice = target.messageOnlySelection(8)
        #expect(choice.hasChoices && choice.messageOnly == true)
        #expect(choice.modelID == target.route.modelID && choice.preferenceRevision == target.preference)
        #expect(choice.compatibleWithMessageOnly && target.accepts(choice, in: empty))
        #expect(!target.accepts(choice, in: old))
        #expect(!target.accepts(target.messageOnlySelection(9), in: empty))
        #expect(!file.canChoose(local: true, preview: nil, selection: choice))
        #expect(!file.canChoose(local: false, preview: "read", selection: choice))
        #expect(!target.initialSelection(8).hasChoices)
        var attempt = choice
        attempt.includeLocal(file)
        #expect(ChatReviewBaseline(choice).matches(attempt))
        attempt.useOnlyMaterial(true)
        #expect(attempt.messageOnly == nil && attempt.selectedOnly == true)
        let conflicts: [(inout TurnSelection) -> Void] = [
            { $0.selectedOnly = true }, { $0.lookup = true }, { $0.approvePreference = true },
            { $0.reference = UUID() }, { $0.skill = UUID() }, { $0.record = UUID() },
            { $0.documents = [file.id] }, { $0.approved = [file.id] }
        ]
        let both = ContextOptions(revision: 8, items: [file], supportsSelectedOnly: true, supportsMessageOnly: true)
        for mix in conflicts {
            var invalid = choice
            mix(&invalid)
            #expect(!target.accepts(invalid, in: both))
        }
        #expect(workspace.canUseMessageOnly(in: chat.id, attached: false))
        #expect(!workspace.canUseMessageOnly(in: chat.id, attached: true))
        workspace.files.targets[chat.id] = UUID()
        #expect(!workspace.canUseMessageOnly(in: chat.id, attached: false))
        #expect(L10n.lookup("This message only", language: .simplifiedChinese) == "仅本条消息")
        #expect(L10n.lookup("This message only", language: .english) == "This message only")
    }

    @Test func exclusiveMaterialIsOneTurnAndRequiresHostSupport() throws {
        let workspace = Workspace(preview:true)
        let chat = Chat(title:"Draft",role:.task,areaID:UUID())
        let model = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace,chat:chat,model:model))
        let file = TurnOption(UUID(),.reference,"Plan.md","",eligible:false)
        let legacy = ContextOptions(revision:8,items:[file])
        let current = ContextOptions(revision:8,items:[file],supportsSelectedOnly:true)
        var selection = target.initialSelection(8)
        let initial = ChatReviewBaseline(selection)
        selection.selectedOnly = true
        #expect(selection.hasChoices && !initial.matches(selection))
        #expect(!selection.hasSelectedMaterial(attachments:false))
        #expect(selection.hasSelectedMaterial(attachments:true))
        #expect(!target.accepts(selection,in:legacy))
        selection.includeLocal(file)
        #expect(selection.hasSelectedMaterial(attachments:false) && target.accepts(selection,in:current))
        let tool = TurnOption(UUID(),.progress,"Operation","",eligible:true)
        selection.approved.append(tool.id)
        selection.lookup = true
        selection.approvePreference = true
        selection.reference = UUID()
        selection.analysisDocuments = [file.id]
        selection.useOnlyMaterial(true)
        #expect(selection.approved == [file.id] && selection.documents == [file.id])
        #expect(selection.reference == nil && selection.analysisDocuments == nil)
        #expect(selection.approvePreference == nil && !selection.lookup)
        #expect(!tool.canChoose(local:false,preview:"visible",selection:selection))
        #expect(!tool.canChoose(local:true,preview:nil,selection:selection))
        #expect(file.canChoose(local:true,preview:nil,selection:selection))
        #expect(target.accepts(selection,in:current))
        let submitted = try AppJSON.decoder().decode(TurnSelection.self,from:AppJSON.encoder().encode(selection))
        #expect(submitted.selectedOnly == true)
        let reviewed = ChatReviewBaseline(selection)
        selection.remove(file.id)
        #expect(!reviewed.matches(selection) && !selection.hasSelectedMaterial(attachments:false))
        selection.reference = UUID()
        #expect(!target.accepts(selection,in:current))
        #expect(target.initialSelection(8).selectedOnly == nil)
    }

    @Test func draftRequiresExactDocumentVersionAndCurrentScope() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task, areaID: UUID())
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        let id = UUID()
        let item = TurnOption(id, .reference, "Test.md", "", eligible: false, version: 3)
        let options = ContextOptions(revision: 7, items: [item])
        let matching = ChatDocumentRequest(document: id, version: 3, chatID: chat.id)
        #expect(matching.find(in: options, for: target)?.id == id)
        #expect(ChatDocumentRequest(document: id, version: 2, chatID: chat.id).find(in: options, for: target) == nil)
        #expect(ChatDocumentRequest(document: id, version: 3, chatID: UUID()).find(in: options, for: target) == nil)
        let legacy = ContextOptions(revision: 7, items: [.init(id, .reference, "Test.md", "", eligible: false)])
        #expect(matching.find(in: legacy, for: target) == nil)
        var selection = target.initialSelection(options.revision)
        selection.includeLocal(item)
        selection.includeLocal(item)
        #expect(selection.documents == [id])
        #expect(target.accepts(selection, in: options))
        #expect(!target.accepts(selection, in: ContextOptions(revision: 8, items: [item])))
        #expect(!target.accepts(selection, in: ContextOptions(revision: 7, items: [])))
        let cloudModel = try #require(workspace.state.chatModels.first { !$0.kind.isLocal })
        let cloud = try #require(ChatTurnTarget(workspace, chat: chat, model: cloudModel))
        #expect(!cloud.accepts(selection, in: options))
        var unauthorized = cloud.initialSelection(options.revision)
        unauthorized.includeLocal(item)
        #expect(!cloud.accepts(unauthorized, in: options))
        selection.remove(id)
        #expect(!selection.hasChoices)
    }

    @Test func arrowsBrowseWithoutMutatingApprovalAndManualSelectionReplacesSkill() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task, areaID: UUID())
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        let sources = ChatTurnSources()
        let one = TurnOption(UUID(), .skill, "One", "", eligible: true)
        let two = TurnOption(UUID(), .skill, "Two", "", eligible: false)
        let docs = (0...8).map { TurnOption(UUID(), .reference, String($0), "", eligible: true) }
        let options = ContextOptions(revision: 9, items: [one, two] + docs)
        sources.loaded = target
        sources.options = options
        sources.mention = .parse("/", caret: NSRange(location: 1, length: 0), typed: "/", prior: nil)
        #expect(!sources.chooseFocused())
        #expect(sources.move(1) && sources.focusedID == one.id)
        #expect(sources.move(1) && sources.focusedID == two.id)
        #expect(sources.chooseFocused() && sources.confirmID == two.id)
        #expect(workspace.turnSelections[chat.id] == nil)
        var selection = target.initialSelection(options.revision)
        selection.includeLocal(one)
        selection.includeLocal(two)
        #expect(selection.approved == [two.id] && selection.skill == two.id)
        for item in docs.prefix(8) { selection.includeLocal(item) }
        #expect(target.accepts(selection, in: options))
        selection.includeLocal(docs[8])
        #expect(!target.accepts(selection, in: options))
        let cloud = try #require(workspace.state.chatModels.first { !$0.kind.isLocal })
        sources.loaded = ChatTurnTarget(workspace, chat: chat, model: cloud)
        #expect(sources.candidates.map(\.id) == [one.id])
        #expect(!sources.checked(selection, for: target, in: workspace.state))
    }
}

// Recreate selections saved by the former source picker for compatibility
// tests only. Removing a restriction must never implicitly add permissions.
extension TurnSelection {
    mutating func useOnlyMaterial(_ on: Bool) {
        guard !requestsChange else { return }
        selectedOnly = on ? true : nil
        guard on else { return }
        messageOnly = nil
        lookup = false
        clearSubagentConsent()
        approvePreference = nil
        reference = nil
        record = nil
        approveRecord = nil
        reviewedInterval = nil
        let files = (workspaceSources ?? []).filter { $0.kind == .document || $0.kind == .file }
        workspaceSources = files.isEmpty ? nil : files
        analysisConnector = nil
        analysisDocuments = nil
        reportCanvas = nil
        canvasRevision = nil
        canvasSummary = nil
        let allowed = Set(documents + [skill].compactMap { $0 })
        approved.removeAll { !allowed.contains($0) }
    }
}
