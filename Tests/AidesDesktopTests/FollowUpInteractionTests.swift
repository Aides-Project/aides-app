#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

// Opt-in, isolated AppKit delivery. Never post a global key or mouse event,
// activate another process, consult a saved account or read screen pixels.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_RENDER"] == "1"))
struct FollowUpInteractionTests {
    @Test func sidebarSwitchPreservesDraftAndDeliveryIdentity() async throws {
        try await sidebarDraft(.lostFollowUp)
    }

    enum DraftChange: Sendable { case lostFollowUp, same, replacement, nextAttempt, finished, fromIdle }

    @Test(arguments: [DraftChange.same, .replacement, .nextAttempt, .finished, .fromIdle])
    func sidebarDraftDoesNotFollowAnotherTask(_ change: DraftChange) async throws {
        try await sidebarDraft(change)
    }

    private func sidebarDraft(_ change: DraftChange) async throws {
        _ = NSApplication.shared
        let suite = "AidesDesktopTests.follow-up-navigation." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        var other = Chat(title:"Daily cards",role:.task)
        other.modelID = peer.model.id
        other.messages = [Message("Read yesterday's card.",role:.user)]
        peer.state.chats.append(other)
        if change == .fromIdle { peer.complete("Done.") }
        peer.publish()

        let root = WorkspaceView(canvasWorkspace:peer.workspace,updates:DesktopUpdates(),location:.home,
            page:.chat(peer.chat.id),settings:nil,search:false)
        let host = NSHostingView(rootView:root.frame(width:1060,height:770)
            .desktopWindowStyle().defaultAppStorage(preferences))
        let shell = NSPanel(contentRect:CGRect(x:0,y:0,width:1060,height:770),
            styleMask:[.titled,.nonactivatingPanel],backing:.buffered,defer:false)
        shell.isReleasedWhenClosed = false
        shell.alphaValue = 0
        shell.ignoresMouseEvents = true
        shell.contentView = host
        shell.orderBack(nil)
        defer { shell.close() }
        func wait(_ ready:() -> Bool, at location:Testing.SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<60 {
                try await Task.sleep(for:.milliseconds(60))
                host.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            try #require(ready(),sourceLocation:location)
        }
        func editor(in node:NSView) -> ComposerTextView? {
            if let field = node as? ComposerTextView { return field }
            for child in node.subviews { if let field = editor(in:child) { return field } }
            return nil
        }
        // Request this process's accessibility tree explicitly, even when this
        // test runs in isolation before any other native timeline fixture.
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        func choose(_ chat:Chat, at location:Testing.SourceLocation = #_sourceLocation) async throws {
            try await wait({
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                _ = host.accessibilityHitTest(shell.convertPoint(toScreen:.init(x:20,y:20)))
                return element(in:host) {
                    labels($0).contains(chat.title) && $0.accessibilityPerformPress?() == true
                }
            }, at:location)
        }
        try await wait { editor(in:host) != nil }
        let field = try #require(editor(in:host))
        let draft = "Preserve the current notes."
        field.insertText(draft,replacementRange:NSRange(location:0,length:0))
        try await wait { field.string == draft }
        try #require(!shell.isKeyWindow && !shell.isMainWindow)
        if change != .lostFollowUp {
            try await choose(other)
            try await wait { editor(in:host)?.string == "" }
            switch change {
            case .replacement, .fromIdle:
                if change == .replacement { peer.complete("Done.") }
                peer.beginNext("Another client started a different task.")
                peer.publish()
            case .nextAttempt:
                peer.state.tasks[0].followUpAttemptID = UUID()
                peer.publish()
            case .finished: peer.complete("Done.")
            case .same, .lostFollowUp: break
            }
            try await choose(peer.chat)
            try await wait { editor(in:host)?.string == draft }
            let restored = try #require(editor(in:host))
            try pressReturn(restored)
            if change == .same {
                try await wait { restored.string.isEmpty && !peer.workspace.isWorking }
                #expect(peer.attempts.map(\.taskID) == [peer.task.id])
            } else {
                try await wait { !peer.workspace.isWorking }
                #expect(peer.attempts.isEmpty)
                #expect(restored.string == draft)
                #expect(peer.workspace.state.chats[0].messages.count == peer.chat.messages.count)
                #expect(peer.cancellations.isEmpty)
                try await wait {
                    element(in:host) {
                        $0.accessibilityIdentifier?() == "chat-draft-retarget" && $0.accessibilityPerformPress?() == true
                    }
                }
                try await wait { !element(in:host) { $0.accessibilityIdentifier?() == "chat-draft-retarget" } }
                #expect(peer.attempts.isEmpty && restored.string == draft)
                try pressReturn(restored)
                try await wait { restored.string.isEmpty && !peer.workspace.isWorking }
                if change == .finished {
                    #expect(peer.attempts.isEmpty)
                    #expect(peer.workspace.state.chats[0].messages.last?.text == draft)
                } else {
                    let recipient = try #require(peer.state.tasks.last)
                    #expect(peer.attempts.map(\.taskID) == [recipient.id])
                    #expect(peer.attempts.first?.attemptID == recipient.followUpAttemptID)
                    #expect(peer.attempts.first?.originMessageID == recipient.inputMessageID)
                }
            }
            return
        }
        peer.loseAcknowledgement = true
        peer.offlineReadback = true
        try pressReturn(field)
        try await wait { peer.readFailures > 0 && !peer.workspace.isWorking }
        peer.workspace.error = nil
        let original = try #require(peer.workspace.pendingFollowUps[peer.chat.id]?.id)
        try await choose(other)
        try await wait { editor(in:host)?.string == "" }
        peer.applySteering(at:0,answer:"Kept the original text.")
        peer.complete("Both notes are unchanged.")
        peer.offlineReadback = false
        try await choose(peer.chat)
        try await wait { editor(in:host)?.string == draft }
        #expect(peer.workspace.pendingFollowUps[peer.chat.id]?.id == original)
        let restored = try #require(editor(in:host))
        try pressReturn(restored)
        try await wait { !peer.workspace.isWorking }
        #expect(restored.string == draft && peer.attempts.count == 1)
        #expect(peer.workspace.state.chats[0].messages.count == 2)
        try await wait {
            element(in:host) {
                $0.accessibilityIdentifier?() == "chat-follow-up-check" && $0.accessibilityPerformPress?() == true
            }
        }
        try await wait { restored.string.isEmpty && peer.workspace.pendingFollowUps[peer.chat.id] == nil }
        #expect(peer.attempts.count == 1)
    }

    private func hasElement(_ id:String, in view:ChatTimelineFixture) -> Bool {
        element(in:view.host) { $0.accessibilityIdentifier?() == id }
    }

    @Test func lostInitialReceiptDoesNotResendAsFollowUp() async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        peer.loseAcknowledgement = true
        peer.offlineReadback = true
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state:peer.state,cursor:peer.cursor,progress:[]), device:peer.device)
            workspace.files.stop()
            let view = ChatTimelineFixture(workspace:workspace,chat:peer.chat)
            defer { view.window.close() }
            try await view.settle { view.find(ComposerTextView.self).count == 1 }
            let draft = "Compare both notes."
            let editor = try await type(draft,in:view)
            try pressReturn(editor)
            try await view.settle { peer.initialSubmissions.count == 1 && peer.readFailures > 0 && !workspace.isWorking }
            #expect(editor.string == draft)
            workspace.error = nil
            peer.offlineReadback = false
            workspace.state = peer.state
            try await view.settle { view.find(SelectionTextView.self).contains { $0.string == draft } }
            let restored = try #require(view.find(ComposerTextView.self).first)
            let pending = try #require(workspace.pendingSubmission(in: peer.chat.id))
            #expect(pending.request == peer.initialSubmissions.first)
            #expect(pending.receipt?.id == peer.task.inputMessageID)
            let active = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                workspaceID: peer.cursor.workspaceID, route: workspace.chatRoutesSeen[peer.chat.id]))
            #expect(await !workspace.sendFollowUp(draft, to: active, mode: .queue))
            workspace.error = nil
            try pressReturn(restored)
            try await view.settle { !workspace.isWorking }
            #expect(restored.string == draft)
            try await view.press("chat-submission-resolve")
            try await view.settle { restored.string.isEmpty && workspace.pendingSubmission(in: peer.chat.id) == nil }
            #expect(peer.initialSubmissions.count == 1)
            #expect(peer.attempts.isEmpty)
            #expect(peer.state.chatFollowUps.isEmpty)
            #expect(peer.state.tasks.count == 1)
        }
    }

    func element(in host:NSView, matching condition:(AnyObject) -> Bool) -> Bool {
        var pending = [host as AnyObject]
        var seen = Set<ObjectIdentifier>()
        while let item = pending.popLast(), seen.count < 1_000 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if condition(item) { return true }
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return false
    }

    enum TextScope: Sendable { case local, cloud, oldHost, missingRoute }

    enum LateChoice: Sendable { case unchanged, replaced, reselected }

    @Test(arguments: [LateChoice.unchanged, .replaced, .reselected])
    func delayedTextReceiptConsumesOnlyItsOwnSelection(_ choice: LateChoice) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.state.tasks = []
        peer.loseAcknowledgement = true
        peer.offlineReadback = true
        peer.contextOptions = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            let chat = peer.chat
            try peer.activateWindow(workspace)
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
            workspace.turnSelections[chat.id] = target.messageOnlySelection(8)
            let view = ChatTimelineFixture(workspace: workspace, chat: chat)
            defer { view.window.close() }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-message-only-review" }
            let editor = try await type("List three colors.", in: view)
            try pressReturn(editor)
            try await view.settle { peer.readFailures > 0 && !workspace.isWorking }
            workspace.error = nil
            peer.offlineReadback = false
            if choice != .unchanged {
                workspace.turnSelections[chat.id] = nil
                var replacement = target.messageOnlySelection(8)
                if choice == .replaced {
                    replacement = target.initialSelection(8)
                    replacement.reference = peer.origin.id
                }
                workspace.turnSelections[chat.id] = replacement
            }
            let expected = ChatReviewBaseline(choice == .unchanged ? nil : workspace.turnSelections[chat.id])
            workspace.state = peer.state
            try await view.press("chat-submission-resolve")
            try await view.settle { workspace.pendingSubmission(in: chat.id) == nil && editor.string.isEmpty }
            #expect(expected.matches(workspace.turnSelections[chat.id]))
            #expect(peer.initialPaths == ["/api/v1/chats/" + chat.id.uuidString + "/message-only"])
            #expect(peer.attempts.isEmpty)
        }
    }

    @Test func hostRestartPreservesOnlyTheTextRestriction() async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.state.tasks = []
        let chat = peer.chat
        let next = SyncCursor(workspaceID: peer.cursor.workspaceID, generation: UUID(), position: 0)
        peer.waitForRestart = true
        peer.contextOptions = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            let old = workspace.connectionRevision
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
            let choice = target.messageOnlySelection(8)
            workspace.turnSelections[chat.id] = choice
            var additional = target.initialSelection(8)
            additional.lookup = true
            workspace.turnSelections[UUID()] = additional
            let view = ChatTimelineFixture(workspace: workspace, chat: chat)
            defer { view.window.close() }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-message-only-review" }
            let editor = try await type("List three rivers.", in: view)
            try await view.settle { peer.resumeChanges != nil && workspace.chatRoutesSeen[chat.id] == target.route }
            peer.waitForRestart = false
            peer.restart = SyncBootstrap(state: peer.state, cursor: next, progress: [])
            try peer.resumeChanges?()
            peer.resumeChanges = nil
            try await view.settle { workspace.connectionRevision > old }
            #expect(workspace.connectionRevision > old && peer.restart == nil)
            #expect(workspace.turnSelections.count == 1)
            #expect(ChatReviewBaseline(choice).matches(workspace.turnSelections[chat.id]))
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-message-only-review" }
            #expect(editor.string == "List three rivers.")
            try pressReturn(editor)
            try await view.settle { !workspace.isWorking }
            #expect(peer.initialPaths == ["/api/v1/chats/" + chat.id.uuidString + "/message-only"])
            #expect(editor.string.isEmpty)
        }
    }

    @Test(arguments: [TextScope.local, .cloud, .oldHost, .missingRoute])
    func retainedMessageOnlySubmission(_ scope: TextScope) async throws {
        struct Submission: Decodable {
            var text: String
            var approveCloud: Bool
            var cloudPreferenceRevision: Int?
            var selection: TurnSelection
        }
        let peer = try FollowWindowPeer(cloud: scope == .cloud)
        defer { peer.close() }
        peer.state.tasks = []
        peer.state.settings.preference = "Style marker XF21"
        peer.state.settings.preferenceRevision = 9
        peer.contextOptions = ContextOptions(revision: 8, items: [], supportsMessageOnly: scope == .oldHost ? nil : true)
        peer.missingMessageOnlyRoute = scope == .missingRoute
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let chat = peer.chat
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
            // A retained text-only selection must never fall back to a normal send.
            workspace.turnSelections[chat.id] = target.messageOnlySelection(8)
            let view = ChatTimelineFixture(workspace: workspace, chat: chat)
            defer { view.window.close() }
            try await view.settle { view.find(ComposerTextView.self).count == 1 }
            let text = "What is the capital of France?"
            let editor = try await type(text, in: view)
            if scope == .oldHost {
                try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-review-invalid-sources" }
                try pressReturn(editor)
                try await view.settle()
                #expect(peer.initialPaths.isEmpty && editor.string == text)
                #expect(ChatReviewBaseline(target.messageOnlySelection(8)).matches(workspace.turnSelections[chat.id]))
                return
            }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-message-only-review" }
            let staged = try #require(workspace.turnSelections[chat.id])
            #expect(staged.messageOnly == true && staged.compatibleWithMessageOnly)
            try pressReturn(editor)
            try await view.settle { !workspace.isWorking && !peer.initialPaths.isEmpty }
            #expect(peer.initialPaths == ["/api/v1/chats/" + chat.id.uuidString + "/message-only"])
            let body = try #require(peer.initialBodies.first)
            let sent = try AppJSON.decoder().decode(Submission.self, from: body)
            #expect(sent.text == text && sent.approveCloud == (scope == .cloud))
            #expect(sent.cloudPreferenceRevision == nil && sent.selection.preferenceRevision == 9)
            #expect(ChatReviewBaseline(target.messageOnlySelection(8)).matches(sent.selection))
            #expect(!String(decoding: body, as: UTF8.self).contains("XF21"))
            if scope == .missingRoute {
                #expect(editor.string == text && workspace.turnSelections[chat.id]?.messageOnly == true)
                #expect(workspace.error == L10n.text("This host cannot guarantee a reply limited to this message."))
            } else {
                try await view.settle { workspace.turnSelections[chat.id] == nil && editor.string.isEmpty }
            }
        }
    }

    @Test func uncertainReceiptCannotBecomeANewTurnAfterRemount() async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        for action in ["check","discard","retry"] {
            let suite = "AidesDesktopTests.follow-up-pending." + UUID().uuidString
            let prefs = try #require(UserDefaults(suiteName:suite))
            defer { prefs.removePersistentDomain(forName:suite) }
            let peer = try FollowWindowPeer()
            defer { peer.close() }
            let draft = "Keep both dates."
            let before = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,windowPreferences:prefs)
            do {
                defer { before.window.close() }
                try await before.settle { before.find(ComposerTextView.self).count == 1 }
                let editor = try await type(draft,in:before)
                peer.dropBeforeDelivery = action == "retry"
                peer.loseAcknowledgement = !peer.dropBeforeDelivery
                peer.offlineReadback = true
                try pressReturn(editor)
                try await before.settle { peer.attempts.count == 1 && peer.readFailures > 0 && !peer.workspace.isWorking }
                try await before.waitForElement { $0.accessibilityIdentifier?() == "chat-follow-up-check" }
                #expect(!hasElement("chat-follow-up-rejected",in:before))
                #expect(peer.workspace.pendingFollowUps[peer.chat.id]?.id == peer.attempts[0].requestID)
                #expect(editor.string == draft)
                try capture(before,"delivery-pending")
            }
            peer.workspace.error = nil
            peer.offlineReadback = false
            if action != "retry" {
                try #require(peer.state.chatFollowUps.count == 1)
                peer.applySteering(at:0,answer:"Both dates were verified.")
                peer.complete("The dates agree.")
            }
            let after = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,windowPreferences:prefs)
            defer { after.window.close() }
            try await after.settle { after.find(ComposerTextView.self).count == 1 }
            let editor = try await type(draft,in:after)
            try pressReturn(editor)
            try await after.settle()
            #expect(peer.attempts.count == 1)
            #expect(editor.string == draft)
            #expect(peer.workspace.state.chats[0].messages.count == peer.chat.messages.count)
            if action == "discard" { _ = try await type("Draft for a different day.",in:after) }
            try await after.press("chat-follow-up-" + action)
            let expected = action == "discard" ? "Draft for a different day." : ""
            try await after.settle { editor.string == expected && !peer.workspace.isWorking }
            #expect(!hasElement("chat-follow-up-check",in:after))
            #expect(peer.attempts.count == (action == "retry" ? 2 : 1))
            #expect(Set(peer.attempts.map(\.requestID)).count == 1)
            #expect(peer.state.chatFollowUps.count == 1)
        }
    }

    @Test func cloudTransmissionRequiresTheReviewedPayloadAndRoute() async throws {
        let peer = try FollowWindowPeer(cloud:true)
        defer { peer.close() }
        let workspace = peer.workspace
        let target = try #require(ChatFollowUpTarget(task:peer.task,chat:peer.chat,state:peer.state,
            workspaceID:workspace.currentWorkspaceID,route:ChatModelRoute(peer.model,in:peer.state)))
        let text = "Compare only the dates."
        let session = try #require(ChatSession(workspace))
        let review = try #require(ChatFollowUpReview(target:target,mode:.steer,text:text,session:session))
        #expect(await !workspace.sendFollowUp(text,to:target,mode:.steer))
        #expect(await !workspace.sendFollowUp(text,to:target,mode:.queue,review:review))
        #expect(await !workspace.sendFollowUp("Compare names too.",to:target,mode:.steer,review:review))
        workspace.state.settings.preferenceRevision += 1
        #expect(await !workspace.sendFollowUp(text,to:target,mode:.steer,review:review))
        #expect(peer.attempts.isEmpty)

        workspace.state = peer.state
        #expect(await workspace.sendFollowUp(text,to:target,mode:.steer,review:review))
        #expect(await !workspace.sendFollowUp(text,to:target,mode:.steer,review:review))
        #expect(await !workspace.sendFollowUp(text,to:target,mode:.steer))
        try #require(peer.attempts.count == 1)
        #expect(peer.attempts[0].approveCloud)
        #expect(peer.attempts[0].cloudPreferenceRevision == peer.state.settings.preferenceRevision)
        #expect(peer.attempts[0].expectedRoute == target.route)
        let queue = try #require(ChatFollowUpReview(target:target,mode:.queue,text:text,session:session))
        #expect(await workspace.sendFollowUp(text,to:target,mode:.queue,review:queue))
        #expect(peer.attempts.map(\.mode) == [.steer,.queue])
        #expect(peer.state.chatFollowUps.map(\.status) == [.received,.queued])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_RESTART"] != nil))
    func preferredModeSurvivesTestProcessRestart() async throws {
        let args = ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_RESTART"]?.components(separatedBy:":") ?? []
        try #require(args.count == 2 && ["write","read"].contains(args.last ?? ""))
        let suite = "AidesDesktopTests.follow-up-restart." + (try #require(UUID(uuidString:args[0]))).uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        let writer = args[1] == "write"
        if writer { try #require(prefs.persistentDomain(forName:suite)?.isEmpty != false) }
        var keepForReader = false
        defer { if !keepForReader { prefs.removePersistentDomain(forName:suite) } }
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let view = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,windowPreferences:prefs)
        defer { view.window.close() }
        let panel = NSHostingView(rootView:ChatFollowUpSettings().padding().frame(width:720,height:100)
            .background(Color(nsColor:.windowBackgroundColor)).defaultAppStorage(prefs))
        panel.frame = CGRect(x:24,y:24,width:720,height:100)
        view.host.addSubview(panel)
        try await view.settle { view.find(NSSegmentedControl.self).contains { $0.segmentCount == 2 } }
        let control = try #require(view.find(NSSegmentedControl.self).first { $0.segmentCount == 2 })
        let pid = Int(ProcessInfo.processInfo.processIdentifier)
        if writer {
            try #require(control.selectedSegment == 1)
            control.selectedSegment = 0
            try #require(control.sendAction(control.action,to:control.target))
            try await view.settle { prefs.string(forKey:ChatFollowUpMode.preferenceKey) == "queue" }
            prefs.set(pid,forKey:"writer")
            keepForReader = prefs.synchronize()
            #expect(keepForReader)
        } else {
            try #require(prefs.integer(forKey:"writer") > 0 && prefs.integer(forKey:"writer") != pid)
            #expect(control.selectedSegment == 0)
            if let folder = ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_EVIDENCE"] {
                let dir = URL(fileURLWithPath:folder,isDirectory:true)
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                let pixels = try #require(panel.bitmapImageRepForCachingDisplay(in:panel.bounds))
                panel.cacheDisplay(in:panel.bounds,to:pixels)
                let data = try #require(pixels.representation(using:.png,properties:[:]))
                try data.write(to:dir.appendingPathComponent("settings-restored.png"),options:.atomic)
            }
            let editor = try await type("Keep a summary for later.",in:view)
            try pressReturn(editor)
            try await view.settle { peer.attempts.count == 1 && editor.string.isEmpty }
            #expect(peer.attempts.first?.mode == .queue)
        }
    }

    @Test func readingPositionSurvivesSteeringFromAnotherDevice() async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let suite = "AidesDesktopTests.follow-up-reading." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        var earlier = [Message]()
        for n in 1...24 {
            earlier.append(Message("Field note \(n)",role:.user))
            earlier.append(Message("Observation \(n). No changes were made.",role:.assistant))
        }
        peer.state.chats[0].messages.insert(contentsOf:earlier,at:0)
        let oldInput = earlier[earlier.count-2]
        var oldTask = RunSummary(title:"Read a field note",chatID:peer.chat.id,modelID:peer.model.id,
                                 id:earlier[earlier.count-1].id,inputMessageID:oldInput.id)
        oldTask.status = .completed
        oldTask.followUpAttemptID = UUID()
        peer.state.tasks.append(oldTask)
        for n in 1...2 {
            let past = ChatFollowUp(id:UUID(),chatID:peer.chat.id,taskID:oldTask.id,originMessageID:oldInput.id,
                attemptID:oldTask.followUpAttemptID,mode:.steer,text:"Keep note \(n).",sequence:n,
                status:.applied,queuedTaskID:nil)
            peer.state.chatFollowUps.append(past)
        }
        peer.publish()
        let view = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,windowPreferences:prefs)
        defer { view.window.close() }
        func visible(_ text:String) -> SelectionTextView? {
            view.find(SelectionTextView.self).first { !$0.visibleRect.isEmpty && $0.string == text }
        }
        try await view.settle { visible(peer.origin.text) != nil }
        for _ in 0..<6 where visible(peer.origin.text) != nil {
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-timeline-rail" && $0.accessibilityPerformDecrement?() == true
            }
            try await Task.sleep(for:.milliseconds(230))
        }
        try await view.settle { visible(peer.origin.text) == nil }
        let first = try #require(view.find(SelectionTextView.self).first {
            !$0.visibleRect.isEmpty && $0.string.hasPrefix("Observation")
        })
        let reading = first.string
        let selection = NSRange(location:0,length:6)
        first.setSelectedRange(selection)
        let question = "What was verified?"
        let item = ChatFollowUp(id:UUID(),chatID:peer.chat.id,taskID:peer.task.id,originMessageID:peer.origin.id,
            attemptID:peer.task.followUpAttemptID,mode:.steer,text:question,sequence:1,
            status:.received,queuedTaskID:nil)
        peer.state.chatFollowUps.append(item)
        peer.publish()
        try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-new-below" }
        peer.applySteering(at:2,answer:"The dates match.")
        try await view.settle()
        #expect(visible(reading)?.selectedRange() == selection)
        #expect(visible(question) == nil)
        try capture(view,"older-selection")
        try await view.press("chat-new-below")
        try await view.settle { visible(question) != nil && visible("The dates match.") != nil }
        #expect(peer.attempts.isEmpty && peer.cancellations.isEmpty)
    }

    private func capture(_ fixture:ChatTimelineFixture, _ name:String) throws {
        guard let folder = ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_EVIDENCE"] else { return }
        try fixture.capture(to:URL(fileURLWithPath:folder, isDirectory:true).appendingPathComponent(name+".png"))
    }

    private func settings(in view:ChatTimelineFixture, name:String, preferences:UserDefaults,
                          width:CGFloat) async throws {
        guard let folder = ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_EVIDENCE"] else { return }
        let root = GeneralSettingsView().frame(width:width,height:296)
            .background(Color(nsColor:.windowBackgroundColor)).defaultAppStorage(preferences)
        let panel = NSHostingView(rootView:root)
        panel.frame = CGRect(x:0,y:0,width:width,height:296)
        view.host.addSubview(panel)
        defer { panel.removeFromSuperview() }
        try await view.settle { view.find(NSSegmentedControl.self).contains { $0.segmentCount == 2 } }
        let pixels = try #require(panel.bitmapImageRepForCachingDisplay(in:panel.bounds))
        panel.cacheDisplay(in:panel.bounds,to:pixels)
        let data = try #require(pixels.representation(using:.png,properties:[:]))
        try data.write(to:URL(fileURLWithPath:folder,isDirectory:true)
            .appendingPathComponent(name+"-settings.png"),options:.atomic)
    }

    func type(_ text:String, in fixture:ChatTimelineFixture) async throws -> ComposerTextView {
        let field = try #require(fixture.find(ComposerTextView.self).first)
        try #require(fixture.window.makeFirstResponder(field))
        field.insertText(text,replacementRange:NSRange(location:0, length:field.string.utf16.count))
        try await fixture.settle { field.string == text }
        return field
    }

    @Test func defaultAndAlternateReachTheRightRun() async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        for mode in [ChatFollowUpMode.steer, .queue] {
            let suite = "AidesDesktopTests.follow-up." + UUID().uuidString
            let prefs = try #require(UserDefaults(suiteName:suite))
            defer { prefs.removePersistentDomain(forName:suite) }
            let zh = mode == .steer
            let locale = DesktopLocalization(preferences:prefs)
            locale.language = zh ? .simplifiedChinese : .english
            // Deferred AppKit rows can render outside the task-local scope.
            // This temporary argument domain belongs to this test process.
            let process = UserDefaults.standard
            let domain = UserDefaults.argumentDomain
            let previous = process.volatileDomain(forName:domain)
            defer { process.setVolatileDomain(previous,forName:domain) }
            var overrides = previous
            overrides["aides.language"] = locale.language.rawValue
            process.setVolatileDomain(overrides,forName:domain)
            prefs.set(zh ? "dark" : "light",forKey:"aides.appearance")
            if !zh { prefs.set(mode.rawValue,forKey:ChatFollowUpMode.preferenceKey) }
            try await DesktopLocalization.$shared.withValue(locale) {
                let peer = try FollowWindowPeer()
                defer { peer.close() }
                if zh {
                    peer.state.tasks[0].status = .waiting
                    peer.state.tasks[0].projectEditReview = true
                    peer.publish()
                }
                let prefix = zh ? "zh-dark" : "en-light"
                let window = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,
                    width:zh ? 462 : 880,height:810,windowPreferences:prefs)
                do {
                    defer { window.window.close() }
                    try await window.settle { window.find(ComposerTextView.self).count == 1 }
                    try capture(window,prefix+"-1-initial")
                    let texts = zh ? ["已核对到哪一步？","根据结果列出摘要。","只读，不修改任何文件。"]
                                   : ["Summarize the comparison.","Quick question: Which weekday comes after Tuesday? Then continue.","List the dates."]
                    for (i, text) in texts.enumerated() {
                        let editor = try await type(text,in:window)
                        if i == 0 {
                            try await window.waitForElement {
                                $0.accessibilityIdentifier?() == "chat-follow-up-send" && $0.isAccessibilityEnabled?() == true
                            }
                            try capture(window,prefix+"-send")
                        }
                        try pressReturn(editor,flags:i == 1 ? .command : [])
                        try await window.settle {
                            peer.attempts.count == i+1 && editor.string.isEmpty && !peer.workspace.isWorking
                        }
                        #expect(peer.attempts[i].text == text)
                        #expect(peer.attempts[i].taskID == peer.task.id)
                        #expect(peer.attempts[i].mode == (i == 1 ? mode.other : mode))
                        if i == 0 { try capture(window,prefix+"-2-received") }
                    }
                    try await window.press("chat-follow-up-queue")
                    let last = try #require(peer.state.chatFollowUps.last)
                    try await window.settle()
                    try capture(window,prefix+"-3-pending")
                    let i = try #require(peer.state.chatFollowUps.firstIndex { $0.mode == .steer })
                    let id = peer.state.chatFollowUps[i].id.uuidString
                    let answer = zh ? "你发来消息时，任务正在等待批准。" : "Wednesday."
                    if zh {
                        #expect(peer.task.status == .waiting)
                        let event = TaskProgress(workspaceID:peer.cursor.workspaceID,taskID:peer.task.id,
                            chatID:peer.chat.id,originMessageID:peer.origin.id,attemptID:peer.task.followUpAttemptID,
                            sequence:1,status:.waiting,phase:.waiting,verified:0,missing:0,date:.now)
                        peer.state.chatFollowUps[i].progress = event
                        peer.state.chatFollowUps[i].answer = answer
                        peer.publish()
                        try await window.settle { window.find(SelectionTextView.self).contains { $0.string == answer } }
                        #expect(!hasElement("chat-steer-continued-" + id,in:window))
                        try capture(window,prefix+"-3-approval")
                    }
                    peer.applySteering(at:i,answer:answer)
                    try await window.waitForElement { $0.accessibilityIdentifier?() == "chat-steer-continued-" + id }
                    try await window.settle { window.find(SelectionTextView.self).contains { $0.string == answer } }
                    try capture(window,prefix+"-4-applied")
                    #expect(peer.cancellations.isEmpty)
                    let final = zh ? "核对完成。两条记录均为周三。" : "Both notes are dated Wednesday."
                    // Another chat holds the executor after this parent ends.
                    var room = Chat(title:"Another chat",role:.task)
                    room.messages = [Message("Open the next file.",role:.user)]
                    var busy = RunSummary(title:"Other task",chatID:room.id,inputMessageID:room.messages.first?.id)
                    busy.status = .running
                    peer.state.chats.append(room)
                    peer.state.tasks.append(busy)
                    peer.complete(final)
                    try await window.settle { window.find(SelectionTextView.self).contains { $0.string == final } }
                    try capture(window,prefix+"-5-delivered")
                    let head = try #require(peer.state.chatFollowUps.first { $0.status == .queued })
                    let withdrawal = "chat-follow-up-withdraw-" + head.id.uuidString
                    let waiting = zh ? "等待处理下一条消息。" : "Waiting to process the next queued message."
                    for expanded in [true, false] {
                        if !expanded { try await window.press("chat-follow-up-queue") }
                        try await window.settle { hasElement(withdrawal, in: window) == expanded }
                        #expect(element(in: window.host) {
                            $0.accessibilityIdentifier?() == "chat-follow-up-waiting" && labels($0).contains(waiting)
                        })
                    }
                    #expect(!hasElement("chat-follow-up-stop",in:window))
                    if last.mode == .queue {
                        try await window.press("chat-follow-up-queue")
                        try await window.press("chat-follow-up-withdraw-" + last.id.uuidString)
                        try await window.settle { peer.withdrawals == [last.id] && !peer.workspace.isWorking }
                        #expect(peer.state.tasks.last?.status == .running && peer.cancellations.isEmpty)
                    }
                    let held = try await type("Save this as a draft.",in:window)
                    try pressReturn(held)
                    try await window.settle()
                    #expect(held.string == "Save this as a draft." && peer.attempts.count == 3)
                    #expect(peer.workspace.state.chats[0].messages.count == 2)
                }
                // A newly mounted conversation must project one ordered copy
                // of the host's snapshots even when the queued task has started.
                let queued = try #require(peer.state.chatFollowUps.firstIndex { $0.status == .queued })
                let other = peer.state.tasks.count - 1
                peer.state.tasks[other].status = .completed
                try peer.startQueue(at:queued)
                let reopenedPreferences = try #require(UserDefaults(suiteName:suite))
                let restored = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,
                    width:zh ? 870 : 485,height:870,windowPreferences:reopenedPreferences)
                defer { restored.window.close() }
                let question = try #require(peer.state.chatFollowUps.first { $0.mode == .steer })
                let reply = try #require(question.answer)
                let ordered = [question.text,reply,peer.chat.messages[1].text,peer.chat.messages[2].text]
                try await restored.settle {
                    let rows = restored.find(SelectionTextView.self).filter { ordered.contains($0.string) }
                    let topDown = rows.sorted { $0.convert($0.bounds,to:nil).midY > $1.convert($1.bounds,to:nil).midY }
                    return topDown.map(\.string) == ordered
                }
                try capture(restored,prefix+"-6-restored")
                try await restored.waitForElement { $0.accessibilityIdentifier?() == "chat-follow-up-send" }
                #expect(peer.attempts.count == 3)
                #expect((prefs.string(forKey:ChatFollowUpMode.preferenceKey) ?? "steer") == mode.rawValue)
                try await settings(in:restored,name:prefix,preferences:prefs,width:zh ? 720 : 475)
            }
        }
    }

    // Static SwiftUI text may expose its contents as AXValue with no AXLabel.
    private func labels(_ node:AnyObject) -> [String] {
        [node.accessibilityLabel?(),node.accessibilityTitle?(),
         (node.accessibilityValue?() as Any?) as? String].compactMap { $0 }
    }

    private func verifyRejection(_ message:String, in view:ChatTimelineFixture) async throws {
        let expected = L10n.lookup(message)
        let uncertain = L10n.lookup("Delivery unconfirmed. Check the conversation before sending again.")
        var visible = [String]()
        try await view.waitForElement { item in
            guard item.accessibilityIdentifier?() == "chat-follow-up-rejected" else { return false }
            visible = labels(item)
            return true
        }
        #expect(visible.contains(expected))
        #expect(!hasElement("chat-follow-up-check",in:view))
        #expect(!element(in:view.host) { labels($0).contains(uncertain) })
    }

    @Test(arguments:[
        "Queue the separate question or send it when this task finishes.",
        "The last reply is in progress. Queue this message or send it after the task finishes."
    ])
    func rejectedSecondQuestionCanBeQueuedExplicitly(_ reason:String) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let suite = "AidesDesktopTests.follow-up-conflict." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let view = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,windowPreferences:prefs)
        defer { view.window.close() }
        try await view.settle { view.find(ComposerTextView.self).count == 1 }
        let first = try await type("Quick question: Which day follows Tuesday?",in:view)
        try pressReturn(first)
        try await view.settle { peer.state.chatFollowUps.count == 1 && first.string.isEmpty }
        peer.applySteering(at:0,answer:"Wednesday.")
        let original = peer.state.chatFollowUps[0]
        let draft = "Quick question: Which month follows March?"
        let editor = try await type(draft,in:view)
        peer.conflictReason = reason
        peer.rejectOnce = true
        try pressReturn(editor)
        try await view.settle { peer.attempts.count == 2 && !peer.workspace.isWorking }
        if reason.hasPrefix("Queue") { try capture(view,"second-question-rejected") }
        try await verifyRejection(reason,in:view)
        #expect(peer.workspace.pendingFollowUps[peer.chat.id] == nil)
        #expect(editor.string == draft && peer.state.chatFollowUps == [original])
        #expect(peer.task.status == .running && peer.state.tasks.count == 1)
        #expect(peer.workspace.error == nil)
        try pressReturn(editor,flags:.command)
        try await view.settle { peer.attempts.count == 3 && editor.string.isEmpty && !peer.workspace.isWorking }
        #expect(peer.attempts.map(\.mode) == [.steer,.steer,.queue])
        #expect(peer.attempts[1].requestID != peer.attempts[2].requestID)
        #expect(peer.state.chatFollowUps.map(\.status) == [.applied,.queued])
        #expect(peer.state.chatFollowUps.last?.text == draft)
        #expect(!hasElement("chat-follow-up-rejected",in:view))
        #expect(peer.task.status == .running && peer.cancellations.isEmpty)
    }

    @Test func failedOneShotPreservesDraftAndStopIsIndependent() async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let suite = "AidesDesktopTests.follow-up-retry." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let view = ChatTimelineFixture(workspace:peer.workspace,chat:peer.chat,windowPreferences:prefs)
        defer { view.window.close() }
        try await view.settle { view.find(ComposerTextView.self).count == 1 }
        let draft = "Compare locations too."
        let editor = try await type(draft,in:view)
        peer.rejectOnce = true
        try pressReturn(editor,flags:.command)
        try await view.settle { peer.attempts.count == 1 && !peer.workspace.isWorking }
        try await verifyRejection("Message not sent. Your draft was kept.",in:view)
        #expect(peer.workspace.pendingFollowUps[peer.chat.id] == nil)
        #expect(peer.workspace.error != nil)
        #expect(editor.string == draft && peer.state.chatFollowUps.isEmpty)
        peer.workspace.error = nil
        peer.workspace.connectionError = "Disconnected"
        try await view.settle()
        try pressReturn(editor)
        try await view.settle()
        #expect(peer.attempts.count == 1 && editor.string == draft)
        peer.workspace.connectionError = nil
        try await view.settle()
        try pressReturn(editor)
        try await view.settle { peer.attempts.count == 2 && editor.string.isEmpty }
        #expect(peer.attempts.map(\.mode) == [.queue,.steer])
        _ = try await type("Keep a separate summary.",in:view)
        try await view.press("chat-follow-up-alternate")
        try await view.settle { peer.state.chatFollowUps.count == 2 && !peer.workspace.isWorking }
        #expect(peer.cancellations.isEmpty)
        try await view.press("chat-follow-up-stop")
        try await view.settle { peer.cancellations == [peer.task.id] && !peer.workspace.isWorking }
        #expect(peer.state.chatFollowUps.last?.status == .queued)
        #expect(peer.state.tasks.last?.status == .queued)
    }

    func pressReturn(_ field: ComposerTextView, flags: NSEvent.ModifierFlags = [],
                             repeated: Bool = false) throws {
        let window = try #require(field.window)
        try #require(window.makeFirstResponder(field))
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: repeated, keyCode: 36))
        if flags.contains(.command), window.performKeyEquivalent(with:key) { return }
        window.sendEvent(key)
    }

    @Test func nativeEditorProtectsCompositionAndLineBreaks() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x:0,y:0,width:400,height:125),
                              styleMask:[.titled], backing:.buffered, defer:false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer { window.close() }
        var text = ""
        var sends = [String]()
        let focus = ChatComposerFocus()
        let input = ChatComposerInput(text:.init(get:{text},set:{text = $0}),placeholder:"Follow up",fontSize:16,
            send:{ sends.append("regular") }, sendAlternate:{ sends.append("alternate") }, focus:focus)
        let host = NSHostingView(rootView:input.frame(width:400,height:125))
        window.contentView = host
        window.orderBack(nil)
        try await Task.sleep(for:.milliseconds(80))
        host.layoutSubtreeIfNeeded()
        let field = try #require(focus.field)
        try #require(window.makeFirstResponder(field))

        // Exercise the real marked range and NSTextInputClient delegate
        // without changing the system keyboard layout or input source.
        let replace = NSRange(location:NSNotFound,length:0)
        field.setMarkedText("zhidu",selectedRange:NSRange(location:5,length:0),replacementRange:replace)
        try #require(field.hasMarkedText())
        let coordinator = try #require(field.delegate as? ChatComposerInput.Coordinator)
        #expect(!coordinator.textView(field,doCommandBy:#selector(NSResponder.insertNewline(_:))))
        #expect(sends.isEmpty)
        field.insertText("只读",replacementRange:replace)
        try #require(!field.hasMarkedText() && text == "只读")
        try pressReturn(field,flags:.shift)
        #expect(sends.isEmpty && text == "只读\n")
        field.insertText("Continue",replacementRange:replace)
        try pressReturn(field)
        try pressReturn(field,repeated:true)
        try pressReturn(field,flags:.command)
        try pressReturn(field,flags:.command,repeated:true)
        try pressReturn(field)
        #expect(sends == ["regular","alternate","regular"])
        #expect(text == "只读\nContinue")
    }

    @Test func receiptReadbackDoesNotRetargetOrRedeliver() async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let workspace = peer.workspace
        let target = try #require(ChatFollowUpTarget(task:peer.task,chat:peer.chat,state:peer.state,
            workspaceID:workspace.currentWorkspaceID, route:ChatModelRoute(peer.model,in:peer.state)))

        peer.loseAcknowledgement = true
        #expect(await workspace.sendFollowUp("Where are we?",to:target,mode:.steer))
        #expect(peer.attempts.count == 1)
        #expect(workspace.state.chatFollowUps.map(\.status) == [.received])

        peer.rejectOnce = true
        #expect(await !workspace.sendFollowUp("Write the summary",to:target,mode:.queue))
        #expect(workspace.state.chatFollowUps.count == 1)
        #expect(await workspace.sendFollowUp("Write the summary",to:target,mode:.queue))
        #expect(peer.attempts.map(\.mode) == [.steer,.queue,.queue])
        let queued = try #require(workspace.state.chatFollowUps.last)
        await workspace.withdrawFollowUp(queued)
        await workspace.withdrawFollowUp(queued)
        #expect(peer.withdrawals == [queued.id])
        #expect(peer.cancellations.isEmpty)
        #expect(workspace.state.tasks.first?.status == .running)

        workspace.state.tasks[0].followUpAttemptID = UUID()
        #expect(await !workspace.sendFollowUp("Late",to:target,mode:.steer))
        workspace.state = peer.state
        workspace.state.supportsChatFollowUps = false
        #expect(await !workspace.sendFollowUp("Legacy",to:target,mode:.queue))
        #expect(peer.attempts.count == 3)
    }
}

