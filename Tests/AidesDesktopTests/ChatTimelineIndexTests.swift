import AidesCore
import Testing
@testable import AidesDesktop

@Test func timelineIndexPreservesEveryTurnAcrossSparseScrollWindows() {
    let messages = (0..<5_000).flatMap { index in
        [Message("Question \(index)", role: .user), Message("Answer \(index)", role: .assistant)]
    }
    let turns = ChatTimelineTurns(messages)
    #expect(turns.indices.count == 5_000)
    for row in stride(from: 1, to: messages.count - 2, by: 142) {
        let visible = turns.visibleUserIDs(for: [messages[row].id, messages[row + 2].id])
        #expect(Set(visible.compactMap { turns.indices[$0] }) == [row / 2, row / 2 + 1])
    }
}
