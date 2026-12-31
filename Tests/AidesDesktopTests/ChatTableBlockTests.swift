import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatTableBlockTests {
    @Test func filteredCountsAgreeWithMatchesAndTotalRows() {
        func label(_ shown: Int, _ loaded: Int = 4, _ total: Int = 12, language: AppLanguage = .english) -> String {
            ChatTableCount.label(shown: shown, loaded: loaded, total: total, filtered: true, language: language)
        }
        #expect(label(0) == "0 matches\nLoaded the first 4 of 12 rows")
        #expect(label(1) == "1 match\nLoaded the first 4 of 12 rows")
        #expect(label(2) == "2 matches\nLoaded the first 4 of 12 rows")
        #expect(label(1, 1, 1) == "1 of 1 row")
        #expect(label(1, 4, 4) == "1 of 4 rows")
        #expect(label(1, language: .simplifiedChinese) == "匹配 1 行\n共 12 行，仅载入前 4 行")
    }

    @Test func partialTablesDistinguishLoadedRowsFromFilteredMatches() {
        for chinese in [false, true] {
            let value = ChatTableCount.label(shown: 4, loaded: 4, total: 12, filtered: false,
                                             language: chinese ? .simplifiedChinese : .english)
            #expect(value == (chinese ? "共 12 行，仅载入前 4 行" : "Loaded the first 4 of 12 rows"))
        }
    }

    @Test func loadingAndExportUseTheTotalAsThePluralAndRetainTheSelectedCount() {
        #expect(ChatTableCount.label(shown: 0, loaded: 0, total: 1, filtered: false, language: .english)
                == "0 of 1 row loaded")
        #expect(ChatTableCount.label(shown: 0, loaded: 0, total: 3, filtered: false, language: .simplifiedChinese)
                == "共 3 行，尚未载入数据")
        #expect(ChatTableCount.exporting(1, total: 1, language: .english) == "Exporting 1 of 1 row to CSV.")
        #expect(ChatTableCount.exporting(1, total: 3, language: .english) == "Exporting 1 of 3 rows to CSV.")
        #expect(ChatTableCount.exporting(1, total: 3, language: .simplifiedChinese) == "共 3 行，将导出 1 行到 CSV。")
    }

    /// Runs in the native window matrix. No real chat, clipboard or file panel.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TABLE_WINDOW"] == "1"))
    func narrowAndExpandedVirtualTables() async throws {
        _ = NSApplication.shared
        let workspace = Workspace(preview: true)
        let rows: [ComponentJSON] = (0..<1_000).map { .array([.string("行 \($0)"), .number(Double($0))]) }
        let payload: ComponentJSON = .object([
            "columns": .array([.string("Item"), .string("Cost (USD)")]),
            "rows": .array(rows), "totalRows": .number(1_500)
        ])
        let block = MessageBlock(id: "table", kind: "table", fallback: "Prices", payload: payload)
        let reply = Message("Prices", role: .assistant, presentation: .init(blocks: [block]))
        var chat = Chat(title: "Fixture", role: .task)
        chat.messages = [reply]
        workspace.state.chats = [chat]
        let context = ChatBlockContext(workspace: workspace, chat: chat, message: reply, block: block,
                                       scope: .init(workspace, chat, reply, block), lifetime: ChatBlockLifetime())
        for width: CGFloat in [320, 960] {
            let view = ChatTableBlock(context: width == 320 ? context : context.expanded)
                .environment(\.desktopTypography, DesktopTypography(ui: 17, content: 22))
                .frame(width: width)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 720),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            for _ in 0..<50 {
                if nativeTable(host)?.numberOfRows == rows.count { break }
                try await Task.sleep(for: .milliseconds(20))
                host.layoutSubtreeIfNeeded()
            }
            let table = try #require(nativeTable(host))
            #expect(table.numberOfRows == rows.count)
            #expect(table.tableColumns.map(\.title) == ["Item", "Cost (USD)"])
            #expect(table.tableColumns.allSatisfy { $0.sortDescriptorPrototype != nil })
            try await Task.sleep(for: .milliseconds(30))
            table.selectRowIndexes(IndexSet([2, 6]), byExtendingSelection: false)
            try await Task.sleep(for: .milliseconds(30))
            #expect(table.selectedRowIndexes == IndexSet([2, 6]))
            #expect(table.rows(in: table.visibleRect).length < rows.count)
            let cost = try #require(table.tableColumns[1].sortDescriptorPrototype)
            let reverse = try #require(cost.reversedSortDescriptor as? NSSortDescriptor)
            table.sortDescriptors = [cost.ascending ? reverse : cost]
            let sortedSelection = IndexSet([993, 997])
            for _ in 0..<50 {
                if table.selectedRowIndexes == sortedSelection { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(table.selectedRowIndexes == sortedSelection)
        }
    }

    private func nativeTable(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let match = nativeTable(child) { return match }
        }
        return nil
    }
}
