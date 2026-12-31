import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatChartGraphicTests {
    private func fixture() throws -> ChatChartData {
        let points: [ChatChart.Point] = (0..<50).flatMap { i in
            let x = Double(i) / 10
            return [ChatChart.Point(series: "Sine", x: x, y: sin(x)),
                    ChatChart.Point(series: "Cosine", x: x, y: cos(x))]
        }
        return try ChatChartData(chart: ChatChart(kind: .function, title: "Waves", sample: true, points: points),
                                 sha256: "fixture")
    }

    @Test func nativePNGRespectsVisibleSeriesAndCannotOverwrite() throws {
        let data = try fixture()
        for chinese in [true, false] {
            func export(_ hidden: Set<Int>) throws -> Data {
                try #require(ChatChartGraphic.png(data: data, hidden: hidden, language: chinese ? .simplifiedChinese : .english,
                                                 typography: DesktopTypography(ui: chinese ? 20 : 13),
                                                 scheme: chinese ? .dark : .light, accent: DesktopAccent(.blue)))
            }
            let both = try export([])
            let one = try export([0])
            #expect(ArtifactFormat.png.accepts(both))
            #expect(ArtifactFormat.png.accepts(one))
            #expect(both != one)
            #expect(NSBitmapImageRep(data: one)?.pixelsWide == 1920)
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".png")
            try PlotExport.write(both, to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            #expect(throws: (any Error).self) { try PlotExport.write(one, to: url) }
            #expect(try Data(contentsOf: url) == both)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TABLE_WINDOW"] == "1"))
    func nativeChartSelectionRetainsOriginalOffsetThroughSort() async throws {
        _ = NSApplication.shared
        let workspace = Workspace(preview: true)
        let block = MessageBlock(id: "waves", kind: "chart", fallback: "Waves",
                                 artifact: .init(id: UUID(), revision: 1))
        let reply = Message("Waves", role: .assistant, presentation: .init(blocks: [block]))
        var chat = Chat(title: "Fixture", role: .task)
        chat.messages = [reply]
        workspace.state.chats = [chat]
        let context = ChatBlockContext(workspace: workspace, chat: chat, message: reply, block: block,
                                       scope: .init(workspace, chat, reply, block), lifetime: ChatBlockLifetime())
        let data = try fixture()
        let selection = Selection()
        let binding = Binding<Int?>(get: { selection.value }, set: { selection.value = $0 })
        let view = ChatChartTable(context: context, data: data, indices: data.indices(hiding: [0]),
                                  selection: binding, language: .simplifiedChinese).frame(width: 360)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 450),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<80 where !condition() {
                try await Task.sleep(for: .milliseconds(20))
                host.layoutSubtreeIfNeeded()
            }
        }
        try await waitFor { nativeTable(host)?.selectedRow == 4 }
        let table = try #require(nativeTable(host))
        #expect(table.numberOfRows == 50)
        #expect(table.selectedRow == 4)
        table.selectRowIndexes(IndexSet(integer: 12), byExtendingSelection: false)
        try await waitFor { selection.value == 25 }
        #expect(selection.value == 25)
        let sort = try #require(table.tableColumns.first?.sortDescriptorPrototype)
        let reverse = try #require(sort.reversedSortDescriptor as? NSSortDescriptor)
        table.sortDescriptors = [sort.ascending ? reverse : sort]
        try await waitFor { table.selectedRow == 37 }
        #expect(table.selectedRow == 37)
        #expect(selection.value == 25)
        selection.value = 91
        try await waitFor { table.selectedRow == 4 }
        #expect(table.selectedRow == 4)
    }

    @Observable fileprivate final class Selection { var value: Int? = 9 }

    private func nativeTable(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let match = nativeTable(child) { return match }
        }
        return nil
    }
}
