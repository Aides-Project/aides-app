import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct MemorySettingsEditorTests {
    @Test func onlyTheCitedVersionOpensAndPeerChangesKeepTheDraft() throws {
        let scope = ContextScope.project(UUID())
        var record = note("Original", scope: scope)
        let source = ContextCitation(id: "R2", kind: .memory, location: .init(record.id, version: 1), label: "Paper")
        var editor = MemorySettingsEditor()
        editor.receive(snapshot(1,[record]))
        let missing = editor.open(source, scopes: [.global])
        let found = editor.open(source, scopes: [.global,scope])
        #expect(!missing && found)
        #expect(editor.scope == scope && editor.current?.id == record.id)
        editor.draft?.value = "Private draft"
        editor.draft?.expires = .distantPast
        #expect(editor.dirty && !editor.valid)
        record.version = 2
        editor.receive(snapshot(2,[record]))
        #expect(editor.conflict && editor.draft?.value == "Private draft")
        var fresh = MemorySettingsEditor()
        fresh.receive(snapshot(2,[record]))
        let stale = fresh.open(source, scopes: [scope])
        #expect(!stale)
        record.version = 1
        record.expires = .distantPast
        fresh.receive(snapshot(3,[record]))
        let expired = fresh.open(source, scopes: [scope])
        #expect(!expired)
        #expect(ChatCitation.caption(source, language: .simplifiedChinese).contains("已确认记忆"))
        let suggestion = ContextCitation(id: "R3", kind: .history, location: .init(UUID()),
                                        label: "Earlier assistant proposal (unverified)")
        #expect(ChatCitation.caption(suggestion, language: .simplifiedChinese).contains("助手之前的建议"))
    }

    @Test func rememberingEitherSpeakerKeepsOnlyTheChosenTextAndItsSource() throws {
        let scope = ContextScope.chat(UUID())
        let text = "Atlas · Thursday · 09:00"
        for message in [Message(text, role: .user), Message(text, role: .assistant)] {
            for excerpt: String? in [nil, "Thursday"] {
                var editor = MemorySettingsEditor(initial: scope, message: message, excerpt: excerpt)
                let draft = try #require(editor.draft)
                #expect(editor.request(.save(draft)) == nil)
                editor.receive(snapshot(2, []))
                editor.receive(snapshot(1, []))
                let edit = try #require(editor.request(.save(draft)))
                guard case .save(let note) = edit.change else {
                    Issue.record("Expected an explicit memory save")
                    return
                }
                #expect(edit.revision == 2 && note.scope == scope && note.source == message.id)
                #expect(note.value == (excerpt ?? text) && !note.automatic && !note.eligible)
                #expect(editor.draft?.id == draft.id && !editor.dirty)
            }
            var stale = MemorySettingsEditor(initial: scope, message: message, excerpt: "Friday")
            stale.receive(snapshot(2, []))
            let empty = try #require(stale.draft)
            #expect(empty.value.isEmpty && !stale.valid && stale.request(.save(empty)) == nil)
        }
    }
    private func snapshot(_ revision: Int, _ notes: [ContextNote]) -> MemorySettings {
        MemorySettings(revision: revision, notes: notes, disabled: [])
    }

    private func note(_ text: String, scope: ContextScope = .global) -> ContextNote {
        var value = ContextNote(scope: scope, value: text)
        value.version = 1
        return value
    }

    @Test func scopePickerResolvesProjectParentAndNeverOffersUnrelatedAreas() {
        let area = Area(name: "Work", icon: .briefcase, sortOrder: 1)
        let other = Area(name: "Work", icon: .briefcase, sortOrder: 2)
        let project = Project(name: "Travel", areaID: area.id)
        var chat = Chat(title: "Travel", role: .project, projectID: project.id)
        let user = Message("准备资料", role: .user)
        let answer = Message("Details", role: .assistant)
        let temporary = answer.displaying("Temporary", until: .distantFuture)
        let system = Message("Internal", role: .system)
        chat.messages = [user, answer, system]
        var state = AppState()
        state.areas = [area, other]
        state.projects = [project]
        state.chats = [chat]
        func options(_ initial: ContextScope, _ message: Message? = nil) -> [ContextScope] {
            MemoryScopeOptions(state: state, initial: initial, message: message).scopes
        }
        #expect(options(.global) == [.global, .area(area.id), .area(other.id), .project(project.id), .chat(chat.id)])
        #expect(options(.area(area.id)) == [.area(area.id)])
        #expect(options(.project(project.id)) == [.project(project.id)])
        #expect(options(.chat(chat.id), user) == [.chat(chat.id), .project(project.id), .area(area.id), .global])
        #expect(options(.chat(chat.id), answer) == [.chat(chat.id)])
        #expect(options(.chat(chat.id), system).isEmpty)
        #expect(options(.chat(chat.id), temporary).isEmpty)
        #expect(options(.chat(chat.id), Message("Other", role: .user)).isEmpty)
        state.chats[0].areaID = other.id
        #expect(options(.chat(chat.id), user).isEmpty)
        state.projects = []
        #expect(options(.project(project.id)).isEmpty)
        state.areas = []
        #expect(options(.area(area.id)).isEmpty)
    }

    @Test func rememberRetainsSourceAndContentAcrossTargetOrRevisionChange() throws {
        let source = Message("会议 09:00", role: .user)
        var editor = MemorySettingsEditor(initial: .chat(UUID()), message: source)
        #expect(editor.draft?.value == source.text)
        #expect(!editor.dirty && !editor.supportsInstructions)
        editor.receive(snapshot(1, []))
        editor.draft?.value = "会议 10:00"
        editor.navigate(.scope(.global))
        editor.receive(snapshot(2, []))
        let draft = try #require(editor.draft)
        #expect(draft.scope == .global && draft.source == source.id && !draft.eligible)
        #expect(draft.value == "会议 10:00")
        #expect(editor.dirty && editor.pending == nil)
        editor.navigate(.cancel)
        #expect(editor.pending == .cancel && editor.draft != nil)
        editor.navigate(.cancel, discarding: true)
        #expect(editor.draft == nil && !editor.dirty)
    }

    @Test func visibleSectionsRespectScopeStatusSearchAndInstructionLimits() {
        let area = ContextScope.area(UUID())
        var instruction = note("提醒", scope: area)
        instruction.type = .instruction
        let saved = note("台北会议", scope: area)
        var candidate = note("Meet", scope: area)
        candidate.status = .candidate
        var superseded = saved
        superseded.status = .superseded
        let settings = snapshot(1, [note("台北会议"), instruction, candidate, saved, superseded])
        let sections = MemorySections(settings, scope: area, search: "")
        #expect(sections.saved.map(\.id) == [saved.id])
        #expect(sections.candidates.map(\.id) == [candidate.id])
        #expect(sections.instructions.map(\.id) == [instruction.id])
        let filtered = MemorySections(settings, scope: area, search: "  台北 ")
        #expect(filtered.saved.map(\.id) == [saved.id])
        #expect(filtered.candidates.isEmpty)
        #expect(filtered.instructions.count == 1)
        for scope in [ContextScope.global, .chat(UUID()), area, .project(UUID())] {
            var editor = MemorySettingsEditor(initial: scope)
            editor.navigate(.add(.instruction))
            switch scope {
            case .area, .project: #expect(editor.draft?.type == .instruction)
            case .global, .chat: #expect(editor.draft == nil)
            }
        }
    }

    @Test func independentActionsAndFailedSavePreserveTheActiveDraft() throws {
        let existing = note("One")
        var candidate = note("Two")
        candidate.status = .candidate
        let other = note("Three")
        var editor = MemorySettingsEditor()
        editor.receive(snapshot(4, [existing, candidate, other]))
        editor.navigate(.edit(existing.id))
        editor.draft?.value = "我的草稿"
        let save = try #require(editor.request(.save(existing)))
        guard case .save(let payload) = save.change else { Issue.record("Expected note edit"); return }
        #expect(save.revision == 4 && payload.value == "我的草稿")
        // Failed request: no successful receipt. A refresh must preserve the pending input.
        editor.receive(snapshot(4, [existing, candidate, other]))
        #expect(editor.dirty && editor.draft?.value == "我的草稿")
        #expect(editor.request(.forget(existing.id)) == nil)
        #expect(editor.request(.forget(other.id))?.revision == 4)
        editor.receive(snapshot(5, [existing, candidate]))
        let accept = try #require(editor.request(.save(candidate)))
        guard case .save(let accepted) = accept.change else { Issue.record("Expected acceptance"); return }
        #expect(accepted.id == candidate.id && accepted.status == .confirmed)
        #expect(accept.revision == 5 && editor.dirty)
        editor.receive(snapshot(6, [existing, accepted]))
        #expect(editor.request(.save(candidate)) == nil)
        #expect(editor.request(.automatic(.global, false))?.revision == 6)
        editor.receive(snapshot(7, [existing, accepted]))
        editor.receive(snapshot(3, []))
        #expect(editor.settings?.revision == 7 && editor.draft?.value == "我的草稿")
        editor.receive(snapshot(8, [payload, accepted]), savedDraft: existing.id)
        #expect(editor.draft == nil && !editor.dirty)
    }

    @Test func dirtyDraftGuardsScopeAddEditAndCancel() {
        let existing = note("One")
        let next = note("Two")
        var editor = MemorySettingsEditor()
        editor.receive(snapshot(1, [existing, next]))
        editor.navigate(.edit(existing.id))
        editor.draft?.topic = "会议"
        for target in [MemorySettingsEditor.Destination.edit(next.id), .add(.fact), .scope(.area(UUID())), .cancel] {
            editor.navigate(target)
            #expect(editor.pending == target)
            #expect(editor.scope == .global && editor.draft?.topic == "会议")
            editor.pending = nil
        }
        editor.navigate(.edit(next.id), discarding: true)
        #expect(editor.draft?.id == next.id && !editor.dirty)
    }

    @Test func remoteEditsRequireExplicitReviewAndRemovalCannotBeUndoneBySaving() throws {
        var existing = note("First")
        existing.eligible = true
        var editor = MemorySettingsEditor()
        editor.receive(snapshot(1, [existing]))
        editor.navigate(.edit(existing.id))
        editor.draft?.value = "Mine"
        let deadline = Date.now.addingTimeInterval(600)
        editor.draft?.expires = deadline
        var latest = existing
        latest.version += 1
        latest.value = "Peer"
        latest.eligible = false
        editor.receive(snapshot(2, [latest]))
        #expect(editor.conflict && !editor.valid && editor.request(.save(existing)) == nil)
        editor.resolveConflict(keepDraft: true)
        let draft = try #require(editor.draft)
        #expect(draft.version == latest.version && draft.value == "Mine" && !draft.eligible)
        #expect(draft.expires == deadline)
        #expect(editor.request(.save(draft))?.revision == 2 && editor.dirty)
        editor.receive(snapshot(3, []))
        editor.resolveConflict(keepDraft: true)
        #expect(editor.conflict && editor.draft?.value == "Mine")
        #expect(editor.request(.save(draft)) == nil)
    }

    @Test func aLostReceiptDoesNotAllowReplayOrWidenCloudPermissionOnRebase() throws {
        var editor = MemorySettingsEditor()
        editor.receive(snapshot(1, []))
        editor.navigate(.add(.fact))
        editor.draft?.value = "Draft on first device"
        editor.draft?.eligible = false
        var synced = try #require(editor.draft)
        synced.version = 1
        synced.value = "Concurrent update"
        synced.eligible = true
        editor.receive(snapshot(2, [synced]))
        #expect(editor.conflict && !editor.valid)
        editor.resolveConflict(keepDraft: true)
        #expect(editor.draft?.eligible == false)
        #expect(editor.draft?.value == "Draft on first device")
        #expect(editor.draft?.version == 1)
    }

    @Test func onlyAnExistingGlobalRefinementSettingCanBeCleared() throws {
        var editor = MemorySettingsEditor()
        editor.receive(snapshot(1, []))
        #expect(!editor.canClearRefinement)
        #expect(editor.request(.refinement(nil)) == nil)
        #expect(editor.request(.refinement(UUID())) == nil)

        var candidate = note("Keep this exact suggestion")
        candidate.status = .candidate
        let saved = note("Existing memory")
        var legacy = snapshot(2, [candidate, saved])
        legacy.refinementModelID = UUID()
        editor.receive(legacy)
        try #require(editor.canClearRefinement)
        #expect(editor.request(.refinement(legacy.refinementModelID)) == nil)
        #expect(editor.request(.refinement(UUID())) == nil)

        var fromChat = MemorySettingsEditor(initial: .chat(UUID()), message: Message("A memory", role: .user))
        fromChat.receive(legacy)
        fromChat.navigate(.scope(.global))
        #expect(!fromChat.canClearRefinement && fromChat.request(.refinement(nil)) == nil)
        editor.navigate(.scope(.area(UUID())))
        #expect(!editor.canClearRefinement && editor.request(.refinement(nil)) == nil)
        editor.navigate(.scope(.global))

        editor.navigate(.add(.fact))
        editor.draft?.value = "Unsaved"
        let edit = try #require(editor.request(.refinement(nil)))
        #expect(edit.revision == 2)
        guard case .refinement(nil) = edit.change else {
            Issue.record("Expected a clear-only request")
            return
        }
        editor.receive(snapshot(3, legacy.notes))
        editor.receive(legacy)
        #expect(!editor.canClearRefinement && editor.request(.refinement(nil)) == nil)
        #expect(editor.draft?.value == "Unsaved" && editor.dirty)
        let groups = MemorySections(try #require(editor.settings), scope: .global, search: "")
        #expect(groups.saved.map(\.id) == [saved.id])
        #expect(groups.candidates.map(\.id) == [candidate.id])
        #expect(editor.request(.save(candidate))?.revision == 3)
        #expect(editor.request(.automatic(.global, false))?.revision == 3)
    }

    @Test func rejectAndChangingPreferencesCannotSubmitForOtherScopes() {
        var candidate = note("Candidate")
        candidate.status = .candidate
        let other = ContextScope.project(UUID())
        let elsewhere = note("Other", scope: other)
        var editor = MemorySettingsEditor()
        editor.receive(snapshot(1, [candidate, elsewhere]))
        #expect(editor.request(.forget(candidate.id))?.revision == 1)
        #expect(editor.request(.forget(elsewhere.id)) == nil)
        #expect(editor.request(.automatic(other, false)) == nil)
        editor.navigate(.scope(other))
        #expect(editor.request(.refinement(nil)) == nil)
        #expect(editor.request(.save(candidate)) == nil)
        editor.navigate(.add(.instruction))
        editor.draft?.value = "Prefer concise updates"
        var remote = note("Already added", scope: other)
        remote.type = .instruction
        editor.receive(snapshot(2, [remote]))
        #expect(editor.conflict && editor.dirty && !editor.valid)
    }

    @Test func newManualFactsFollowModelButExistingRestrictionsAndInputLimitsRemain() {
        var editor = MemorySettingsEditor()
        let privateNote = note("Existing")
        editor.receive(snapshot(1, [privateNote]))
        editor.navigate(.edit(privateNote.id))
        #expect(editor.draft?.eligible == false)
        editor.navigate(.add(.fact))
        #expect(editor.draft?.eligible == true)
        editor.draft?.value = "   "
        #expect(!editor.valid)
        editor.draft?.value = String(repeating: "会", count: 2000)
        editor.draft?.topic = String(repeating: "题", count: 100)
        #expect(editor.valid)
        editor.draft?.topic += "字"
        #expect(!editor.valid)
        editor.draft?.topic = ""
        editor.draft?.value = String(repeating: "a", count: 2001)
        #expect(!editor.valid)
    }
}