/// This is a scripted desktop peer, not a second implementation of the
/// scheduler. Only address this test's URLProtocol, even for a retry.
@MainActor final class FollowWindowPeer {
    let cursor = SyncCursor(workspaceID:UUID(),generation:UUID(),position:0)
    let device = UUID()
    let origin = Message("Compare the two field notes. Verify the dates before summarizing.",role:.user)
    var model = ModelProfile(name:"Test model",kind:.mock,endpoint:"",model:"context-fixture")
    let workspace = Workspace(preview:true)
    let session: URLSession
    var state = AppState()
    var attempts = [ChatFollowUpRequest]()
    var componentRequest: ((ComponentClient.Payload) throws -> ComponentJSON)?
    var acceptsChatCreation = false
    var chatCreations = [Data]()
    var initialSubmissions = [UUID]()
    var initialBodies = [Data]()
    var initialPaths = [String]()
    var contextOptions: ContextOptions?
    var contextRequests = 0
    var referencePreviews = [UUID]()
    var restart: SyncBootstrap?
    var waitForRestart = false
    var resumeChanges: (@MainActor () throws -> Void)?
    var missingMessageOnlyRoute = false
    var initialRejection: Int?
    var preferredNameResponse = 200
    var holdNamePreview = false
    var resumeNamePreview: (@MainActor () throws -> Void)?
    var cancellations = [UUID]()
    var withdrawals = [UUID]()
    var rejectOnce = false
    var conflictReason = "Review the target."
    var loseAcknowledgement = false
    var dropBeforeDelivery = false
    var offlineReadback = false
    var readFailures = 0
    var chat: Chat { state.chats[0] }
    var task: RunSummary { state.tasks[0] }

