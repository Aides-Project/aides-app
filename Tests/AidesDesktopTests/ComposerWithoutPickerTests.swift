#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// Opt in with a new absolute directory. Only the fixture and its own children
/// are traversed or rendered. No editor submission, file picker or device action.
@MainActor @Suite(.serialized)
struct ComposerWithoutPickerTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_COMPOSER_EVIDENCE"] != nil))
    func menusAndSingleReference() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_COMPOSER_EVIDENCE"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var domain = prior
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let name = "composer.fixture." + UUID().uuidString
            let settings = try #require(UserDefaults(suiteName: name))
            defer { settings.removePersistentDomain(forName: name) }
            let localization = DesktopLocalization(preferences: settings)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                try await exercise(zh: language == .simplifiedChinese, directory: directory)
            }
        }
    }

    private func exercise(zh: Bool, directory: URL) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        peer.state.models = [peer.model]
        peer.state.supportsLocalSolo = true
        peer.state.tasks = []
        let area = Area(name: "Design", icon: .folder, sortOrder: 0)
        let project = Project(name: "Cover", areaID: area.id)
        peer.state.areas = [area]
        peer.state.projects = [project]
        peer.state.chats[0] = Chat(title: "Layout", role: .task, projectID: project.id, areaID: area.id)
        peer.state.chats[0].modelID = peer.model.id
        let message = Message(zh ? "请在周四校对封面。" : "Proofread the cover on Thursday.", role: .user)
        peer.state.chats[0].messages = [message]
        let offer = AgentToolOffer(host: peer.device, account: "synthetic", searchProvider: "Mwmbl",
                                   workspace: peer.cursor.workspaceID)
        let file = TurnOption(UUID(), .reference, "Atlas.txt", "Sample", eligible: true, version: 2)
        var options = ContextOptions(revision: 8, items: [file], supportsWorkspaceSearch: true, supportsMessageOnly: true)
        options.agentTools = offer
        options.subagentVersion = 1
        options.sharedSubagentVersion = 1
        peer.contextOptions = options
        let store = WorkspaceConnectionStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let local = LocalPairingFixture(store: store, credential: nil) { _, _ in
            Issue.record("Reviewing the composer must not invoke a local helper")
            throw ServerError.invalidResponse
        }
        try await LocalPairingFixture.$current.withValue(local) {
            try await ServerClient.$testSession.withValue(peer.session) {
                let workspace = Workspace()
                workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
                defer { workspace.stopTestPeer() }
                let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:51439"),
                    credential: .init(token: "synthetic", deviceID: peer.device))
                try workspace.activateLoopbackPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                                   using: client, local: true)
                workspace.files.stop()
                let chat = peer.chat
                let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
                try #require(workspace.isLocalMode && target.route.kind == .mlx && peer.model.supportsLocalFiles)
                workspace.chatRoutesSeen[chat.id] = target.route
                let view = ChatTimelineFixture(workspace: workspace, chat: chat, width: 510, height: 740,
                                               dark: !zh, type: .init(ui: 16))
                defer { view.window.close() }
                let draft = zh ? "请整理一下计划。" : "Summarize the plan."
                try await view.settle { view.find(ComposerTextView.self).count == 1 }
                try await view.waitForElement {
                    $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == false
                }
                let editor = try await FollowUpInteractionTests().type(draft, in: view)
                try await view.waitForElement {
                    $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true &&
                        title($0) == ChatView.sendLabel(for: peer.model)
                }
                let folder = directory.appending(path: zh ? "zh-light" : "en-dark")
                try await view.waitForElement {
                    $0.accessibilityIdentifier?() == "chat-attachments" && $0.isAccessibilityEnabled?() == true
                }
                try #require(workspace.turnSelections[chat.id] == nil)
                try view.capture(to: folder.appending(path: "composer.png"))
                checkNoPicker(view.window)
                try await checkApproval(view, chat: chat, workspace: workspace, folder: folder)
                try await checkOptions(view, folder: folder)
                #expect(peer.contextRequests == 0)
                #expect(!elements(view.window).contains { $0.accessibilityIdentifier?() == "chat-local-lookup-review" })
                try await checkReferenceAccess(view, message: message, expected: true)

                // Restoring old tool permissions is a local clear-only state,
                // even when the fixture still advertises the same offer.
                var stale = target.initialSelection(options.revision)
                stale.agentTools = AgentToolGrant(offer: offer, web: true, terminal: false)
                workspace.turnSelections[chat.id] = stale
                try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-review-invalid-sources" }
                checkNoPicker(view.window)
                try await checkReferenceAccess(view, message: message, expected: false)
                try FollowUpInteractionTests().pressReturn(editor)
                try await Task.sleep(for: .milliseconds(140))
                #expect(ChatReviewBaseline(stale).matches(workspace.turnSelections[chat.id]))
                #expect(editor.string == draft && view.window.attachedSheet == nil)
                #expect(peer.referencePreviews.isEmpty && peer.initialBodies.isEmpty && peer.attempts.isEmpty)
                #expect(peer.contextRequests == 0)
                try view.capture(to: folder.appending(path: "retired.png"))
                try await clear(view, workspace: workspace, id: chat.id)
                try await checkReferenceAccess(view, message: message, expected: true)

                workspace.turnSelections[chat.id] = target.messageOnlySelection(options.revision)
                try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-message-only-review" }
                checkNoPicker(view.window)
                try view.capture(to: folder.appending(path: "restored.png"))
                try await clear(view, workspace: workspace, id: chat.id)
                // A prior explicit lookup may still be staged. Its summary
                // discloses that grant but cannot create one for a new turn.
                var priorLookup = target.initialSelection(options.revision)
                priorLookup.lookup = true
                workspace.turnSelections[chat.id] = priorLookup
                try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-local-lookup-review" }
                try view.capture(to: folder.appending(path: "restored-lookup.png"))
                checkNoPicker(view.window)
                try await clear(view, workspace: workspace, id: chat.id)
                try await view.settle {
                    !elements(view.window).contains { $0.accessibilityIdentifier?() == "chat-local-lookup-review" }
                }
                try await checkReference(view, workspace: workspace, id: chat.id, message: message, folder: folder)
                try await clear(view, workspace: workspace, id: chat.id)
                try await checkRestoredSubtasks(view, workspace: workspace, target: target, options: options,
                                                file: file, message: message, folder: folder)
                #expect(editor.string == draft && view.window.attachedSheet == nil)
                #expect(peer.referencePreviews.isEmpty && peer.initialBodies.isEmpty && peer.attempts.isEmpty)
                try await checkWorkspacePicks(view, workspace: workspace, target: target, editor: editor, folder: folder)
                try await checkAttachments(view, folder: folder)
                #expect(editor.string == draft)
                #expect(workspace.turnSelections[chat.id] == nil)
                #expect(peer.initialBodies.isEmpty && peer.initialPaths.isEmpty && peer.attempts.isEmpty)
                #expect(peer.chat.messages == [message] && peer.state.tasks.isEmpty)
            }
        }
    }

    private func checkReferenceAccess(_ view: ChatTimelineFixture, message: Message, expected: Bool) async throws {
        let reference = L10n.text("Reference one message")
        let remember = L10n.text("Remember…")
        try await view.settle {
            let actions = elements(view.window).flatMap { $0.accessibilityCustomActions?() ?? [] }.map(\.name)
            return actions.contains(remember) && actions.contains(reference) == expected
        }
        // Ask for the message bubble's menu without posting any event or opening
        // a native tracking loop. The editor's own text-selection menu is unrelated.
        let field = try #require(view.find(SelectionTextView.self).first { $0.string == message.text })
        let point = field.convert(NSPoint(x: field.bounds.minX - 3, y: field.bounds.midY), to: nil)
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let memory = ccText("Memory and automatic context…", "记忆与自动上下文…")
        var parent = field.superview
        while let current = parent, current.window === view.window {
            if let menu = current.menu(for: event), menu.items.contains(where: { $0.title == memory }) {
                #expect(menu.items.contains { $0.title == reference && !$0.isHidden } == expected)
                return
            }
            if current === view.host { break }
            parent = current.superview
        }
        Issue.record("The transcript menu must be observable even when the reference action is absent")
    }

    private func checkRestoredSubtasks(_ view: ChatTimelineFixture, workspace: Workspace, target: ChatTurnTarget,
                                       options: ContextOptions, file: TurnOption, message: Message,
                                       folder: URL) async throws {
        let id = target.chatID
        var restored = target.initialSelection(options.revision)
        restored.includeLocal(file)
        restored.lookup = true
        restored.subagents = true
        try #require(target.accepts(restored, in: options) && !restored.acceptsIndividualReference)
        workspace.turnSelections[id] = restored
        let remove = "chat-remove-reference-" + file.id.uuidString
        try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-subagent-review" }
        try await view.waitForElement { $0.accessibilityIdentifier?() == remove && $0.isAccessibilityEnabled?() == true }
        try await checkReferenceAccess(view, message: message, expected: false)
        let items = elements(view.window)
        let labels = items.filter { title($0) == file.displayTitle }
        try #require(!labels.isEmpty)
        #expect(!labels.contains { $0.accessibilityRole?() == .button })
        #expect(ChatReviewBaseline(restored).matches(workspace.turnSelections[id]))
        #expect(view.window.attachedSheet == nil)
        try view.capture(to: folder.appending(path: "restored-subtasks.png"))
        try await view.press(remove)
        try await view.settle {
            guard let remaining = workspace.turnSelections[id] else { return false }
            return remaining.lookup && remaining.subagents == nil && remaining.documents.isEmpty && remaining.approved.isEmpty
        }
        #expect(view.window.attachedSheet == nil)
        try await clear(view, workspace: workspace, id: id)
        try await checkReferenceAccess(view, message: message, expected: true)
    }

    private func checkWorkspacePicks(_ view: ChatTimelineFixture, workspace: Workspace, target: ChatTurnTarget,
                                     editor: ComposerTextView, folder: URL) async throws {
        let id = target.chatID
        let workspaceID = try #require(workspace.currentWorkspaceID)
        var source = Chat(title: "Studio", role: .task)
        source.messages = [Message("Atlas", role: .user), Message("Atlas, second draft", role: .assistant)]
        workspace.state.chats.append(source)
        var selection = target.initialSelection(8)
        for message in source.messages.reversed() {
            var pick = WorkspaceSource(workspace: workspaceID, area: nil, project: nil, chat: source.id, kind: .message,
                                       id: message.id, version: 1, position: message.role.rawValue,
                                       fingerprint: "synthetic", localOnly: true)
            pick.signature = Data(repeating: 0x19, count: 32).base64EncodedString()
            selection = try #require(WorkspaceLookup.reference(pick, to: selection, from: target.area, in: workspace.state))
        }
        workspace.turnSelections[id] = selection
        let kept = source.messages[0].id
        let remove = "chat-remove-workspace-" + source.messages[1].id.uuidString
        try await view.waitForElement { $0.accessibilityIdentifier?() == remove }
        try view.capture(to: folder.appending(path: "workspace.png"))
        try await view.press(remove)
        try await view.settle { workspace.turnSelections[id]?.workspaceSources?.map(\.id) == [kept] }
        let original = editor.string
        let alternate = ModelProfile(name: "Other", kind: .mlx, endpoint: "", model: "other", downloadAvailable: true)
        workspace.state.models.append(alternate)
        workspace.state.chats[0].modelID = alternate.id
        try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-review-invalid-sources" }
        try FollowUpInteractionTests().pressReturn(editor)
        try await Task.sleep(for: .milliseconds(140))
        #expect(editor.string == original && workspace.turnSelections[id]?.workspaceSources?.map(\.id) == [kept])
        checkNoPicker(view.window)
        try view.capture(to: folder.appending(path: "changed-model.png"))
        workspace.state.chats[0].modelID = target.route.modelID
        try await view.press("chat-remove-workspace-" + kept.uuidString)
        try await view.settle { workspace.turnSelections[id] == nil }
    }

    private func clear(_ view: ChatTimelineFixture, workspace: Workspace, id: UUID) async throws {
        let action = workspace.turnSelections[id]?.reference.map { "chat-remove-reference-" + $0.uuidString }
            ?? "chat-clear-selection"
        try await view.waitForElement {
            $0.accessibilityIdentifier?() == action && $0.accessibilityPerformPress?() == true
        }
        try await view.settle { workspace.turnSelections[id] == nil && view.window.attachedSheet == nil }
        try await view.waitForElement {
            $0.accessibilityIdentifier?() == "chat-attachments" && $0.isAccessibilityEnabled?() == true
        }
        checkNoPicker(view.window)
    }

    private func checkOptions(_ view: ChatTimelineFixture, folder: URL) async throws {
        try await view.waitForElement {
            ($0.accessibilityIdentifier?() == "chat-options" || title($0) == L10n.text("Chat options")) &&
                $0.accessibilityPerformPress?() == true
        }
        try await view.settle { view.window.childWindows?.contains { $0 is DesktopActionMenuPanel } == true }
        let panel = try #require(view.window.childWindows?.compactMap { $0 as? DesktopActionMenuPanel }.first)
        panel.alphaValue = 0
        let anchor = try #require(panel.anchor)
        let items = [ccText("Chat memory…", "对话记忆…"), L10n.text("Reply preferences…"), L10n.text("Archive chat")]
        try await view.settle {
            let labels = elements(panel).map { title($0) }
            return items.allSatisfy { labels.contains($0) }
        }
        checkNoPicker(panel)
        try capture(panel, to: folder.appending(path: "more.png"))
        anchor.dismiss()
        try await view.settle { panel.parent == nil }
    }

    private func checkApproval(_ view: ChatTimelineFixture, chat: Chat, workspace: Workspace, folder: URL) async throws {
        try #require(workspace.approvalChoice(for: chat) == .project)
        try await view.press("approval-menu")
        try await view.settle { view.window.childWindows?.contains { $0.isVisible } == true }
        let popup = try #require(view.window.childWindows?.first { $0.isVisible })
        popup.alphaValue = 0
        let choices = ChatApprovalChoice.options(for: chat)
        let footer = L10n.text("Choose a check folder in Project Settings.")
        try await view.settle {
            let text = elements(popup).map { title($0) }.joined(separator: "\n")
            return choices.allSatisfy { text.contains(L10n.text($0.label)) } && text.contains(footer)
        }
        let nodes = elements(popup)
        let visible = nodes.map { title($0) }.joined(separator: "\n")
        // The separate confirmation still needs both warnings. Only the picker omits them.
        let scope = L10n.text("This chat’s approval mode applies on every workspace device.")
        #expect(!visible.contains(scope))
        #expect(!visible.contains(workspace.executionDevice))
        try capture(popup, to: folder.appending(path: "approval.png"))
        let full = try #require(nodes.first {
            $0.accessibilityRole?() == .button && title($0).contains(L10n.text(ApprovalMode.full.label))
        })
        try #require(full.accessibilityPerformPress?() == true)
        try await view.settle { view.window.attachedSheet != nil }
        let alert = try #require(view.window.attachedSheet)
        alert.alphaValue = 0
        try await view.settle {
            let text = elements(alert).map { title($0) }.joined(separator: "\n")
            return text.contains(scope) && text.contains(workspace.executionDevice)
        }
        try capture(alert, to: folder.appending(path: "approval-confirmation.png"))
        // The confirmation is an AppKit alert. Press its actual Cancel
        // button, not a text node with the same accessible name.
        var views = [try #require(alert.contentView)]
        var button: NSButton?
        while let view = views.popLast() {
            if let action = view as? NSButton, action.title == L10n.text("Cancel") {
                button = action
                break
            }
            views += view.subviews
        }
        let cancel = try #require(button)
        try #require(cancel.isEnabled)
        cancel.performClick(nil)
        try await view.settle { view.window.attachedSheet == nil }
        #expect(workspace.approvalChoice(for: chat) == .project)
    }

    private func checkAttachments(_ view: ChatTimelineFixture, folder: URL) async throws {
        try await view.press("chat-attachments")
        try await view.settle { view.window.childWindows?.contains { $0.isVisible } == true }
        let popup = try #require(view.window.childWindows?.first { $0.isVisible })
        popup.alphaValue = 0
        let component = L10n.text("Open a component…")
        let items = [L10n.text("Device files"), L10n.text("Images and Files"), component]
        try await view.settle {
            let buttons = elements(popup)
            return buttons.contains {
                $0.accessibilityIdentifier?() == "chat-project-file-access" && $0.isAccessibilityEnabled?() == true
            } && items.allSatisfy { expected in
                buttons.contains { title($0) == expected && $0.isAccessibilityEnabled?() == true }
            }
        }
        checkNoPicker(popup)
        try capture(popup, to: folder.appending(path: "attachments.png"))
        let open = try #require(elements(popup).first { title($0) == component })
        try #require(open.accessibilityPerformPress?() == true)
        try await view.settle { view.window.attachedSheet != nil }
        let sheet = try #require(view.window.attachedSheet)
        sheet.alphaValue = 0
        // The fixture has no installed component. Only open and close the
        // independent component browser, without invoking a component.
        try await view.settle {
            elements(sheet).contains {
                $0.accessibilityIdentifier?() == "chat-component-reader-close" && $0.accessibilityPerformPress?() == true
            }
        }
        try await view.settle { view.window.attachedSheet == nil }
    }

    private func checkReference(_ view: ChatTimelineFixture, workspace: Workspace, id: UUID,
                                message: Message, folder: URL) async throws {
        let label = L10n.text("Reference one message")
        for add in [false, true] {
            // The transcript's named action and the right-click item share
            // the same review. No global pointer events or menu tracking.
            try await view.waitForElement { ($0.accessibilityCustomActions?() ?? []).contains { $0.name == label } }
            let actions = elements(view.window).flatMap { $0.accessibilityCustomActions?() ?? [] }
            let command = try #require(actions.first { $0.name == label })
            if let perform = command.handler {
                _ = perform()
            } else {
                let selector = try #require(command.selector)
                let receiver = try #require(command.target)
                _ = receiver.perform(selector, with: command)
            }
            try await view.settle { view.window.attachedSheet != nil }
            let sheet = try #require(view.window.attachedSheet)
            sheet.alphaValue = 0
            try await view.settle {
                elements(sheet).contains {
                    $0.accessibilityIdentifier?() == "chat-add-reference" && $0.isAccessibilityEnabled?() == true
                }
            }
            try #require(workspace.turnSelections[id] == nil)
            checkNoPicker(sheet)
            if !add { try capture(sheet, to: folder.appending(path: "single-message.png")) }
            let action = try #require(elements(sheet).first {
                add ? $0.accessibilityIdentifier?() == "chat-add-reference" : title($0) == L10n.text("Cancel")
            })
            try #require(action.accessibilityPerformPress?() == true)
            try await view.settle { view.window.attachedSheet == nil }
            if add {
                let selection = try #require(workspace.turnSelections[id])
                #expect(selection.reference == message.id)
                #expect(selection.agentTools == nil && selection.chatBrowse == nil && selection.documents.isEmpty)
                try await view.waitForElement { title($0) == ChatTurnSources.referenceLabel(message) }
                checkNoPicker(view.window)
                try view.capture(to: folder.appending(path: "referenced.png"))
            } else {
                #expect(workspace.turnSelections[id] == nil)
            }
        }
    }

    private func title(_ item: AnyObject) -> String {
        if let label = item.accessibilityLabel?(), !label.isEmpty { return label }
        if let label = item.accessibilityTitle?(), !label.isEmpty { return label }
        if item.accessibilityRole?() == .staticText, let text = item.accessibilityValue?() as String? { return text }
        return (item as? NSAccessibilityProtocol)?.accessibilityValue() as? String ?? ""
    }

    private func checkNoPicker(_ window: NSWindow, at location: Testing.SourceLocation = #_sourceLocation) {
        let removed = ["Context for next message", "下一条消息的上下文", "Review sources", "重新审阅资料"]
        let nodes = elements(window)
        #expect(nodes.count > 1, sourceLocation: location)
        let found = nodes.contains { item in
            let text = title(item)
            return removed.contains { text.contains($0) } ||
                ["chat-agent-tool-review", "chat-browse-review"].contains(item.accessibilityIdentifier?() ?? "")
        }
        #expect(!found, sourceLocation: location)
    }

    private func elements(_ window: NSWindow) -> [AnyObject] {
        guard let host = window.contentView else { return [] }
        host.layoutSubtreeIfNeeded()
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 24, y: 24)))
        var pending: [AnyObject] = [host], visited = Set<ObjectIdentifier>(), result = [AnyObject]()
        while let item = pending.popLast(), visited.count < 1_000 {
            guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
            result.append(item)
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }

    private func capture(_ window: NSWindow, to url: URL) throws {
        let host = try #require(window.contentView)
        let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: pixels)
        let png = try #require(pixels.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
    }
}
#endif
