import Testing
@testable import AidesDesktop

@Test func chatSidebarStartsOneQuarterWiderWithUnchangedLimits() {
    let narrow = ChatSidebarSize(windowWidth: 750)
    let regular = ChatSidebarSize(windowWidth: 900)
    let wide = ChatSidebarSize(windowWidth: 1_400)

    #expect(narrow.minimum == 188)
    #expect(regular.minimum == 216)
    #expect(wide.minimum == 244)
    #expect(narrow.clampedWidth(narrow.minimum * ChatSidebarSize.defaultScale) == 235)
    #expect(regular.clampedWidth(regular.minimum * ChatSidebarSize.defaultScale) == 270)
    #expect(wide.clampedWidth(wide.minimum * ChatSidebarSize.defaultScale) == 305)
    #expect(abs(wide.clampedWidth(1_000) - 512.4) < 0.01)
    #expect(wide.clampedWidth(300) == 300)
}

@Test func chatSidebarSnapsOnlyAfterDraggingPastItsMinimum() {
    let size = ChatSidebarSize(windowWidth: 900)
    #expect(size.clampedWidth(200) == size.minimum)
    #expect(!size.snapsClosed(at: size.minimum))
    #expect(!size.snapsClosed(at: size.minimum - 10))
    #expect(size.snapsClosed(at: size.minimum - 20))
}