    init(cloud:Bool = false) throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FollowWindowTransport.self]
        config.urlCache = nil
        let transport = URLSession(configuration:config)
        session = transport
        let peer = try ServerClient.$testSession.withValue(transport) {
            try ServerClient(endpoint:ServerEndpoint("http://127.0.0.1:51439"),
                credential:.init(token:"synthetic",deviceID:device),requests:ConnectionRequests(revoked:{}))
        }
        workspace.previewPeer(peer,cursor:cursor)
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.supportsChatFollowUps = true
        if cloud {
            let connection = CloudPreviewData.save(.openAIKey,to:&state)
            try #require(state.enableCloudConnection(connection) == true)
            model = try #require(state.chatModels.first { !$0.kind.isLocal })
        } else { state.models = [model] }
        var room = Chat(title:"Field notes",role:.task)
        room.modelID = model.id
        room.messages = [origin]
        var parent = RunSummary(title:"Compare notes",chatID:room.id,modelID:model.id,inputMessageID:origin.id)
        parent.status = .running
        parent.followUpAttemptID = UUID()
        state.chats = [room]
        state.tasks = [parent]
        workspace.state = state
        FollowWindowTransport.peer = self
    }

    // The source bar loads from SwiftUI tasks, which need not
    // inherit testSession. The loopback fixture retains the URLProtocol
    // session for those tasks, with no socket or device service.
    func activateWindow(_ target: Workspace) throws {
        let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:51439"),
            credential: .init(token: "synthetic", deviceID: device))
        try target.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: []), using: client, local: false)
    }

    func publish() {
        state.revision += 1
        workspace.state = state
    }

    func applySteering(at row:Int, answer:String) {
        let event = TaskProgress(workspaceID:cursor.workspaceID, taskID:task.id, chatID:chat.id,
            originMessageID:origin.id, attemptID:task.followUpAttemptID, sequence:2, status:.running,
            phase:.verified, verified:1, missing:0, date:.now)
        state.tasks[0].status = .running
        state.tasks[0].projectEditReview = nil
        for i in state.chatFollowUps.indices where state.chatFollowUps[i].mode == .steer {
            state.chatFollowUps[i].status = .applied
        }
        if state.chatFollowUps[row].progress == nil { state.chatFollowUps[row].progress = event }
        state.chatFollowUps[row].answer = answer
        state.chatFollowUps[row].continued = true
        publish()
    }

    func complete(_ final:String) {
        let delivery = Message(final,role:.assistant,id:task.id)
        state.tasks[0].status = .completed
        state.chats[0].messages.append(delivery)
        publish()
    }

    func beginNext(_ text:String, messageID: UUID = UUID()) {
        state.chats[0].messages.append(Message(text,role:.user,id:messageID))
        var next = RunSummary(title:"New task",chatID:chat.id,modelID:model.id,inputMessageID:messageID)
        next.status = .running
        next.followUpAttemptID = UUID()
        state.tasks.append(next)
    }

    func startQueue(at row:Int) throws {
        let queued = state.chatFollowUps[row]
        let i = try #require(state.tasks.firstIndex { $0.id == queued.queuedTaskID })
        state.tasks[i].status = .running
        state.tasks[i].followUpAttemptID = UUID()
        state.chatFollowUps[row].status = .started
        state.chats[0].messages.append(Message(queued.text,role:.user,id:queued.id))
        publish()
    }

    func close() {
        resumeChanges = nil
        FollowWindowTransport.peer = nil
        session.invalidateAndCancel()
    }

    func receive(_ command: ChatFollowUpRequest) throws -> Int {
        attempts.append(command)
        guard let task = state.tasks.first(where: { $0.chatID == chat.id && [.running, .queued, .waiting].contains($0.status) })
        else { return 409 }
        guard command.workspaceID == cursor.workspaceID, command.taskID == task.id,
              command.attemptID == task.followUpAttemptID, command.chatID == chat.id,
              command.originMessageID == task.inputMessageID, command.expectedRoute.modelID == model.id,
              command.approveCloud == !model.kind.isLocal,
              command.cloudPreferenceRevision == (model.kind.isLocal ? nil : state.settings.preferenceRevision)
        else { return 409 }
        if rejectOnce { rejectOnce = false; return 409 }
        if dropBeforeDelivery {
            dropBeforeDelivery = false
            throw URLError(.notConnectedToInternet)
        }
        let id = ChatSubmission.messageID(device:device,chat:chat.id,request:command.requestID)
        if !state.chatFollowUps.contains(where: { $0.id == id }) {
            let child = command.mode == .queue ? UUID() : nil
            let receipt = ChatFollowUp(id:id,chatID:chat.id,taskID:task.id,originMessageID:command.originMessageID,
                attemptID:task.followUpAttemptID,mode:command.mode,text:command.text,
                sequence:state.chatFollowUps.count+1,status:child == nil ? .received : .queued,queuedTaskID:child)
            if let child {
                let next = RunSummary(title:"Next",chatID:chat.id,modelID:model.id,id:child,inputMessageID:id)
                state.tasks.append(next)
            }
            state.chatFollowUps.append(receipt)
            state.revision += 1
        }
        if loseAcknowledgement {
            loseAcknowledgement = false
            throw URLError(.networkConnectionLost)
        }
        return 200
    }

    func withdraw(_ input: ChatFollowUpWithdrawal) -> Int {
        guard input.workspaceID == cursor.workspaceID, input.chatID == chat.id, input.taskID == task.id,
              let index = state.chatFollowUps.firstIndex(where: {
                  $0.id == input.id && $0.queuedTaskID == input.queuedTaskID && $0.status == .queued
              }), let row = state.tasks.firstIndex(where:{ $0.id == input.queuedTaskID }) else { return 409 }
        withdrawals.append(input.id)
        state.chatFollowUps[index].status = .withdrawn
        state.tasks[row].status = .cancelled
        state.revision += 1
        return 200
    }
}

