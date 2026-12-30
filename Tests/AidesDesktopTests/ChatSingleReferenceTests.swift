#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func cloudReferencesAreReviewedOneAtATime(_ language: AppLanguage) async throws {
        // SwiftUI sheets can resolve their locale outside the mounting task.
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        var domain = prior
        domain["aides.language"] = language.rawValue
        defaults.setVolatileDomain(domain, forName: key)
        let suite = "cloud-reference-fixture." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: settings)
        localization.language = language
        try await DesktopLocalization.$shared.withValue(localization) {
            try await checkCloudReference(zh: language == .simplifiedChinese)
        }
    }

    private func triggerSymbol(_ symbol: String, editor: ComposerTextView, in view: ChatTimelineFixture) throws {
        try #require(view.window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: symbol == "@" ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window.windowNumber, context: nil, characters: symbol,
            charactersIgnoringModifiers: symbol == "@" ? "2" : "/", isARepeat: false,
            keyCode: symbol == "@" ? 19 : 44))
        editor.keyDown(with: key)
    }

    private func checkCloudReference(zh: Bool) async throws {
        struct Body: Decodable {
            var text: String
            var selection: TurnSelection
        }
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.tasks = []
        let file = TurnOption(UUID(), .reference, "Proof.txt", "Short", eligible: true, version: 5)
        let skill = TurnOption(UUID(), .skill, "Proofreading", "Short", eligible: true)
        let second = TurnOption(UUID(), .skill, "Editing", "Short", eligible: true)
        let tool = TurnOption(UUID(), .progress, "Calendar", "", eligible: true)
        peer.contextOptions = ContextOptions(revision: 31, items: [file, skill, second, tool])
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let chat = peer.chat
            let view = ChatTimelineFixture(workspace: workspace, chat: chat, width: 510, height: 740,
                                           dark: !zh, type: .init(ui: 16))
            defer { view.window.close() }
            try await view.settle { view.find(ComposerTextView.self).count == 1 }
            let draft = "Check wording "
            let editor = try await type(draft, in: view)

            @MainActor func choose(_ item: TurnOption, add: Bool, fromChip: Bool = false) async throws {
                let before = ChatReviewBaseline(workspace.turnSelections[chat.id])
                let symbol = item.kind == .skill ? "/" : "@"
                let prior = peer.referencePreviews
                if fromChip {
                    try await view.waitForElement {
                        $0.accessibilityLabel?() == item.label && $0.accessibilityPerformPress?() == true
                    }
                } else {
                    try triggerSymbol(symbol, editor: editor, in: view)
                    try await view.press("chat-mention-" + item.id.uuidString)
                }
                try await view.settle { view.window.attachedSheet != nil }
                let sheet = try #require(view.window.attachedSheet)
                sheet.alphaValue = 0
                let host = try #require(sheet.contentView)
                try await view.settle {
                    host.layoutSubtreeIfNeeded()
                    _ = host.accessibilityHitTest(sheet.convertPoint(toScreen: NSPoint(x: 10, y: 10)))
                    return element(in: host) {
                        $0.accessibilityIdentifier?() == "chat-add-reference" && $0.isAccessibilityEnabled?() == true
                    }
                }
                #expect(peer.referencePreviews == prior + [item.id])
                let replace = item == second
                let label = replace ? (zh ? "替换草稿中的技能" : "Replace skill") : (zh ? "加入草稿" : "Add to draft")
                #expect(element(in: host) {
                    $0.accessibilityIdentifier?() == "chat-add-reference" &&
                        ($0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label)
                })
                if let root = ProcessInfo.processInfo.environment["AIDES_COMPOSER_EVIDENCE"] {
                    let output = URL(fileURLWithPath: root + "-cloud").appending(path: zh ? "zh" : "en")
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: output.appending(path: String(prior.count) + ".png"), options: .withoutOverwriting)
                }
                #expect(element(in: host) {
                    $0.accessibilityLabel?() == "Approved content for " + item.label ||
                    (($0 as? NSAccessibilityProtocol)?.accessibilityValue() as? String) == "Approved content for " + item.label
                })
                #expect(before.matches(workspace.turnSelections[chat.id]))
                #expect(editor.string == draft + (fromChip ? "" : symbol))
                let action = add ? "chat-add-reference" : "chat-cancel-reference"
                try #require(element(in: host) {
                    $0.accessibilityIdentifier?() == action && $0.accessibilityPerformPress?() == true
                })
                try await view.settle { view.window.attachedSheet == nil }
                #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty)
                if add {
                    try await view.settle { editor.string == draft }
                } else {
                    #expect(before.matches(workspace.turnSelections[chat.id]))
                    #expect(editor.string == draft + (fromChip ? "" : symbol))
                    _ = try await type(draft, in: view)
                }
            }

            try await choose(file, add: false)
            try await choose(skill, add: false)
            try await choose(file, add: true)
            try await choose(file, add: false, fromChip: true)
            try await choose(skill, add: true)
            try await choose(second, add: true)
            let choice = try #require(workspace.turnSelections[chat.id])
            #expect(choice.approved == [file.id, second.id] && choice.documents == [file.id])
            #expect(choice.skill == second.id && choice.agentTools == nil && !choice.lookup)
            #expect(choice.chatBrowse == nil)
            try pressReturn(editor)
            try await view.settle { !workspace.isWorking && peer.initialBodies.count == 1 }
            let body = try AppJSON.decoder().decode(Body.self, from: peer.initialBodies[0])
            #expect(body.text == draft.trimmed)
            #expect(ChatReviewBaseline(choice).matches(body.selection))
            #expect(peer.initialPaths == ["/api/v1/chats/" + chat.id.uuidString + "/messages"])
        }
    }

    @Test func mentionEscapeAndReturnDoNotGrantAReference() async throws {
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.tasks = []
        peer.contextOptions = ContextOptions(revision: 5, items: [])
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat)
            defer { view.window.close() }
            try await view.settle { view.find(ComposerTextView.self).count == 1 }
            let editor = try await type("Keep ", in: view)
            let coordinator = try #require(editor.delegate as? ChatComposerInput.Coordinator)
            let sources = try #require(coordinator.input.sources)
            for _ in 0..<2 {
                let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: view.window.windowNumber, context: nil, characters: "/",
                    charactersIgnoringModifiers: "/", isARepeat: false, keyCode: 44))
                editor.keyDown(with: key)
                try await view.settle { sources.mention != nil && sources.options != nil }
                if peer.contextRequests == 1 {
                    let cancel = coordinator.textView(editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                    #expect(cancel && sources.mention == nil && editor.string == "Keep /")
                    #expect(peer.initialBodies.isEmpty)
                    _ = try await type("Keep ", in: view)
                    try await view.settle { sources.options == nil }
                } else {
                    try pressReturn(editor)
                }
            }
            try await view.settle { !workspace.isWorking && peer.initialBodies.count == 1 }
            let result = try #require(JSONSerialization.jsonObject(with: peer.initialBodies[0]) as? [String: Any])
            #expect(result["text"] as? String == "Keep /" && result["selection"] == nil)
            #expect(peer.referencePreviews.isEmpty)
        }
    }
}

