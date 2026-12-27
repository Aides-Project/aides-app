import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ChatWeeklyCanvasTests {
    private final class Wire: ChatCanvasConnection {
        let original: WeeklyCanvasPlan
        var applied: WeeklyCanvasPlan
        var calls = [String]()
        var stale = false

        init(_ plan: WeeklyCanvasPlan) {
            original = plan
            applied = plan
        }

        func start() async throws -> CanvasFrame {
            calls.append("start")
            applied = original
            return .init(state: applied.state)
        }

        func send(id: String, value: ComponentJSON) async throws -> CanvasFrame {
            calls.append(id)
            var fields = applied.state.objectValue ?? [:]
            if !stale { fields[id] = value }
            applied = try #require(WeeklyCanvasPlan(weekday: fields["weekday"]?.intValue ?? 0,
                                         saturday: fields["saturday"]?.intValue ?? 0,
                                         sunday: fields["sunday"]?.intValue ?? 0))
            return .init(state: applied.state)
        }

        func stop() { calls.append("stop") }
    }

    @Test func settledFramesOnly() async throws {
        let first = try #require(WeeklyCanvasPlan(weekday: 35, saturday: 60, sunday: 45))
        let next = try #require(WeeklyCanvasPlan(weekday: 40, saturday: 60, sunday: 45))
        let wire = Wire(first)
        let doc = first.document(chinese: true, capturedAt: .now)
        let player = ChatCanvasPlayer(document: doc, canRead: { true }, connect: { wire }, release: {})
        #expect(wire.calls.isEmpty && player.phase == .preview)
        player.startWeekly(restoring: nil)
        try await settle(player)
        player.send(id: "weekday", value: .number(40))
        #expect(player.displayedGoals == next && !player.settled)
        try await settle(player)
        #expect(WeeklyCanvasPlan(state: player.frame.state)?.total == 305)
        player.pause()
        player.send(id: "sunday", value: .number(55))
        #expect(player.phase == .paused && player.displayedGoals == next)
        player.resume()
        #expect(player.phase == .running)
        let csv = try CanvasTransferData.csv(doc, frame: player.frame)
        #expect(String(decoding: csv, as: UTF8.self).hasSuffix("40.0,60.0,45.0,305.0\r\n"))
        #expect(throws: (any Error).self) { try CanvasTransferData.package(doc, frame: player.frame) }
        player.stop()
        #expect(player.phase == .preview && player.displayedGoals == first)
        player.startWeekly(restoring: next)
        try await settle(player)
        #expect(player.displayedGoals == next)
        #expect(wire.calls == ["start", "weekday", "stop", "start", "weekday"])
        wire.stale = true
        player.send(id: "saturday", value: .number(70))
        try await settle(player)
        #expect(player.phase == .failed && player.displayedGoals == first)
    }

    private func settle(_ player: ChatCanvasPlayer) async throws {
        for _ in 0..<100 {
            if player.settled { return }
            try await Task.sleep(for: .milliseconds(3))
        }
        Issue.record("Canvas timed out")
    }
}

extension ChatWeeklyCanvasTests {
    @Test func narrowPreviewWrapsWithoutStarting() throws {
        let plan = try #require(WeeklyCanvasPlan(weekday: 35, saturday: 60, sunday: 45))
        var events = 0
        func measured(_ width: CGFloat) -> CGSize {
            let content = VStack {
                ChatWeeklyCanvasTitle(plan: plan)
                ChatWeeklyCanvas(plan: plan, active: false) { _, _ in events += 1 }
            }
            .environment(\.desktopTypography, DesktopTypography(ui: 20, content: 28))
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: content).fittingSize
        }
        let wide = measured(700)
        let narrow = measured(220)
        #expect(wide.height > 0 && narrow.height > wide.height)
        #expect(narrow.width == 220)
        #expect(events == 0)
    }
}
