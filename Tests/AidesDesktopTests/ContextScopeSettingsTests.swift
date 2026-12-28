import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ContextScopeSettingsTests {
    @Test func selectingACloudComponentCannotGrantBroaderLookupImplicitly() throws {
        let workspace = Workspace(preview: true)
        let cloud = try #require(workspace.state.chatModels.first { !$0.kind.isLocal })
        let chat = Chat(title: "Review", role: .task, areaID: UUID())
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: cloud))
        let tool = TurnOption(UUID(), .progress, "List", "", eligible: true)
        let offered = ContextOptions(revision: 1, items: [tool])
        var selection = target.initialSelection(1)
        #expect(!tool.canChoose(local: false, preview: "Read rows", selection: selection))
        #expect(tool.canChoose(local: true, preview: nil, selection: selection))
        selection.lookup = true
        #expect(tool.canChoose(local: false, preview: "Read rows", selection: selection))
        selection.approved = [tool.id]
        #expect(target.accepts(selection, in: offered))
        selection.lookup = false
        #expect(!target.accepts(selection, in: offered))
        selection.remove(tool.id)
        #expect(target.accepts(selection, in: offered))
    }

    @Test func credentialLabelsNeverBecomeSearchMatchesOrManualMessagePreviews() {
        let raw = "token=synthetic-only"
        let choice = TurnOption(UUID(), .reference, raw, "", eligible: false)
        let source = ContextCitation(id: "R1", kind: .reference, location: .init(choice.id), label: raw)
        #expect(!ChatCitation.caption(source, chinese: true).contains("synthetic"))
        #expect(ChatReviewOptions.visible([choice], search: "synthetic", requested: nil, approved: []).isEmpty)
        #expect(!ChatTurnSources.mayReference(Message(raw, role: .user)))
        let area = Area(name: raw, icon: .book, sortOrder: 0)
        let chat = Chat(title: raw, role: .task, areaID: area.id)
        var state = AppState()
        state.areas = [area]
        state.chats = [chat]
        #expect(!ChatReferenceNames(state).title(chat).contains("synthetic"))
    }

    @Test func hierarchyFollowsActualOwnerAndNeverBorrowsAnAreaForLegacyProjects() {
        let area = Area(name: "Print", icon: .book, sortOrder: 0)
        let other = Area(name: "Print", icon: .book, sortOrder: 1)
        var project = Project(name: "Print", areaID: area.id)
        var chat = Chat(title: "Letter", role: .task, projectID: project.id)
        var state = AppState()
        state.areas = [area, other]
        state.projects = [project]
        state.chats = [chat]
        let scope = ContextScope.chat(chat.id)
        #expect(MemoryScopeOptions.parents(of: scope, in: state) == [.project(project.id), .area(area.id), .global])
        #expect(ContextScope.area(area.id).scopeTitle(in: state) != ContextScope.project(project.id).scopeTitle(in: state))
        project.areaID = nil
        state.projects = [project]
        #expect(MemoryScopeOptions.parents(of: scope, in: state) == [.project(project.id), .global])
        chat.areaID = other.id
        state.chats = [chat]
        #expect(MemoryScopeOptions.parents(of: scope, in: state) == nil)
        state.areas[0].name = "token=synthetic-only"
        #expect(!ContextScope.area(area.id).scopeTitle(in: state).contains("synthetic"))
    }

    @Test func originSummaryCountsOnlyCurrentSavedFactsAndInstructions() {
        let scope = ContextScope.area(UUID())
        let fact = ContextNote(scope: scope, value: "Common paper")
        let instruction = ContextNote(scope: scope, type: .instruction, value: "Use metric")
        var expired = instruction, old = fact, pending = fact
        expired.expires = .distantPast
        old.status = .superseded
        pending.status = .candidate
        let notes = [fact, instruction, expired, old, pending, ContextNote(scope: .global, value: "Other")]
        let summary = MemorySections.current(.init(revision: 1, notes: notes, disabled: [.global]), scope: scope)
        #expect(summary.saved.map(\.id) == [fact.id])
        #expect(summary.instructions.map(\.id) == [instruction.id])
        #expect(summary.candidates.isEmpty)
    }

    @Test func parentWindowCannotFollowAMovedProjectOrOverwriteItsUnsavedDraft() throws {
        let workspace = Workspace(preview: true)
        let a = Area(name: "North", icon: .book, sortOrder: 0)
        let b = Area(name: "South", icon: .book, sortOrder: 1)
        let project = Project(name: "Posters", areaID: a.id)
        workspace.state.areas = [a, b]
        workspace.state.projects = [project]
        let local = ContextScope.project(project.id)
        let origin = MemoryOwner(id: .area(a.id), session: try #require(ChatSession(workspace)), origin: local)
        var draft = MemorySettingsEditor(initial: local)
        draft.receive(.init(revision: 1, notes: [], disabled: []))
        draft.navigate(.add(.instruction))
        draft.draft?.value = "Use captions"
        #expect(origin.available(in: workspace))
        let updated = ContextNote(scope: .area(a.id), type: .instruction, value: "Use labels")
        draft.receive(.init(revision: 2, notes: [updated], disabled: [.global]))
        #expect(draft.dirty && draft.draft?.value == "Use captions" && draft.draft?.scope == local)
        workspace.state.projects[0].areaID = b.id
        #expect(!origin.available(in: workspace))
        workspace.state.projects = [project]
        workspace.deviceID = UUID()
        #expect(!origin.available(in: workspace))
    }

    @Test func bothPreferenceEditorsCheckTrimmedCharactersAndUTF8Bytes() {
        var draft = SettingsFieldDraft("")
        for valid in [String(repeating: "物", count: 2_000), String(repeating: "🐚", count: 2_000)] {
            draft.value = "  \(valid)\n"
            #expect(ChatSettingEdit.preference.accepts(draft))
            draft.value += "!"
            #expect(!ChatSettingEdit.preference.accepts(draft))
        }
        draft.value = String(repeating: "👩‍💻", count: 1_000)
        #expect(draft.value.count < 2_000 && draft.value.utf8.count > 8_000)
        #expect(!ChatSettingEdit.preference.accepts(draft))
        draft.receive("Peer")
        draft.value = "Shorter"
        #expect(!ChatSettingEdit.preference.accepts(draft))
        draft.keepDraft()
        #expect(ChatSettingEdit.preference.accepts(draft))
    }

    @Test func unrelatedSyncCanKeepAPickerOnlyAfterRecheckingTheCatalog() throws {
        let workspace = Workspace(preview: true)
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        var chat = Chat(title: "Posters", role: .task, areaID: UUID())
        let reviewed = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        var next = reviewed.initialSelection(21)
        let document = TurnOption(UUID(), .reference, "Notes", "", eligible: false, version: 3)
        next.includeLocal(document)
        workspace.state.revision += 1
        let synced = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        #expect(synced != reviewed && reviewed.sameReview(as: synced))
        #expect(synced.accepts(next, in: .init(revision: 21, items: [document])))
        #expect(!synced.accepts(next, in: .init(revision: 22, items: [document])))
        #expect(!synced.accepts(next, in: .init(revision: 21, items: [])))
        let before = ContextOptions(revision: 21, items: [document])
        let other = TurnOption(UUID(), .instruction, "Summary", "", eligible: true)
        let changed = TurnOption(document.id, .reference, "Notes", "", eligible: false, version: 4)
        #expect(ChatReviewOptions.unchanged([document.id], from: before, to: .init(revision: 21, items: [other, document])))
        #expect(!ChatReviewOptions.unchanged([document.id], from: before, to: .init(revision: 21, items: [other])))
        #expect(!ChatReviewOptions.unchanged([document.id], from: before, to: .init(revision: 21, items: [changed])))
        workspace.state.settings.preferenceRevision += 1
        #expect(!reviewed.sameReview(as: ChatTurnTarget(workspace, chat: chat, model: local)))
        workspace.state.settings.preferenceRevision -= 1
        chat.areaID = UUID()
        #expect(!reviewed.sameReview(as: ChatTurnTarget(workspace, chat: chat, model: local)))
    }

    @Test func olderDisplayPayloadsDoNotInventAnOwnerOrUpgradeALocalOption() throws {
        let legacy = TurnOption(UUID(), .instruction, "defaults", "", eligible: false)
        let encoded = try AppJSON.encoder().encode(legacy)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("displayScope"))
        let decoded = try AppJSON.decoder().decode(TurnOption.self, from: encoded)
        #expect(decoded.displayScope == nil)
        #expect(!decoded.canChoose(local: false, preview: "Shown", selection: .init(revision: 0)))
        var trace = ContextTrace()
        trace.sources = [.init(id: "R1", kind: .instruction, location: .init(legacy.id), label: "defaults")]
        let old = try AppJSON.decoder().decode(ChatCitationTrace.self, from: AppJSON.encoder().encode(trace))
        #expect(ChatCitationIndex(old, blocks: []).entries.first?.displayScope == nil)
        let area = ContextScope.area(UUID())
        let response = ChatCitationTrace(trace: trace, anchors: [:], displayScopes: ["R1": area])
        var index = ChatCitationIndex(response, blocks: [])
        let entry = try #require(index.entries.first)
        #expect(entry.displayScope == area)
        index.revoke(entry)
        #expect(index.entries.isEmpty)
    }

    @Test func selectedMaterialAndProjectCheckCannotShareADraft() async throws {
        let workspace = Workspace(preview: true)
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let area = UUID()
        var project = Project(name: "Launch", areaID: area)
        project.checkBinding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        workspace.state.projects = [project]
        var chat = Chat(title: "Plans", role: .task, projectID: project.id, areaID: area)
        chat.modelID = local.id
        workspace.state.chats = [chat]
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        workspace.chatRoutesSeen[chat.id] = target.route
        let review = try #require(ProjectCheckReview(workspace: workspace, chat: chat, model: local))
        let check = try #require(review.choice(run: true, report: "weekly.md"))
        let document = TurnOption(UUID(), .reference, "Brief.pdf", "", eligible: false)
        var selection = target.initialSelection(1)
        selection.includeLocal(document)
        workspace.turnSelections[chat.id] = selection
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) != nil)
        selection.useOnlyMaterial(true)
        workspace.turnSelections[chat.id] = selection
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) == nil)
        // A second window still had the check sheet open when the scope changed.
        workspace.projectSelections[chat.id] = check
        #expect(workspace.selectedMaterialIssue(selection, in: chat.id, attached: true) != nil)
        #expect(workspace.selectedMaterialIssue(selection, in: UUID(), attached: false) == nil)
        #expect(await !workspace.send("Review", in: chat.id, modelID: local.id, approveCloud: false))
        #expect(workspace.projectSelections[chat.id] == check)
        #expect(ChatReviewBaseline(selection).matches(workspace.turnSelections[chat.id]))
        workspace.projectSelections[chat.id] = nil
        // Removing the final document cannot silently widen the evidence set.
        selection.remove(document.id)
        workspace.turnSelections[chat.id] = selection
        #expect(workspace.selectedMaterialIssue(selection, in: chat.id, attached: true) == nil)
        #expect(workspace.selectedMaterialIssue(selection, in: chat.id, attached: false) != nil)
        #expect(await !workspace.send("Review", in: chat.id, modelID: local.id, approveCloud: false))
        #expect(workspace.turnSelections[chat.id]?.selectedOnly == true)
        #expect(workspace.state.chats.first?.messages.isEmpty == true)
        selection.useOnlyMaterial(false)
        workspace.turnSelections[chat.id] = selection
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) != nil)
        workspace.turnSelections[chat.id] = target.messageOnlySelection(1)
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) == nil)
    }
}