@MainActor struct SingleReferenceBoundaryTests {
    @Test func restoredExclusiveSelectionsCannotStartAPreview() throws {
        let workspace = Workspace(preview: true)
        let model = try #require(workspace.state.chatModels.first { !$0.kind.isLocal })
        var chat = Chat(title: "Single source", role: .task)
        chat.modelID = model.id
        workspace.state.chats = [chat]
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let binding = UUID()
        let file = TurnOption(UUID(), .reference, "Proof.csv", "", eligible: true, version: 1, canvasBindingID: binding)
        let sources = ChatTurnSources()
        sources.loaded = target
        sources.options = ContextOptions(revision: 7, items: [file], supportsSelectedOnly: true)
        let review = try #require(sources.reviewItem(file))
        var regular = target.initialSelection(7)
        regular.approved = [file.id]
        regular.documents = [file.id]
        workspace.turnSelections[chat.id] = regular
        let previous = try #require(ChatReferenceRequest(review: review, target: target, sources: sources,
                                                        chat: chat, workspace: workspace))
        var csv = regular, analysis = regular, team = regular, limited = regular
        csv.canvasSummary = .init(documentID: file.id, version: 1, bindingID: binding)
        analysis.analysisDocuments = [file.id]
        team.subagents = true
        team.lookup = true
        limited.selectedOnly = true
        for exclusive in [csv, analysis, team, target.messageOnlySelection(7)] {
            workspace.turnSelections[chat.id] = exclusive
            #expect(!workspace.canStageReference(in: chat.id, message: true))
            #expect(!previous.current(in: workspace, chat: chat, model: model, draft: ""))
            #expect(ChatReferenceRequest(review: review, target: target, sources: sources,
                                         chat: chat, workspace: workspace) == nil)
            #expect(ChatReviewBaseline(exclusive).matches(workspace.turnSelections[chat.id]))
        }
        workspace.turnSelections[chat.id] = limited
        #expect(!workspace.canStageReference(in: chat.id, message: true))
        #expect(ChatReferenceRequest(review: review, target: target, sources: sources,
                                     chat: chat, workspace: workspace) != nil)
    }

    @Test func reviewBoundToTheSameGrantAndRecipient() throws {
        let workspace = Workspace(preview: true)
        let model = try #require(workspace.state.chatModels.first { !$0.kind.isLocal })
        var chat = Chat(title: "Review", role: .task)
        chat.modelID = model.id
        workspace.state.chats = [chat]
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let original = TurnOption(UUID(), .reference, "Original", "Sample", eligible: true, version: 2)
        let options = ContextOptions(revision: 7, items: [original])
        let sources = ChatTurnSources()
        sources.loaded = target
        sources.options = options
        sources.mention = .parse("@", caret: NSRange(location: 1, length: 0), typed: "@", prior: nil)
        let picked = try #require(sources.reviewItem(original, mention: sources.mention))
        let request = try #require(ChatReferenceRequest(review: picked, target: target, sources: sources,
                                                        chat: chat, workspace: workspace))
        #expect(request.current(in: workspace, chat: chat, model: model, draft: "@"))
        #expect(!request.current(in: workspace, chat: chat, model: model, draft: "/"))
        #expect(!request.current(in: workspace, chat: chat, model: nil, draft: "@"))
        #expect(request.choice(in: workspace, options: options, preview: "token=fixture-value", attached: false) == nil)
        let choice = try #require(request.choice(in: workspace, options: options, preview: "Document", attached: false))
        #expect(choice.documents == [original.id] && choice.approved == [original.id])
        for changed in [
            ContextOptions(revision: 8, items: [original]),
            ContextOptions(revision: 7, items: [original, original]),
            ContextOptions(revision: 7, items: []),
            ContextOptions(revision: 7, items: [.init(original.id, .reference, original.label, original.preview,
                                                   eligible: false, version: 2)])
        ] {
            #expect(request.choice(in: workspace, options: changed, preview: "Document", attached: false) == nil)
        }
        workspace.turnSelections[chat.id] = target.messageOnlySelection(7)
        #expect(!request.current(in: workspace, chat: chat, model: model, draft: "@"))
        #expect(request.choice(in: workspace, options: options, preview: "Document", attached: false) == nil)
    }
}
#endif
