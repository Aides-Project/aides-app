import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension HomeAgentDesktopTests {
    @Test @MainActor func scopeAdjustmentBelongsOnlyToTheCurrentLastReply() {
        var thread = HomeAgentConversation()
        let turn = HomeAgentConversation.Turn(question: "Where are my queued exports?", answer: "Confirm the device.")
        thread.turns = [turn, turn]
        let reading = HomeAgentReading()
        reading.select(thread)
        reading.research.question = "Unsent research draft"
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 12)
        snapshot.conversations = [thread]
        let studio = HomeScopeCorrection.Device(id: UUID(), name: "Studio")
        func correction(_ revision: Int, _ turn: Int) -> HomeScopeCorrection {
            HomeScopeCorrection(title: "Exports", statuses: [.queued], devices: [studio, .init(id: UUID(), name: "Laptop")],
                                initial: .init(revision: revision, turn: turn, origin: .pending, target: .unrestricted))
        }
        #expect(reading.scopeCorrection(in: snapshot) == nil)
        snapshot.scopeCorrections = [thread.id: correction(11, 1)]
        #expect(reading.scopeCorrection(in: snapshot) == nil)
        snapshot.scopeCorrections = [thread.id: correction(12, 0)]
        #expect(reading.scopeCorrection(in: snapshot) == nil)
        let current = correction(12, 1)
        snapshot.scopeCorrections = [thread.id: current]
        #expect(reading.scopeCorrection(in: snapshot) == current)
        #expect(reading.scopeEdit == nil)
        reading.scopeEdit = current.initial
        var previousNames = current.initial
        previousNames.devicesVersion = "previous"
        #expect(!current.acceptsSelection(previousNames))
        #expect(current.wideningNotice(for: current.initial) == nil)
        reading.scopeEdit?.origin = .unrestricted
        #expect(current.acceptsSelection(reading.scopeEdit ?? current.initial))
        #expect(current.wideningNotice(for: reading.scopeEdit ?? current.initial) != nil)
        var anyOrigin = current.initial
        anyOrigin.origin = .unrestricted
        anyOrigin.target = .device(studio.id)
        #expect(current.wideningNotice(for: anyOrigin) == L10n.text("Search will include tasks submitted to \(studio.name) from any device."))
        var pendingTarget = current.initial
        pendingTarget.origin = .unrestricted
        pendingTarget.target = .pending
        let opposite = HomeScopeCorrection(title: current.title, statuses: current.statuses,
                                           devices: current.devices, initial: pendingTarget)
        var anyTarget = pendingTarget
        anyTarget.origin = .device(studio.id)
        anyTarget.target = .unrestricted
        #expect(opposite.wideningNotice(for: anyTarget) == L10n.text("Search will include tasks submitted from \(studio.name) to any device."))
        #expect(current.filters.contains("Exports") && current.filters.contains(L10n.text("Queued")))
        #expect(!current.filters.contains("·"))
        #expect(reading.research.question == "Unsent research draft")
        #expect(reading.conversation(in: snapshot) == thread)
        snapshot.conversations[0].turns.append(turn)
        #expect(reading.scopeCorrection(in: snapshot) == nil)
        snapshot.conversations = [thread]
        snapshot.conversations[0].archived = true
        #expect(reading.scopeCorrection(in: snapshot) == nil)
        snapshot.conversations = []
        #expect(reading.scopeCorrection(in: snapshot) == nil)
        reading.overview()
        #expect(reading.scopeEdit == nil)
        reading.select(thread)
        #expect(reading.research.question == "Unsent research draft")
    }
}