/// The route decides the wire format. Downstream assertions inspect the
/// submitted fields only after the peer has checked the outer packet.
func desktopMessagePayload(_ packet: Data, action: String) throws -> Data {
    let fields = try #require(JSONSerialization.jsonObject(with: packet) as? [String: Any])
    if action == "message-only" || action == "withdraw-follow-up" {
        try #require(fields["explicitInput"] == nil)
        return packet
    }
    try #require(Set(fields.keys) == ["explicitInput"])
    let payload = try #require(fields["explicitInput"] as? [String: Any])
    return try JSONSerialization.data(withJSONObject: payload)
}

private final class FollowWindowTransport: URLProtocol, @unchecked Sendable {
    @MainActor static weak var peer: FollowWindowPeer?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Delivery: Sendable {
        let request: FollowWindowTransport
        @MainActor func run() {
            do { try request.deliver() }
            catch { request.client?.urlProtocol(request,didFailWithError:error) }
        }
    }

    override func startLoading() {
        let delivery = Delivery(request:self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() throws {
        guard let peer = Self.peer, let url = request.url,
              (url.host == "127.0.0.1" && url.port == 51439) ||
              url.host?.lowercased() == peer.device.uuidString.lowercased() + ".example.invalid",
              request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic"
        else { throw ServerError.invalidAddress }
        let decoder = AppJSON.decoder()
        var status = 200
        var payload: Data?
        switch (request.httpMethod,url.lastPathComponent) {
        case ("POST", "manage") where url.path == "/api/v1/components/manage" && peer.componentRequest != nil:
            let receive = try #require(peer.componentRequest)
            payload = try AppJSON.encoder().encode(receive(decoder.decode(ComponentClient.Payload.self, from: body())))
        case ("GET", "changes") where peer.waitForRestart:
            peer.resumeChanges = { try self.deliver() }
            return
        case ("GET", "changes") where peer.restart != nil:
            status = 404
        case ("GET", "changes"):
            return
        case ("GET", "bootstrap") where peer.restart != nil:
            payload = try AppJSON.encoder().encode(peer.restart)
            peer.restart = nil
        case ("POST", "chats") where peer.acceptsChatCreation && url.path == "/api/v1/chats":
            struct Opening: Decodable {
                let id: UUID
                let title: String
                let role: String
                let projectID: UUID?
                let areaID: UUID?
                let automaticallyTitle: Bool
            }
            let data = try body()
            peer.chatCreations.append(data)
            let opening = try decoder.decode(Opening.self, from: data)
            guard peer.state.chats.isEmpty, opening.role == "task" else { status = 409; break }
            // Creation commits only the shell. The model belongs to the first accepted message.
            peer.state.chats = [Chat(title: opening.title, role: .task, projectID: opening.projectID,
                                     areaID: opening.areaID, id: opening.id,
                                     awaitsAutomaticTitle: opening.automaticallyTitle ? true : nil)]
            peer.state.revision += 1
        case ("POST","options") where url.path == "/api/v1/context/options":
            guard let options = peer.contextOptions else { throw ServerError.invalidResponse }
            peer.contextRequests += 1
            payload = try AppJSON.encoder().encode(options)
        case ("POST", _) where url.path.hasPrefix("/api/v1/context/preview/"):
            guard let menu = peer.contextOptions, Int(url.lastPathComponent) == menu.revision,
                  let id = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent),
                  let item = menu.items.first(where: { $0.id == id && $0.eligible }) else {
                throw ServerError.invalidResponse
            }
            peer.referencePreviews.append(id)
            payload = try AppJSON.encoder().encode(ContextEvidence("Approved content for " + item.label))
        case ("POST", "preferred-name") where url.path == "/api/v1/about-me/preferred-name":
            if peer.holdNamePreview {
                peer.resumeNamePreview = { [self] in try deliver() }
                return
            }
            let reference = PreferredNameUse(workspace: peer.cursor.workspaceID, device: peer.device,
                                            chat: peer.chat.id, revision: 1, ticket: UUID())
            payload = try AppJSON.encoder().encode(PreferredNamePreview(name: "Clover", use: reference))
        case ("POST", let action) where ["messages", "local-reply", "message-only", "attachment-messages", "selected-messages", "preferred-name"].contains(action)
            && url.deletingLastPathComponent().lastPathComponent == peer.chat.id.uuidString:
            struct Submission: Decodable { let text: String; let requestID: UUID }
            let data = try desktopMessagePayload(body(), action: action)
            let input = try decoder.decode(Submission.self, from:data)
            peer.initialSubmissions.append(input.requestID)
            peer.initialBodies.append(data)
            peer.initialPaths.append(url.path)
            if let rejection = peer.initialRejection { status = rejection; break }
            if action == "preferred-name", peer.preferredNameResponse != 200 { status = peer.preferredNameResponse; break }
            if action == "message-only", peer.missingMessageOnlyRoute { status = 404; break }
            if peer.acceptsChatCreation {
                struct Recipient: Decodable { let modelID: UUID; let expectedRoute: ChatModelRoute }
                let recipient = try decoder.decode(Recipient.self, from: data)
                guard peer.chat.modelID == nil, peer.chat.messages.isEmpty,
                      recipient.modelID == peer.model.id, recipient.expectedRoute == ChatModelRoute(peer.model, in: peer.state)
                else { status = 409; break }
                peer.state.chats[0].modelID = recipient.modelID
            }
            let message = ChatSubmission.messageID(device: peer.device, chat: peer.chat.id, request: input.requestID)
            peer.beginNext(input.text, messageID: message)
            peer.state.revision += 1
            if peer.loseAcknowledgement {
                peer.loseAcknowledgement = false
                throw URLError(.networkConnectionLost)
            }
        case ("GET","state"):
            if peer.offlineReadback {
                peer.readFailures += 1
                throw URLError(.notConnectedToInternet)
            }
        case ("POST","follow-ups") where url.deletingLastPathComponent().lastPathComponent == peer.chat.id.uuidString:
            let data = try desktopMessagePayload(body(), action: url.lastPathComponent)
            status = try peer.receive(decoder.decode(ChatFollowUpRequest.self,from:data))
        case ("POST","withdraw-follow-up"):
            let data = try desktopMessagePayload(body(), action: url.lastPathComponent)
            status = try peer.withdraw(decoder.decode(ChatFollowUpWithdrawal.self,from:data))
        case ("POST","cancel") where url.deletingLastPathComponent().lastPathComponent == peer.task.id.uuidString:
            peer.cancellations.append(peer.task.id)
            peer.state.tasks[0].status = .cancelled
            peer.state.revision += 1
        default:
            // Isolated subscription polls remain pending until fixture teardown.
            if url.host?.hasSuffix(".example.invalid") == true { return }
            throw ServerError.invalidAddress
        }
        let headers = [ChatPresentationProtocol.header:ChatPresentationProtocol.version,
                       ChatPresentationProtocol.turnHeader:ChatPresentationProtocol.turnVersion,
                       ProjectEditProtocol.header:ProjectEditProtocol.version]
        guard let response = HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:headers)
        else { throw ServerError.invalidResponse }
        let data = status == 200 ? try (payload ?? AppJSON.encoder().encode(peer.state)) :
            try JSONSerialization.data(withJSONObject:["error":true,"reason":peer.conflictReason])
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating:0,count:1024)
        while data.count < 8192 {
            let n = stream.read(&buffer,maxLength:1024)
            if n == 0 { return data }
            guard n > 0 else { break }
            data.append(contentsOf:buffer.prefix(n))
        }
        throw ServerError.invalidResponse
    }
}
#endif
