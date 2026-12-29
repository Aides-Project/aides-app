import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatTurnSourceTests {
    @Test func subscriptionHistoryShowsOnlyTheApplicableScope() {
        var choice = TurnSelection(revision: 1)
        #expect(!ChatHistoryReview.permitsEarlier(choice, subscription: true, attached: false))
        choice.lookup = true
        #expect(ChatHistoryReview.permitsEarlier(choice, subscription: true, attached: false))
        #expect(!ChatHistoryReview.permitsEarlier(choice, subscription: false, attached: false))
        #expect(!ChatHistoryReview.permitsEarlier(choice, subscription: true, attached: true))
        choice.approved = [UUID()]
        #expect(!ChatHistoryReview.permitsEarlier(choice, subscription: true, attached: false))
        choice.approved = []
        choice.selectedOnly = true
        #expect(!ChatHistoryReview.permitsEarlier(choice, subscription: true, attached: false))
        for key in [
            "This cloud model may receive up to 6 eligible exchanges from this chat. For a follow-up, up to 4 may come from earlier in the chat.",
            "Your local review model checks the proposed text before it goes to the cloud and can block sending.",
            "The cloud model received earlier exchanges from this chat in place of some recent ones.",
        ] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }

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
