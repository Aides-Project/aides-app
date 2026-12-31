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
    var loadCases: (@MainActor () async throws -> JUnitReport?)? = nil
    @ViewState private var showLocalReport = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let report {
                JUnitSummary(report: report, loadCases: loadCases)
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
    var localImport = false
    var loadCases: (@MainActor () async throws -> JUnitReport?)? = nil
    @ViewState private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let warning {
                Label(warning, systemImage: report.status == .missing ? "info.circle" : "exclamationmark.triangle")
                    .desktopUIFont(.callout)
                    .foregroundStyle(.secondary)
            }
            if report.status == .complete {
                DisclosureGroup(isExpanded: $expanded) {
                    if expanded {
                        JUnitCaseList(report: report, localImport: localImport, loadCases: loadCases)
                            .padding(.top, 6)
                    }
                } label: {
                    counts
                }
                .accessibilityIdentifier("junit-disclosure")
            } else if report.status == .exitMismatch {
                counts
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .textSelection(.disabled)
    }

    private var counts: some View {
        SettingsActions {
            Label(localImport ? L10n.text("Local report") : L10n.text("Test results"),
                  systemImage: "checklist")
            Text(L10n.text("Passed \(report.passed)"))
            Text(L10n.text("Failed \(report.failed)"))
            Text(L10n.text("Skipped \(report.skipped)"))
        }
        .desktopUIFont(.body, weight: .medium, monospacedDigit: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("junit-counts")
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

/// Created only while expanded. The parent removes the entire projection
/// when the command lease, session, operation, or authorization changes.
private struct JUnitCaseList: View {
    let report: JUnitReport
    let localImport: Bool
    let loadCases: (@MainActor () async throws -> JUnitReport?)?
    @ViewState private var items: [JUnitReport.TestCase]?
    @ViewState private var unavailable = false
    @ViewState private var start = 0
    @ViewState private var failuresOnly = false
    private let pageSize = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let items {
                if report.failed > 0 && report.failed < items.count {
                    Button(failuresOnly ? L10n.text("Show all cases") :
                            L10n.text("Show failures only")) {
                        failuresOnly.toggle()
                        start = 0
                    }.desktopLink()
                }
                let rows = failuresOnly ? items.filter { $0.outcome == .failed || $0.outcome == .error } : items
                page(rows)
            } else if unavailable {
                Text(L10n.text("Case details couldn’t be verified. Check access or reopen the results."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            } else if !localImport && loadCases == nil {
                Text(L10n.text("Only summary data is available for this report."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                ForEach(report.failures.prefix(start + pageSize)) { failure in
                    caseRow(failure.id, name: nil, outcome: failure.isError ? .error : .failed,
                            xmlLine: failure.xmlLine, sourceLine: failure.sourceLine)
                }
                if start + pageSize < report.failures.count {
                    Button(L10n.text("Show more failures")) { start += pageSize }.desktopLink()
                } else if report.failed > report.failures.count {
                    Text(L10n.text("Only the first \(report.failures.count) failures are listed."))
                        .desktopUIFont(.caption).foregroundStyle(.secondary)
                }
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(L10n.text("Loading test cases"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            let detail: JUnitReport?
            if localImport { detail = report }
            else if let loadCases { detail = try? await loadCases() }
            else { return }
            guard !Task.isCancelled else { return }
            items = detail?.details(matching: report)
            unavailable = items == nil
        }
        .onDisappear {
            items = nil
            unavailable = false
        }
    }

    @ViewBuilder
    private func page(_ rows: [JUnitReport.TestCase]) -> some View {
        ForEach(rows.dropFirst(start).prefix(pageSize)) { item in
            caseRow(item.id, name: item.name, outcome: item.outcome,
                    xmlLine: item.xmlLine, sourceLine: item.sourceLine)
        }
        if rows.count > pageSize {
            SettingsActions {
                Button(L10n.text("Previous")) { start = max(0, start - pageSize) }
                    .disabled(start == 0)
                Text(verbatim: "\(start + 1)–\(min(start + pageSize, rows.count)) / \(rows.count)").monospacedDigit()
                Button(L10n.text("Next")) { start += pageSize }
                    .disabled(start + pageSize >= rows.count)
            }
        }
    }

    private func caseRow(_ id: Int, name: String?, outcome: JUnitReport.TestCase.Outcome,
                         xmlLine: Int, sourceLine: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: JUnitCaseText.title(id, name: name, outcome: outcome))
                .desktopContentFont().fixedSize(horizontal: false, vertical: true)
            if outcome == .error || outcome == .failed {
                Text(verbatim: JUnitCaseText.location(xmlLine, sourceLine: sourceLine))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("junit-case-\(id)")
    }
}

@MainActor
enum JUnitCaseText {
    static func title(_ id: Int, name: String?, outcome: JUnitReport.TestCase.Outcome) -> String {
        let state = switch outcome {
        case .passed: L10n.text("Passed")
        case .failed: L10n.text("Failed")
        case .error: L10n.text("Error")
        case .skipped: L10n.text("Skipped", id: "chatTestsBlock.skipped")
        }
        let prefix = L10n.text("Case #\(id) — \(state)")
        return name.map { "\(prefix)　\($0)" } ?? prefix
    }

    static func location(_ xmlLine: Int, sourceLine: Int?) -> String {
        if let line = sourceLine {
            return L10n.text("Reported source line \(line) (XML line \(xmlLine))")
        }
        return L10n.text("XML line \(xmlLine)")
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
    @ViewState private var panelOwner = WorkspacePresentation()
    @ViewState private var panel: NSOpenPanel?
    @ViewState private var selection: URL?
    @ViewState private var imported: LocalJUnitImport?
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Local JUnit report")).desktopUIFont(.title3, weight: .semibold)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.text("Choose one XML file on this Mac (up to 1 MiB). It stays here, outside chat history and command results."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                    if let imported {
                        JUnitSummary(report: imported.report, localImport: true)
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
        .background { WorkspaceWindowAnchor(owner: panelOwner).allowsHitTesting(false).accessibilityHidden(true) }
        .modalBackdropDismiss(disabled: panel != nil)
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
        guard let window = panelOwner.window, window.isVisible, window.attachedSheet == nil,
              panel == nil, selection == nil else { return }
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
            guard result == .OK, panelOwner.window === window, window.isVisible,
                  picker.urls.count == 1, let url = picker.url else { return }
            failed = false
            imported = nil
            selection = url
        }
    }
}
