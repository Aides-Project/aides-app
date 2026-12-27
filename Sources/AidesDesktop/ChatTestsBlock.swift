import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Never promote a message payload to a test receipt. The authenticated
/// ProjectOperationRow → ChatCommandProgress path supplies ChatTestResults.
struct ChatTestsBlock: View {
    let context: ChatBlockContext
    var body: some View { context.fallback }
}

struct ChatTestResults: View {
    let report: JUnitReport?
    let operationID: UUID
    @ViewState private var showLocalReport = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let report {
                JUnitSummary(report: report, localLabels: nil)
                    .id(operationID)
            } else {
                Text(L10n.text("No complete test report is available for this command."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            if report?.status != .complete {
                ChatJUnitImportButton { showLocalReport = true }
                    .desktopUIFont(.body)
            }
        }
        .sheet(isPresented: $showLocalReport) { ChatJUnitImportSheet() }
        .onChange(of: operationID) { showLocalReport = false }
    }
}

private struct JUnitSummary: View {
    let report: JUnitReport
    let localLabels: [Int: String]?
    @ViewState private var expanded = true
    @ViewState private var shown = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if localLabels == nil {
                Label(ccText("JUnit results from this command", "本次命令的 JUnit 结果"), systemImage: "checklist")
                    .desktopUIFont(.headline)
            }
            if let warning {
                Label(warning, systemImage: report.status == .missing ? "info.circle" : "exclamationmark.triangle")
                    .desktopUIFont(.callout)
                    .foregroundStyle(.secondary)
            }
            if report.status == .complete || report.status == .exitMismatch {
                SettingsActions {
                    Text(ccText("Passed \(report.passed)", "通过 \(report.passed)"))
                    Text(ccText("Failed \(report.failed)", "失败 \(report.failed)"))
                    Text(ccText("Skipped \(report.skipped)", "跳过 \(report.skipped)"))
                }
                .desktopUIFont(.body, weight: .medium, monospacedDigit: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("junit-counts")
                if !report.failures.isEmpty {
                    DisclosureGroup(L10n.text("Failed cases"), isExpanded: $expanded) {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(report.failures.prefix(shown)) { item in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: description(item)).desktopUIFont(.body)
                                    if let label = localLabels?[item.id] {
                                        Text(verbatim: label).desktopCodeFont()
                                    }
                                    Text(verbatim: location(item)).desktopUIFont(.caption).foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                            }
                            if shown < report.failures.count {
                                Button(L10n.text("Show more failures")) { shown += 10 }
                                    .desktopLink()
                            } else if report.failed > report.failures.count {
                                Text(L10n.text("Only the first \(shownCount) failures are listed."))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 3)
                    }
                    .desktopUIFont(.body)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
    }

    private var shownCount: Int { report.failures.count }

    private func description(_ failure: JUnitReport.Failure) -> String {
        failure.isError ? ccText("Error in case #\(failure.id)", "用例 \(failure.id) 出错") :
            ccText("Case #\(failure.id) failed", "用例 \(failure.id) 失败")
    }

    private func location(_ failure: JUnitReport.Failure) -> String {
        if let line = failure.sourceLine {
            return ccText("Reported source line \(line) (XML line \(failure.xmlLine))",
                          "报告中的源代码第 \(line) 行（XML 第 \(failure.xmlLine) 行）")
        }
        return L10n.text("XML line \(failure.xmlLine)")
    }

    private var warning: String? {
        switch report.status {
        case .complete:
            nil
        case .missing:
            L10n.text("No JUnit test cases found.")
        case .invalid:
            L10n.text("The JUnit XML is incomplete or unsupported.")
        case .limit:
            L10n.text("The report exceeds the size, nesting or case limit.")
        case .conflicting:
            L10n.text("Conflicting totals or case outcomes prevent confirming these results.")
        case .exitMismatch:
            L10n.text("The exit code disagrees with the XML. Review the command before relying on these reported counts.")
        }
    }
}

struct ChatJUnitImportButton: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Label(L10n.text("View local test report…"), systemImage: "doc.text.magnifyingglass")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .desktopLink()
        .accessibilityIdentifier("chat-junit-import")
    }
}

struct ChatJUnitImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState private var panel: NSOpenPanel?
    @ViewState private var selection: URL?
    @ViewState private var imported: LocalJUnitImport?
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ccText("Local JUnit report", "本机 JUnit 报告")).desktopUIFont(.title3, weight: .semibold)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.text("Choose one XML file on this Mac (up to 1 MiB). It stays here, outside chat history and command results."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                    if let imported {
                        JUnitSummary(report: imported.report, localLabels: imported.failureLabels)
                    } else if failed {
                        Text(L10n.text("Couldn’t read this file. Choose an unchanged regular file up to 1 MiB, without links."))
                            .fixedSize(horizontal: false, vertical: true)
                    } else if selection != nil {
                        ProgressView().controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Choose XML…")) { choose() }
                    .disabled(panel != nil || selection != nil)
                    .accessibilityIdentifier("junit-choose-local-file")
                Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .desktopUIFont(.body)
        .privacySensitive()
        .padding(20)
        .managementSheetSize(SourcePanel.size(width: 460, height: 375))
        .task(id: selection) {
            guard let selection else { return }
            let value = try? await Self.load(selection)
            guard !Task.isCancelled, self.selection == selection else { return }
            imported = value
            failed = value == nil
            self.selection = nil
        }
        .onDisappear {
            panel?.cancel(nil)
            panel = nil
            selection = nil
            imported = nil
        }
    }

    @concurrent private static func load(_ url: URL) async throws -> LocalJUnitImport {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        return try LocalJUnitImport.open(url)
    }

    private func choose() {
        guard let window = NSApp.keyWindow, panel == nil, selection == nil else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.canCreateDirectories = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.xml]
        picker.allowsOtherFileTypes = false
        picker.message = L10n.text("Choose one XML file on this Mac (up to 1 MiB). It stays here, outside chat history and command results.")
        panel = picker
        picker.beginSheetModal(for: window) { result in
            guard panel === picker else { return }
            panel = nil
            guard result == .OK, picker.urls.count == 1, let url = picker.url else { return }
            failed = false
            imported = nil
            selection = url
        }
    }
}
