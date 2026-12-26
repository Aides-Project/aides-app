import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@Test func chatBlockWidthExpandsWithoutForcingTheChatToGrow() {
    let narrow = ChatReadingWidths(row: 336, viewport: 430)
    #expect(narrow.container(expanded: false) == 336)
    #expect(narrow.container(expanded: true) == 336)
    #expect(narrow.content(expanded: false) == 336)
    #expect(narrow.content(expanded: true) == 960)
    #expect(narrow.page(from: 600, forward: true) == 624)
    #expect(narrow.page(from: 100, forward: false) == 0)
    let wide = ChatReadingWidths(row: 736, viewport: 1300)
    #expect(wide.container(expanded: true) == 1204)
    #expect(wide.content(expanded: true) == 1204)
    #expect(wide.page(from: 0, forward: true) == nil)
    let large = ChatReadingWidths(row: 736, viewport: 3000)
    #expect(large.content(expanded: true) == 1440)
    #expect(ChatReadingWidths(row: 360, viewport: .infinity).container(expanded: true) == 360)
    for invalid in [CGFloat.nan, .infinity, -1, 0] {
        #expect(ChatReadingWidths(row: invalid).content(expanded: true) == nil)
    }
}

@MainActor
@Test func chatBlockRestoresItsOffsetDespiteEarlierPreviewsChangingHeight() {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
    let document = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 1500))
    let row = NSView(frame: NSRect(x: 0, y: 650, width: 480, height: 140))
    scroll.documentView = document
    document.addSubview(row)
    scroll.contentView.scroll(to: .init(x: 0, y: 470))
    let anchor = ChatReadingAnchor()
    anchor.row = row
    anchor.remember()
    anchor.reveal()
    #expect(scroll.contentView.bounds.minY == 574)
    row.setFrameOrigin(.init(x: 0, y: 700))
    scroll.contentView.scroll(to: .init(x: 0, y: 800))
    anchor.restore()
    #expect(scroll.contentView.bounds.minY == 520)
    scroll.contentView.scroll(to: .init(x: 0, y: 450))
    anchor.restore()
    #expect(scroll.contentView.bounds.minY == 450)

    // A return token must never jump a new conversation.
    anchor.remember()
    let next = NSView(frame: document.frame)
    scroll.documentView = next
    next.addSubview(row)
    scroll.contentView.scroll(to: .init(x: 0, y: 200))
    anchor.restore()
    #expect(scroll.contentView.bounds.minY == 200)
    anchor.remember()
    anchor.cancel()
    scroll.contentView.scroll(to: .init(x: 0, y: 350))
    anchor.restore()
    #expect(scroll.contentView.bounds.minY == 350)
}

@Test func openResultStopsFollowingNewMessagesIndependentlyOfSiblingOrder() {
    var open = ChatOpenBlockKey.defaultValue
    #expect(!open)
    for flag in [false, true, false] {
        ChatOpenBlockKey.reduce(value: &open) { flag }
    }
    #expect(open)
}
