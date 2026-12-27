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
            func find(_ view: NSView) -> NSTableView? {
                if let sheet = view as? NSTableView { return sheet }
                for subview in view.subviews {
                    if let sheet = find(subview) { return sheet }
                }
                return nil
            }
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
}
