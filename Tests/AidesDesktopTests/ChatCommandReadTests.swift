import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatCommandReadTests {
    private let operation = UUID(), capture = UUID(), now = Date()
    private func row(_ outcome: CommandDisplay.Outcome = .exited, code: Int32? = 2,
                     body: String = "", receipt: UUID? = nil, lease: UUID? = nil,
                     report: JUnitReport? = nil) -> CommandDisplay {
        CommandDisplay(id: receipt ?? operation, program: .macCheck, outcome: outcome, milliseconds: 16,
                       exitCode: code, output: body, standardError: nil, truncated: true, redacted: true,
                       expiresAt: now.addingTimeInterval(20), junit: report, captureID: lease ?? capture)
    }

    @Test func logsCannotMasqueradeAsSummariesOrChangeUnderAnOpenRow() throws {
        let step = OperationPlan.Step(id: operation, action: .validate, status: .verified, exitCode: 2)
        let summary = row()
        #expect(summary.isSummary(for: step, now: now))
        #expect(!summary.isSummary(for: nil, now: now))
        #expect(!summary.isSummary(for: step, now: summary.expiresAt))
        #expect(!row(body: "output").isSummary(for: step, now: now))
        #expect(!row(code: 0).isSummary(for: step, now: now))
        #expect(!row(receipt: UUID()).isSummary(for: step, now: now))
        #expect(row(body: "output").matchesCapture(summary, now: now))
        #expect(!row(lease: UUID()).matchesCapture(summary, now: now))
        #expect(!row(receipt: UUID()).matchesCapture(summary, now: now))
        #expect(!row(code: 0).matchesCapture(summary, now: now))
        #expect(!row().matchesCapture(summary, now: summary.expiresAt))
        let old = try JSONDecoder().decode(OperationPlan.Step.self, from:
            Data("{\"id\":\"\(operation)\",\"action\":\"validate\",\"status\":\"verified\"}".utf8))
        #expect(old.exitCode == nil)
    }

    @Test func incompleteExecutionHasNoExitOrTestCount() {
        let failed = OperationPlan.Step(id: operation, action: .validate, status: .failed, exitCode: 0)
        let running = OperationPlan.Step(id: operation, action: .validate, status: .dispatched, exitCode: 0)
        #expect(failed.exitCode == nil && running.exitCode == nil)
        #expect(PlanStage(running, run: .running) == .dispatched)
        #expect(!row().isSummary(for: running, now: now))
        for outcome in [CommandDisplay.Outcome.timedOut, .limit, .unavailable] {
            #expect(row(outcome, code: nil).isSummary(for: failed, now: now))
            #expect(!row(outcome, code: 0).isSummary(for: failed, now: now))
        }
        let cancelled = OperationPlan.Step(id: operation, action: .validate, status: .unknown)
        #expect(row(.cancelled, code: nil).isSummary(for: cancelled, now: now))
    }

    @Test func onlyMixedRunsDisplayChecksAlongsideEdits() {
        var task = RunSummary(title: "Reply", chatID: UUID(), inputMessageID: UUID())
        task.hasOperations = true
        task.status = .completed
        #expect(task.showsOperationDetails(editSummary: false, event: nil))
        task.projectEditReview = false
        #expect(!task.showsOperationDetails(editSummary: true, event: nil))
        task.hasOperationDetails = true
        #expect(task.showsOperationDetails(editSummary: true, event: nil))
        task.status = .waiting
        task.projectEditReview = true
        #expect(!task.showsOperationDetails(editSummary: true, event: nil))
    }

    #if DEBUG
    @Test func bilingualClosedCommandAndTestsNeverRequestLogsOrCaseLabels() throws {
        _ = NSApplication.shared
        let suite = "chat-command-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        let xml = Data("<testsuite><testcase><failure/></testcase></testsuite>".utf8)
        let report = JUnitReport.read(xml, exitCode: 2)
        DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                var requested = false
                let view = CommandTranscript(result: row(report: report)) { _ in
                    requested = true
                    throw ServerError.invalidResponse
                }
                let timeout = CommandTranscript(result: row(.timedOut, code: nil), fetch: view.fetch)
                #expect(view.purpose == (language == .english ? "Isolated project check" : "隔离项目检查"))
                #expect(view.status == (language == .english ? "Exit code 2" : "退出码 2"))
                #expect(timeout.status == (language == .english ? "Timed out" : "已超时"))
                let narrow = NSHostingView(rootView: view.frame(width: 208)).fittingSize
                let wide = NSHostingView(rootView: view.frame(width: 650)).fittingSize
                #expect(narrow.height >= wide.height && wide.height > 0)
                #expect(!requested)
            }
        }
    }
    #endif
}
