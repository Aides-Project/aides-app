import AidesCore
import Testing
@testable import AidesDesktop

@Test func timelineHidesOnlyTheIdleMarkOnAShortSingleTurn() {
    let single = ChatTimelineScale(count: 1, height: 16)
    #expect(!single.showsTicks(canScrollTranscript: false, focused: false, bookmarked: false))
    #expect(single.showsTicks(canScrollTranscript: true, focused: false, bookmarked: false))
    #expect(single.showsTicks(canScrollTranscript: false, focused: true, bookmarked: false))
    #expect(single.showsTicks(canScrollTranscript: false, focused: false, bookmarked: true))
    #expect(single.contains(single.position(of: 0)))
    let multiple = ChatTimelineScale(count: 2, height: 27)
    #expect(multiple.showsTicks(canScrollTranscript: false, focused: false, bookmarked: false))
}

@Test func timelinePositionsAreInvertibleAndClampToTheChat() {
    let scale = ChatTimelineScale(count: 14, height: 170)
    for index in 0..<14 {
        #expect(scale.nearest(to: scale.position(of: index)) == index)
    }
    #expect(scale.nearest(to: -1_000) == 0)
    #expect(scale.nearest(to: 1_000) == 13)
    #expect(!scale.contains(-1_000))
}

@Test func denseTimelinesThinTheDrawingWithoutDroppingJumpTargets() {
    let scale = ChatTimelineScale(count: 1_000, height: 190)
    #expect(scale.tickCount < scale.count)
    #expect(scale.position(ofTick: 1) - scale.position(ofTick: 0) >= 8)
    let ticksFromReadingRange = Set((552...576).map { scale.tick(for: $0) })
    #expect(ticksFromReadingRange.count < 25)
    #expect(ticksFromReadingRange.contains(scale.tick(for: 576)))
    #expect(scale.nearest(to: scale.position(of: 576)) == 576)
}

@Test func timelineScrubProgressIsContinuousBetweenMarkersAndClamped() {
    let scale = ChatTimelineScale(count: 3, height: 100)
    let start = scale.position(of: 0)
    let middle = scale.position(of: 1)
    let end = scale.position(of: 2)

    #expect(scale.fraction(at: start - 20) == 0)
    #expect(scale.fraction(at: (start + middle) / 2) == 0.25)
    #expect(scale.fraction(at: middle) == 0.5)
    #expect(scale.fraction(at: end + 20) == 1)
}

@Test func timelineMarksOnlyUserMessagesAndHighlightsTheTurnBeingRead() {
    let intro = Message("App notice", role: .system)
    let first = Message("First question", role: .user)
    let firstAnswer = Message("First answer", role: .assistant)
    let second = Message("Follow-up question", role: .user)
    let secondAnswer = Message("Follow-up answer", role: .assistant)
    let turns = ChatTimelineTurns([intro, first, firstAnswer, second, secondAnswer])

    #expect(turns.userMessages.map(\.id) == [first.id, second.id])
    #expect(turns.visibleUserIDs(for: [intro.id]).isEmpty)
    #expect(turns.visibleUserIDs(for: [firstAnswer.id]) == [first.id])
    #expect(turns.visibleUserIDs(for: [firstAnswer.id, secondAnswer.id]) == [first.id, second.id])
}

@Test func longTimelineKeepsEveryTickBeyondTheViewport() {
    let viewport = ChatTimelineViewport(windowHeight: 900, availableHeight: 700, count: 200)
    let scale = ChatTimelineScale(count: viewport.count, height: viewport.contentHeight)

    #expect(viewport.height == 400)
    #expect(viewport.maxOffset > 0)
    #expect(scale.tickCount == viewport.count)
    #expect(viewport.reveal(scale.position(of: 199), from: 0) == viewport.maxOffset)
    #expect(viewport.reveal(scale.position(of: 1), from: viewport.maxOffset) == 11)
}

@Test func timelineEdgePullIsLimitedAndRequiresAnActualEnd() {
    let viewport = ChatTimelineViewport(windowHeight: 900, availableHeight: 700, count: 200)
    #expect(viewport.pull(at: -100, offset: 0) == 12)
    #expect(viewport.pull(at: -100, offset: 1) == 0)
    #expect(viewport.pull(at: viewport.height + 100, offset: viewport.maxOffset) == -12)
    #expect(viewport.pull(at: viewport.height + 100, offset: viewport.maxOffset - 1) == 0)
    #expect(viewport.pull(at: 20, offset: 0) == 0)
}

@Test func timelineScrollsAtHalfSpeedWithoutDampingNativeOverscroll() {
    let viewport = ChatTimelineViewport(windowHeight: 900, availableHeight: 700, count: 200)
    let nativeEnd = viewport.scrollOffset(for: viewport.maxOffset)

    #expect(viewport.tickOffset(for: 100) == 50)
    #expect(viewport.scrollOffset(for: 50) == 100)
    #expect(abs(viewport.scrollContentHeight - (viewport.height + nativeEnd)) < 0.001)
    #expect(viewport.tickOffset(for: nativeEnd) == viewport.maxOffset)
    #expect(viewport.tickOffset(for: -5) == -5)
    #expect(abs(viewport.tickOffset(for: nativeEnd + 5) - (viewport.maxOffset + 5)) < 0.001)
}
