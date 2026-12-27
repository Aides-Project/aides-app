import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct MemoryHierarchyTests {
    @Test func onlyRealDestinationChoicesShowAPicker() {
        let area = Area(name: "Work", icon: .briefcase, sortOrder: 1)
        let project = Project(name: "Visit", areaID: area.id)
        let answer = Message("Response", role: .assistant)
        let question = Message("Question", role: .user)
        var chat = Chat(title: "Trip", role: .project, projectID: project.id)
        chat.messages = [question, answer]
        var state = AppState()
        func canChoose(_ scope: ContextScope, _ source: Message? = nil) -> Bool {
            MemoryScopeOptions(state: state, initial: scope, message: source).canChoose
        }
        #expect(!canChoose(.global))
        state.areas = [area]
        state.projects = [project]
        state.chats = [chat]
        #expect(canChoose(.global))
        #expect(!canChoose(.area(area.id)))
        #expect(!canChoose(.project(project.id)))
        #expect(!canChoose(.chat(chat.id), answer))
        #expect(canChoose(.chat(chat.id), question))
    }

    @Test func messageExcerptsPreserveSourceWithoutImplicitlySavingSurroundingText() {
        let source = Message("Private note. 会议 10:00 📆. Unrelated details.", role: .user)
        let scope = ContextScope.chat(UUID())
        var editor = MemorySettingsEditor(initial: scope, message: source, excerpt: "会议 10:00 📆")
        editor.receive(.init(revision: 1, notes: [], disabled: []))
        editor.navigate(.scope(.global))
        guard let draft = editor.draft, let request = editor.request(.save(draft)),
              case .save(let proposed) = request.change else { Issue.record("Expected a scoped excerpt"); return }
        #expect(proposed.value == "会议 10:00 📆" && proposed.source == source.id)
        #expect(!proposed.eligible && proposed.scope == .global)
        for stale in ["", "Other chat", "会议 11:00"] {
            let blocked = MemorySettingsEditor(initial: scope, message: source, excerpt: stale)
            #expect(blocked.draft?.value.isEmpty == true && !blocked.valid)
        }
    }

    @Test func aDisabledParentPausesCaptureWithoutOverwritingTheLocalChoice() {
        let area = Area(name: "Work", icon: .briefcase, sortOrder: 1)
        let project = Project(name: "Visit", areaID: area.id)
        let chat = Chat(title: "Trip", role: .project, projectID: project.id)
        var state = AppState()
        state.areas = [area]
        state.projects = [project]
        state.chats = [chat]
        let parent = ContextScope.area(area.id)
        let child = ContextScope.project(project.id)
        let leaf = ContextScope.chat(chat.id)
        func reason(_ scope: ContextScope, _ disabled: Set<ContextScope>) -> ContextScope? {
            MemoryScopeOptions.disabledParent(of: scope, state: state, disabled: disabled)
        }
        #expect(reason(leaf, [parent]) == parent)
        #expect(reason(leaf, [child]) == child)
        #expect(reason(child, [parent]) == parent)
        #expect(reason(parent, [.global]) == .global)
        #expect(reason(leaf, [child, leaf]) == nil)
        #expect(reason(leaf, [.area(UUID())]) == nil)
        #expect(reason(parent, [child]) == nil)
    }

    @Test func filtersOnlyApplyToSearchableMemoriesAndRemainClearableAfterSync() {
        let scope = ContextScope.area(UUID())
        let instruction = ContextNote(scope: scope, type: .instruction, value: "English")
        var suggestion = ContextNote(scope: scope, value: "会议")
        suggestion.status = .candidate
        func sections(_ notes: [ContextNote], _ query: String) -> MemorySections {
            MemorySections(.init(revision: 1, notes: notes, disabled: []), scope: scope, search: query)
        }
        let empty = sections([instruction, ContextNote(scope: .global, value: "会议")], "")
        #expect(!empty.showsSearch && !empty.noMatches)
        let match = sections([instruction, suggestion], " 会 ")
        #expect(match.showsSearch && !match.noMatches && match.candidates.count == 1)
        #expect(match.contains(instruction.id) && match.contains(suggestion.id))
        let saved = ContextNote(scope: scope, value: "Lunch")
        #expect(!sections([instruction, suggestion, saved], "会议").contains(saved.id))
        #expect(sections([instruction, suggestion, saved], "").contains(saved.id))
        let removed = sections([instruction], "会议")
        #expect(removed.showsSearch && removed.noMatches && removed.instructions.count == 1)
        let spaces = sections([], "  ")
        #expect(spaces.showsSearch && !spaces.noMatches)
    }

    @Test func staleRejectionCannotForgetAcceptedOrSupersededContent() {
        var note = ContextNote(scope: .global, value: "Initial")
        note.status = .candidate
        var editor = MemorySettingsEditor()
        editor.receive(.init(revision: 1, notes: [note], disabled: []))
        #expect(editor.canForget(note))
        let preview = note
        note.status = .confirmed
        editor.receive(.init(revision: 2, notes: [note], disabled: []))
        #expect(!editor.canForget(preview) && editor.canForget(note))
        editor.navigate(.edit(note.id))
        editor.draft?.value = "Unsaved"
        #expect(!editor.canForget(note) && editor.dirty)
        editor.navigate(.cancel, discarding: true)
        note.status = .superseded
        editor.receive(.init(revision: 3, notes: [note], disabled: []))
        #expect(!editor.canForget(note) && editor.request(.forget(note.id)) == nil)
    }
}
