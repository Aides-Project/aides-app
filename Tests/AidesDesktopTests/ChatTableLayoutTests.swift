import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatTableLayoutTests {
    @Test func typedValuesRemainTypedAcrossAllRows() throws {
        let table = try #require(ChatTable(columns: ["ID", "分钟", "Mixed", "Empty"], rows: [
            [.string("0001"), .number(0), .number(2), .null],
            [.string("0002"), .number(-3.5), .string("3"), .null],
            [.string("0003"), .null, .null, .null]
        ]))
        for size: CGFloat in [11, 16, 28] {
            let layout = ChatTableLayout(table, metrics: ChatReadingMetrics(bodySize: size))
            #expect(layout.columns.map(\.numeric) == [false, true, false, false])
            #expect(layout.columns.map(\.alignment) == [.left, .right, .left, .left])
            #expect(layout.headerSize == 14.1 * (size / 16))
            #expect(layout.bodySize == 15 * (size / 16))
            #expect(layout.widths(available: 30) == layout.columns.map(\.minimum))
            #expect(layout.widths(available: 704).reduce(0, +) == 704)
        }
    }

    @Test func wrapDescriptionBeforeScrolling() {
        let layout = ChatTableLayout(metrics: ChatReadingMetrics(bodySize: 16), indices: 0..<2, sortable: false) { index in
            var sample = ChatTableLayout.Sample(header: index == 0 ? "Description" : "分钟")
            sample.include(index == 0 ? String(repeating: "a", count: 80) : "280", numeric: index == 1)
            return sample
        }
        let widths = layout.widths(available: 240)
        #expect(widths.reduce(0, +) == 240)
        #expect(widths[0] < layout.columns[0].ideal)
        #expect(widths[1] == layout.columns[1].ideal)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TABLE_WINDOW"] == "1"))
    func wrappedNativeHeaderKeepsFirstRowVisibleAndRemeasuresText() async throws {
        _ = NSApplication.shared
        let text = "Very long item containing multiple lines in the description, with 中文 and emoji 📊"
        let source = try #require(ChatTable(columns: ["Date", "内容", "Cost (USD)"],
            rows: (0..<100).map { [.string("行 \($0)"), .string($0 == 1 ? text : "Reading"), .number(Double($0))] }))
        var heights: [CGFloat] = []
        for width: CGFloat in [320, 704] {
            let view = ChatNativeTable(table: source, rows: source.project(filters: [:]), selected: .constant([]),
                                       sort: .constant([]), missing: "空值", copyRows: {}, menu: { _ in NSMenu() }, open: { _ in })
            let host = NSHostingView(rootView: view.frame(width: width, height: 400))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let sheet = try #require(find(host))
            let scroll = try #require(sheet.enclosingScrollView)
            let header = try #require(sheet.headerView)
            #expect(!sheet.usesAlternatingRowBackgroundColors)
            #expect(abs(scroll.contentView.bounds.minY + header.frame.height) < 1)
            #expect(sheet.rect(ofRow: 1).height > sheet.rect(ofRow: 0).height)
            heights.append(sheet.rect(ofRow: 1).height)
        }
        #expect(heights[0] > heights[1])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TABLE_WINDOW"] == "1"))
    func resizingPreservesSelectionAndScrollsOnlyColumns() async throws {
        _ = NSApplication.shared
        let source = try #require(ChatTable(columns: ["Date", "Long description", "Minutes"],
                                            rows: [[.string("December 21"), .string("A long book title"), .number(42)]]))
        var copies = 0
        let view = ChatNativeTable(table: source, rows: source.project(filters: [:]), selected: .constant([0]),
                                   sort: .constant([]), missing: "No value", copyRows: { copies += 1 },
                                   menu: { _ in NSMenu() }, open: { _ in })
        let host = NSHostingView(rootView: view.environment(\.desktopTypography, DesktopTypography(content: 28)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 340),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for width: CGFloat in [320, 960, 320] {
            window.setContentSize(.init(width: width, height: 340))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let sheet = try #require(find(host))
            let header = try #require(sheet.headerView)
            let scroll = try #require(sheet.enclosingScrollView)
            #expect(sheet.selectedRowIndexes == IndexSet(integer: 0))
            #expect(abs(host.frame.width - width) < 1)
            if width == 320 {
                #expect(sheet.bounds.width > width)
                sheet.scrollColumnToVisible(2)
                #expect(scroll.contentView.bounds.minX > 0)
                #expect(abs((header.superview?.bounds.minX ?? 0) - scroll.contentView.bounds.minX) < 1)
            } else {
                #expect(abs(sheet.bounds.width - width) < 1)
            }
            #expect(window.makeFirstResponder(sheet))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "c",
                charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
            #expect(sheet.performKeyEquivalent(with: event))
        }
        #expect(copies == 3)
    }

    private func find(_ view: NSView) -> NSTableView? {
        if let sheet = view as? NSTableView { return sheet }
        for subview in view.subviews {
            if let sheet = find(subview) { return sheet }
        }
        return nil
    }
}
